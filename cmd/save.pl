# 
# save the output of ANY command to a file
#
# From an idea by Rene OZ1LQH
#
# Copyright (c) 2002 Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 9 || $self->remotecmd || $self->inscript;

my ($date_req, $time_req);
my $app_req = '>';
# the options are words of their own: a "-d" inside a name is not an option
if ($line =~ s/(^|\s)-d(?=\s|$)\s*/$1/) {	# add a date to the end of the filename
	$date_req = 1;
}
if ($line =~ s/(^|\s)-t(?=\s|$)\s*/$1/) {	# add a time to the end of the filename
	$time_req = 1;
}
if ($line =~ s/(^|\s)-a(?=\s|$)\s*/$1/) {	# append to the file
	$app_req = '>>';
}

#$DB::single = 1;

my ($fn, $rest) = split /\s+/, $line, 2;
$fn = "$main::root/packclus/$fn" unless $fn =~ m|^/|;
$fn =~ s/\.\.//g;
$fn =~ s|/+|/|g;
$fn .= '_' . cldate if $date_req;
$fn .= '_' . ztime if $time_req;
$fn =~ s/\s+//g;

my @cmd;
if (defined $rest && $rest =~ /^\s*\"/) {
	@cmd = split /\s*\"[\s,]?\"?/, $rest;
} else {
	push @cmd, $rest;
}
# without a command there is nothing to save: leave the file alone
@cmd = grep { defined $_ && /\S/ } @cmd;
return (1, $self->msg('e30', $fn)) unless @cmd;
open my $of, $app_req, $fn or return (1, $self->msg('e30', $fn));
my $written = 1;
for (@cmd) {
	++$self->{_nospawn};
	print {$of} map {"$_\n"} $self->run_cmd($_) or $written = 0;
	$self->{_nospawn} = 0 if exists $self->{_nospawn} && --$self->{_nospawn} <= 0;
}
close $of or $written = 0;
return (1, $self->msg('e30', $fn)) unless $written;
return (1, $self->msg('ok'));


