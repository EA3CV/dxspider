#
# show filter commands
#
# Copyright (c) 2000 Dirk Koopman G1TLH
#
#
#
my ($self, $line) = @_;
my @f = split /\s+/, $line;
my @out;
my $call = $self->call;

if (@f) {
	if (is_callsign(uc $f[0])) {
		return (1, $self->msg('e5')) unless $self->priv >= 1;
		$call = uc shift @f;
    } elsif ($f[0] eq 'node_default' || $f[0] eq 'user_default') {
		return (1, $self->msg('e5')) unless $self->priv >= 1;
		$call = shift @f;
	}
}

my @in;
if (@f) {
	push @in, @f;
} else {
	push @in, qw(route ann spots wcy wwv rbn);
}

# Resolve the default in the same way as Filter::load_dxchan.
# An explicit default name is a request to show that default only.
my $default;
unless ($call eq 'node_default' || $call eq 'user_default') {
	my $station = $call eq $self->call ? $self :
		DXChannel::get($call) || DXUser::get_current($call);
	# Preserve the historical user default for an unknown station.
	$default = $station && !$station->is_user ? 'node_default' : 'user_default';
}

my $sort;
foreach $sort (@in) {
	my $nossid = $call;
	$nossid =~ s/-\d+$//;
	my $ref = Filter::read_in($sort, $call,  1)	||
			Filter::read_in($sort, $nossid,  1) ||
				(defined $default && Filter::read_in($sort, $default, 1));
	push @out, $ref->print($call, $sort, "input") if $ref;
	$ref = Filter::read_in($sort, $call,  0)	||
			Filter::read_in($sort, $nossid,  0) ||
				(defined $default && Filter::read_in($sort, $default, 0));
	push @out, $ref->print($call, $sort, "") if $ref;
}
push @out, $self->msg('filter3', $call) unless @out;
return (1, @out);
