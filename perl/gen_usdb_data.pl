#!/usr/bin/env perl
#
# Something to create my subset of the US call book data,
# in my flat file form, either from the main data base or
# else the daily updates. 
#
# You can get the main database from: 
#
#   https://data.fcc.gov/download/pub/uls/complete/l_amat.zip
#
# The daily data bases are available as a set of seven from here:-
#
#  https://data.fcc.gov/download/pub/uls/daily/l_am_sat.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_sun.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_mon.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_tue.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_wed.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_thu.zip 
#  https://data.fcc.gov/download/pub/uls/daily/l_am_fri.zip
# 
# this program expects one or more zip files containing the call book
# data as arguments.
#
# Copyright (c) 2002 Dirk Koopman G1TLH
#
#
#

use strict;

# make sure that modules are searched in the order local then perl
BEGIN {
	# root of directory tree for this system
	use vars qw($root);
	
	$root = "/spider"; 
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};

	mkdir "$root/local_data", 02777 unless -d "$root/local_data";

	unshift @INC, "$root/perl";	# this IS the right way round!
	unshift @INC, "$root/local";
}

use SysVar;

use Archive::Zip qw(:ERROR_CODES);
use Archive::Zip::MemberRead;
use IO::File;
use File::Copy ();
use Compress::Zlib;
use DXUtil;

my $blksize = 1024 * 1024;

STDOUT->autoflush(1);

my $dbrawfn = localdata("usdbraw.gz");

die "usage: gen_usdb_data.pl <zip file> ...\n" unless @ARGV;

# Build the new data in a temporary file. The existing $dbrawfn and its older
# copies are only rotated once the new file is complete.
my $tmpfn = "$dbrawfn.new";
my $gzfh = gzopen($tmpfn, "wb") or die "Cannot open $tmpfn $!";

my $ctycount = 0;				# records written
my $failed = 0;					# input files that could not be used
my $werr = 0;					# failed writes to the new file
my $published = 0;

# never leave the temporary file behind (including after a die)
END { unlink $tmpfn if defined $tmpfn && !$published && -e $tmpfn }

foreach my $argv (@ARGV) {
	my $zip = new Archive::Zip($argv);
	unless ($zip) {
		print STDERR "Cannot open $argv\n";
		++$failed;
		next;
	}
	print "Doing $argv\n";
	handleEN($zip, $argv);
	handleAM($zip, $argv);
	handleHS($zip, $argv);
}

# Compress::Zlib::gzFile::gzclose returns 0 on success (see its documentation)
my $closestatus = $gzfh->gzclose;

my $problem;
$problem = "$failed input file(s) could not be used" if $failed;
$problem ||= "$werr write(s) to $tmpfn failed" if $werr;
$problem ||= "no records were found" unless $ctycount;
$problem ||= "cannot close $tmpfn cleanly (status $closestatus)" if $closestatus != 0;
$problem ||= verify_gz($tmpfn, $ctycount);

if ($problem) {
	unlink $tmpfn;
	print STDERR "gen_usdb_data.pl: $problem; $dbrawfn not changed\n";
	exit(1);
}

# Publish. The previous file is kept (as a second link or copy) until the new one
# is in place, so that any failure leaves it as it was.
my $keep = "$dbrawfn.keep";
if (-e $dbrawfn) {
	unlink $keep;
	unless (link($dbrawfn, $keep) || File::Copy::copy($dbrawfn, $keep)) {
		my $err = "$!";
		unlink $tmpfn, $keep;
		print STDERR "gen_usdb_data.pl: cannot keep $dbrawfn ($err); $dbrawfn not changed\n";
		exit(1);
	}
}
unless (rename $tmpfn, $dbrawfn) {
	my $err = "$!";
	unlink $tmpfn, $keep;
	print STDERR "gen_usdb_data.pl: cannot rename $tmpfn to $dbrawfn ($err); $dbrawfn not changed\n";
	exit(1);
}
$published = 1;

# rotate the older copies; the new file is already in place
my @rotate = ([ "$dbrawfn.oo", "$dbrawfn.ooo" ], [ "$dbrawfn.o", "$dbrawfn.oo" ]);
push @rotate, [ $keep, "$dbrawfn.o" ] if -e $keep;
my @rotfail;
for my $r (@rotate) {
	next unless -e $r->[0];
	rename($r->[0], $r->[1]) or push @rotfail, "$r->[0] -> $r->[1]: $!";
}
if (@rotfail) {
	print STDERR "gen_usdb_data.pl: $dbrawfn replaced, but rotating the older copies failed (the previous file is kept as $keep or $dbrawfn.o): ", join('; ', @rotfail), "\n";
	exit(1);
}

exit(0);

# Re-read the gzip file written: the stream must be complete (the trailer is
# checked by zlib at the end of the data) and hold exactly $expect records.
# Returns undef if it is sound, otherwise the reason.
sub verify_gz
{
	my ($fn, $expect) = @_;
	# gzopen would read a file that is not gzip as plain data, so check the magic first
	my $magic = '';
	if (open my $mfh, '<:raw', $fn) {
		read($mfh, $magic, 2);
		close $mfh;
	}
	return "$fn is not a gzip file" unless $magic eq "\x1f\x8b";
	my $gz = gzopen($fn, "rb") or return "cannot reopen $fn to verify it";
	my ($buf, $tail, $n, $r) = ('', '', 0);
	while (($r = $gz->gzread($buf, 65536)) > 0) {
		$tail .= $buf;
		my $last = rindex($tail, "\n");
		if ($last >= 0) {
			$n += (substr($tail, 0, $last + 1) =~ tr/\n//);
			$tail = substr($tail, $last + 1);
		}
	}
	my $bad = $r < 0;
	$gz->gzclose;
	return "$fn is damaged (read error while verifying it)" if $bad;
	return "$fn ends in an incomplete record" if length $tail;
	return "$fn holds $n records, expected $expect" if $n != $expect;
	return undef;
}

sub handleEN
{
	my ($zip, $argv) = @_;
	my $mname = "EN.dat";
	my $ofn = localdata($mname);
	print "  Handling EN records, unzipping";
	if ($zip->extractMember($mname, $ofn) == AZ_OK) {
		my $fh = new IO::File "$ofn" or die "Cannot open $ofn $!";
		if ($fh) {
			
			print ", storing";
			
			my $count;
			my $buf;
			
			while (my $l = $fh->getline) {
				$l =~ s/[\r\n]+$//;
				my ($rt,$usi,$ulsfn,$ebfno,$call,$type,$lid,$name,$first,$middle,$last,$suffix,
					$phone,$fax,$email,$street,$city,$state,$zip,$pobox,$attl,$sgin,$frn) = split /\|/, $l;

#				print "ERR: $l\n" unless $call && $city && $state;

				if ($call && $city && $state) {
					my $rec = uc join '|', $call,$city,$state if $city && $state;
					$buf .= "$rec\n";
					if (length $buf > $blksize) {
						$gzfh->gzwrite($buf) == length($buf) or ++$werr;
						undef $buf;
					}
					$count++;
				}
			}
			if (length $buf) {
					$gzfh->gzwrite($buf) == length($buf) or ++$werr;
				}
			print ", $count records\n";
				$ctycount += $count || 0;
			$fh->close;
		}
		unlink $ofn;
	} else {
		print STDERR "EN missing in $argv\n";
		++$failed;
		return;
	}
}

sub handleAM
{

}

sub handleHS
{

}
