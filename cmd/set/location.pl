#
# set the latitude and longtitude field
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

return (1, $self->msg('loce1')) if !$line;
return (1, $self->msg('loce3', uc $line)) if is_qra($line);
return (1, $self->msg('loce2', $line)) unless DXBearing::valid_latlong($line);

$user = DXUser::get_current($call);
if ($user) {
	$line = uc $line;
	my ($lat, $long) = DXBearing::stoll($line);
	my $oldlat = $user->lat;
	my $oldlong = $user->long;
	my %previous = %$user;
	my $newpos = !defined($oldlat) || !length($oldlat) || !defined($oldlong) || !length($oldlong)
		|| $oldlat != $lat || $oldlong != $long;
	if ($newpos) {
		$user->lat($lat);
		$user->long($long);
	}
	my $qra = DXBearing::lltoqra($lat, $long);
	my $oldqra = $user->qra || "";
	my $newqra = $oldqra ne $qra;
	$user->qra($qra) if $newqra;

	# announce only what has actually been saved
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save location'));
	}
	if ($newpos) {
		my $l = DXBearing::lltos($lat, $long);
		my $s = DXProt::pc41($call, 3, $l);
		DXProt::eph_dup($s);
		DXChannel::broadcast_all_nodes($s, $main::me);
	}
	if ($newqra) {
		my $s = DXProt::pc41($call, 5, $qra);
		DXProt::eph_dup($s);
		DXChannel::broadcast_all_nodes($s, $main::me);
	}
	return (1, $self->msg('loc', $line));
} else {
	return (1, $self->msg('namee2', $call));
}
