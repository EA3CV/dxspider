#
# unset the prompt of the user
#
# Copyright (c) 2001 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my $call = $self->call;
my $user;

$user = DXUser::get_current($call);
if ($user) {
	my %previous = %$user;
	delete $user->{prompt};
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save user preference'));
	}
	delete $self->{prompt};
	return (1, $self->msg('pru', $line));
} else {
	return (1, $self->msg('namee2', $call));
}

