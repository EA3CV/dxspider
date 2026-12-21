#
# create a user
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

return (1, $self->msg('e5')) if $self->priv < 9 || $self->remotecmd;

foreach $call (@args) {
	$call = uc $call;
	$user = DXUser::get($call);
	unless ($user) {
		unless (DXUtil::is_callsign($call)) {
			push @out, "Invalid callsign: $call";
			next;
		}
		$user = eval { DXUser->new($call) };
		if ($user) {
			$user->sort('U');
			$user->homenode($main::mycall);
		}
		unless ($user && eval { $user->put() }) {
			push @out, $self->msg('e2', "Unable to create $call");
			next;
		}
		push @out, $self->msg('creuser', $call);
		Log('DXCommand', $self->msg('creuser', $call) . " (by " . $self->call . ")");
	} else {
		push @out, $self->msg('hasha', $call, 'Users');
	}
}
return (1, @out);










