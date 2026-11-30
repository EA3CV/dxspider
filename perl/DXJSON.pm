#
# A light shim over JSON for DXSpider general purpose serialising
#
# Copyright (c) 2020 Dirk Koopman, G1TLH
#

package DXJSON;

use strict;
use warnings;

use JSON;
use Data::Structure::Util qw(unbless);
use Scalar::Util qw(blessed);
use DXDebug;
use DXUtil;

our @ISA = qw(JSON);

sub new
{
	return shift->SUPER::new()->canonical(1);
}

sub encode
{
	my $json = shift;
	my $ref = shift;
	my $private = shift; # optional: do not log values or exception text
	my $name = blessed $ref;
	unbless($ref) if $name;
	my $s;
	
	eval {$s = $json->SUPER::encode($ref) };
	if ($s && !$@) {
		bless $ref, $name if $name;
		return $s;
	}
	elsif ($private) {
		bless $ref, $name if $name;
		dbg "DXJSON::encode failed (private data omitted)";
		return undef;
	}
	else {
		$s = dd($ref);
		dbg "DXJSON::encode '$s' - $@";
	}
}

sub decode
{
	my $json = shift;
	my $s = shift;
	my $name = shift;
	my $private = shift;
	
	my $ref;
	eval { $ref = $json->SUPER::decode($s) };
	if ($ref && !$@) {
		return bless $ref, $name if $name;
		return $ref;
	}
	elsif ($private) {
		dbg "DXJSON::decode failed (private data omitted)";
	}
	else {
		dbg "DXJSON::decode '$s' - $@";
	}
	return undef;
}

1;
