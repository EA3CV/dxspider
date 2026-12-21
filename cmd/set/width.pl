#
# set the page width for this session and the saved preference
#
# Copyright (c) 2021 - Dirk Koopman G1TLH
#
#
#
my $self = shift;
my $l = shift;
$l = 80 if $l < 80;
my $user = $self->user;
my $had_width = exists $user->{width};
my $old_width = $user->width;
$user->width($l);
unless (eval { $user->put(preserve_lastseen => 1) }) {
    if ($had_width) { $user->width($old_width); }
    else { delete $user->{width}; }
    return (1, $self->msg('e2', 'Unable to save width'));
}
$self->width($l);
return (1, $self->msg('pagewidth', $l));
