package Plugins::SpacedShuffle::Plugin;

# Plays playlists, or reorders the current queue, in random order with songs from the
# same album kept apart. In the menu of every player and in the web interface, and as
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

	$prefs->init({ gap => 20, playlists => [] });
	$prefs->setValidate({ validator => 'intlimit', low => 0, high => 500 }, 'gap');

	if (main::WEBUI) {
		require Plugins::SpacedShuffle::Settings;
		Plugins::SpacedShuffle::Settings->new;
	}

	$class->SUPER::initPlugin(
		feed   => \&menu,
		tag    => 'spacedshufflemenu',
		is_app => 1,
		weight => 50,
	);

	Slim::Control::Request::addDispatch(['spacedshuffle', 'queue'], [1, 0, 0, \&queueCommand]);
	Slim::Control::Request::addDispatch(['spacedshuffle', 'mix'],   [1, 0, 1, \&mixCommand]);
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
	] });
}

sub result {
	my ($client, $callback, $count) = @_;
	my $text = $count
		? sprintf cstring($client, 'PLUGIN_SPACEDSHUFFLE_DONE'), $count
		: cstring($client, 'PLUGIN_SPACEDSHUFFLE_NOTHING');
	$callback->({ items => [ { name => $text, type => 'text', showBriefly => 1, popback => 1 } ] });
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

sub playMix {
	my ($client, @ids) = @_;

	my (@tracks, %seen);
	for my $id (@ids) {
		my $playlist = Slim::Schema->find('Playlist', $id) or next;
		push @tracks, grep { !$seen{ $_->url }++ } grep { blessed $_ } $playlist->tracks;
	}
	return 0 unless @tracks;

	my @order = Plugins::SpacedShuffle::Shuffle::order([ map { albumOf($_) } @tracks ], $prefs->get('gap'));

	# Lyrion's own shuffle would undo the order
	$client->execute(['playlist', 'shuffle', 0]);
	$client->execute(['playlist', 'loadtracks', 'listRef', [ @tracks[@order] ]]);
	return scalar @tracks;
}

# Moves the playing song to the top and shuffles the rest, without interrupting it.
# Works like Slim::Player::Playlist::reshuffle(), but changes the queue itself, so
# that songs can be added later without the order being lost.
sub shuffleQueue {
	my $client = shift->master;

	$client->execute(['playlist', 'shuffle', 0]) if Slim::Player::Playlist::shuffle($client);

	my $list  = Slim::Player::Playlist::playList($client);
	my $count = @$list;
	return 0 if $count < 2;

	my @tracks  = map { Slim::Player::Playlist::track($client, $_) || $list->[$_] } 0 .. $count - 1;
	my $playing = Slim::Player::Source::playingSongIndex($client) || 0;
	my @rest    = grep { $_ != $playing } 0 .. $count - 1;
	my @order   = Plugins::SpacedShuffle::Shuffle::order(
		[ map { albumOf($tracks[$_]) } @rest ], $prefs->get('gap'), albumOf($tracks[$playing]));
	@order = ($playing, @rest[@order]);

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

1;
