#
# 
#
# Copyright (c) 2025 - Dirk Koopman G1TLH
#
#
#
my $self = shift;
my $call = $self->call;
my $user = DXUser::get_current($call);
if ($user) {
	my %previous = %$user;
	$user->autoftx(1);
	unless (eval { $user->put }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save user preference'));
	}
	return (1, $self->msg('autoftxe'));
} else {
	return (1, $self->msg('namee2', $call));
}


