#
# Stop all or selected RBN categories.
# Copyright (c) 2020 - Dirk Koopman G1TLH
#

my ($self, $line) = @_;
my (@calls, @want, @out);

for my $a (split ' ', uc $line) {
	my $field = DXUser::rbn_category($a, 0);
	if ($field && $field ne 'none') {
		push @want, $field;
	} elsif (is_callsign($a)) {
		return (1, $self->msg('e5')) if $a ne $self->call && $self->priv < 9;
		push @calls, $a;
	} else {
		return (1, $self->msg('e39', $a));
	}
}
push @calls, $self->call unless @calls;

for my $call (@calls) {
	my $user = DXUser::get_current($call);
	if ($user) {
		my %previous = %$user;
		if (@want) {
			$user->$_(0) for @want;
			$user->wantbeaconraw(0) unless $user->wantbeacon && $user->wantrbn;
			$user->wantrbn(0) unless grep { $user->$_() } qw(wantft wantbeacon wantcw wantpsk wantrtty);
		} else {
			$user->wantrbn(0);
			$user->wantbeaconraw(0);
			# Preserve the legacy remembered category flags while the feed is off.
		}
		if (eval { $user->put }) {
			my @labels;
			if ($user->wantrbn) {
				push @labels, 'CW' if $user->wantcw;
				push @labels, ($user->wantbeaconraw ? 'BEACONS RAW' : 'BEACONS') if $user->wantbeacon;
				push @labels, 'PSK, FSK' if $user->wantpsk;
				push @labels, 'RTTY' if $user->wantrtty;
				push @labels, 'FT8 & FT4' if $user->wantft;
			}
			push @out, @labels ? $self->msg('skims', $call, join(', ', @labels))
				: $self->msg('wantd', 'RBN', $call);
		} else {
			%$user = %previous;
			push @out, $self->msg('e2', "Unable to save $call");
		}
	} else {
		push @out, $self->msg('e3', "Unset wantrbn", $call);
	}
}
return (1, @out);
