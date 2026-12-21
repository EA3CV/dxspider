#
# catchup some or all of the non-private messages for a node.
#
# in other words mark all messages as being already received
# by this node.
#
#
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#

my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 5;

my @f = split /\s+/, $line;
return (1, "usage: uncatchup <node call> all|<msgno>|<from>-<to> ...") unless @f >= 2;

my $call = uc shift @f;
my $user = DXUser::get_current($call);
return (1, "$call not a node") unless $user && $user->sort ne 'U';

my @out;
my $ref;
my @ref;

# get a more or less valid set of messages
foreach my $msgno (@f) {
	if ($msgno =~ /^al/oi) {
		@ref = DXMsg::get_all();
		last;
	} elsif (my ($f, $t) = $msgno =~ /(\d+)-(\d+)/) {
		# look at the messages that exist, not at every number in the range
		push @ref, grep {ref($_) && $_->{msgno} >= $f && $_->{msgno} <= $t} DXMsg::get_all();
	} else {
		$ref = DXMsg::get($msgno);
		unless ($ref) {
			push @out, $self->msg('m13', $msgno);
			next;
		}
		push @ref, $ref;
	}
}

foreach $ref (@ref) {
	next if $ref->{private};
	if (grep {$_ eq $call} @{$ref->{gotit}}) {
		my $body = $ref->try_read_msg_body;
		unless ($body) {
			push @out, "Msg $ref->{msgno}: message file cannot be read, not changed";
			next;
		}
		$ref->{gotit} = [ grep {$_ ne $call} @{$ref->{gotit}} ]; # mark this up as NOT being received
		$ref->store($body);	# re- store the file
		push @out, $self->msg('m15', $ref->{msgno}, $call);
	}
}

return (1, @out);
		
