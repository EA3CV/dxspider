#
# set the RBN seeme flag
#
# Copyright (c) 2000 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my @out;

return (0, $self->msg('e5')) unless $self->isa('DXCommandmode');
my $user = $self->user;
my %previous = %$user;
$user->rbnseeme(1);
unless (eval { $user->put }) {
	%$user = %previous;
	return (1, $self->msg('e2', 'Unable to save user preference'));
}
$self->rbnseeme(1);
RBN::add_seeme($self->call);


push @out, $self->msg('ok');
return (1, @out);
