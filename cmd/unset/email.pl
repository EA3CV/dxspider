#
# unset the email address  of the user
#
# Copyright (c) 2001 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my $call = $self->call;
my $user;

$user = DXUser::get_current($call);
if ($user) {
	my %previous = %$user;
	$user->wantemail(0);
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save user preference'));
	}
	return (1, $self->msg('emaila', $line));
} else {
	return (1, $self->msg('namee2', $call));
}

