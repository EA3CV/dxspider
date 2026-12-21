#
# set back to user
#
# Please note that this is only effective if the user is not on-line
#
# Copyright (c) 1998 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, $line;
my $call;
my @out;
my $user;
my $create;

return (1, $self->msg('e5')) if $self->priv < 5;

foreach $call (@args) {
	$call = uc $call;
	if ($call eq $main::mycall) {
		push @out, $self->msg('e11', $call);
		next;
	}
	my $chan = DXChannel::get($call);
	if ($chan) {
		push @out, $self->msg('nodee1', $call);
	} else {
		$user = DXUser::get($call);
		return (1, $self->msg('usernf', $call)) if !$user;
		# nobody takes privileges from a higher level; the sysop's own call needs full privilege
		if (($user->priv || 0) > $self->priv || ($call eq uc $main::myalias && $self->priv < 9)) {
			push @out, "$call: " . $self->msg('e5');
			next;
		}
		my %previous = %$user;
		$user->sort('U');
		$user->priv(0);
		if (eval { $user->put() }) {
			push @out, $self->msg('nodeu', $call);
		} else {
			%$user = %previous;
			push @out, $self->msg('e2', "Unable to save $call");
		}
	}
}
return (1, @out);
