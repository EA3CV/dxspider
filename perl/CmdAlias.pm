#
# This package impliments some of the ak1a aliases that can't
# be done with interpolation from the file names.
#
# Basically it takes the input and bashes down the list of aliases
# for that starting letter until it either matches (in which a substitution
# is done) or fails
#
# To roll your own Aliases, copy the /spider/cmd/Aliases file to 
# /spider/local_cmd and alter it to your taste.
#
# To make it active type 'load/aliases'
#
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
#

package CmdAlias;

use DXVars;
use DXDebug;

use strict;

use vars qw(%alias %newalias $fn $localfn);

%alias = ();
%newalias = ();

$fn = "$main::cmd/Aliases";
$localfn = "$main::localcmd/Aliases";

# Read each source into a fresh table. Leave the live aliases untouched
# until both sources have been evaluated successfully.
sub _load_alias_file
{
	my $file = shift;
	local %alias;
	local ($@, $!);
	my $loaded = do $file;
	return (undef, "Cannot load $file: $@") if $@;
	return (undef, "Cannot load $file: $!") if !defined $loaded && $!;
	return ({%alias}, undef);
}

sub load
{
	my $ref = shift;
	my ($standard, $err) = _load_alias_file($fn);
	my $local;
	if (!$err && (-e $localfn || -l $localfn)) {
		($local, $err) = _load_alias_file($localfn);
	}
	if ($err) {
		return ($err) if ref $ref;
		die "$err\n";
	}

	if ($local) {
		foreach my $let (keys %$local) {
			$standard->{$let} = [@{$local->{$let}},
				@{$standard->{$let} || []}];
		}
	}
	%alias = %$standard;
	%newalias = ();
	return ();
}

sub init
{
	load();
}

#
# called as CmdAlias::get_cmd("string");
#
sub get_cmd
{
	my $s = shift;
	my ($let) = unpack "A1", $s;
	my ($i, $n, $ref);
	
	$let = lc $let;
	
	$ref = $alias{$let};
	return undef if !$ref;
	
	$n = @{$ref};
	for ($i = 0; $i < $n; $i += 3) {
		if ($s =~ /$ref->[$i]/i) {
			my $ri = qq{\$ro = "$ref->[$i+1]"};
			my $ro;
			eval $ri;
			dbg qq{CmdAlias: s='$s' let='$let' matched} if isdbg 'cmdalias';
			return $ro;
		}
	}
	return undef;
}

#
# called as CmdAlias::get_hlp("string");
#
sub get_hlp
{
	my $s = shift;
	my ($let) = unpack "A1", $s;
	my ($i, $n, $ref);
	
	$let = lc $let;
	
	$ref = $alias{$let};
	return undef if !$ref;
	
	$n = @{$ref};
	for ($i = 0; $i < $n; $i += 3) {
		if ($s =~ /$ref->[$i]/i) {
			my $ri = qq{\$ro = "$ref->[$i+2]"};
			my $ro;
			eval $ri;
			return $ro;
		}
	}
	return undef;
}

1;


