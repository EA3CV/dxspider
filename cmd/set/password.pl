#
# set a user's password
#
# Copyright (c) 1998 Iain Phillips G0RDI
# 21-Dec-1998
#
# Syntax:	set/pass <callsign> <password> 
#

my ($self, $line) = @_;
my @args = split /\s+/, $line, 2;
my $call = shift @args;
my @out;
my $user;
my $ref;

if ($self->remotecmd || $self->inscript) {
	$call ||= $self->call;
	Log('DXCommand', $self->call . " attempted to change password for $call remotely");
	return (1, $self->msg('e5'));
}

if ($call) {
	if ($self->priv < 9) {
		Log('DXCommand', $self->call . " attempted to change password for $call");
		return (1, $self->msg('e5'));
	}
	return (1, $self->msg('e29')) unless @args;
	if ($ref = DXUser::get_current($call)) {
		my ($saved, $changed) = $ref->change_password($args[0]);
		return (1, 'Password update failed') unless $saved;
		Web::revoke_password_session($ref->call, $self)
			if $changed && defined &Web::revoke_password_session;
		push @out, $self->msg("password", $call);
		Log('DXCommand', $self->call . " changed password for $call");
	} else {
		push @out, $self->msg('e3', 'User record for', $call);
	}
} else {
	if ($self->conn->{csort} eq 'telnet' ||
	    $self->conn->{csort} eq 'ssh' ||
	    $self->conn->{csort} eq 'local') {
		$self->conn->{decho} = $self->conn->{echo};
		$self->conn->{echo} = 0;

		if ($self->user->passwd) {
			push @out, $self->msg('pw0');
			$self->state('passwd');
		} else {
			# A record with more privilege than this session has (a login
			# without a password is reduced to 0) must not set its own first
			# password: sysop would then restore the full privilege. The
			# sysop sets it with set/password <call> <password>.
			if (($self->user->priv || 0) > $self->priv) {
				$self->conn->{echo} = $self->conn->{decho};
				delete $self->conn->{decho};
				Log('DXCommand', $self->call . " attempted to set an initial password without privilege");
				return (1, $self->msg('e5'));
			}
			push @out, $self->msg('pw1');
			$self->state('passwd1');
		}
	} else {
		push @out, $self->msg('e5');
	}
}

return (1, @out);

