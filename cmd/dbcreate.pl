#!/usr/bin/perl
#
# Database update routine
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#
my ($self, $line) = @_;
my @f = split /\s+/, $line;
my $name = shift @f if @f;
my @out;

return (1, $self->msg('e5')) if $self->priv < 9;
return (1, "usage: dbcreate <database name>") unless defined $name && length $name;
my $existing = DXDb::getdesc($name);
return (1, $self->msg('db6', $name)) if $existing && $existing->name eq lc $name;
# the name becomes a file name (only checked when creating, not for existing ones)
return (1, "Invalid database name: $name") unless $name =~ /\A[A-Za-z0-9_-]+\z/;

my $remote;
my $chain;
my $cmd;
while (@f) {
	my $f = lc shift @f;
	if ($f eq 'remote') {
		$remote = uc shift @f if @f;
		next;
	}
	if ($f eq 'cmd') {
		$cmd = lc shift @f if @f;
		next;
	}
	if ($f eq 'chain') {
		if (@f) {
			$chain = [ @f ];
			last;
		}
	}
}
my $ok = eval { DXDb::new($name, $remote, $chain, $cmd); 1 };
return (1, $@ || "Cannot create database $name") unless $ok;
push @out, $self->msg($remote ? 'db7' : 'db8', $name, $remote);
return (1, @out);
