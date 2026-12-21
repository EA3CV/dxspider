#!/usr/bin/env perl
#
# convert an AK1A DX.DAT file to comma delimited form
#
# PLEASE BE WARNED:
#
# This routine is really designed for archive data. It will create and add to 
# standard DXSpider spot files. If those spot files already exist (because you
# were running DXSpider at the same time as collecting this 'old' data) then
# this will simply append the data onto the end of the appropriate spot file
# for that day. This may then give strange 'out of order' results when viewed
# with the show/dx command
#
#
#
# Copyright (c) 1998-2003 Dirk Koopman G1TLH
#

# search local then perl directories
BEGIN {
	# root of directory tree for this system
	$root = "/spider"; 
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};
	
	unshift @INC, "$root/perl";	# this IS the right way round!
	unshift @INC, "$root/local";
}

use DXUtil;
use Spot;
use Prefix;
use Time::Local qw(timegm);

# Archive dates are independent of the live cluster date acceptance window.
sub archive_time {
    my ($date, $time) = @_;
    return undef unless $date =~ /^\s*(\d{1,2})-([A-Za-z]{3})-((?:19|20)\d{2})$/;
    my ($day, $name, $year) = ($1, lc($2), $3);
    my %months;
    @months{qw(jan feb mar apr may jun jul aug sep oct nov dec)} = (0..11);
    return undef unless exists $months{$name};
    return undef unless $time =~ /^([01]\d|2[0-3])([0-5]\d)Z$/;
    my ($hour, $minute) = ($1, $2);
    my $value = eval { timegm(0, $minute, $hour, $day, $months{$name}, $year) };
    return undef if $@;
    return $value;
}

$ifn = "$root/data/DX.DAT";
$ifn = shift if @ARGV;
print "Using: $ifn as input... \n";

sysopen(IN, $ifn, 0) or die "can't open $ifn ($!)";

Prefix::init();
Spot::init();

binmode IN or die "binmode failed: $!\n";
my $failed = 0;
while (1) {
  $buf = '';
  while (length($buf) < 86) {
    my $n = sysread(IN, $buf, 86 - length($buf), length($buf));
    die "read failed: $!\n" unless defined $n;
    last unless $n;
  }
  last unless length $buf;
  die "incomplete record: " . length($buf) . " of 86 bytes\n" unless length($buf) == 86;
  ($freq,$call,$date,$time,$comment,$spotter) = unpack 'A10A13A12A6A31A14', $buf;
#  printf "%-13s %10.1f %s %s by %s %s\n", $call, $freq, $date, $time, $spotter, $comment;
  
  $dt = archive_time($date, $time);
  $comment =~ s/^\s+//o;
  if (defined $dt) {
	  my @spot = Spot::prepare($freq, $call, $dt, $comment, $spotter);
	  Spot::add_local(@spot);
  } else {
    $failed = 1;
    print "ERROR: $call $freq $date $time by $spotter $comment\n";
  }
}

close(IN) or die "close input failed: $!\n";
exit($failed);
