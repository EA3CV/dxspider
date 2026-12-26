#
# show the public half of the node's own SSH authentication key pair
#
# Syntax:	show/sshnodekey
#
# Give this public key to the sysop of every peer node that this node connects to with "auth key".
#

my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->remotecmd || $self->inscript || $self->priv < 9 || !DXUser::ssh_session_verified($self);

require DXSSH::Wire;
my ($pub, $priv) = DXUser::ssh_node_keys();
undef $priv;
unless (defined $pub) {
	return (1, 'The node has no SSH authentication key pair' . ($main::dxssh_manager ? ' (use set/sshnodekey)' : ' (DXSSH is not enabled)'));
}
my $state = $DXSSH::Spider::node_key_state;
my @out = ("Public key  : $pub", 'Fingerprint : ' . (DXSSH::Wire::pubkey_fingerprint($pub) // '(invalid key stored)'));
push @out, 'The stored pair is not consistent and was not replaced; use set/sshnodekey replace' if defined $state && $state eq 'inconsistent';
return (1, @out);
