#
# set the home mail bbs  of the user
#
# Copyright (c) 1998 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my $call = $self->call;
my $user;

# remove leading and trailing spaces
$line =~ s/^\s+//;
$line =~ s/\s+$//;

return (1, $self->msg('bbse1')) if !$line;

$user = DXUser::get_current($call);
if ($user) {
	$line = uc $line;
	my %previous = %$user;
	$user->bbs($line);
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save BBS address'));
	}
	return (1, $self->msg('bbs', $line));
} else {
	return (1, $self->msg('namee2', $call));
}

