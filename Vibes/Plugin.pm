package Plugins::Vibes::Plugin;

# Endless random mixes of songs that share a feel. A vibe is a list of examples (songs,
# albums, artists, playlists, descriptions) and a list of songs that don't fit.
# AudioMuse-AI finds what sounds similar; Pick.pm chooses. Commands:
#
#   vibes list
#   <player> vibes play <id>
#   <player> vibes like | dislike | stop          (the playing song, the playing vibe)

use strict;
use base qw(Slim::Plugin::OPMLBased);

use Scalar::Util qw(blessed);
use Storable qw(dclone);

use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.vibes',
	defaultLevel => 'ERROR',
	description  => 'PLUGIN_VIBES',
});

use Plugins::Vibes::Engine;
use Plugins::Vibes::Pick;

use constant LEFT     => 5;       # add songs when fewer are left
use constant EXAMPLES => 40;      # examples looked up at a time
use constant HISTORY  => 300;     # songs remembered per vibe
use constant KEEP     => 6 * 3600;

my %RANGE = (CLOSE => 150, MEDIUM => 500, WIDE => 1500);
my $prefs = preferences('plugin.vibes');
my %samples;                      # vibe id => { time, like => [track ids], dislike => [track ids] }
my %busy;                         # player id => 1 while songs are being chosen

sub initPlugin {
	my $class = shift;

	$prefs->init({
		server => '', token => '', batch => 20, gap => 8, minimum => 60, maximum => 1200,
		seasonal => 0, words => 'christmas, xmas, winter solstice',
		vibes => {}, history => {}, last => 0,
	});
	$prefs->setValidate({ validator => 'intlimit', low => 5, high => 100 }, 'batch');
	$prefs->setValidate({ validator => 'intlimit', low => 0, high => 50 }, 'gap');
	$prefs->setValidate({ validator => 'intlimit', low => 0, high => 86400 }, qw(minimum maximum));
	$prefs->setChange(sub { Plugins::Vibes::Engine::forget() }, qw(server token));

	if (main::WEBUI) {
		require Plugins::Vibes::Settings;
		Plugins::Vibes::Settings->new;
	}

	$class->SUPER::initPlugin(feed => \&menu, tag => 'vibesmenu', is_app => 1, weight => 49);

	Slim::Control::Request::addDispatch(['vibes', 'list'],        [0, 1, 0, \&listCommand]);
	Slim::Control::Request::addDispatch(['vibes', 'play', '_id'], [1, 0, 0, \&playCommand]);
	Slim::Control::Request::addDispatch(['vibes', 'like'],        [1, 0, 0, sub { judgeCommand($_[0], 'like') }]);
	Slim::Control::Request::addDispatch(['vibes', 'dislike'],     [1, 0, 0, sub { judgeCommand($_[0], 'dislike') }]);
	Slim::Control::Request::addDispatch(['vibes', 'stop'],        [1, 0, 0, sub { stop($_[0]->client); $_[0]->setStatusDone }]);

	Slim::Control::Request::subscribe(\&refill, [['playlist'], ['newsong', 'delete']]);

	for (['Track', 'song'], ['Album', 'album'], ['Artist', 'artist'], ['Playlist', 'playlist']) {
		my ($name, $type) = @$_;
		my $menu = "Slim::Menu::${name}Info";
		eval "require $menu" or next;
		$menu->registerInfoProvider(vibes => (
			after => 'bottom',
			func  => sub { infoItem($type, @_) },
		));
	}
}

sub getDisplayName { 'PLUGIN_VIBES' }

sub shutdownPlugin { Slim::Control::Request::unsubscribe(\&refill) }

# ---------- vibes ----------

sub vibes { $prefs->get('vibes') }

# Changes a vibe, or creates it if $id is undef, and returns its id.
sub change {
	my ($id, $code) = @_;
	my $vibes = dclone(vibes());
	if (!defined $id) {
		$id = $prefs->get('last') + 1;
		$prefs->set('last', $id);
		$vibes->{$id} = { name => '', range => 'MEDIUM', like => [], dislike => [] };
	}
	my $vibe = $vibes->{$id} or return;
	$code->($vibe);
	$prefs->set('vibes', $vibes);
	return $id;
}

sub remove {
	my $id = shift;
	for my $pref (qw(vibes history)) {
		my $all = dclone($prefs->get($pref));
		delete $all->{$id};
		$prefs->set($pref, $all);
	}
	delete $samples{$id};
}

# Adds an example to one of the lists and takes it off the other.
sub judge {
	my ($id, $list, $example) = @_;
	my $same = sub { $_[0]{type} eq $example->{type} && $_[0]{key} eq $example->{key} };
	change($id, sub {
		my $vibe = shift;
		@{ $vibe->{$_} } = grep { !$same->($_) } @{ $vibe->{$_} } for qw(like dislike);
		push @{ $vibe->{$list} }, $example;
		$vibe->{name} = $example->{name} if $vibe->{name} eq '';
	});
	delete $samples{$id};
}

# An example is kept in a form that is still valid after a rescan, which changes all ids.
sub example {
	my ($type, $object) = @_;
	return { type => 'text', key => $object, name => $object } if $type eq 'text';
	return unless blessed $object;

	if ($type eq 'song') {
		return if $object->remote;
		my $artist = $object->artistName;
		return { type => $type, key => $object->url, name => $object->title . ($artist ? " - $artist" : '') };
	}
	if ($type eq 'album') {
		my $track = $object->tracks->first or return;
		my $artist = $object->contributor;
		return { type => $type, key => $track->url, name => $object->title . ($artist ? ' - ' . $artist->name : '') };
	}
	return { type => $type, key => $object->name, name => $object->name } if $type eq 'artist';
	return { type => $type, key => $object->url, name => $object->title || $object->url };
}

# The ids of the songs an example stands for.
sub songsOf {
	my $example = shift;
	my ($type, $key) = @$example{qw(type key)};
	my $dbh = Slim::Schema->dbh;

	return $dbh->selectcol_arrayref('SELECT id FROM tracks WHERE url = ?', undef, $key) if $type eq 'song';
	return $dbh->selectcol_arrayref(
		'SELECT id FROM tracks WHERE audio = 1 AND album = (SELECT album FROM tracks WHERE url = ?)', undef, $key,
	) if $type eq 'album';
	return $dbh->selectcol_arrayref(
		'SELECT DISTINCT contributor_track.track FROM contributor_track
		JOIN contributors ON contributors.id = contributor_track.contributor
		WHERE contributors.name = ? AND contributor_track.role IN (1, 5, 6)', undef, $key,
	) if $type eq 'artist';
	return $dbh->selectcol_arrayref(
		'SELECT tracks.id FROM playlist_track
		JOIN tracks playlists ON playlists.id = playlist_track.playlist
		JOIN tracks ON tracks.url = playlist_track.track
		WHERE playlists.url = ?', undef, $key,
	) if $type eq 'playlist';
	return [];
}

# ---------- finding songs ----------

# Calls $done->($pool, $error) with the songs that fit, best first.
sub findSongs {
	my ($id, $done) = @_;
	my $vibe = vibes()->{$id} or return $done->(undef, 'PLUGIN_VIBES_EMPTY');
	return $done->(undef, 'PLUGIN_VIBES_EMPTY') unless @{ $vibe->{like} };

	my $sample = $samples{$id};
	if (!$sample || $sample->{time} < time - KEEP) {
		$sample = $samples{$id} = { time => time };
		for my $list (qw(like dislike)) {
			$sample->{$list} = [ Plugins::Vibes::Pick::sample(EXAMPLES,
				map { songsOf($_) } grep { $_->{type} ne 'text' } @{ $vibe->{$list} }) ];
		}
	}

	my @searches;
	for my $list (qw(like dislike)) {
		push @searches, map { { id => $_, list => $list } } @{ $sample->{$list} };
		push @searches, map { { text => $_->{key}, list => $list } } grep { $_->{type} eq 'text' } @{ $vibe->{$list} };
	}

	Plugins::Vibes::Engine::search(\@searches, sub {
		my ($searches, $error) = @_;
		return $done->(undef, $error) if $error;

		my %found = (like => [], dislike => []);
		for my $search (grep { $_->{rows} } @$searches) {
			# an example is its own best match
			my @self = defined $search->{id} ? [ $search->{id}, 1 ] : ();
			push @{ $found{ $search->{list} } }, {
				text => defined $search->{text},
				rows => [ @self, grep { !defined $search->{id} || $_->[0] != $search->{id} } @{ $search->{rows} } ],
			};
		}
		return $done->(undef, 'PLUGIN_VIBES_ERROR_NOTHING') unless @{ $found{like} };

		my %out   = map { $_ => 1 } map { @{ songsOf($_) } } @{ $vibe->{dislike} };
		my $ids   = Plugins::Vibes::Pick::rank($found{like}, $found{dislike});

		Plugins::Vibes::Engine::total(sub {
			my $size  = Plugins::Vibes::Pick::size($RANGE{ $vibe->{range} } || $RANGE{MEDIUM}, shift);
			my $songs = details([ grep { !$out{$_} } @$ids ], 4 * $size);
			my $pool  = Plugins::Vibes::Pick::pool($songs, $size);
			$done->($pool, @$pool ? undef : 'PLUGIN_VIBES_ERROR_NONE');
		});
	});
}

# What is needed to choose from the first $limit of these songs, in the same order.
# Leaves out songs that are gone, too short, too long or out of season.
sub details {
	my ($ids, $limit) = @_;
	my @ids = @$ids > $limit ? @$ids[ 0 .. $limit - 1 ] : @$ids;
	my $dbh = Slim::Schema->dbh;
	my (%song, @songs);

	my ($minimum, $maximum) = map { $prefs->get($_) || 0 } qw(minimum maximum);
	my $words = join '|', map { quotemeta lc } grep { length } map { s/^\s+|\s+$//gr } split /,/, $prefs->get('words') // '';
	$words = '' if $prefs->get('seasonal');

	while (my @part = splice @ids, 0, 500) {
		my $marks = join ',', ('?') x @part;
		my $rows = $dbh->selectall_arrayref(
			"SELECT tracks.id, tracks.url, tracks.title, tracks.secs, albums.title, COALESCE(tracks.primary_artist, albums.contributor)
			FROM tracks LEFT JOIN albums ON albums.id = tracks.album
			WHERE tracks.audio = 1 AND tracks.id IN ($marks)", undef, @part);
		my %genres;
		if ($words) {
			push @{ $genres{ $_->[0] } }, $_->[1] for @{ $dbh->selectall_arrayref(
				"SELECT genre_track.track, genres.name FROM genre_track
				JOIN genres ON genres.id = genre_track.genre WHERE genre_track.track IN ($marks)", undef, @part) };
		}
		for (@$rows) {
			my ($id, $url, $title, $secs, $album, $artist) = @$_;
			next if $secs && ($minimum && $secs < $minimum || $maximum && $secs > $maximum);
			next if $words && lc(join "\n", map { $_ // '' } $title, $album, @{ $genres{$id} || [] }) =~ /\b(?:$words)\b/;
			$song{$id} = { id => $id, url => $url, artist => $artist };
		}
		push @songs, grep { $_ } map { $song{$_} } @part;
	}
	return \@songs;
}

# ---------- playing ----------

# Chooses songs for a vibe and calls $done->($count, $error). $how is
#   load     replace the queue and play
#   add      add to the end of the queue
#   replace  replace the songs after the playing one
sub addSongs {
	my ($client, $id, $how, $done) = @_;
	$client = $client->master;
	$busy{ $client->id } = 1;
	my $finish = sub {
		delete $busy{ $client->id };
		$done->(@_);
	};

	findSongs($id, sub {
		my ($pool, $error) = @_;
		return $finish->(0, $error) if $error;

		# The songs are in random order already, and shuffling again would bring back old
		# ones. So shuffle goes off, but the queue stays in the order it has now.
		if ($how eq 'load') { $client->execute(['playlist', 'shuffle', 0]) }
		else                { Slim::Player::Playlist::preserveShuffleOrder($client) }

		my $queue = Slim::Player::Playlist::playList($client);
		my $now   = Slim::Player::Source::playingSongIndex($client) || 0;
		my @stay  = $how eq 'load' ? () : $how eq 'add' ? @$queue : @$queue ? @$queue[ 0 .. $now ] : ();
		my $gap   = $prefs->get('gap');

		my %skip = map { (blessed $_ ? $_->url : $_) => 1 } @stay;
		my @before = map { blessed $_ && $_->can('artistid') ? $_->artistid : undef }
			@stay[ (@stay > $gap ? @stay - $gap : 0) .. $#stay ];

		my @songs = Plugins::Vibes::Pick::pick($pool, $prefs->get('batch'),
			recent => $prefs->get('history')->{$id}, skip => \%skip, before => \@before, gap => $gap);
		my @tracks = grep { $_ } map { Slim::Schema->find('Track', $_->{id}) } @songs;
		return $finish->(0, 'PLUGIN_VIBES_ERROR_NONE') unless @tracks;

		my $history = dclone($prefs->get('history'));
		my $list = $history->{$id} ||= [];
		push @$list, map { $_->url } @tracks;
		splice @$list, 0, @$list - HISTORY if @$list > HISTORY;
		$prefs->set('history', $history);

		$prefs->client($client)->set('playing', { id => $id, urls => [ map { $_->url } @tracks ] });

		if ($how eq 'replace') {
			$client->execute(['playlist', 'delete', $_])
				for reverse $now + 1 .. Slim::Player::Playlist::count($client) - 1;
		}
		$client->execute(['playlist', $how eq 'load' ? 'loadtracks' : 'addtracks', 'listRef', \@tracks]);
		$finish->(scalar @tracks);
	});
}

# The vibe that is playing. It is over when none of the songs added last is in the queue.
sub playing {
	my $client = shift or return;
	$client = $client->master;
	my $playing = $prefs->client($client)->get('playing') or return;
	return unless vibes()->{ $playing->{id} };
	my %ours = map { $_ => 1 } @{ $playing->{urls} };
	for (@{ Slim::Player::Playlist::playList($client) }) {
		return $playing->{id} if $ours{ blessed $_ ? $_->url : $_ };
	}
	return;
}

sub stop {
	my $client = shift->master;
	$prefs->client($client)->remove('playing');
}

sub refill {
	my $client = shift->client or return;
	$client = $client->master;
	return if $busy{ $client->id };
	my $left = Slim::Player::Playlist::count($client) - 1 - (Slim::Player::Source::streamingSongIndex($client) || 0);
	return if $left >= LEFT;
	my $id = playing($client) // return;
	addSongs($client, $id, 'add', sub {
		$log->error(cstring($client, $_[1])) if $_[1];
	});
}

# Asked by Don't Stop The Music, which then leaves the queue to us.
sub disableDSTM {
	my ($class, $client) = @_;
	return defined playing($client);
}

# Uses the playing song as a good or bad example for the playing vibe.
sub judgeNow {
	my ($client, $list, $done) = @_;
	$client = $client->master;
	my $id      = playing($client);
	my $example = example('song', Slim::Player::Playlist::track($client));
	return $done->('PLUGIN_VIBES_ERROR_NONE') unless defined $id && $example;

	judge($id, $list, $example);
	addSongs($client, $id, 'replace', sub {
		my ($count, $error) = @_;
		$client->execute(['playlist', 'index', '+1']) if $list eq 'dislike';
		$done->($error);
	});
}

# ---------- commands ----------

sub listCommand {
	my $request = shift;
	my $vibes = vibes();
	my $count = 0;
	for my $id (sorted($vibes)) {
		$request->addResultLoop('vibes_loop', $count, 'id', $id);
		$request->addResultLoop('vibes_loop', $count++, 'name', $vibes->{$id}{name});
	}
	$request->addResult('count', $count);
	$request->setStatusDone;
}

sub playCommand {
	my $request = shift;
	my $id = $request->getParam('_id');
	return $request->setStatusBadParams unless defined $id && vibes()->{$id};
	$request->setStatusProcessing;
	addSongs($request->client, $id, 'load', sub { finish($request, @_) });
}

sub judgeCommand {
	my ($request, $list) = @_;
	return $request->setStatusBadDispatch unless defined playing($request->client);
	$request->setStatusProcessing;
	judgeNow($request->client, $list, sub { finish($request, undef, @_) });
}

sub finish {
	my ($request, $count, $error) = @_;
	$request->addResult('count', $count) if defined $count;
	$request->addResult('error', cstring($request->client, $error)) if $error;
	$request->setStatusDone;
}

# ---------- menu ----------

sub sorted {
	my $vibes = shift;
	return sort { lc $vibes->{$a}{name} cmp lc $vibes->{$b}{name} || $a <=> $b } keys %$vibes;
}

sub text { my ($client, $name, @values) = @_; $name = cstring($client, "PLUGIN_VIBES_$name"); @values ? sprintf($name, @values) : $name }

sub item { my ($name, $code, %more) = @_; return { name => $name, type => 'link', url => $code, %more } }

# Shows a message and goes back.
sub message {
	my ($callback, $text) = @_;
	$callback->({ items => [ { name => $text, type => 'text', showBriefly => 1, popback => 1 } ] });
}

sub show { my ($callback, @items) = @_; $callback->({ items => \@items, cachetime => 0 }) }

sub menu {
	my ($client, $callback) = @_;
	my $vibes = vibes();
	my @items;

	if (defined(my $id = $client && playing($client))) {
		push @items, { name => text($client, 'PLAYING', $vibes->{$id}{name}), type => 'text' };
		for (['BADNOW', 'dislike'], ['GOODNOW', 'like']) {
			my ($name, $list) = @$_;
			push @items, item(text($client, $name), sub {
				my ($client, $callback) = @_;
				judgeNow($client, $list, sub { message($callback, $_[0] ? cstring($client, $_[0]) : text($client, 'CHANGED')) });
			}, nextWindow => 'parent');
		}
		push @items, item(text($client, 'STOP'), sub {
			stop($_[0]);
			message($_[1], text($_[0], 'STOPPED'));
		}, nextWindow => 'parent');
	}

	push @items, map { my $id = $_; item($vibes->{$id}{name}, sub { vibeMenu(@_[0, 1], $id) }) } sorted($vibes);

	push @items,
		{ name => text($client, 'NEWTEXT'), type => 'search', url => sub {
			my ($client, $callback, $args) = @_;
			addText($client, $callback, $args, undef, 'like');
		} },
		songNow($client) ? item(text($client, 'NEWSONG'), sub { addSong(@_[0, 1], undef, 'like') }) : (),
		item(text($client, 'NEWLIST'), sub { playlistMenu(@_[0, 1], undef, 'like') }),
		item(text($client, 'SEASONAL') . ': ' . text($client, $prefs->get('seasonal') ? 'IN' : 'OUT'), sub {
			my ($client, $callback) = @_;
			$prefs->set('seasonal', $prefs->get('seasonal') ? 0 : 1);
			message($callback, text($client, 'SEASONAL') . ': ' . text($client, $prefs->get('seasonal') ? 'IN' : 'OUT'));
		}, nextWindow => 'refresh');

	show($callback, @items);
}

sub vibeMenu {
	my ($client, $callback, $id) = @_;
	my $vibe = vibes()->{$id} or return message($callback, text($client, 'EMPTY'));

	show($callback,
		$client ? item(text($client, 'PLAY'), sub {
			my ($client, $callback) = @_;
			addSongs($client, $id, 'load', sub {
				my ($count, $error) = @_;
				message($callback, $error ? cstring($client, $error) : text($client, 'STARTED', $vibe->{name}, $count));
			});
		}, nextWindow => 'nowPlaying') : (),
		item(text($client, 'EXAMPLES') . ' (' . @{ $vibe->{like} } . ')', sub { exampleMenu(@_[0, 1], $id, 'like') }),
		item(text($client, 'REJECTS') . ' (' . @{ $vibe->{dislike} } . ')', sub { exampleMenu(@_[0, 1], $id, 'dislike') }),
		item(text($client, 'RANGE') . ': ' . text($client, $vibe->{range}), sub { rangeMenu(@_[0, 1], $id) }),
		{ name => text($client, 'RENAME'), type => 'search', url => sub {
			my ($client, $callback, $args) = @_;
			my $name = typed($args);
			change($id, sub { $_[0]{name} = $name }) if length $name;
			vibeMenu($client, $callback, $id);
		} },
		item(text($client, 'DELETE'), sub {
			my ($client, $callback) = @_;
			show($callback, item(text($client, 'SURE', $vibe->{name}), sub {
				remove($id);
				menu(@_[0, 1]);
			}, nextWindow => 'grandparent'));
		}),
	);
}

sub exampleMenu {
	my ($client, $callback, $id, $list) = @_;
	my $vibe = vibes()->{$id} or return message($callback, text($client, 'EMPTY'));

	show($callback,
		{ name => text($client, 'ADDTEXT'), type => 'search', url => sub { addText(@_[0 .. 2], $id, $list) } },
		songNow($client) ? item(text($client, 'ADDSONG'), sub { addSong(@_[0, 1], $id, $list) }) : (),
		item(text($client, 'ADDLIST'), sub { playlistMenu(@_[0, 1], $id, $list) }),
		map {
			my $example = $_;
			item($example->{name}, sub {
				my ($client, $callback) = @_;
				show($callback, item(text($client, 'REMOVE', $example->{name}), sub {
					change($id, sub {
						my $vibe = shift;
						@{ $vibe->{$list} } = grep { $_->{type} ne $example->{type} || $_->{key} ne $example->{key} } @{ $vibe->{$list} };
					});
					delete $samples{$id};
					exampleMenu(@_[0, 1], $id, $list);
				}, nextWindow => 'grandparent'));
			})
		} @{ $vibe->{$list} },
	);
}

sub rangeMenu {
	my ($client, $callback, $id) = @_;
	my $vibe = vibes()->{$id} or return message($callback, text($client, 'EMPTY'));
	show($callback, map {
		my $range = $_;
		item(text($client, $range) . ($vibe->{range} eq $range ? ' *' : ''), sub {
			change($id, sub { $_[0]{range} = $range });
			rangeMenu(@_[0, 1], $id);
		}, nextWindow => 'parent')
	} qw(CLOSE MEDIUM WIDE));
}

sub playlistMenu {
	my ($client, $callback, $id, $list) = @_;
	my @items = map {
		my $playlist = $_->id;
		item($_->title || $_->url, sub {
			add(@_[0, 1], $id, $list, example('playlist', Slim::Schema->find('Playlist', $playlist)));
		})
	} Slim::Schema->rs('Playlist')->getPlaylists('all')->all;
	@items = ({ name => text($client, 'NOLISTS'), type => 'text' }) unless @items;
	show($callback, @items);
}

sub typed { my $text = $_[0]{search} // ''; $text =~ s/^\s+|\s+$//g; $text }

sub addText {
	my ($client, $callback, $args, $id, $list) = @_;
	my $text = typed($args);
	return menu($client, $callback) unless length $text;
	add($client, $callback, $id, $list, example('text', $text));
}

sub songNow {
	my $client = shift or return;
	my $track = Slim::Player::Playlist::track($client->master);
	return blessed $track && !$track->remote ? $track : undef;
}

sub addSong {
	my ($client, $callback, $id, $list) = @_;
	add($client, $callback, $id, $list, example('song', songNow($client)));
}

# Adds an example to a vibe, or to a new one, and shows that vibe.
sub add {
	my ($client, $callback, $id, $list, $example) = @_;
	return message($callback, text($client, 'ERROR_NONE')) unless $example;
	$id //= change(undef, sub {});
	judge($id, $list, $example);
	vibeMenu($client, $callback, $id);
}

# "Vibes" in the context menu of a song, album, artist or playlist.
sub infoItem {
	my ($type, $client, $url, $object) = @_;
	my $example = eval { example($type, $object) } or return;

	return item(cstring($client, 'PLUGIN_VIBES'), sub {
		my ($client, $callback) = @_;
		my $vibes = vibes();
		show($callback,
			item(text($client, 'NEWTHIS'), sub { add(@_[0, 1], undef, 'like', $example) }),
			map {
				my $id = $_;
				map {
					my ($name, $list) = @$_;
					item(text($client, $name, $vibes->{$id}{name}), sub {
						judge($id, $list, $example);
						message($_[1], text($_[0], 'DONE', $vibes->{$id}{name}));
					}, nextWindow => 'parent')
				} ['FITS', 'like'], ['FITSNOT', 'dislike']
			} sorted($vibes),
		);
	});
}

1;
