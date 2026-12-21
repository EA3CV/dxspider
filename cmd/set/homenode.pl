#
# set the user's home node
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my $call = $self->call;
my $user;

# remove leading and trailing spaces
$line =~ s/^\s+//;
$line =~ s/\s+$//;
$line =~ s/[{}]//g;   # no braces allowed

return (1, $self->msg('hnodee1')) if !$line;

$user = DXUser::get_current($call);
if ($user) {
	$line = uc unpad($line);
	# the home node is sent to other nodes: it must be a callsign (or this node)
	return (1, $self->msg('e22', $line)) unless $line eq uc $main::mycall || is_callsign($line);
	my $old = $user->homenode;
	if (!defined($old) || $old ne $line) {
		my %previous = %$user;
		$user->homenode($line);
		unless (eval { $user->put() }) {
			%$user = %previous;
			return (1, $self->msg('e2', 'Unable to save home node'));
		}
		my $s = DXProt::pc41($call, 4, $line);
		DXProt::eph_dup($s);
		DXChannel::broadcast_all_nodes($s, $main::me);
	}
	return (1, $self->msg('hnode', $line));
} else {
	return (1, $self->msg('namee2', $call));
}

