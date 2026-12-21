#
# join a group (note this applies only to users)
#
# Copyright (c) 2003 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, uc $line;
my $group;
my @out;

my $user = $self->user;
my @group = @{$user->group || []};

foreach $group (@args) {
  push @group, $group unless grep $_ eq $group, @group;
  push @out, $self->msg('join', $group);
}

my %previous = %$user;
$user->group(\@group);
unless (eval { $user->put }) {
  %$user = %previous;
  return (1, $self->msg('e2', 'Unable to save group list'));
}

return (1, @out);
