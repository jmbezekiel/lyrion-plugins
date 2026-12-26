package Plugins::SpacedShuffle::Plugin;

# Plays playlists, or reorders the current queue, in random order with songs from the
# same album kept apart. On Lyrion's shuffle button, in the menu of every player and in the web interface, and as
# commands:
#
#   <player> spacedshuffle queue
#   <player> spacedshuffle mix playlists:<id>,<id>,...

use strict;
use base qw(Slim::Plugin::OPMLBased);

use File::Basename qw(dirname);
use Scalar::Util qw(blessed);
use Time::HiRes;

use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

use Plugins::SpacedShuffle::Shuffle;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.spacedshuffle',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_SPACEDSHUFFLE',
});

my $prefs = preferences('plugin.spacedshuffle');

sub initPlugin {
	my $class = shift;

	$prefs->init({ gap => 20, button => 1, playlists => [] });
	$prefs->setValidate({ validator => 'intlimit', low => 0, high => 500 }, 'gap');

	if (main::WEBUI) {
		require Plugins::SpacedShuffle::Settings;
		Plugins::SpacedShuffle::Settings->new;

		require Slim::Web::Pages::JS;
		Slim::Web::Pages->addPageFunction('spacedshuffle-button\.js', \&buttonScript);
		Slim::Web::Pages::JS->addJSFunction('js-main', 'spacedshuffle-button.js');
		refreshScripts($class->_pluginDataFor('version'));
	}

	$class->SUPER::initPlugin(
		feed   => \&menu,
		tag    => 'spacedshufflemenu',
		is_app => 1,
		weight => 50,
	);

	Slim::Control::Request::addDispatch(['spacedshuffle', 'queue'], [1, 0, 0, \&queueCommand]);
	Slim::Control::Request::addDispatch(['spacedshuffle', 'mix'],   [1, 0, 1, \&mixCommand]);

	hookShuffle();
}

sub getDisplayName { 'PLUGIN_SPACEDSHUFFLE' }

# ---------- menu ----------

sub menu {
	my ($client, $callback) = @_;
	my $selected = @{ $prefs->get('playlists') };

	$callback->({ items => [
		{
			name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_PLAY') . " ($selected)",
			type => 'link',
			url  => \&playSelected,
			nextWindow => 'parent',
		},
		{
			name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_PLAYLISTS'),
			type => 'link',
			url  => \&playlistMenu,
		},
		{
			name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_QUEUE'),
			type => 'link',
			url  => sub { result(@_[0, 1], shuffleQueue($_[0])) },
			nextWindow => 'parent',
		},
		{
			name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_GAP') . ': ' . $prefs->get('gap'),
			type => 'link',
			url  => \&gapMenu,
		},
		$prefs->get('button') && $client && Slim::Player::Playlist::shuffle($client) ? {
			name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_OFF'),
			type => 'link',
			url  => \&turnOff,
			nextWindow => 'parent',
		} : (),
	] });
}

sub result {
	my ($client, $callback, $count) = @_;
	my $text = $count
		? sprintf cstring($client, 'PLUGIN_SPACEDSHUFFLE_DONE'), $count
		: cstring($client, 'PLUGIN_SPACEDSHUFFLE_NOTHING');
	$callback->({ items => [ { name => $text, type => 'text', showBriefly => 1, popback => 1 } ] });
}

sub turnOff {
	my ($client, $callback) = @_;
	$client->execute(['playlist', 'shuffle', 0]);
	$callback->({ items => [ { name => cstring($client, 'SHUFFLE_OFF'), type => 'text', showBriefly => 1, popback => 1 } ] });
}

sub playSelected {
	my ($client, $callback) = @_;
	result($client, $callback, playMix($client, @{ $prefs->get('playlists') }));
}

sub playlistMenu {
	my ($client, $callback) = @_;
	my %selected = map { $_ => 1 } @{ $prefs->get('playlists') };

	my @items = map {
		my $id = $_->id;
		{
			name => ($selected{$id} ? '[x] ' : '[  ] ') . ($_->title || $_->url),
			type => 'link',
			url  => \&togglePlaylist,
			passthrough => [ { id => $id } ],
			nextWindow  => 'refresh',
		}
	} Slim::Schema->rs('Playlist')->getPlaylists('all')->all;

	@items = ({ name => cstring($client, 'PLUGIN_SPACEDSHUFFLE_NONE'), type => 'text' }) unless @items;
	$callback->({ items => \@items });
}

sub togglePlaylist {
	my ($client, $callback, $args, $passthrough) = @_;
	my $id  = $passthrough->{id};
	my @old = @{ $prefs->get('playlists') };
	my @new = grep { $_ != $id } @old;
	push @new, $id if @new == @old;
	$prefs->set('playlists', \@new);
	playlistMenu($client, $callback);
}

sub gapMenu {
	my ($client, $callback) = @_;
	my $current = $prefs->get('gap');
	my %choices = map { $_ => 1 } 1, 2, 5, 10, 15, 20, 30, 50, $current;

	$callback->({ items => [ map {
		my $gap = $_;
		{
			name => $gap == $current ? "$gap *" : $gap,
			type => 'link',
			url  => sub {
				$prefs->set('gap', $gap);
				gapMenu(@_[0, 1]);
			},
			nextWindow => 'parent',
		}
	} sort { $a <=> $b } keys %choices ] });
}

# ---------- commands ----------

sub queueCommand {
	my $request = shift;
	$request->addResult('count', shuffleQueue($request->client));
	$request->setStatusDone;
}

sub mixCommand {
	my $request = shift;
	my $ids = $request->getParam('playlists');
	my @ids = defined $ids ? grep { /^\d+$/ } split /,/, $ids : @{ $prefs->get('playlists') };
	$request->addResult('count', playMix($request->client, @ids));
	$request->setStatusDone;
}

# ---------- shuffling ----------

# A song without an album counts as belonging to its folder.
sub albumOf {
	my $track = shift;
	return 'url:' . $track unless blessed $track;
	return 'album:' . $track->albumid if $track->can('albumid') && $track->albumid;
	return 'folder:' . dirname($track->url);
}

# The positions of $tracks in a new order.
sub spacedOrder {
	my ($tracks, $playing) = @_;
	return Plugins::SpacedShuffle::Shuffle::order(
		[ map { albumOf($_) } @$tracks ], $prefs->get('gap'), defined $playing ? albumOf($playing) : undef);
}

# The current queue with $playing, a position in it, at the top and the rest shuffled.
sub queueOrder {
	my ($client, $playing) = @_;
	my $list   = Slim::Player::Playlist::playList($client);
	my @rest   = grep { !defined $playing || $_ != $playing } 0 .. $#$list;
	my @order  = @rest[ spacedOrder([ @$list[@rest] ], defined $playing ? $list->[$playing] : undef) ];
	unshift @order, $playing if defined $playing;
	return @order;
}

sub playMix {
	my ($client, @ids) = @_;
	$client = $client->master;

	my (@tracks, %seen);
	for my $id (@ids) {
		my $playlist = Slim::Schema->find('Playlist', $id) or next;
		push @tracks, grep { !$seen{ $_->url }++ } grep { blessed $_ } $playlist->tracks;
	}
	return 0 unless @tracks;

	if ($prefs->get('button')) {
		Slim::Player::Playlist::shuffle($client, 1);    # shuffled while loading
	}
	else {
		# Lyrion's own shuffle would undo the order
		$client->execute(['playlist', 'shuffle', 0]);
		@tracks = @tracks[ spacedOrder(\@tracks) ];
	}
	$client->execute(['playlist', 'loadtracks', 'listRef', \@tracks]);
	return scalar @tracks;
}

# Moves the playing song to the top and shuffles the rest, without interrupting it.
sub shuffleQueue {
	my $client = shift->master;
	my $list   = Slim::Player::Playlist::playList($client);
	my $count  = @$list;
	return 0 if $count < 2;

	if ($prefs->get('button')) {
		$client->execute(['playlist', 'shuffle', 1]);
		return $count;
	}

	# Like Slim::Player::Playlist::reshuffle(), but changes the queue itself, because
	# Lyrion's shuffle has to stay off here.
	$client->execute(['playlist', 'shuffle', 0]) if Slim::Player::Playlist::shuffle($client);

	my @order = queueOrder($client, Slim::Player::Source::playingSongIndex($client) || 0);
	my %newIndex;
	@newIndex{@order} = 0 .. $#order;

	@$list = @$list[@order];
	@{ Slim::Player::Playlist::shuffleList($client) } = 0 .. $#order;

	$_->index($newIndex{ $_->index } // 0) for @{ $client->currentsongqueue };

	# the player may already have been sent the start of what used to be the next song
	Slim::Player::Source::flushStreamingSong($client)
		if Slim::Player::Source::playingSongIndex($client) != Slim::Player::Source::streamingSongIndex($client);

	Slim::Player::Playlist::refreshPlaylist($client);
	$client->currentPlaylistModified(1);
	$client->currentPlaylistUpdateTime(Time::HiRes::time());
	Slim::Control::Request::notifyFromArray($client, ['playlist', 'shuffle', 0]);
	return $count;
}

# ---------- Lyrion's shuffle button ----------

# Added to the scripts of the web interface, whose shuffle button ignores clicks while
# the player is off. Commands of radio stations (cmd) still need it to be on.
sub buttonScript {
	my $script = <<'JS';

if (window.SqueezeJS && SqueezeJS.UI && SqueezeJS.UI.Buttons && SqueezeJS.UI.Buttons.Shuffle) {
	Ext.override(SqueezeJS.UI.Buttons.Shuffle, {
		handler: function(){
			if (!this.cmd)
				SqueezeJS.Controller.playerControl(['playlist', 'shuffle', (this.state + 1) % 3]);
			else if (this.power)
				SqueezeJS.Controller.playerControl(this.cmd);
		}
	});
}
JS
	return \$script;
}

# Browsers keep the scripts of the web interface for a week. Their address contains
# Lyrion's revision; adding our version to it makes browsers load them again after an
# update of this plugin.
sub refreshScripts {
	my $version = shift;

	no strict 'refs';
	no warnings 'redefine';

	my $fill = \&Slim::Web::HTTP::filltemplatefile;
	*{'Slim::Web::HTTP::filltemplatefile'} = sub {
		my ($path, $params) = @_;
		return $fill->(@_) unless ref $params eq 'HASH' && ($path || '') =~ m{^/?index\.html$};
		local $params->{revision} = ($params->{revision} || '') . "-spacedshuffle-$version";
		return $fill->(@_);
	};
}

# Makes Lyrion's shuffle by song use our order. Lyrion keeps the original order of the
# queue and restores it when shuffle is turned off.
sub hookShuffle {
	my $command;
	$command = Slim::Control::Request::addDispatch(['playlist', 'shuffle', '_newvalue'], [1, 0, 0, sub {
		my $request = shift;
		my $value   = $request->getParam('_newvalue');

		# The button goes from songs to albums to off. Shuffle by song again instead, so
		# that every press gives a new order. Turning it off is a separate request.
		$request->addParam('_newvalue', 1)
			if $prefs->get('button')
			&& Slim::Player::Playlist::shuffle($request->client) == 1
			&& (!defined $value || $value eq '2');

		$command->($request);
	}]);

	no strict 'refs';
	no warnings 'redefine';

	my $reshuffle = \&Slim::Player::Playlist::reshuffle;
	*{'Slim::Player::Playlist::reshuffle'} = sub {
		my ($client, $restart) = @_;
		$client = $client->master;

		return $reshuffle->(@_) unless $prefs->get('button')
			&& Slim::Player::Playlist::shuffle($client) == 1
			&& Slim::Player::Playlist::count($client) > 1;

		my $playing;
		if (!$restart) {
			$playing = Slim::Player::Playlist::shuffleList($client)->[ Slim::Player::Source::playingSongIndex($client) || 0 ];
			undef $playing if defined $playing && $playing >= Slim::Player::Playlist::count($client);
		}

		my @order = eval { queueOrder($client, $playing) };
		if ($@) {
			$log->error($@);
			return $reshuffle->(@_);
		}

		# Lyrion does everything else, and only gets its order from us
		local *{'Slim::Player::Playlist::fischer_yates_shuffle'} = sub { @{ $_[0] } = @order };
		local *{'Slim::Player::Playlist::balancedShuffle'}       = sub { [ @order ] };
		return $reshuffle->(@_);
	};
}

1;
