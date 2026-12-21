#
# module to manage the band list
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

package Bands;

use DXUtil;
use DXDebug;
use DXVars;
use File::Temp ();

use strict;
use vars qw(%bands %regions %aliases $bandsfn %valid);

%bands = ();					# the 'raw' band data
%regions = ();					# list of regions for shortcuts eg vhf ssb
%aliases = ();					# list of aliases

# load() copies data/ over the local file, and only after checking it
$bandsfn = "$main::local_data/bands.pl";

%valid = (
		  band => '0,BAND,parraypairs',
		  beacon => '0,BEACON,parraypairs',
		  cw => '0,CW,parraypairs',
		  data => '0,DATA,parraypairs',
		  fax => '0,FAX,parraypairs',
		  fstv => '0,FSTV,parraypairs',
		  packet => '0,PACKET,parraypairs',
		  pactor => '0,PACTOR,parraypairs',
		  repeater => '0,REPEATER,parraypairs',
		  rtty => '0,RTTY,parraypairs',
		  ssb => '0,SSB,parraypairs',
		  sstv => '0,SSTV,parraypairs',
		 );

# load the band data
sub load
{
	my $self = shift;
	my $lfn = "$main::local_data/bands.pl";
	my $dfn = "$main::data/bands.pl";
	my ($err, $b, $r, $a);

	$bandsfn = $lfn;
	if (-e $dfn && (!-e $lfn || (stat($dfn))[9] > (stat($lfn))[9])) {
		# data/ is newer (the same rule as localdata()): the new copy is
		# checked in a temporary file and replaces the local file only if valid
		($err, $b, $r, $a) = _refresh($dfn, $lfn);
	} else {
		($err, $b, $r, $a) = _read_bands($lfn, $lfn);
	}
	if (defined $err && !$self) {
		# at start up there are no tables in use: take whichever copy is valid,
		# leaving the files as they are for the sysop to repair
		for my $fn ($lfn, $dfn) {
			next unless -e $fn;
			my ($aerr, @tables) = _read_bands($fn, $fn);
			next if defined $aerr;
			dbg("Bands: $err; using $fn");
			($err, $b, $r, $a) = (undef, @tables);
			last;
		}
	}
	if (defined $err) {
		return $err if $self;
		die "$err\n";
	}
	%bands = %$b;
	%regions = %$r;
	%aliases = %$a;
	return ();
}

# evaluate a bands file into fresh tables, without exposing incomplete data
# on failure. Returns the error (or undef) and references to the new tables
sub _read_bands
{
	my ($fn, $label) = @_;
	my ($err, %newbands, %newregions, %newaliases);
	{
		local (%bands, %regions, %aliases);
		local ($@, $!);
		my $loaded = do $fn;
		if ($@) {
			$err = "Cannot load $label: $@";
		} elsif (!defined $loaded && $!) {
			$err = "Cannot load $label: $!";
		} else {
			%newbands = %bands;
			%newregions = %regions;
			%newaliases = %aliases;
			# an empty or incomplete file must not replace the tables in use
			$err = "Cannot load $label: no band definitions found" unless %newbands;
		}
	}
	return ($err, \%newbands, \%newregions, \%newaliases);
}

# Check the copy in data/ in a temporary file and only then replace the local
# file, keeping its owner and mode. A failure leaves the local file untouched.
sub _refresh
{
	my ($dfn, $lfn) = @_;
	my $keep = -e $lfn ? ' (previous local file kept)' : '';
	my $bytes;
	if (open(my $in, '<:raw', $dfn)) {
		local $/;
		$bytes = <$in>;
		close $in;
	}
	return "Cannot load $dfn: cannot read it$keep" unless defined $bytes;

	my ($fh, $tmp) = eval { File::Temp::tempfile('.bands-XXXXXX', DIR => $main::local_data, UNLINK => 0) };
	return "Cannot load $dfn: cannot create a temporary file in $main::local_data$keep" unless $fh;
	binmode $fh;
	my $ok = print {$fh} $bytes;
	$ok = close($fh) && $ok;
	my ($err, $b, $r, $a);
	if ($ok) {
		($err, $b, $r, $a) = _read_bands($tmp, $dfn);
	} else {
		$err = "Cannot load $dfn: cannot write the temporary file";
	}
	unlink $tmp;
	return ($err . $keep) if defined $err;

	my $werr = DXUtil::write_file_atomic($lfn, $bytes);
	return "Cannot replace $lfn: $werr$keep" if defined $werr;
	return (undef, $b, $r, $a);
}

# obtain a band object by callsign [$obj = Band::get($call)]
sub get
{
	my $call = shift;
	my $ncall = $aliases{$call};
	$call = $ncall if $ncall;
	return $bands{$call};
}

# obtain all the band objects
sub get_all
{
	return values(%bands);
}

# get all the band keys
sub get_keys
{
	return keys(%bands);
}

# get all the region keys
sub get_region_keys
{
	return keys(%regions);
}

# get all the alias keys
sub get_alias_keys
{
	return keys(%aliases);
}

# get a region 
sub get_region
{
	my $reg = shift;
	return $regions{$reg};
}

# get all the frequency pairs associated with the band and sub-band offered
# the band can be a region, sub-band can be missing
# 
# called Bands::get_freq(band-label, subband-label)
sub get_freq
{
	my ($band, $subband) = @_;
	my @band;
	my $b;
	my @out;
	return () if !$band;
	$subband = 'band' if !$subband;
  
	# first look in the region
	$b = $regions{$band};
	@band = @$b if $b;
	@band = ($band) if @band == 0;
  
	# we now have a list of bands to scan for sub bands
	foreach $b (@band) {
		my $wb = get($b);
		if ($wb) {
			my $sb = $wb->{$subband};
			push @out, @$sb if $sb;
		}
	}
	return @out;
}

#
# return a list of valid elements 
# 

sub fields
{
	return keys(%valid);
}

#
# return a prompt for a field
#

sub field_prompt
{ 
	my ($self, $ele) = @_;
	return $valid{$ele};
}

#no strict;
sub AUTOLOAD
{
	no strict;
	my $name = $AUTOLOAD;
	return if $name =~ /::DESTROY$/;
	$name =~ s/^.*:://o;
  
	# this clever line of code creates a subroutine which takes over from autoload
	# from OO Perl - Conway
	*$AUTOLOAD = sub {@_ > 1 ? $_[0]->{$name} = $_[1] : $_[0]->{$name}};
	goto &$AUTOLOAD;
}

1;
