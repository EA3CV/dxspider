#
# delete a usdb entry
#
# Please note that this may screw up everything to do with
# spotting onwards
#
# Copyright (c) 2002 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, $line;
my $call;
my @out;
my $user;

return (1, $self->msg('e5')) if $self->priv < 9;

return (1, $self->msg('db3', 'FCC USDB')) unless $USDB::present;

foreach $call (@args) {
	unless (defined USDB::del($call)) {
		push @out, $self->msg('db2', uc $call, 'FCC USDB');
		next;
	}
	push @out, $self->msg('susdb4', $call);
	Log('DXCommand', $self->msg('susdb4', $call));
}
return (1, @out);
