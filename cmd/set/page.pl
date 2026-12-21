#
# set the page length for this invocation of the client
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#
my $self = shift;
my $l = shift;
# only a number of lines is valid: 0 turns paging off, negative and non-numeric values are rejected
return (1, $self->msg('e21', defined $l ? $l : '')) unless defined $l && $l =~ /^\s*(\d+)\s*$/;
$l = 0 + $1;
$l = 10 if $l < 10 && $l > 0;
$self->pagelth($l);
$self->user->pagelth($l);
return (1, $self->msg('pagelth', $l));
