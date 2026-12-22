#
# set the want rbn (at all)
#
# Copyright (c) 2020 - Dirk Koopman
#
#
#

my ($self, $line) = @_;
my @args = split ' ', uc $line;
my $call;
my @out;

my @calls;
my @want;
my $raw = 0;
my $previous_category;

dbg('set/skimmer @args = "' . join(', ', @args) . '"') if isdbg('set/skim');

while (@args) {
	my $a = shift @args;
	dbg("set/skimmer argument: $a") if isdbg('set/skim');
	if ($a eq 'RAW') {
		return (1, $self->msg('e39', $a))
			unless defined($previous_category) && $previous_category eq 'wantbeacon' && !$raw;
		$raw = 1;
		$previous_category = undef;
		next;
	}
	# Reject a glued RAW suffix rather than silently treating it as normal.
	return (1, $self->msg('e39', $a)) if $a =~ /RAW$/ && DXUser::rbn_category($a, 1);
	my $want = DXUser::rbn_category($a, 1);
	if ($want) {
		push @want, $want;
		# RAW is a separate modifier of an actual beacon alias only.
		$previous_category = $a =~ /\A(?:BEACON|BCN|DXF)\z/ ? 'wantbeacon' : undef;
	} elsif (is_callsign($a)) {
		return (1, $self->msg('e5')) if $a ne $self->call && $self->priv < 9;
		push @calls, $a;
		$previous_category = undef;
	} else {
		return (1, $self->msg('e39', $a));
	}
}
return (1, $self->msg('e39', 'RAW')) if $raw && grep { $_ eq 'none' } @want;

dbg('set/skimmer @calls = "' . join(', ', @calls) . '"') if isdbg('set/skim');
dbg('set/skimmer @want = "' . join(', ', @want) . '"') if isdbg('set/skim');

push @calls, $self->call unless @calls;

foreach $call (@calls) {
	$call = uc $call;
	my $user = DXUser::get_current($call);
	if ($user) {

		dbg(sprintf("set/skimmer before rbn:%d ft:%d bcn:%d cw:%d psk:%d rtty:%d",
					$user->wantrbn,
					$user->wantft,
					$user->wantbeacon,
					$user->wantcw,
					$user->wantpsk,
					$user->wantrtty,
				   )) if isdbg('set/skim');

		my %previous = %$user;
		$user->wantrbn(1);
		$user->wantbeaconraw($raw ? 1 : 0);
		for my $field (qw(wantft wantbeacon wantcw wantpsk wantrtty)) {
			$user->$field(@want ? 0 : 1);
		}
		for my $field (@want) {
			if ($field eq 'none') {
				$user->wantrbn(0);
			} else {
				$user->$field(1);
			}
		}
		$user->wantbeaconraw(0) unless $user->wantrbn && $user->wantbeacon;

		dbg(sprintf("set/skimmer after rbn:%d ft:%d bcn:%d cw:%d psk:%d rtty:%d",
					$user->wantrbn,
					$user->wantft,
					$user->wantbeacon,
					$user->wantcw,
					$user->wantpsk,
					$user->wantrtty,
				   )) if isdbg('set/skim');
		
		my $s = '';
		my @labels;
		if (@want) {
			push @labels, 'CW' if $user->wantcw;
			push @labels, ($user->wantbeaconraw ? 'BEACONS RAW' : 'BEACONS') if $user->wantbeacon;
			push @labels, 'PSK, FSK' if $user->wantpsk;
			push @labels, 'RTTY' if $user->wantrtty;
			push @labels, 'FT8 & FT4' if $user->wantft;
		    $s = join(', ', @labels) if @labels && $user->wantrbn;
		} 
		
		dbg("set/skimmer \$s = $s") if isdbg('set/skim');;
		dbg('set/skimmer @labels = "' . join(', ', @labels) . '"') if isdbg('set/skim');
		
		$s ||= $user->wantrbn ? 'ALL MODES' : 'NONE';
		if (eval { $user->put }) {
			push @out, $self->msg('skims', $call, $s);
		} else {
			%$user = %previous;
			push @out, $self->msg('e2', "Unable to save $call");
		}
	}
	else {
		push @out, $self->msg('e3', "Set Skimmer", $call);
	}
}
return (1, @out);
