package Plugins::Vibes::Engine;

# Searches in AudioMuse-AI. Results are kept in memory for a while, because the same
# examples are looked up again whenever a vibe changes.

use strict;
use JSON::XS::VersionOneAndTwo;

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

use constant LIMIT    => 400;      # results per search
use constant PARALLEL => 4;
use constant KEEP     => 6 * 3600;

my $prefs = preferences('plugin.vibes');
my $log   = logger('plugin.vibes');
my %cache;                         # key => [ time, packed ids and similarities ]
my $total;                         # [ time, number of analysed songs ]

sub forget { %cache = (); undef $total }

# Calls $done->($count) with the number of songs analysed so far, undef if unknown.
sub total {
	my $done = shift;
	return $done->($total->[1]) if $total && $total->[0] > time - 600;
	my ($url, @headers) = address() or return $done->();
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $data = eval { from_json($_[0]->content) };
			my $count = ref $data eq 'HASH' ? $data->{song_count} : undef;
			$total = [ time, $count ] if $count;
			$done->($count);
		},
		sub { $done->() },
		{ timeout => 15 },
	)->get("$url/api/clap/stats", @headers);
}

# The address of AudioMuse-AI and the headers for it.
sub address {
	my $url = $prefs->get('server') || '';
	$url =~ s{/+$}{};
	return unless $url =~ m{^https?://}i;
	my $token = $prefs->get('token');
	return ($url, $token ? (Authorization => "Bearer $token") : ());
}

# Runs searches, each { id => <track id> } or { text => <description> }, and calls
# $done->($searches, $error). A search that worked has rows; $error is the name of a
# string, and only set if the searches as a whole failed.
sub search {
	my ($searches, $done) = @_;
	my @todo;
	my $now = time;

	for (keys %cache) { delete $cache{$_} if $cache{$_}[0] < $now - KEEP }

	for my $search (@$searches) {
		my $hit = $cache{ key($search) };
		if ($hit) { $search->{rows} = unpackRows($hit->[1]) }
		else      { push @todo, $search }
	}

	my ($running, $over, $right, $wrong, $error) = (0, 0, 0, 0);
	my $finish = sub {
		$over = 1;
		$done->($searches, $_[0]);
	};

	my $next;
	$next = sub {
		return if $over;
		if (!@todo && !$running) {
			my $ok = grep { $_->{rows} } @$searches;
			undef $next;
			# Lyrion gives songs new ids when the library is cleared and rescanned
			if ($wrong > $right) {
				forget();
				return $finish->('PLUGIN_VIBES_ERROR_IDS');
			}
			return $finish->($ok ? undef : $error || 'PLUGIN_VIBES_ERROR_NOTHING');
		}
		while (@todo && $running < PARALLEL) {
			my $search = shift @todo;
			$running++;
			request($search, sub {
				my ($rows, $problem, $fatal) = @_;
				$running--;
				return if $over;
				if ($rows) {
					my ($good, $bad) = checkIds($rows);
					$right += $good;
					$wrong += $bad;
					$search->{rows} = [ map { [ $_->{item_id}, $_->{similarity} || 0 ] } @$rows ];
					$cache{ key($search) } = [ time, packRows($search->{rows}) ];
				}
				elsif ($fatal) {
					undef $next;
					return $finish->($problem);
				}
				else {
					$error ||= $problem;
				}
				$next->() if $next;
			});
		}
	};
	$next->();
}

sub key { defined $_[0]{text} ? "text:$_[0]{text}" : "id:$_[0]{id}" }

sub packRows   { pack '(Nf)*', map { @$_ } @{ $_[0] } }
sub unpackRows { my @v = unpack '(Nf)*', $_[0]; my @r; push @r, [ splice @v, 0, 2 ] while @v; \@r }

# Do the first ids belong to the songs that AudioMuse-AI thinks they do?
sub checkIds {
	my $rows = shift;
	my ($good, $bad) = (0, 0);
	for my $row (@$rows[ 0 .. ($#$rows < 2 ? $#$rows : 2) ]) {
		my $track = Slim::Schema->find('Track', $row->{item_id});
		if ($track && plain($track->title) eq plain($row->{title})) { $good++ } else { $bad++ }
	}
	return ($good, $bad);
}

sub plain { my $text = lc($_[0] // ''); $text =~ s/[^a-z0-9]+//g; $text }

sub request {
	my ($search, $done) = @_;
	my ($url, @headers) = address() or return $done->(undef, 'PLUGIN_VIBES_ERROR_SETUP', 1);

	my ($path, %body) = defined $search->{text}
		? ('search', query => $search->{text})
		: ('search_by_song', item_id => "$search->{id}", eliminate_duplicates => JSON::XS::false());

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $data = eval { from_json($_[0]->content) };
			my $rows = ref $data eq 'HASH' ? $data->{results} : undef;
			return $done->(undef, 'PLUGIN_VIBES_ERROR_ANSWER', 1) unless ref $rows eq 'ARRAY';
			$done->([ grep { ($_->{item_id} // '') =~ /^\d+$/ } @$rows ]);
		},
		sub {
			my ($http, $error, $response) = @_;
			my $code = $response && $response->code || 0;
			$log->info(key($search) . ": $error");
			return $done->(undef, 'PLUGIN_VIBES_ERROR_NOTHING') if $code == 404;    # not analysed yet
			$log->error("$url: $error");
			$done->(undef, $code == 401 || $code == 403 ? 'PLUGIN_VIBES_ERROR_TOKEN'
				: $code == 503 ? 'PLUGIN_VIBES_ERROR_NOTHING'
				: $code        ? 'PLUGIN_VIBES_ERROR_ANSWER'
				:                'PLUGIN_VIBES_ERROR_SERVER', 1);
		},
		{ timeout => 60 },
	)->post(
		"$url/api/clap/$path",
		'Content-Type' => 'application/json',
		@headers,
		to_json({ %body, limit => LIMIT }),
	);
}

1;
