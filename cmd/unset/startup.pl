#
# remove a startup script
#
# Copyright (c) 2005 Dirk Koopman G1TLH
#
#
#
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->remotecmd || $self->inscript;
return (1, $self->msg('e5')) if $line && $self->priv < 5;

# Below full privilege only the script of a callsign which is not higher: not
# the node's own scripts (startup, user_default ...), mycall or myalias. The
# file name drops some characters, so that name is checked too.
if ($line && $self->priv < 9) {
	my $call = uc $line;
	(my $file = $call) =~ s/[^-\w\.]//g;
	return (1, $self->msg('e5')) unless is_callsign($call);
	foreach my $c ($call, $file) {
		return (1, $self->msg('e5')) if $c eq uc $main::myalias || $c eq uc $main::mycall;
		my $user = DXUser::get_current($c);
		return (1, $self->msg('e5')) if $user && ($user->priv || 0) > $self->priv;
	}
}

my $s = Script->new($line || $self->call);
return (1, $s ? scalar $s->erase : 0);
