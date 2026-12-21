#
# set the dxdxcq flag
#
# Copyright (c) 2000 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, $line;
my $call;
my @out;

@args = $self->call if (!@args || $self->priv < 9);

foreach $call (@args) {
	$call = uc $call;
	my $user = DXUser::get_current($call);
	if ($user) {
		my %previous = %$user;
		my @saved_messages;
		$user->wantdxcq(1);
		if ($user->wantdxitu) {
			push @saved_messages, $self->msg('dxituu', $call);
			$user->wantdxitu(0);
		}
#		if ($user->wantusstate) {
#			push @out, $self->msg('usstateu', $call);
#			$user->wantusstate(0);
#		}
		unless (eval { $user->put() }) {
			%$user = %previous;
			push @out, $self->msg('e2', "Unable to save user preference for $call");
			next;
		}
		push @out, @saved_messages;
		push @out, $self->msg('dxcqs', $call);
	} else {
		push @out, $self->msg('e3', "Set DX CQ", $call);
	}
}
return (1, @out);
