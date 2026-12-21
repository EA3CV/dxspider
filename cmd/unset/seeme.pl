#
# unset the RBN seeme flag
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
$user->rbnseeme(0);
unless (eval { $user->put }) {
	%$user = %previous;
	return (1, $self->msg('e2', 'Unable to save user preference'));
}
$self->rbnseeme(0);
RBN::del_seeme($self->call);

push @out, $self->msg('ok');
return (1, @out);
