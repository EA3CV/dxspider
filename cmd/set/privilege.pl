#
# set the privilege of the user
#
# call as set/priv n <call> ...
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
#
my ($self, $line) = @_;
my @args = split /\s+/, $line;
my $call;
my $priv = shift @args;
my @out;
my $user;
my $ref;

if ($self->priv < 9 || $self->remotecmd || $self->inscript) {
	Log('DXCommand', $self->call . " attempted to set privilege $priv for @args");
	return (1, $self->msg('e5'));
}

unless (defined $priv && $priv =~ /^[0-9]$/) {
  return (1, $self->msg('e5')); 
}

foreach $call (@args) {
	$call = uc $call;
	unless ($self->remotecmd || $self->inscript) {
		if ($ref = DXChannel::get($call)) {
			# a public web session always runs at 0: only the record changes
			$ref->priv($priv) unless $ref->isa('Web::UserChannel')
				&& (($ref->{web_owner} && $ref->{web_owner}{web_role}) || '') ne 'dxweb-admin';
			$ref->user->priv($priv);
			$ref->user->put();
			# Revoke the administrative browser generation after persistence.
			if ($priv < 9 && $ref->isa('Web::UserChannel')
			    && $ref->{web_owner}
			    && ($ref->{web_owner}{web_role} || '') eq 'dxweb-admin') {
				$ref->disconnect();
			}
		}
		if (!$ref && ($user = DXUser::get($call))) {
			$user->priv($priv);
			$user->put();
		}
		if ($ref || $user) {
			push @out, $self->msg('priv', $call);
			Log('DXCommand', "Privilege set to $priv on $call by " . $self->call);
		} else {
			push @out, $self->msg('e3', "Set Privilege", $call);
		}
	} else {
		push @out, $self->msg('sorry');
		Log('DXCommand', $self->call . " attempted to set privilege $priv for $call remotely");
	}
}
return (1, @out);
