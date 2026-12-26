#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use Test::More;
require "$FindBin::Bin/../Vibes/Pick.pm";

sub search { my ($text, @rows) = @_; return { text => $text, rows => \@rows } }
sub rank   { [ @{ Plugins::Vibes::Pick::rank(@_) } ] }

is_deeply rank([ search(0, [1, .9], [2, .8], [3, .7]), search(0, [3, .9], [4, .8]) ], []), [3, 1, 2, 4],
	'a song that several examples lead to comes first';
# three examples of different kinds: ten close matches each, and the same songs further down
my @far = map { [ $_, .1 ] } 101 .. 130;
my $mixed = rank([ map { my $n = $_; search(0, (map { [ $n * 1000 + $_, .9 ] } 1 .. 10), (map { [ $n * 1000 + $_, .5 ] } 11 .. 40), @far) } 1 .. 3 ], []);
is scalar(grep { $_ > 1000 && $_ % 1000 <= 10 } @$mixed[ 0 .. 29 ]), 30, 'close to one example beats a little like all';
is_deeply rank([ search(0, [1, .9], [2, .5]) ], [ search(0, [2, .8], [1, .3]) ]), [1],
	'closer to a song that does not fit: out';
is_deeply rank([ search(1, [1, .2], [2, .19]) ], [ search(0, [2, .8]) ]), [1],
	'also for descriptions, whose similarities are lower';
is_deeply rank([ search(0, [1, 1]) ], [ search(0, [1, 1]) ]), [], 'the same song on both lists is out';

my @songs = map { { id => $_, url => "u$_", artist => $_ <= 300 ? 1 : $_ } } 1 .. 1000;
my $pool = Plugins::Vibes::Pick::pool(\@songs, 500);
is @$pool, 500, 'pool size';
is scalar(grep { $_->{artist} == 1 } @$pool), 20, 'limit per artist';

$pool = [ map { { id => $_, url => "u$_", artist => 1 + $_ % 15 } } 1 .. 300 ];
for my $round (1 .. 50) {
	my @picked = Plugins::Vibes::Pick::pick($pool, 30, before => [ 1 .. 8 ], gap => 8,
		skip => { u5 => 1 }, recent => [ map { "u$_" } 100 .. 180 ]);
	my @artists = (1 .. 8, map { $_->{artist} } @picked);
	my %last;
	my $bad = @picked != 30;
	for (0 .. $#artists) {
		$bad++ if defined $last{ $artists[$_] } && $_ - $last{ $artists[$_] } <= 8;
		$last{ $artists[$_] } = $_;
	}
	$bad += grep { $_->{id} == 5 || $_->{id} >= 100 && $_->{id} <= 180 } @picked;
	ok !$bad, "round $round: spaced, nothing recent or skipped" or last;
}

is scalar(Plugins::Vibes::Pick::pick([ @$pool[0 .. 9] ], 5, recent => [ map { "u$_" } 1 .. 10 ])), 5,
	'a small pool is not used up by the history';
is scalar(my @one = Plugins::Vibes::Pick::pick([ map { { url => "x$_", artist => 7 } } 1 .. 6 ], 6)), 6,
	'one artist only still works';

is Plugins::Vibes::Pick::size(500, 105_000), 500, 'full size in a large library';
is Plugins::Vibes::Pick::size(500, 700), 70, 'smaller early in the analysis';
is Plugins::Vibes::Pick::size(150, 48), 15, 'but not tiny';
is Plugins::Vibes::Pick::size(500, undef), 500, 'number of songs unknown';

my %times;
$times{ $_->{id} }++ for map { Plugins::Vibes::Pick::pick($pool, 20) } 1 .. 600;
is keys %times, 300, 'every song of the pool gets its turn';
my ($top, $end) = (0, 0);
$top += $times{$_} for 1 .. 100;
$end += $times{$_} for 201 .. 300;
ok $top > $end, "better matches more often ($top, $end)";

my @sample = Plugins::Vibes::Pick::sample(40, [ 1 .. 600 ], [ 1001 .. 1005 ], [ 2001 .. 2100 ]);
is @sample, 40, 'sample size';
is scalar(grep { $_ > 1000 && $_ < 2000 } @sample), 5, 'a short example is not drowned by a long one';
is_deeply [ sort { $a <=> $b } Plugins::Vibes::Pick::sample(40, [ 1, 2 ], [ 2, 3 ]) ], [ 1, 2, 3 ], 'no duplicates';
done_testing;
