#
# set the don't want to send PC19 route flag
#
# Copyright (c) 2002 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, uc $line;
my $call;
my @out;

return (1, $self->msg('e5')) if $self->priv < 9;

foreach $call (@args) {
	return (1, $self->msg('e12')) unless is_callsign($call);

	my $user = DXUser::get_current($call);
	if ($user) {
		my %previous = %$user;
		$user->wantroutepc19(0);
		if (eval { $user->put }) {
			push @out, $self->msg('wpc19u', $call);
		} else {
			%$user = %previous;
			push @out, $self->msg('e2', "Unable to save $call");
		}
	} else {
		push @out, $self->msg('e3', "unset/wantroutepc19", $call);
	}
}
return (1, @out);
