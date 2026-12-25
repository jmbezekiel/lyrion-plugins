package Plugins::SpacedShuffle::Shuffle;

use strict;
use warnings;
use List::Util qw(shuffle);
use Time::HiRes;

use constant MAX_TIME => 0.3;    # seconds; the server cannot do anything else meanwhile

# Returns the positions 0..$#$albums in random order, with at least $gap other songs
# between two of the same album. An album with too many songs for that is spread out
# evenly instead. $albums holds the album of each song; $playing (optional) is the
# album of the song that comes right before.
#
# A random draw occasionally leaves two songs a little too close near the end. Such
# draws are repeated, and the best one is used if none is perfect.
sub order {
	my $start = Time::HiRes::time();
	my ($best, $fewest);
	do {
		my ($order, $tooClose) = draw(@_);
		($best, $fewest) = ($order, $tooClose) if !defined $fewest || $tooClose < $fewest;
	} while ($fewest && Time::HiRes::time() - $start < MAX_TIME);
	return @$best;
}

# The widest gap, up to $gap, at which $count songs of one album fit into $places places.
sub widestGap {
	my ($gap, $count, $places) = @_;
	return $gap if $count < 2;
	my $widest = int(($places - 1) / ($count - 1)) - 1;
	return $widest < 0 ? 0 : $widest < $gap ? $widest : $gap;
}

# One random order, and by how many places in all songs came too early in it.
sub draw {
	my ($albums, $gap, $playing) = @_;

	my %songs;
	push @{ $songs{ $albums->[$_] } }, $_ for shuffle 0 .. $#$albums;

	# Albums that may be used now, grouped by how many songs they have left, and
	# albums that have to wait, as [album, first allowed place], soonest first.
	my (%free, @waiting, %total, %aim, %last);
	$aim{$_} = widestGap($gap, scalar @{ $songs{$_} }, scalar @$albums) for keys %songs;
	$total{ scalar @$_ }++ for values %songs;
	for my $album (keys %songs) {
		if (defined $playing && $album eq $playing) {
			push @waiting, [ $album, widestGap($gap, @{ $songs{$album} } + 1, @$albums + 1) ];
		}
		else {
			push @{ $free{ @{ $songs{$album} } } }, $album;
		}
	}

	my $tooClose = 0;
	my @order;
	while (@order < @$albums) {
		my $place = @order;
		my $left  = @$albums - $place;

		# if nothing is free there are too few albums: use the one heard longest ago
		while (@waiting && ($waiting[0][1] <= $place || !%free)) {
			my $album = (shift @waiting)->[0];
			push @{ $free{ @{ $songs{$album} } } }, $album;
		}

		# Albums with many songs left must not wait too long, or their last songs end
		# up close together. $slack is how many more songs can be played before an
		# album with $count songs has to start; it has to cover all such albums,
		# including those that are waiting.
		my ($pick, $total, $tight) = (undef, 0, 0);
		for my $count (sort { $b <=> $a } keys %total) {
			my $slack = $left - ($count - 1) * (widestGap($gap, $count, $left) + 1) - 1;
			$tight += $total{$count};
			next unless $free{$count};
			if ($slack < $tight) {
				$pick = $count;
				last;
			}
			$total += $count * @{ $free{$count} };
		}

		if (!defined $pick) {
			# no hurry: every song is equally likely
			my $random = rand $total;
			for my $count (keys %free) {
				$pick = $count;
				last if ($random -= $count * @{ $free{$count} }) < 0;
			}
		}

		my $group = $free{$pick};
		my $index = int rand @$group;
		@$group[$index, -1] = @$group[-1, $index];
		my $album = pop @$group;
		delete $free{$pick} unless @$group;

		delete $total{$pick} unless --$total{$pick};
		$total{ $pick - 1 }++ if $pick > 1;

		push @order, pop @{ $songs{$album} };
		if (defined $last{$album}) {
			my $missing = $aim{$album} - ($place - $last{$album} - 1);
			$tooClose += $missing if $missing > 0;
		}
		$last{$album} = $place;

		if (my $more = @{ $songs{$album} }) {
			# counted from this place, so that the gap includes this song
			my $next = [ $album, $place + widestGap($gap, $more + 1, $left) + 1 ];
			my $at = @waiting;
			$at-- while $at && $waiting[ $at - 1 ][1] > $next->[1];
			splice @waiting, $at, 0, $next;
		}
	}
	return (\@order, $tooClose);
}

1;
