#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use Test::More;
require "$FindBin::Bin/../SpacedShuffle/Shuffle.pm";

sub smallestGap {
	my ($albums, @order) = @_;
	my (%last, $smallest);
	for my $place (0 .. $#order) {
		my $album = $albums->[ $order[$place] ];
		my $gap = defined $last{$album} ? $place - $last{$album} - 1 : 1e9;
		$smallest = $gap if !defined $smallest || $gap < $smallest;
		$last{$album} = $place;
	}
	return $smallest;
}

sub order { Plugins::SpacedShuffle::Shuffle::order(@_) }

my @even = map { my $album = $_; ($album) x 10 } 1 .. 40;
my @uneven = ((1) x 12, map { ($_) x 3 } 2 .. 100);
for (1 .. 200) {
	my @order = order(\@even, 20);
	is(join(',', sort { $a <=> $b } @order), join(',', 0 .. $#even), 'every song exactly once');
	cmp_ok(smallestGap(\@even, @order), '>=', 20, 'gap kept: equal albums');
	cmp_ok(smallestGap(\@uneven, order(\@uneven, 20)), '>=', 20, 'gap kept: one large album');
}
cmp_ok(smallestGap([ (1) x 5, (2) x 5, (3) x 5 ], order([ (1) x 5, (2) x 5, (3) x 5 ], 20)), '>=', 1, 'too few albums: spread as far as possible');
my @dominated = ((1) x 9, 2 .. 16);
for (1 .. 50) {
	cmp_ok(smallestGap(\@dominated, order(\@dominated, 20)), '>=', 1, 'one album with too many songs is spread out');
	cmp_ok(smallestGap(\@dominated, order(\@dominated, 20, 1)), '>=', 1, 'also when it is playing');
}
isnt((order([ 1, 2 ], 1, 1))[0], 0, 'does not follow the playing song with its own album');
is(scalar(order([], 20)), 0, 'empty list');
isnt(join(',', order(\@even, 20)), join(',', order(\@even, 20)), 'random');

use Time::HiRes qw(time);
my $start = time;
order([ map { int rand 800 } 1 .. 10000 ], 20);
cmp_ok(time - $start, "<", 1, "10000 songs");
diag('10000 songs took about ', time - $start, ' s');
done_testing;
