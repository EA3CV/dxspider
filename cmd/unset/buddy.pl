#
# remove a buddy from the list
#
# Copyright (c) 2006 - Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
my @args = split /\s+/, uc $line;
my $buddies;
my @out;
my @invalid;

my $user = $self->user;
my @buddies = @{$user->buddies || []};

foreach my $call (@args) {
	unless (is_callsign($call)) {
		my $m = $self->msg('e22', $call);
		push @out, $m;
		push @invalid, $m;
		next;
	}
	next if $call eq $self->call;
	@buddies = grep $_ ne $call, @buddies;
	push @out, $self->msg('buddyu', $call);
}

my %previous = %$user;
$user->buddies(\@buddies);
unless (eval { $user->put }) {
	%$user = %previous;
	return (1, @invalid, $self->msg('e2', 'Unable to save buddy list'));
}

return (1, @out);
