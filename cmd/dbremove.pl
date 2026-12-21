#!/usr/bin/perl
#
# Database update routine
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#
my ($self, $line) = @_;
my ($name) = split /\s+/, $line;
my @out;

return (1, $self->msg('e5')) if $self->priv < 9;
return(1, "usage: dbremove <database name>" ) unless $name;

my $db = DXDb::getdesc($name);
# removing needs the full name: a prefix could pick another database
if ($db && $db->name eq lc $name) {
	my $ok = eval { $db->delete; 1 };
	return (1, $@ || "Cannot remove database $name") unless $ok;
	push @out, $self->msg('db9', $name);
} else {
	return (1, $self->msg('db3', $name));
}

return (1, @out);
