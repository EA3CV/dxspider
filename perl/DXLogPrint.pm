#
# Log Printing routines
#
# Copyright (c) - 1998 Dirk Koopman G1TLH
#
#
#

package DXLog;

use 5.10.1;

use IO::File;
use DXVars;
use DXDebug qw(dbg isdbg);
use DXUtil;
use DXLog;
use Julian;


our $readback = $main::is_win ? 0 : 1;
if ($readback) {
	$readback = `which tac`;
} 
chomp $readback;
#undef $readback; 				# yet another reason not to use the cloud!
 

use strict;

use vars qw($maxmonths);
$maxmonths = 2;

#
# print some items from the log backwards in time
#
# This command outputs a list of n lines starting from time t with $pattern tags
#
sub search
{
	my $fcb = $DXLog::log;
	my $from = shift // 0;
	my $to = shift // 10;
	my $jdate = $fcb->unixtoj(shift);
	my $pattern = shift;
	my $who = shift;
	my @in;

	$from ||= 1;
	$who = uc $who if defined $who;
	dbg("from: $from to: $to pattern: " . ($pattern // '')) if isdbg('search');

	# The log tags and optional text filter retain their historical matching.
	my $matches = sub {
		return 0 if $pattern ? !m{^\d+\^\Q$pattern\E\^}i : m{\^(?:ann|rcmd|talk|chat)\^};
		return 0 if $who && !m{\Q$who\E}i;
		return 1;
	};

	$fcb->close;
	for (my $months = 0; $months < $maxmonths && @in < $to; $months++, $jdate = $jdate->sub(1)) {
		my $fn = $fcb->fn($jdate);
		# An absent month does not consume any result positions.
		next unless -f $fn;
		my $remaining = $to - @in;
		my $fh;
		if ($readback && open($fh, '-|', $readback, $fn)) {
			while (<$fh>) {
				next unless $matches->();
				chomp;
				push @in, $_;
				last if @in >= $to;
			}
			my $complete = @in >= $to;
			my $closed = close $fh;
			return ('Log search error', "Cannot read $fn") unless $closed || $complete;
		} else {
			$fh = IO::File->new($fn, 'r');
			return ('Log search error', "Cannot read $fn: $!") unless $fh;
			my @last;
			while (<$fh>) {
				next unless $matches->();
				chomp;
				push @last, $_;
				shift @last if @last > $remaining;
			}
			close $fh;
			push @in, reverse @last;
		}
	}

	splice @in, 0, $from - 1 if $from > 1;
	unless (@in) {
		my $name = $pattern ? $pattern : 'log';
		my $s = $who ? "$who " : '';
		return "show/$name: ${s}not found";
	}

	return map { [ split /\^/ ] } sort { $a cmp $b } @in;
}

sub print
{
	my @out;

	my @in = search(@_);
	for (@in) {
		push @out, ref $_ eq 'ARRAY' ? print_item($_) : $_;
	}
	return @out;
}


#
# the standard log printing interpreting routine.
#
# every line that is printed should call this routine to be actually visualised
#
# Don't really know whether this is the correct place to put this stuff, but where
# else is correct?
#
# I get a reference to an array of items
#
sub print_item
{
	my $r = shift;
	my $d = atime($r->[0]);
	my $s = 'undef';
	
	if ($r->[1] eq 'rcmd') {
		$r->[6] ||= 'Unknown';
		if ($r->[2] eq 'in') {
			$r->[5] ||= "";
			$s = "in: $r->[4] ($r->[6] priv: $r->[3]) rcmd: $r->[5]";
		} else {
			$r->[4] ||= "";
			$s = "$r->[3] $r->[6] reply: $r->[4]";
		}
	} elsif ($r->[1] eq 'talk') {
		$r->[5] ||= "";
		$s = "$r->[3] -> $r->[2] ($r->[4]) $r->[5]";
	} elsif ($r->[1] eq 'ann' || $r->[1] eq 'chat') {
		$r->[4] ||= "";
		$r->[4] =~ s/^\#\d+ //;
		$s = "$r->[3] -> $r->[2] $r->[4]";
	} else {
		$r->[2] ||= "";
		$s = "$r->[2]";
	}
	return "$d $s";
}

1;
