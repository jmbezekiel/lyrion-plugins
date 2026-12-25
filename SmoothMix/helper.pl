#!/usr/bin/perl

# SmoothMix audio helper. Started by the plugin, one process per track:
#
#   helper.pl analyze <jobfile>                measure a track, save the result
#   helper.pl stream  <jobfile> [--start=SEC]  write the track to stdout as FLAC
#
# Everything is processed as 48 kHz stereo, 32 bit, and leaves as 24 bit FLAC.
#
# Joining tracks: a track that will be crossfaded stops early and saves the rest
# (its "tail") to a file. The next track, whichever it turns out to be, picks the
# tail up and mixes it into its own beginning. A tail nobody mixes is played out
# in full, so changing the queue never loses audio.
#
# Core Perl only: this runs outside the server, without its bundled modules.

use strict;
use warnings;

use constant {
	RATE        => 48000,
	FRAME       => 8,       # bytes: 2 channels x 32 bit
	PAD         => 960,     # 20 ms of silence around each track, see seams below
	SILENCE     => 0.00316, # -50 dBFS
	SILENCE_MIN => 24000,   # shorter silence (0.5 s) is left alone
	EDGE_SCAN   => 60,      # look for trailing silence in the last minute only
	MAX_PEAK    => -1,      # dBFS after leveling
	MAX_GAIN    => 12,
};

my ($mode, $jobfile, @opts) = @ARGV;
die "usage: $0 analyze|stream jobfile [--start=seconds]\n" unless $mode && $jobfile;

my $job = readFile($jobfile) or die "$jobfile: $!\n";
readFlacFormat() if $job->{type} eq 'flc';
my ($seek) = map { /^--start=([\d.]+)$/ ? $1 : () } @opts;

$mode eq 'analyze' ? analyze() : stream($seek || 0);

# ---------- small files: one key=value per line ----------

sub readFile {
	my $file = shift;
	open(my $fh, '<:raw', $file) or return;
	my %data;
	while (<$fh>) {
		chomp;
		my ($key, $value) = split /=/, $_, 2;
		next unless defined $value;
		$value =~ s/%([0-9A-F]{2})/chr(hex $1)/ge;
		$data{$key} = $value;
	}
	return \%data;
}

# readers never see a half-written file
sub writeFile {
	my ($file, @content) = @_;
	open(my $fh, '>:raw', "$file.$$") or die "$file: $!\n";
	print $fh @content;
	close $fh or die "$file: $!\n";
	rename "$file.$$", $file or die "$file: $!\n";
}

# ---------- decoding ----------

# FLAC is decoded to raw samples, so a wrong format in the library would come out as
# loud noise. Trust the file instead.
sub readFlacFormat {
	open(my $fh, '<:raw', $job->{file}) or return;
	read($fh, my $data, 26) == 26 or return;
	return unless substr($data, 0, 4) eq 'fLaC' && !(ord(substr $data, 4, 1) & 0x7f);
	my ($high, $low) = unpack 'nn', substr($data, 18, 4);
	$job->{rate}     = $high << 4 | $low >> 12;
	$job->{channels} = ($low >> 9 & 7) + 1;
	$job->{bits}     = ($low >> 4 & 31) + 1;
}

sub quote {
	my $s = shift;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

# Shell command that decodes the source, from $from to $to seconds, to raw audio.
sub decodeCommand {
	my ($from, $to, @effects) = @_;

	my $file = quote($job->{file});
	my $sox  = quote($job->{sox}) . ' -q -D';
	my ($decode, $input, $trim) = ('', '', '');

	if ($job->{type} eq 'flc') {
		my $bits = int(($job->{bits} + 7) / 8) * 8;
		my $skip = $from ? ' --skip=' . int($from * $job->{rate} + 0.5) : '';
		$skip   .= ' --until=' . int($to * $job->{rate} + 0.5) if $to;

		$decode = quote($job->{flac}) . " -dcs --totally-silent$skip --force-raw-format"
			. " --endian=little --sign=signed -- $file |";
		$input  = "-t raw -L -e signed-integer -b $bits -r $job->{rate} -c $job->{channels} -";
	}
	else {
		if ($job->{type} =~ /^(?:alc|mp4|aac)/) {
			$decode = quote($job->{faad}) . " -q -w -f 1 $file |";
			$input  = '--ignore-length -t wav -';
		}
		elsif ($job->{type} =~ /^wvp/) {
			$decode = quote($job->{wvunpack}) . " -q $file -o - |";
			$input  = '--ignore-length -t wav -';
		}
		else {
			my %types = (ops => 'opus', aif => 'aiff');
			$input = '-t ' . ($types{ $job->{type} } || $job->{type}) . " $file";
		}
		$trim = "trim $from" . ($to ? " =$to" : '') if $from || $to;
	}

	return "$decode $sox $input -t raw -L -e signed-integer -b 32 -c 2 - $trim @effects";
}

sub decode {
	my ($from, $to, @effects) = @_;
	my $command = decodeCommand($from, $to, @effects, 'pad 0.02 0.02', 'rate -h ' . RATE);
	open(my $fh, '-|:raw', $command) or die "cannot decode: $!\n";
	return $fh;
}

sub readFrames {
	my ($fh, $frames) = @_;
	my $want = $frames * FRAME;
	my $data = '';
	while (length($data) < $want) {
		my $got = sysread($fh, $data, $want - length($data), length $data);
		last unless $got;
	}
	return substr($data, 0, length($data) - length($data) % FRAME);
}

# ---------- analysis ----------

sub analyze {
	# loudness is measured by a second process, so both decodes run at once
	my $pid = open(my $loudness, '-|');
	die "fork: $!\n" unless defined $pid;
	if (!$pid) {
		print join ' ', measureLoudness();
		exit 0;
	}

	my ($frames, $lead, $end) = findEdges();
	my ($loud, $peak) = split / /, (<$loudness> || '');
	close $loudness;

	my %result = (frames => $frames, lead => $lead, end => $end);
	$result{loudness} = $loud if defined $loud && $loud =~ /^-?[\d.]+$/;
	$result{peak}     = $peak if defined $peak && $peak =~ /^-?[\d.]+$/;

	writeFile($job->{result}, map { "$_=$result{$_}\n" } sort keys %result);
	return \%result;
}

sub isSilent {
	my $limit = SILENCE * 2**31;
	for (unpack 'l<*', $_[0]) {
		return 0 if $_ > $limit || $_ < -$limit;
	}
	return 1;
}

# Length in frames, and where the audio starts and stops.
sub findEdges {
	my $fh    = decode(0, 0);
	my $block = RATE / 100;
	my ($total, $lead, @last) = (0);

	readFrames($fh, PAD);

	while (length(my $data = readFrames($fh, $block))) {
		$lead = $total if !defined $lead && !isSilent($data);
		$total += length($data) / FRAME;
		push @last, $data;
		shift @last if @last > EDGE_SCAN * 100;
	}
	close $fh;

	$total -= PAD;
	return (0, 0, 0) if $total <= 0;
	return ($total, 0, $total) unless defined $lead;    # silent throughout

	my $end = $total + PAD;
	while (@last && isSilent($last[-1])) {
		$end -= length(pop @last) / FRAME;
	}
	$end  = $total if $total - $end < SILENCE_MIN;
	$lead = 0 if $lead < SILENCE_MIN;
	return ($total, $lead, $end);
}

# Integrated loudness (LUFS, ITU-R BS.1770) and sample peak (dBFS).
sub measureLoudness {
	my $stats = "$job->{result}.$$.stats";
	my $command = decodeCommand(0, 0,
		'rate -h ' . RATE, 'stats', 'gain -10',    # headroom for the filters
		'biquad 1.53512485958697 -2.69169618940638 1.19839281085285 1 -1.69065929318241 0.73248077421585',
		'biquad 1 -2 1 1 -1.99004745483398 0.99007225036621');

	open(my $fh, '-|:raw', "( $command ) 2>" . quote($stats)) or return;

	my $step = RATE / 10;
	my @energy;
	while (length(my $data = readFrames($fh, $step)) == $step * FRAME) {
		my $sum = 0;
		$sum += $_ * $_ for unpack 'l<*', $data;
		push @energy, $sum / 2**62 / $step;
	}
	close $fh;

	my $peak = 0;
	if (open(my $in, '<', $stats)) {
		while (<$in>) { $peak = $1 if /^Pk lev dB\s+(-?[\d.]+)/ }
	}
	unlink $stats;

	# 400 ms blocks overlapping by 75%, gated at -70 LUFS and then 10 LU below the mean
	my @blocks = map { ($energy[$_] + $energy[$_ + 1] + $energy[$_ + 2] + $energy[$_ + 3]) / 4 } 0 .. $#energy - 3;
	my $lufs = sub { -0.691 + 10 * log($_[0]) / log(10) + 10 };
	for my $gate (sub { -70 }, sub { $lufs->($_[0]) - 10 }) {
		@blocks = grep { $_ > 0 } @blocks or return ('', $peak);
		my $mean = 0;
		$mean += $_ / @blocks for @blocks;
		my $limit = $gate->($mean);
		@blocks = grep { $lufs->($_) > $limit } @blocks;
	}
	return ('', $peak) unless @blocks;
	my $mean = 0;
	$mean += $_ / @blocks for @blocks;
	return (sprintf('%.2f', $lufs->($mean)), $peak);
}

# ---------- playback ----------

sub stream {
	my $seek = shift;
	$SIG{PIPE} = 'DEFAULT';

	my ($total, $lead, $end, $gain);
	my ($from, $to) = ($job->{from} || 0, $job->{to} || 0);

	if ($job->{result}) {
		my $info = readFile($job->{result}) || analyze();
		$total = $info->{frames} or die "cannot decode $job->{file}\n";
		($lead, $end) = $job->{trim} ? @$info{qw(lead end)} : (0, $total);

		if (defined $job->{target} && defined $info->{loudness}) {
			$gain = $job->{target} - $info->{loudness};
			$gain = MAX_GAIN if $gain > MAX_GAIN;
			$gain = MAX_PEAK - $info->{peak} if defined $info->{peak} && $gain > MAX_PEAK - $info->{peak};
		}
	}
	else {
		# part of a larger file (cue sheet): play the given range as it is
		$total = int(($to - $from) * RATE + 0.5);
		($lead, $end) = (0, $total);
	}

	my @effects = defined $gain ? (sprintf 'gain %.2f', $gain) : ();
	my $left    = $end - $lead;
	my $in;

	open(my $out, '|-:raw', quote($job->{sox}) . ' -q -D -t raw -L -e signed-integer -b 32 -r ' . RATE
		. ' -c 2 - -t flac -C 0 -b 24 -') or die "cannot encode: $!\n";

	if ($seek) {
		my $skip = int($seek * RATE + 0.5);
		$skip  = $left if $skip > $left;
		$left -= $skip;
		$in = decode($from + ($lead + $skip) / RATE, $to, @effects);
		readFrames($in, PAD);
	}
	else {
		$in = decode($from, $to, @effects);
		$left -= joinPrevious($in, $out, $lead, $left);
	}

	# Copy everything up to the point where the ending has to be decided. That is as
	# late as possible, because the queue may still change.
	my $hold = int(($job->{maxfade} || 0) * RATE);
	$hold = PAD   if $hold < PAD;
	$hold = $left if $hold > $left;
	$left -= $hold;
	while ($left > 0) {
		my $data = readFrames($in, $left > 4096 ? 4096 : $left);
		last unless length $data;
		print $out $data or exit 0;
		$left -= length($data) / FRAME;
	}

	my $rest = readFrames($in, $hold);
	my $have = length($rest) / FRAME;
	my $plan = readFile($job->{plan}) || {};
	my $keep = 0;

	if ($plan->{fade}) {
		$keep = int($plan->{fade} * RATE);
		$keep = $have if $keep > $have;
		saveTail('fade', substr($rest, ($have - $keep) * FRAME)) if $keep;
	}
	elsif ($plan->{seam} && $end == $total && $have >= PAD) {
		$keep = PAD;
		my $after = readFrames($in, PAD);
		$after .= "\0" x (PAD * FRAME - length $after);
		saveTail('seam', substr($rest, ($have - $keep) * FRAME) . $after);
	}

	print $out substr($rest, 0, ($have - $keep) * FRAME);
	close $out;
}

sub saveTail {
	my ($type, $data) = @_;
	writeFile($job->{tail}, "$type\n", $data);
}

# Plays the previous track's tail, if there is one, leaving $in positioned right
# behind what was played. Returns the number of this track's frames used.
#
# A seam joins tracks of one album without a gap. Resampling smears audio slightly
# past a track's edges; the padding around each track captures that, and adding the
# overlapping edges of both tracks restores what one continuous file would give.
sub joinPrevious {
	my ($in, $out, $lead, $left) = @_;

	my ($type, $tail) = ('', '');
	if ($job->{previous} && open(my $fh, '<:raw', $job->{previous})) {
		$type = <$fh> // '';
		chomp $type;
		local $/;
		$tail = <$fh> // '';
	}
	my $frames = length($tail) / FRAME;

	if ($type eq 'seam' && $job->{join} eq 'seam' && !$lead && $left > 2 * PAD) {
		print $out mix($tail, readFrames($in, 2 * PAD));
		return PAD;
	}

	readFrames($in, PAD + $lead);

	if ($type eq 'fade' && $job->{join} eq 'fade') {
		my $overlap = $frames;
		$overlap = int($left / 2) if $overlap > $left / 2;
		print $out substr($tail, 0, ($frames - $overlap) * FRAME);
		print $out mix(substr($tail, ($frames - $overlap) * FRAME), readFrames($in, $overlap), 1);
		return $overlap;
	}

	print $out $type eq 'seam' ? substr($tail, 0, PAD * FRAME) : $tail;
	return 0;
}

# Adds two equally long pieces; with $fade, the first fades out as the second fades in.
sub mix {
	my ($a, $b, $fade) = @_;
	$b .= "\0" x (length($a) - length $b) if length $b < length $a;

	my $frames = length($a) / FRAME;
	my $chunk  = 4096;
	my $mixed  = '';
	for (my $pos = 0; $pos < $frames; $pos += $chunk) {
		my @a = unpack 'l<*', substr($a, $pos * FRAME, $chunk * FRAME);
		my @b = unpack 'l<*', substr($b, $pos * FRAME, $chunk * FRAME);
		for my $i (0 .. $#a) {
			my $v;
			if ($fade) {
				my $x = ($pos + ($i >> 1)) / $frames;
				$v = $a[$i] * (1 - $x) + $b[$i] * $x;
			}
			else {
				$v = $a[$i] + $b[$i];
			}
			$a[$i] = $v > 2147483647 ? 2147483647 : $v < -2147483648 ? -2147483648 : int $v;
		}
		$mixed .= pack 'l<*', @a;
	}
	return $mixed;
}
