#!/usr/bin/env perl
#
# export a standard ak1a opernam.dat file into CSV format.
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#
#

sub export
{
	my $rec = shift;
	my @f = unpack "SA13A23SA12A6SSSSA1CSSSA1A80A1A13A1", $rec;
	my $f;

	# clean each field
	for $f (@f) {
		my @a = split m{\0}, $f;
		$f = $a[0] if @a > 1;
	}

	print join('|', @f), "\n" or die "write failed: $!\n";
}

die "Need an filename" unless @ARGV;
open IN, $ARGV[0] or die "can't open $ARGV[0] ($!)";

binmode IN or die "binmode failed: $!\n";
while (1) {
	$buf = '';
	while (length($buf) < 196) {
		my $n = sysread(IN, $buf, 196 - length($buf), length($buf));
		die "read failed: $!\n" unless defined $n;
		last unless $n;
	}
	last unless length $buf;
	die "incomplete record: " . length($buf) . " of 196 bytes\n" unless length($buf) == 196;
	export($buf);
}
close IN or die "close input failed: $!\n";
close STDOUT or die "close output failed: $!\n";
exit(0);
