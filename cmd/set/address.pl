#
# set the address field
#
# Copyright (c) 1998 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my $call;
my @out;
my $user;

$user = $self->user;
$line =~ s/[{}]//g;   # no braces allowed
my $had_addr = exists $user->{addr};
my $old_addr = $user->addr;
$user->addr($line);
unless (eval { $user->put(preserve_lastseen => 1) }) {
    if ($had_addr) { $user->addr($old_addr); }
    else { delete $user->{addr}; }
    return (1, $self->msg('e2', 'Unable to save address'));
}
push @out, $self->msg('addr', $line);

return (1, @out);
