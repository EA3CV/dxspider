#
# bearing and distance calculations together with
# locator convertions to lat/long and back
#
# some of this is nicked from 'Amateur Radio Software' by 
# John Morris GM4ANB and tranlated into perl from the original
# basic by me - I have factorised it where I can be bothered
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

package DXBearing;

use DXUtil;
use POSIX qw(:math_h);

use strict;
use vars qw($pi);

$pi = 3.14159265358979;

# convert a qra locator into lat/long in DEGREES
sub qratoll
{
	my $qra = uc shift;
	# Use the same short-locator convention as show/qra.
	$qra .= "MM" if length $qra == 4;
	my ($p1, $p2, $p3, $p4, $p5, $p6) = unpack 'AAAAAA', $qra;
	($p1, $p2, $p3, $p4, $p5, $p6) = (ord($p1)-ord('A'), ord($p2)-ord('A'), ord($p3)-ord('0'), ord($p4)-ord('0'), ord($p5)-ord('A'), ord($p6)-ord('A') );
	
	my $long = ($p1*20) + ($p3*2) + (($p5+0.5)/12) - 180;
    my $lat = ($p2*10) + $p4 + (($p6+0.5)/24) - 90;
	return ($lat, $long);
}

# convert a lat, long in DEGREES to a qra locator 
sub lltoqra
{
	my $lat = shift;
	my $long = shift;

	my $v;
	my ($p1, $p2, $p3, $p4, $p5, $p6);
	
	# +180 and -180 are the same meridian. The north pole belongs
	# to the last representable latitude row. Adding 180 can round a
	# longitude just below +180 up to 360; keep it in the last column.
	$long = -180 if $long == 180;
	$lat += 90;
	$long += 180;
	$v = $long == 360 ? 17 : int($long / 20);
	$long -= ($v * 20);
	$p1 = chr(ord('A') + $v);
	$v = $lat == 180 ? 17 : int($lat / 10);			   
	$lat -= ($v * 10);
	$p2 = chr(ord('A') + $v);
	$p3 = $long == 20 ? 9 : int($long/2);
	$p4 = $lat == 10 ? 9 : int($lat);
	$long -= $p3*2;
	$lat -= $p4;
	$p3 = chr(ord('0')+$p3);
	$p4 = chr(ord('0')+$p4);
	$p5 = $long == 2 ? 23 : int(12 * $long);
	$p6 = $lat == 1 ? 23 : int((24 * $lat) );
	$p5 = chr(ord('A')+$p5);
	$p6 = chr(ord('A')+$p6);

	return "$p1$p2$p3$p4$p5$p6";
}

# radians to degrees
sub rd
{
	my $n = shift;
	return ($n / $pi) * 180;
}

# degrees to radians
sub dr 
{
	my $n = shift;
	return ($n / 180) * $pi;
}

# Great-circle angle and initial bearing components, with arguments in DEGREES.
# atan2 remains accurate for nearby points and for bearings on the equator.
sub _greatcircle
{
	my ($hn, $he, $n, $e) = map { dr($_) } @_;
	my $delta = $e - $he;
	my $x = cos($hn)*sin($n) - sin($hn)*cos($n)*cos($delta);
	my $y = cos($n)*sin($delta);
	my $dot = sin($hn)*sin($n) + cos($hn)*cos($n)*cos($delta);
	my $angle = atan2(sqrt($x*$x + $y*$y), $dot);
	return ($angle, $x, $y);
}

# home lat/long -> lat/long; bearing (DEGREES) and distance (KM)
sub bdist
{
	return (0, 0) if $_[0] == $_[2] &&
		($_[1] == $_[3] || abs($_[0]) == 90 ||
		 (abs($_[1]) == 180 && abs($_[3]) == 180));
	my ($angle, $x, $y) = _greatcircle(@_);
	my $az = atan2($y, $x);
	$az += 2*$pi if $az < 0;
	return (rd($az), 6367*$angle);
}

# just the distance - parameters as above
sub distance
{
	return 0 if $_[0] == $_[2] &&
		($_[1] == $_[3] || abs($_[0]) == 90 ||
		 (abs($_[1]) == 180 && abs($_[3]) == 180));
	my ($angle) = _greatcircle(@_);
	return 6367*$angle;
}

# Validate a console latitude/longitude, including geographic limits.
# Keep the protocol's existing format validator separate.
sub valid_latlong
{
	my $line = shift;
	return 0 unless defined $line;
	my ($latd, $latm, $longd, $longm) = $line =~ /^\s*([0-9]{1,2})\s+([0-9]{1,2})\s*[NnSs]\s+(1?[0-9]{1,2})\s+([0-9]{1,2})\s*[EeWw]\s*$/;
	return 0 unless defined $longm;
	return 0 if $latd > 90 || $longd > 180 || $latm > 59 || $longm > 59;
	return 0 if ($latd == 90 && $latm) || ($longd == 180 && $longm);
	return 1;
}

# turn a lat long string into floating point lat and long
sub stoll
{
	my ($latd, $latm, $latl, $longd, $longm, $longl) = $_[0] =~ /(\d{1,2})\s+(\d{1,2})\s*([NnSs])\s+(1?\d{1,2})\s+(\d{1,2})\s*([EeWw])/;
	
	$longd += ($longm/60);
	$longd = 0-$longd if (uc $longl) eq 'W'; 
	$latd += ($latm/60);
	$latd = 0-$latd if (uc $latl) eq 'S';
	return ($latd, $longd);
}

# turn a lat and long into a string
sub lltos
{
	my ($lat, $long) = @_;
	my $slat = slat($lat);
	my $slong = slong($long);
	return "$slat $slong";
}
1;
