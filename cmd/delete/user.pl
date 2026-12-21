#
# delete a user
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

return (1, $self->msg('e5')) if $self->priv < 9;

foreach $call (@args) {
	$call = uc $call;
	if ($call eq uc($main::mycall // '') || $call eq uc($main::myalias // '')) {
		push @out, $self->msg('e11', $call);
		next;
	}
	my $chan = DXChannel::get($call);
	if ($chan) {
		push @out, $self->msg('nodee1', $call);
	} else {
		$user = DXUser::get($call);
		if ($user) {
			my $deleted = eval { $user->del };
			if ($deleted) {
				push @out, $self->msg('deluser', $call);
				Log('DXCommand', $self->msg('deluser', $call) . " (by " . $self->call . ")");
			} else {
				Log('DXCommand', "Delete/User: deletion failed for $call (by " . $self->call . ")" . ($@ ? ": $@" : ''));
				push @out, $self->msg('e2', "Delete/User: deletion failed for $call");
			}
		} else {
			push @out, $self->msg('e3', "Delete/User", $call);
		}
	}
}
return (1, @out);
