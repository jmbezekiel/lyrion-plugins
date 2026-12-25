package Plugins::SmoothMix::Plugin;

# Sends a player one fixed format and levels, trims and crossfades its tracks on
# the server. The audio work is done by helper.pl, one process per track; this
# module decides what each process should do.
#
# Lyrion offers no hook for choosing how a local file is transcoded for one player,
# so three server functions are wrapped, see initPlugin(). For players that do not
# use SmoothMix the wrappers just call the original.

use strict;
use base qw(Slim::Plugin::Base);

use Digest::MD5 qw(md5_hex);
use File::Basename qw(dirname);
use File::Path qw(mkpath);
use File::Spec::Functions qw(catdir catfile);
use Proc::Background;
use Scalar::Util qw(blessed);
use Time::HiRes;

use Slim::Player::CapabilitiesHelper;
use Slim::Player::Playlist;
use Slim::Player::Protocols::File;
use Slim::Player::ReplayGain;
use Slim::Player::TranscodingHelper;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use constant {
	RATE      => 48000,
	LOOKAHEAD => 5,        # tracks to measure ahead of the playing one
	MIN_FADE  => 0.5,
	KEEP_RUN  => 6 * 3600, # seconds until a finished track's working files are deleted
	NONE      => 0,        # Lyrion's transition types
	CROSSFADE => 1,
};

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.smoothmix',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_SMOOTHMIX',
});

my $prefs       = preferences('plugin.smoothmix');
my $serverPrefs = preferences('server');

my %defaults = (
	enabled => 0, level => 1, target => -18, trim => 1, crossfade => 'server', fadetime => 5,
);

# Content types the helper can read, and the program each needs besides sox.
my %needs = (
	flc => 'flac', mp3 => '', ogg => '', ops => '', wav => '', aif => '',
	alc => 'faad', alcx => 'faad', mp4 => 'faad', mp4x => 'faad', aac => 'faad', wvp => 'wvunpack',
);

# Internet radio and other streams only get the fixed format.
my $toFlac = '-t flac -C 0 -b 24 -r ' . RATE . ' -c 2 -';
my %streams = (
	mp3 => "[sox] -q -t mp3 \$FILE\$ $toFlac",
	ogg => "[sox] -q -t ogg \$FILE\$ $toFlac",
	ops => "[sox] -q -t opus \$FILE\$ $toFlac",
	aac => "[faad] -q -w -f 1 \$FILE\$ | [sox] -q --ignore-length -t wav - $toFlac",
	flc => "[flac] -dcs -- \$FILE\$ | [sox] -q --ignore-length -t wav - $toFlac",
);

my ($helper, $analysisDir, $runDir);
my $streamCount = 0;
my @queue;       # tracks waiting to be measured
my $worker;      # { process, job }

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	$helper      = catfile($class->_pluginDataFor('basedir'), 'helper.pl');
	$analysisDir = catdir($serverPrefs->get('cachedir'), 'smoothmix', 'analysis');
	$runDir      = catdir($serverPrefs->get('cachedir'), 'smoothmix', 'run');
	mkpath([$analysisDir, $runDir]);

	$prefs->setValidate({ validator => 'numlimit', low => -30, high => -10 }, 'target');
	$prefs->setValidate({ validator => 'numlimit', low => 1, high => 15 }, 'fadetime');
	$prefs->setChange(\&prefsChanged, qw(enabled crossfade fadetime));

	if (main::WEBUI) {
		require Plugins::SmoothMix::Settings;
		Plugins::SmoothMix::Settings->new;
	}

	Slim::Control::Request::subscribe(\&playlistChanged, [['playlist']]);

	no strict 'refs';
	no warnings 'redefine';

	my $getCommand = \&Slim::Player::TranscodingHelper::getConvertCommand2;
	*{'Slim::Player::TranscodingHelper::getConvertCommand2'} = sub {
		my ($song, $type, $modes, $need, $want, $format, $rate) = @_;
		my $transcoder = !$format && eval { transcoder($song, $type, $modes, $need, $want) };
		$log->error($@) if $@;
		return wantarray ? ($transcoder, undef) : $transcoder if ref $transcoder;
		if ($transcoder) {    # a stream: use our rule, or the normal way if it does not fit
			my @result = $getCommand->($song, $type, $modes, $need, $want, 'flc', $rate);
			return wantarray ? @result : $result[0] if $result[0];
		}
		return $getCommand->(@_);
	};

	my $tokenize = \&Slim::Player::TranscodingHelper::tokenizeConvertCommand2;
	*{'Slim::Player::TranscodingHelper::tokenizeConvertCommand2'} = sub {
		my ($transcoder, $file, $url) = @_;
		return $tokenize->(@_) unless $transcoder->{smoothmix};
		my $command = eval { startTrack($transcoder, $file, $url) };
		$log->error($@) if $@;
		return $command;
	};

	my $gainMode = \&Slim::Player::ReplayGain::fetchGainMode;
	*{'Slim::Player::ReplayGain::fetchGainMode'} = sub {
		my ($class, $client, $song) = @_;
		my $state = $song->pluginData('SmoothMix');
		return undef if $state && $state->{leveled};
		return $gainMode->(@_);
	};

	# this one is an official hook, only unused by the file handler
	*{'Slim::Player::Protocols::File::transitionType'} = \&transitionType
		unless Slim::Player::Protocols::File->can('transitionType');
}

sub getDisplayName { 'PLUGIN_SMOOTHMIX' }

sub shutdownPlugin {
	$worker->{process}->die if $worker;
}

sub clientPrefs {
	my $client = shift;
	my $clientPrefs = $prefs->client($client);
	$clientPrefs->init(\%defaults);
	return $clientPrefs;
}

# In 'player' mode the fade length is the player's own setting. Its check for
# differing sample rates looks at the source files, which no longer matters.
sub prefsChanged {
	my $client = $_[2] or return;
	my $p = clientPrefs($client);
	return unless $p->get('enabled') && $p->get('crossfade') eq 'player';
	$serverPrefs->client($client)->set('transitionDuration', int($p->get('fadetime')));
	$serverPrefs->client($client)->set('transitionSampleRestriction', 0);
}

# ---------- tracks ----------

sub isLocal {
	my $track = shift;
	return blessed($track) && $track->can('path') && $track->url =~ /^file:/;
}

# (from, to) in seconds if the track is part of a larger file described by a cue sheet
sub cueRange {
	return $_[0]->url =~ /#([\d.]+)-([\d.]+)$/;
}

sub isPlayable {
	my ($track, $type) = @_;
	return unless isLocal($track);
	$type ||= Slim::Music::Info::contentType($track);
	return unless $type && defined $needs{$type};
	for my $program ('sox', $needs{$type} || ()) {
		return unless Slim::Utils::Misc::findbin($program);
	}
	# decoding failed before: leave it to Lyrion
	my $info = analysis($track);
	return !($info && !$info->{frames});
}

sub bytes {
	my $s = shift;
	utf8::encode($s) if utf8::is_utf8($s);
	return $s;
}

# File holding the measurements of a track. Changes when the file does.
sub resultFile {
	my $track = shift;
	my $path  = bytes($track->path);
	my @stat  = stat($path) or return;
	my $key   = md5_hex(join '|', 1, $path, $stat[7], $stat[9]);
	my $dir   = catdir($analysisDir, substr($key, 0, 2));
	mkpath($dir) unless -d $dir;
	return catfile($dir, $key);
}

sub analysis {
	my $track = shift;
	return if cueRange($track);
	my $file = resultFile($track) or return;
	open(my $fh, '<', $file) or return;
	return { map { chomp; split /=/, $_, 2 } <$fh> };
}

# Playing time in seconds before any crossfade.
sub playingTime {
	my ($track, $p) = @_;
	if (my ($from, $to) = cueRange($track)) {
		return $to - $from;
	}
	my $info = analysis($track) or return $track->secs || 0;
	return ($p->get('trim') ? $info->{end} - $info->{lead} : $info->{frames}) / RATE;
}

sub sameAlbum {
	my ($a, $b) = @_;
	return $a->albumid == $b->albumid if $a->albumid && $b->albumid;
	return dirname($a->path) eq dirname($b->path);
}

# How a track should be joined to the one after it: ('fade', seconds), ('seam') or ().
sub joinType {
	my ($a, $b, $p) = @_;
	return unless isPlayable($a) && isPlayable($b);
	return 'seam' if sameAlbum($a, $b);
	return if $p->get('crossfade') ne 'server';

	my $seconds = $p->get('fadetime');
	for (playingTime($a, $p), playingTime($b, $p)) {
		$seconds = $_ / 2 - 0.1 if $_ && $_ / 2 - 0.1 < $seconds;
	}
	return $seconds >= MIN_FADE ? ('fade', $seconds) : ();
}

# The track after $song, as far as that is known now.
sub nextTrack {
	my ($client, $song, $ahead) = @_;
	my $count  = Slim::Player::Playlist::count($client) || return;
	my $repeat = Slim::Player::Playlist::repeat($client);
	my $index  = $song->index;

	if ($repeat != 1) {
		$index += $ahead || 1;
		return if $index >= $count && !$repeat;
		$index %= $count;
	}
	my $track = Slim::Player::Playlist::track($client, $index);
	return blessed($track) ? $track : undef;
}

# ---------- playback ----------

# Returns a transcoder for a local track, 1 for a stream that has a rule, or nothing
# if Lyrion should handle this itself.
sub transcoder {
	my ($song, $type, $modes, $need, $want) = @_;
	return unless blessed($song) && $song->isa('Slim::Player::Song');

	my $client = $song->master;
	my $p = clientPrefs($client);
	return unless $p->get('enabled');
	return if Slim::Utils::Prefs::maxRate($client);
	return unless grep { $_ eq 'flc' } Slim::Player::CapabilitiesHelper::supportedFormats($client);

	my $track = $song->currentTrack;
	$type ||= Slim::Music::Info::contentType($track);

	if (!isLocal($track)) {
		return if !$streams{$type} || grep { $_ eq 'T' } @$need, @$want;
		my $profile = "$type-flc-*-" . lc $client->id;
		Slim::Player::TranscodingHelper::Conversions()->{$profile} ||= $streams{$type};
		$Slim::Player::TranscodingHelper::capabilities{$profile}
			||= { I => 'noArgs', D => 'RESAMPLE=-r %d', E => {} };
		return 1;
	}

	return unless isPlayable($track, $type) && grep { $_ eq 'F' } @$modes;

	return {
		smoothmix        => sub { $song },    # as a sub to keep it out of debug logs
		type             => $type,
		command          => 'smoothmix',
		profile          => 'smoothmix',
		usedCapabilities => [ @$need, @$want ],
		streamMode       => 'F',
		streamformat     => 'flc',
		rateLimit        => 320,
		samplerateLimit  => RATE,
		sampleRate       => RATE,
		sampleSize       => 24,
		channels         => 2,
		outputChannels   => 2,
		clientid         => $client->id,
		player           => $client->model,
		name             => $client->name,
		groupid          => 0,
		extensions       => {},
	};
}

# Writes the helper's instructions and returns the command to run.
sub startTrack {
	my ($transcoder, $file, $url) = @_;

	my $song   = $transcoder->{smoothmix}->();
	my $client = $song->master;
	my $track  = $song->currentTrack;
	my $p      = clientPrefs($client);
	my $seek   = $transcoder->{start} || 0;
	my $id     = sprintf '%x-%d', Time::HiRes::time() * 1000, ++$streamCount;
	my %job    = trackJob($track, $transcoder->{type});

	cleanUp();

	$job{file}    = bytes($file);
	$job{trim}    = $p->get('trim') ? 1 : 0;
	$job{target}  = $p->get('target') if $p->get('level');
	$job{maxfade} = $p->get('crossfade') eq 'server' ? $p->get('fadetime') : 0;
	$job{plan}    = catfile($runDir, "$id.plan");
	$job{tail}    = catfile($runDir, "$id.tail");
	$job{join}    = 'none';

	# Join only if playback simply runs on from the previous track. After a skip or
	# a jump the player has been stopped, and there is no previous song in the queue.
	my $previous = $client->currentsongqueue()->[1];
	if ($previous && !$seek && !$client->isStopped && (my $state = $previous->pluginData('SmoothMix'))) {
		$job{previous} = $state->{tail};
		($job{join})   = joinType($previous->currentTrack, $track, $p);
		$job{join}   ||= 'none';
	}

	$song->pluginData('SmoothMix', {
		id      => $id,
		plan    => $job{plan},
		tail    => $job{tail},
		leveled => $p->get('level') && $job{result} ? 1 : 0,
	});
	updatePlan($client, $song);

	my $jobfile = catfile($runDir, "$id.job");
	writeFile($jobfile, \%job);

	measureUpcoming($client, $song);
	if ($job{result} && !-e $job{result}) {
		# the helper is measuring it now; correct the displayed length once known
		Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + $_, \&updatePlan, $song) for 5, 15;
	}

	my $command = join ' ', map { shellQuote($_) } $^X, $helper, 'stream', $jobfile, $seek ? "--start=$seek" : ();
	main::INFOLOG && $log->is_info && $log->info("join: $job{join}, command: $command");
	return "$command & |";
}

sub trackJob {
	my ($track, $type) = @_;
	my %job = (
		file     => bytes($track->path),
		type     => $type || Slim::Music::Info::contentType($track),
		rate     => $track->samplerate || 44100,
		bits     => $track->samplesize || 16,
		channels => $track->channels || 2,
	);
	$job{$_} = Slim::Utils::Misc::findbin($_) || '' for qw(sox flac faad wvunpack);

	if (my ($from, $to) = cueRange($track)) {
		@job{qw(from to)} = ($from, $to);
		$job{file} =~ s/#[\d.]+-[\d.]+$//;
	}
	else {
		$job{result} = resultFile($track);
	}
	return %job;
}

sub writeFile {
	my ($file, $data) = @_;
	open(my $fh, '>:raw', "$file.new") or die "$file: $!\n";
	for my $key (sort keys %$data) {
		my $value = $data->{$key} // next;
		$value =~ s/([%\r\n])/sprintf '%%%02X', ord $1/ge;
		print $fh "$key=$value\n";
	}
	close $fh;
	rename "$file.new", $file or die "$file: $!\n";
}

sub shellQuote {
	my $s = shift;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

# Tells the helper how the track it is playing should end. It reads this shortly
# before the end, so changes to the queue still count until then.
sub updatePlan {
	my ($client, $song) = @_;
	my $state = $song->pluginData('SmoothMix') or return;
	my $p     = clientPrefs($client);
	my $track = $song->currentTrack;
	my $next  = nextTrack($client, $song);

	my ($type, $seconds) = $next ? joinType($track, $next, $p) : ();
	$type ||= '';
	my $plan = $type eq 'fade' ? { fade => sprintf '%.3f', $seconds } : $type eq 'seam' ? { seam => 1 } : {};

	eval { writeFile($state->{plan}, $plan) };
	$log->error($@) if $@;

	my $time = playingTime($track, $p) - ($seconds || 0);
	$song->duration($time) if $time > 0;
}

sub playlistChanged {
	my $request = shift;
	my $client  = $request->client or return;
	$client = $client->master;
	return unless clientPrefs($client)->get('enabled');

	my $song = $client->streamingSong or return;
	return unless $song->pluginData('SmoothMix');

	# many notifications can arrive at once, e.g. while tracks are being added
	Slim::Utils::Timers::killTimers($client, \&queueChanged);
	Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 0.3, \&queueChanged);
}

sub queueChanged {
	my $client = shift;
	my $song   = $client->streamingSong or return;
	return unless $song->pluginData('SmoothMix');
	updatePlan($client, $song);
	measureUpcoming($client, $song);
}

# Lyrion asks this for each local track it starts, before telling the player.
sub transitionType {
	my ($class, $client, $song) = @_;
	my $p = clientPrefs($client);
	return undef unless $song && $song->pluginData('SmoothMix') && $p->get('enabled');
	return NONE unless $p->get('crossfade') eq 'player';

	my $streaming = $client->streamingSong;
	my $previous  = $client->currentsongqueue()->[1] or return NONE;
	return NONE unless $streaming && isLocal($previous->currentTrack) && isLocal($streaming->currentTrack);
	return sameAlbum($previous->currentTrack, $streaming->currentTrack) ? NONE : CROSSFADE;
}

# ---------- measuring in the background ----------

sub measureUpcoming {
	my ($client, $song) = @_;
	my %seen;
	@queue = ();
	for my $ahead (1 .. LOOKAHEAD) {
		my $track = nextTrack($client, $song, $ahead) or last;
		next if $seen{ $track->url }++ || cueRange($track) || !isPlayable($track);
		push @queue, { track => $track, client => $client };
	}
	measureNext();
}

sub measureNext {
	Slim::Utils::Timers::killTimers(undef, \&measureNext);

	if ($worker) {
		if ($worker->{process}->alive) {
			Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, \&measureNext);
			return;
		}
		$log->warn("could not measure $worker->{file}") unless -e $worker->{result};
		unlink $worker->{jobfile};
		my $client = $worker->{client};
		$worker = undef;

		# the length of the next track may change how the current one ends
		my $song = $client->streamingSong;
		updatePlan($client, $song) if $song && $song->pluginData('SmoothMix');
	}

	while (my $next = shift @queue) {
		my %job = trackJob($next->{track});
		next if !$job{result} || -e $job{result};

		my $jobfile = catfile($runDir, sprintf 'measure-%d.job', ++$streamCount);
		writeFile($jobfile, \%job);
		$worker = {
			process => Proc::Background->new('nice', $^X, $helper, 'analyze', $jobfile),
			client  => $next->{client},
			file    => $job{file},
			result  => $job{result},
			jobfile => $jobfile,
		};
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 1, \&measureNext);
		return;
	}
}

sub cleanUp {
	opendir(my $dir, $runDir) or return;
	for my $file (grep { /\.(?:job|plan|tail)$/ } readdir $dir) {
		my $path = catfile($runDir, $file);
		my $age  = time() - ((stat $path)[9] || time());
		unlink $path if $age > KEEP_RUN;
	}
}

1;
