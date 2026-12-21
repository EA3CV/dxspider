#!/usr/bin/perl
# 
# The WCY analog of the WWV geomagnetic information and calculation module
#
# Copyright (c) 2000 - Dirk Koopman G1TLH
#
#
#

package WCY;

use DXVars;
use DXUtil;
use DXLog;
use Julian;
use IO::File;
use DXDebug;
use Data::Dumper;
use Time::HiRes qw(gettimeofday tv_interval);

use strict;

use vars qw($date $sfi $k $expk $a $r $sa $gmf $au @denied $fp $node $from 
            $dirprefix $param
            $duplth $dupage $filterdef);

$fp = 0;						# the DXLog fcb
$date = 0;						# the unix time of the WWV (notional)
$sfi = 0;						# the current SFI value
$k = 0;							# the current K value
$a = 0;							# the current A value
$r = 0;							# the current R value
$sa = "";						# solar activity
$gmf = "";						# Geomag activity
$au = 'no';						# aurora warning
$node = "";						# originating node
$from = "";						# who this came from
our @allowed = (qw{EA3CV EA4URE DK0WCY});					# if present only these callsigns are regarded as valid WWV updators
@denied = ();					# if present ignore any wwv from these callsigns
$duplth = 20;					# the length of text to use in the deduping
$dupage = 12*3600;				# the length of time to hold spot dups

$dirprefix = "$main::local_data/wcy";
$param = "$dirprefix/param";

our $maxcache = 20;
our @cache;


$filterdef = bless ([
			  # tag, sort, field, priv, special parser 
			  ['by', 'c', 11],
			  ['origin', 'c', 12],
			  ['channel', 'c', 13],
			  ['by_dxcc', 'nc', 14],
			  ['by_itu', 'ni', 15],
			  ['by_zone', 'nz', 16],
			  ['origin_dxcc', 'nc', 17],
			  ['origin_itu', 'ni', 18],
			  ['origin_zone', 'nz', 19],
			 ], 'Filter::Cmd');

sub init
{
	$fp = DXLog::new('wcy', 'dat', 'm');
	if (-e "$param") {
		do "$param";
		DXLog::LogDbg('err', "WCY: error in $param, using default values: $@") if $@;
	}
	# read in existing data
	my $t0 = [gettimeofday];
	@cache = readfile($main::systime);
	shift @cache while @cache > $maxcache;
	dbg(sprintf "WCY read in last %d records into cache %dmS", scalar @cache, _diffms($t0));
}


# write the current data away
sub store
{
	my $dd = new Data::Dumper([ $date, $sfi, $a, $k, $expk, $r, $sa, $gmf, $au, $from, $node ], [qw(date sfi a k expk r sa gmf au from node)]);
	$dd->Indent(1);
	$dd->Terse(0);
	$dd->Quotekeys(0);
	# replaced only when complete; a failure keeps the previous file
	my $header = "# WCY data parameter file last mod:" . scalar(gmtime) . "\n";
	my $err = DXUtil::write_file_atomic($param, $header . $dd->Dumpxs);
	LogDbg('err', "WCY::store: $err; $param not changed") if defined $err;

	# log it
	my $s =  "$date^$sfi^$a^$k^$expk^$r^$sa^$gmf^$au^$from^$node";
	$fp->writeunix($date, $s);
	push @cache, [ split /\^/, $s ];
	shift @cache while @cache > $maxcache; 
}

# update WCY info in one go (usually from a PC23)
sub update
{
	my ($mydate, $mytime, $mysfi, $mya, $myk, $myexpk, $myr, $mysa, $mygmf, $myau, $myfrom, $mynode) = @_;
	$myfrom =~ s/-\d+$//;
	if ((@allowed && grep {$_ eq $myfrom} @allowed) || 
		(@denied && !grep {$_ eq $myfrom} @denied) ||
		(@allowed == 0 && @denied == 0)) {
		
		#	my $trydate = cltounix($mydate, sprintf("%02d18Z", $mytime));
		if ($mydate >= $date) {
			if ($myr) {
				$r = 0 + $myr;
			} else {
				$r = 0 unless abs ($mysfi - $sfi) > 3;
			}
			$sfi = $mysfi;
			$a = $mya;
			$k = $myk;
			$expk = $myexpk;
			$r = $myr;
			$sa = $mysa;
			$gmf = $mygmf;
			$au = $myau;
			$date = $mydate;
			$from = $myfrom;
			$node = $mynode;
			
			store();
		}
	}
}

# add or substract an allowed callsign
sub allowed
{
	my $flag = shift;
	if ($flag eq '+') {
		push @allowed, map {uc $_} @_;
	} else {
		my $c;
		foreach $c (@_) {
			@allowed = grep {$_ ne uc $c} @allowed;
		} 
	}
	store();
}

# add or substract a denied callsign
sub denied
{
	my $flag = shift;
	if ($flag eq '+') {
		push @denied, map {uc $_} @_;
	} else {
		my $c;
		foreach $c (@_) {
			@denied = grep {$_ ne uc $c} @denied;
		} 
	}
	store();
}

#
# print some items from the log backwards in time
#
# This command outputs a list of n lines starting from line $from to $to
#
sub search
{
	my $from = shift;
	my $to = shift;
	my $t = shift;
	my $date = $fp->unixtoj($t);
	my $pattern = shift;
	my $search;
	my @out;
	my $eval;
	my $count;
	my $i;

	if ($t == $main::systime && ($to && $to <= @cache)) {
		dbg("using wcy cache") if isdbg('wcy');
		@out = reverse @cache;
		pop @out while @out > $to;
		splice @out, 0, $from - 1 if $from > 1;
	} else {
		dbg("using wwv file(s))") if isdbg('wwv');
		$search = 1;
		$eval = qq(
			   my \$c;
			   my \$ref;
			   for (\$c = \$#in; \$c >= 0; \$c--) {
					\$ref = \$in[\$c];
					if ($search) {
						\$count++;
						next if \$count < \$from;
						push \@out, \$ref;
						last if \$count >= \$to; # stop after n
					}
				}
			  );
		
		$fp->close;					# close any open files
		my $fh = $fp->open($date); 
		for ($i = $count = 0; $count < $to; $i++ ) {
			my @in = ();
			if ($fh) {
				while (<$fh>) {
					chomp;
					push @in, [ split '\^' ] if length > 2;
				}
				eval $eval;			# do the search on this file
				return ("Geomag search error", $@) if $@;
				last if $count >= $to; # stop after n
			}
			$fh = $fp->openprev();	# get the next file
			last if !$fh;
		}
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
	my $d = cldate($r->[0]);
	my $t = (gmtime($r->[0]))[2];

	return sprintf("$d   %02d %5d %3d %3d   %3d %3d %-5s %-5s %6s   <%s>", 
				    $t, @$r[1..9]);
}

#
# read in this month's data
#
sub readfile
{
	my $date = $fp->unixtoj(shift);
	my $fh = $fp->open($date); 
	my @spots = ();
	my @in;
	
	if ($fh) {
		while (<$fh>) {
			chomp;
			push @in, [ split '\^' ] if length > 2;
		}
	}
	return @in;
}

# enter the spot for dup checking and return true if it is already a dup
# Use the full bulletin-hour and the originating callsign as the duplicate identity.
# The source is normalized in the same way as update() (base callsign).
# Callers must check allowed_source() before inserting a duplicate key.
sub allowed_source
{
    my ($source) = @_;
    return 0 unless defined $source && length $source;
    $source = uc $source;
    $source =~ s/-\d+$//;
    return 0 if @denied && grep { $_ eq $source } @denied;
    return scalar(grep { $_ eq $source } @allowed) ? 1 : 0 if @allowed;
    return 1;
}

sub dup
{
    my ($d, $source) = @_;
    return 2 unless defined $d && defined $source && length $source;
    return 2 if $d < $main::systime - $dupage;
    $source = uc $source;
    $source =~ s/-\d+$//;
    my $dupkey = "C${d}:$source";
    return DXDupe::check_add($dupkey, $main::systime+$dupage);
}

sub listdups
{
	return DXDupe::listdups('C', $dupage, @_);
}
1;
__END__;

