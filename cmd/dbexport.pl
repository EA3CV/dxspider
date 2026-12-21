#!/usr/bin/perl
#
# Database export routine
#
# Copyright (c) 2010 Dirk Koopman G1TLH
#
my ($self, $line) = @_;
my ($name, $fn) = split /\s+/, $line;
return (1, $self->msg('e5')) if $self->priv < 9;
return (1, "dbexport: <database name> <pathname to export to>") unless $name && $fn;

my @out;

my $db = DXDb::getdesc($name);
return (1, $self->msg('db3', $name)) unless $db;
return (1, $self->msg('db1', $db->remote )) if $db->remote;
my $handle = eval { $db->open };
return (1, "Cannot open database $name") unless $handle;
my $count = 0;
my $error = DXUtil::write_file_atomic($fn, sub {
	my $of = shift;
	my ($k, $v);
	my $flg = DB_File::R_FIRST();
	while (1) {
		my $status = $handle->seq($k, $v, $flg);
		last if defined($status) && $status == 1;
		die "Cannot read database $name: $!" unless defined($status) && $status == 0;
		# The legacy text format requires a separate terminator line.
		die "Cannot export record $k: value has no final newline"
			unless defined($v) && $v =~ /\n\z/;
		$of->print("$k\n$v\&\&\n") or die "Cannot write export $fn: $!";
		++$count;
		$flg = DB_File::R_NEXT();
	}
});
return (1, $error) if defined $error;
return (1, $self->msg("db13", $count, $name, $fn));



