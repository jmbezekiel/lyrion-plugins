package Plugins::Vibes::Pick;

# The choice of songs, without anything from Lyrion so that it can be tested alone.

use strict;
use List::Util qw(max min shuffle);

# Combines the results of several searches into one list of song ids, best first.
#
# $likes and $dislikes are lists of searches. A search is { rows => [ [id, similarity], ... ],
# text => 1 if it was for a description }, best match first. The similarities of
# descriptions and songs are on different scales, so songs are scored by their places in the
# results. High places count much more: a vibe can have examples of different kinds, and a
# song close to one of them is better than one that is a little like all of them.
sub rank {
	my ($likes, $dislikes) = @_;
	my (%score, %near, %bad, %badPlace);

	for my $search (@$likes) {
		my $place = 0;
		for my $row (@{ $search->{rows} }) {
			my ($id, $similarity) = @$row;
			$score{$id} += worth(++$place);
			$near{$id} = $similarity
				if !$search->{text} && (!defined $near{$id} || $similarity > $near{$id});
		}
	}

	for my $search (@$dislikes) {
		my $place = 0;
		for my $row (@{ $search->{rows} }) {
			my ($id, $similarity) = @$row;
			$place++;
			next unless exists $score{$id};
			$score{$id} -= worth($place);
			$bad{$id} = $similarity if !defined $bad{$id} || $similarity > $bad{$id};
			$badPlace{$id} = $place if !defined $badPlace{$id} || $place < $badPlace{$id};
		}
	}

	# out if it is closer to a song that doesn't fit than to every one that does
	for my $id (keys %bad) {
		delete $score{$id} if defined $near{$id} ? $bad{$id} >= $near{$id} : $badPlace{$id} <= 50;
	}

	return [ sort { $score{$b} <=> $score{$a} || $a <=> $b } keys %score ];
}

sub worth { 1 / (10 + $_[0]) ** 2 }

# How many songs to choose from. In a small library, or early in the analysis, the usual
# number would include songs that don't fit at all: use a tenth of the songs at most, or a
# third with the widest range.
sub size {
	my ($range, $total) = @_;
	return $range unless $total;
	return min($range, max(15, int($total * ($range > 500 ? 0.3 : $range > 150 ? 0.1 : 0.05))));
}

# The first $size of @$songs, with a limit per artist so that nobody fills the whole vibe.
sub pool {
	my ($songs, $size) = @_;
	my $limit = max(3, int($size / 25));
	my (%count, @pool);
	for my $song (@$songs) {
		next if $song->{artist} && $count{ $song->{artist} }++ >= $limit;
		push @pool, $song;
		last if @pool >= $size;
	}
	return \@pool;
}

# $count songs from the pool at random, better matches a little more often.
#
# recent => urls played lately, oldest first; skip => { url => 1 }, never picked;
# before => artists of the songs just before; gap => songs between the same artist
sub pick {
	my ($pool, $count, %opt) = @_;
	my $gap    = $opt{gap} // 8;
	my @recent = @{ $opt{recent} || [] };

	# leave at least half of the pool to choose from
	my $keep = int(@$pool / 2);
	splice @recent, 0, @recent - $keep if @recent > $keep;
	my %out = (%{ $opt{skip} || {} }, map { $_ => 1 } @recent);

	my $place = 0;
	my @songs = map { $_->[1] } sort { $b->[0] <=> $a->[0] } map {
		my $weight = 1 - 0.6 * $place++ / @$pool;
		[ rand() ** (1 / $weight), $_ ]
	} @$pool;
	@songs = grep { !$out{ $_->{url} } } @songs;

	my @last = grep { defined } @{ $opt{before} || [] };
	my @picked;
	while (@songs && @picked < $count) {
		my %near = map { $_ => 1 } $gap ? @last[ max(0, @last - $gap) .. $#last ] : ();
		my $next = 0;
		$next++ while $next < @songs && $songs[$next]{artist} && $near{ $songs[$next]{artist} };

		# everyone left was heard just now: take the one that was heard longest ago
		if ($next == @songs) {
			my %heard;
			@heard{@last} = 0 .. $#last;
			($next) = sort { $heard{ $songs[$a]{artist} } <=> $heard{ $songs[$b]{artist} } || $a <=> $b } 0 .. $#songs;
		}
		my $song = splice @songs, $next, 1;
		push @picked, $song;
		push @last, $song->{artist} // '';
	}
	return @picked;
}

# At most $count items from several lists, taking the same number from each if possible.
sub sample {
	my ($count, @lists) = @_;
	@lists = grep { @$_ } map { [ shuffle @$_ ] } @lists;
	my (@sample, %seen);
	while (@lists && @sample < $count) {
		for my $list (@lists) {
			last if @sample >= $count;
			my $item = shift @$list;
			push @sample, $item unless $seen{$item}++;
		}
		@lists = grep { @$_ } @lists;
	}
	return @sample;
}

1;
