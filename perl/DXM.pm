#
# DX cluster message strings for output
#
# Each message string will substitute $_[x] positionally. What this means is
# that if you don't like the order in which fields in each message is output then 
# you can change it. Also you can include various globally accessible variables
# in the string if you want. 
#
# Largely because I don't particularly want to have to change all these messages
# in every upgrade I shall attempt to add new field to the END of the list :-)
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

package DXM;

use strict;
 
use DXVars;
use DXDebug;
use Storable ();

my $localfn = "$main::root/local/Messages";
my $fn = "$main::root/perl/Messages";

use vars qw(%msgs);

sub msg
{
	my $lang = shift;
	my $m = shift;
	my $ref = $msgs{$lang};
	my $s;
	$s = $ref->{$m} if $ref;
	if (!$s && $lang ne 'en') {
		$ref = $msgs{'en'};
		$s = $ref->{$m};
	}
	return "unknown message '$m' in lang '$lang'" if !defined $s;
	my $ans = eval qq{ "$s" };
	warn $@ if $@;
	return $ans;
}

sub load
{
	my $ref = shift;
	my $path = -e $localfn ? $localfn : $fn;
	my $candidate;
	my $ok = eval {
		local %msgs = %{Storable::dclone(\%msgs)};
		die "Cannot read $path: not a regular file\n" unless -f $path;
		local $! = 0;
		my $r = do $path;
		die $@ if $@;
		die "Cannot read $path: $!\n" if !defined $r && $!;
		$candidate = {%msgs};
		1;
	};
	unless ($ok) {
		my $err = $@;
		return ($err) if ref $ref;
		confess $err;
		return ($err);
	}
	%msgs = %$candidate;
	return ();
}

sub init
{
	load();
}

1;
