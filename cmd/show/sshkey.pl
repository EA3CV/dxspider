#
# show the SSH public key registered for a callsign (type and fingerprint)
#
# Syntax:	show/sshkey [<callsign>]
#

my ($self, $line) = @_;
$line = '' unless defined $line;
$line =~ s/^\s+//;
$line =~ s/\s+$//;
return (1, 'Usage: show/sshkey [<callsign>]') if $line =~ /\s/;

my ($ref, @why) = DXUser::ssh_key_target($self, $line);
return (1, $self->msg(@why)) unless $ref;
my $call = $ref->call;
my $key = $ref->ssh_pubkey;
return (1, "$call has no SSH public key") unless defined $key;
require DXSSH::Wire;
my ($type) = split / /, $key, 2;
my $fp = DXSSH::Wire::pubkey_fingerprint($key);
return (1, "SSH public key for $call: $type " . (defined $fp ? $fp : '(invalid key stored)'));
