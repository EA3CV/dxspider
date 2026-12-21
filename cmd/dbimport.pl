#!/usr/bin/perl
#
# Database update routine
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#
my ($self, $line) = @_;
my ($name, $fn) = split /\s+/, $line;
my @out;

return (1, $self->msg('e5')) if $self->priv < 9;

my $db = DXDb::getdesc($name);
# importing needs the full name: a prefix could pick another database
return (1, $self->msg('db3', $name)) unless $db && $db->name eq lc $name;
return (1, $self->msg('db1', $db->remote )) if $db->remote;
return (1, $self->msg('e3', 'dbimport', $fn)) unless -e $fn;

my $state = 0;
my $key;
my $value;
my $count = 0;
my $error;

open my $imp, '<', $fn or return (1, "Cannot open $fn: $!");
while (1) {
	local $! = 0;
	local $_ = <$imp>;
	unless (defined $_) {
		$error = "Cannot read $fn: $!" if $!;
		last;
	}
	s/[\r\n]+$//g;
	if ($state == 0) {
		if (/^\&\&/) {
			$state = 0;
			next;
		}
		$key = uc $_;
		$value = undef;
		++$state if $key;
	} elsif ($state == 1) {
		if (/^\&\&/) {
			if ($key =~ /^#/) {
			} elsif ($key && $value) {
				my $ok = eval { $db->putkey($key, $value) };
				unless ($ok) {
					$error = "Cannot store record $key";
					last;
				}
				$count++;
			}
			$state = 0;
			next;
		} elsif (/^\%\%/) {
			$state = 0;
			next;
		}
		$value .= $_ . "\n";
	}
}
$error ||= "Incomplete final record $key" if $state == 1;
unless (close $imp) {
	$error ||= "Cannot close $fn: $!";
}

# sync once, also after a partial failure, so that the records reported as
# imported are in the database file
if ($count) {
	local $! = 0;
	unless (eval { $db->sync }) {
		my $why = $@ || "$!" || 'unknown error';
		chomp $why;
		my $prefix = $error ? "$error; " : '';
		return (1, "${prefix}Cannot sync database " . $db->name . ": $why; $count records imported but not confirmed on disk.");
	}
}
return (1, "$error; $count records imported before failure.") if $error;

push @out, $self->msg('db10', $count, $fn, $db->name);
return (1, @out);
