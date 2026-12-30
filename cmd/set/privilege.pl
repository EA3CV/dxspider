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
		# Fail closed: a lowering of the privilege is applied at once and is never undone; a raise is only kept if the
		# record is saved. The answer says whether the new privilege has been stored.
		my ($found, $saved, $raise) = (0, undef, 0);
		$user = undef;
		if ($ref = DXChannel::get($call)) {
			$found = 1;
			my $u = $ref->user;
			my $old = $u->priv || 0;
			$raise = $priv > $old;
			# a public web session always runs at 0: only the record changes
			my $setchan = !($ref->isa('Web::UserChannel')
				&& (($ref->{web_owner} && $ref->{web_owner}{web_role}) || '') ne 'dxweb-admin');
			$ref->priv($priv) if $setchan && !$raise;
			$u->priv($priv);
			# put() dies on an SQL error (RaiseError): an exception counts as "not saved" so that a raise is undone
			$saved = eval { $u->put() };
			if ($saved) {
				$ref->priv($priv) if $setchan && $raise;
			} else {
				$u->priv($old) if $raise;
			}
			# Revoke the administrative browser generation, whether or not it could be saved.
			if ($priv < 9 && $ref->isa('Web::UserChannel')
			    && $ref->{web_owner}
			    && ($ref->{web_owner}{web_role} || '') eq 'dxweb-admin') {
				$ref->disconnect();
			}
		} elsif ($user = DXUser::get($call)) {
			$found = 1;
			my $old = $user->priv || 0;
			$raise = $priv > $old;
			$user->priv($priv);
			$saved = eval { $user->put() };
			$user->priv($old) if !$saved && $raise;
		}
		if ($found && $saved) {
			push @out, $self->msg('priv', $call);
			Log('DXCommand', "Privilege set to $priv on $call by " . $self->call);
		} elsif ($found) {
			my $why = $raise ? "privilege of $call not changed"
				: "privilege of $call lowered in memory only, the stored privilege is unchanged";
			Log('DXCommand', "Set Privilege: cannot save $call ($why) by " . $self->call);
			push @out, $self->msg('e2', "Set Privilege: cannot save the record, $why");
		} else {
			push @out, $self->msg('e3', "Set Privilege", $call);
		}
	} else {
		push @out, $self->msg('sorry');
		Log('DXCommand', $self->call . " attempted to set privilege $priv for $call remotely");
	}
}
return (1, @out);
