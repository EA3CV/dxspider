#!/usr/bin/perl
#
# This example takes METARs and TAFs from the standard input and
# prints them out in a readable form, in something approaching English
#
# Note that this is a state machine which can take any old rubbish and looks
# for a start of a forecast in the input. It then searches for a blank line
# before looking for the next.
#
# You can METARs from ftp://weather.noaa.gov/data/observations/metar/ and
# TAFs from ftp://weather.noaa.gov/data/forecasts/taf/ and 
# from ftp://weather.noaa.gov/data/forecasts/shorttaf/
# directories. This program will parse these files directly
#
# You will need to press <return> twice to get any output if you are entering
# stuff manually.
#
# $Id$
#
# Copyright (c) 2003 Dirk Koopman G1TLH
#

use strict;
use Geo::TAF;

my $in;

while (<STDIN>) {
	chomp;
	if (/^\s*$/) {
		decode_report($in) if $in;
		undef $in;
	} else {
		if ($in) {
			$in .= $_;
		} else {
			next unless Geo::TAF::is_weather($_);
			$in = $_;
		}
	}
}

decode_report($in) if $in;

sub decode_report
{
	my $in = shift;
	my $t = new Geo::TAF;
	if ($in =~ /(?:METAR|TAF)/) {
		$t->decode($in);
	} elsif ($in =~ /[QA]\d\d\d\d/) {
		$t->metar($in);
	} else {
		$t->taf($in);
	}
	print_taf($t);
}

sub print_taf
{
	my $t = shift;
	
	print $t->raw, "\n\n";

	my $spc = "";
	foreach my $c ($t->chunks) {
#		print "\n", $c->as_chunk, " ";
		if ((ref $c) =~ /::(?:PROB|TEMPO|BECMG|FROM)$/) {
			print "\n\t";
			$spc = '';
		}
		print $spc, $c->as_string;
		if ((ref $c) =~ /::(?:VALID)$/) {
			print "\n\t";
			$spc = '';
		} else {
			$spc = ' ';
		}
	}
	print "\n\n";
}
