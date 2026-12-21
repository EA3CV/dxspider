#
# set the qra locator field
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

return (1, $self->msg('qrae1')) if !$line;
return (1, $self->msg('qrae2', $line)) unless is_qra($line);

$user = DXUser::get_current($call);
if ($user) {
	my $qra = uc $line;
	my $oldqra = $user->qra || "";
	my ($lat, $long) = DXBearing::qratoll($qra);
	my $oldlat = $user->lat || 0;
	my $oldlong = $user->long || 0;
	my $new_qra = $oldqra ne $qra;
	my $new_position = $oldlat != $lat || $oldlong != $long;

	# save first: other nodes are only told about what has been stored
	my %previous = %$user;
	$user->qra($qra) if $new_qra;
	if ($new_position) {
		$user->lat($lat);
		$user->long($long);
	}
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save QRA locator'));
	}

	if ($new_qra) {
		my $s = DXProt::pc41($call, 5, $qra);
		DXProt::eph_dup($s);
		DXChannel::broadcast_all_nodes($s, $main::me);
	}
	if ($new_position) {
		my $l = DXBearing::lltos($lat, $long);
		my $s = DXProt::pc41($call, 3, $l);
		DXProt::eph_dup($s);
		DXChannel::broadcast_all_nodes($s, $main::me) ;
	}
	return (1, $self->msg('qra', $line));
} else {
	return (1, $self->msg('namee2', $call));
}

