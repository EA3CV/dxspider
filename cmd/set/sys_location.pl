#
# set the system latitude and longtitude field
#
# Copyright (c) 1998 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 9;

my $call = $main::mycall;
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
	my %previous = %$user;
	$user->lat($lat);
	$user->long($long);
	if (!$user->qra) {
		my $qra = DXBearing::lltoqra($lat, $long);
		$user->qra($qra);
	}

	# announce only what has actually been saved
	unless (eval { $user->put() }) {
		%$user = %previous;
		return (1, $self->msg('e2', 'Unable to save location'));
	}
	DXChannel::broadcast_all_nodes(DXProt::pc41($call, 3, $line), $main::me);
	return (1, $self->msg('sloc', $lat, $long));
} else {
	return (1, $self->msg('namee2', $call));
}
