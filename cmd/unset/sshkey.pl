#
# remove the SSH public key of a callsign (revocation)
#
# Syntax:	unset/sshkey [<callsign>]
#
# Already open sessions are not closed; use disconnect if needed.
#

my ($self, $line) = @_;
$line = '' unless defined $line;
$line =~ s/^\s+//;
$line =~ s/\s+$//;
return (1, 'Usage: unset/sshkey [<callsign>]') if $line =~ /\s/;

my ($ref, @why) = DXUser::ssh_key_target($self, $line);
unless ($ref) {
	my $call = length($line) ? uc $line : $self->call;
	Log('DXCommand', $self->call . " attempted to remove an SSH key for $call") if $why[0] eq 'e5';
	return (1, $self->msg(@why));
}
my $call = $ref->call;
return (1, "$call has no SSH public key") unless defined $ref->ssh_pubkey;
my ($saved) = $ref->change_fields({}, ['ssh_pubkey']);
return (1, 'SSH public key removal failed') unless $saved;
Log('DXCommand', $self->call . " removed the SSH public key for $call");
return (1, "SSH public key for $call removed");
