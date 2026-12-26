#
# create (or, expressly, replace) the node's own SSH authentication key pair
#
# Syntax:	set/sshnodekey
#		set/sshnodekey replace
#
# The pair is stored in the node's own user record. The private key is never shown. A pair that already exists
# (even an inconsistent one) is only replaced when "replace" is given: every peer that authorized the old
# public key must then be given the new one (show it with show/sshnodekey).
#

my ($self, $line) = @_;
$line = '' unless defined $line;
$line =~ s/^\s+//;
$line =~ s/\s+$//;
return (1, $self->msg('e5')) if $self->remotecmd || $self->inscript || $self->priv < 9 || !DXUser::ssh_session_verified($self);
my $replace = lc($line) eq 'replace' ? 1 : 0;
return (1, 'Usage: set/sshnodekey [replace]') if length($line) && !$replace;
my $mgr = $main::dxssh_manager;
return (1, 'DXSSH is not enabled on this node') unless $mgr;

my $r = $mgr->node_key_new($replace);
if ($r eq 'exists') {
	return (1, 'The node already has an authentication key pair; use set/sshnodekey replace to replace it (peers must authorize the new key)');
}
if ($r ne 'ok') {
	Log('DXCommand', $self->call . " set/sshnodekey failed");
	return (1, 'The node authentication key pair could not be created');
}
Log('DXCommand', $self->call . ($replace ? ' replaced' : ' created') . " the node SSH authentication key pair");
require DXSSH::Wire;
my ($pub) = DXUser::ssh_node_keys();
return (1, 'Node SSH authentication key pair ' . ($replace ? 'replaced' : 'created'),
	"Public key  : $pub",
	'Fingerprint : ' . DXSSH::Wire::pubkey_fingerprint($pub),
	'Register the public key on each peer node: set/sshkey <this node callsign> <public key>');
