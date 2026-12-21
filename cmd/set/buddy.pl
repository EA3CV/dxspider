#
# add a buddy
#
# Copyright (c) 2006 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, uc $line;
my $group;
my @out;
my @invalid;

my $user = $self->user;
# work on a copy so that a failed save leaves the current list untouched
my $buddies = [ @{ $user->buddies || [] } ];

foreach my $call (@args) {
	unless (is_callsign($call)) {
		my $m = $self->msg('e22', $call);
		push @out, $m;
		push @invalid, $m;
		next;
	}
	next if $call eq $self->call;
	push @$buddies, $call unless grep $_ eq $call, @$buddies;
	push @out, $self->msg('buddya', $call);
}

my %previous = %$user;
$user->buddies($buddies) if @$buddies;
unless (eval { $user->put }) {
	%$user = %previous;
	return (1, @invalid, $self->msg('e2', 'Unable to save buddy list'));
}

return (1, @out);
