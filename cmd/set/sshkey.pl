#
# set (or replace) the SSH public key used to log in as a callsign
#
# Syntax:	set/sshkey <type> <base64> [comment]		(your own callsign)
#		set/sshkey <callsign> <type> <base64> [comment]	(sysop)
#
# One key per exact callsign; EA3CV and EA3CV-2 are independent. See README_DXSSH.
#

my ($self, $line) = @_;
$line = '' unless defined $line;
$line =~ s/^\s+//;
$line =~ s/\s+$//;
my ($first, $rest) = split /\s+/, $line, 2;
my ($arg, $keytext);
if (defined $first && $first =~ /^(?:ssh-|ecdsa-)/i) {
	$keytext = $line;
} else {
	($arg, $keytext) = ($first, $rest);
}
return (1, 'Usage: set/sshkey [<callsign>] <type> <base64> [comment]') unless defined $keytext && length $keytext;

require DXSSH::Wire;
my $key = DXSSH::Wire::pubkey_normalize($keytext);
return (1, 'Not a valid one-line SSH public key (ssh-ed25519, ecdsa-sha2-nistp256/384/521 or ssh-rsa of at least 3072 bits)')
	unless defined $key;

my ($ref, @why) = DXUser::ssh_key_target($self, $arg);
unless ($ref) {
	my $call = (defined $arg && length $arg) ? uc $arg : $self->call;
	Log('DXCommand', $self->call . " attempted to set an SSH key for $call") if $why[0] eq 'e5';
	return (1, $self->msg(@why));
}
my $call = $ref->call;
my ($saved, $changed) = $ref->change_fields({ssh_pubkey => $key});
return (1, 'SSH public key update failed') unless $saved;
Log('DXCommand', $self->call . " set the SSH public key for $call");
return (1, "SSH public key for $call " . ($changed ? 'set' : 'unchanged') . ' (' . DXSSH::Wire::pubkey_fingerprint($key) . ')');
