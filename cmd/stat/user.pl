#
# show either the current user or a nominated set
#
#
#

my ($self, $line) = @_;
my @list = split /\s+/, $line;	# generate a list of callsigns
@list = ($self->call) if !@list; # my channel if no callsigns

# Connection types already used by the node (conn->{csort}, the "Type" column of
# show/connect) and the transport each one really uses. Nothing is inferred from
# whether the channel is a user or a node. Any other type is shown as Other.
my %ctype = (
	telnet => ['Telnet', 'TCP'],
	ssh    => ['SSH',    'TCP'],
	local  => ['Local',  'TCP'],	# console.pl and direct loopback logins: a TCP socket to the local listener
	net    => ['Net',    'TCP'],	# connect.pl "net" helper (IO::Socket::INET)
	ax25   => ['AX.25',  '-'],	# packet radio (AGW, BPQ, UDP or program): not a TCP session; shown as AX.25, the type stays ax25
);

my $call;
my @out;
foreach $call (@list) {
	$call = uc $call;
	my $ref = DXUser::get_current($call);
	if ($ref) {
		my @block;	# this callsign's lines, so that earlier results are kept
		# e-mail and location of other users need privilege 9 (the user's own record is shown in full)
		my $view = $ref;
		if ($self->priv < 9 && $call ne uc $self->call) {
			$view = bless { %$ref }, ref $ref;
			delete @{$view}{qw(email qth qra lat long)};
		}
		if ($self->consort eq 'ax25') {
			@block = grep { !/(Password|Privilege)/ } print_all_fields($self, $view, "User Information $call");
		} else {
			@block = print_all_fields($self, $view, "User Information $call");
		}
		# Password (priv >= 9, never on AX.25): "No" without a password, the real
		# value otherwise, in ONE line on the same colon column (the debug and
		# log redaction of "Password:" lines relies on it not being wrapped).
		if ($self->consort ne 'ax25' && $self->priv >= 9) {
			my $pw = $ref->{passwd};
			my $line_at = -1;
			my $cs = -1;
			for my $i (0 .. $#block) {
				$cs = $i if $cs < 0 && $block[$i] =~ /^\s*Callsign\s*:/;
				$line_at = $i if $line_at < 0 && $block[$i] =~ /^\s*Password\s*:/;
			}
			my $pcolon = $cs >= 0 ? index($block[$cs], ':') : 10;
			$pcolon = 10 if $pcolon < 10;
			my $pline = sprintf('%*s: %s', $pcolon, 'Password', (defined $pw && length $pw) ? $pw : 'No');
			my $pw_at;
			if ($line_at >= 0) {
				$block[$line_at] = $pline;
				$pw_at = $line_at;
			} else {
				my $pos = scalar @block;	# alphabetical, like print_all_fields
				for my $i (0 .. $#block) {
					my ($lab) = $block[$i] =~ /^\s*([^:]*?)\s*:/;
					if (defined $lab && lc $lab gt 'password') { $pos = $i; last; }
				}
				splice @block, $pos, 0, $pline;
				$pw_at = $pos;
			}
			# SSH Public Key: right under Password; the complete key (never truncated or wrapped) or No.
			my $sshkey = $ref->ssh_pubkey;
			splice @block, $pw_at + 1, 0,
				sprintf('%*s: %s', $pcolon, 'SSH Public Key', (defined $sshkey && length $sshkey) ? $sshkey : 'No');
		}
		# Display live session transport without changing persistent DXUser fields.
		# A logical WebChannel user has its own DXChannel identity but shares
		# the technical #WEB-n socket; do not confuse the two.
		my $active = DXChannel::get($call);
		my ($connection, $transport) = ('Offline', '-');
		if ($active) {
			my $cs = $active->{conn} ? ($active->{conn}{csort} // '') : '';
			if ($active->isa('Web::UserChannel') && !$active->{web_released}
			    && !$active->{web_disconnecting} && $active->{web_owner}
			    && $active->{web_owner}{web_users}{$call}
			    && $active->{web_owner}{web_users}{$call}{authenticated}
			    && $active->{web_owner}{web_users}{$call}{channel}
			       == $active) {
				$connection = 'WebChannel';
				$transport = $active->{web_owner}{call} || '-';
			} elsif ($active->is_web) {
				$connection = 'WebChannel';
				$transport = $active->call;
			} elsif ($ctype{$cs}) {
				# the real connection type, for users and for incoming or outgoing node links
				($connection, $transport) = @{$ctype{$cs}};
			} else {
				$connection = 'Other';
				$transport = '-';
			}
		}
		my @session;	# built below, once the colon column of the other fields is known
		my $at = -1;
		for my $i (0 .. $#block) {
			if ($block[$i] =~ /^\s*Callsign\s*:/) { $at = $i; last; }
		}
		# Right-align the labels on the same colon column as the other fields.
		my $colon = $at >= 0 ? index($block[$at], ':') : -1;
		$colon = 10 if $colon < 10;	# never narrower than the label itself
		@session = (sprintf('%*s: %s', $colon, 'Connection', $connection),
		            sprintf('%*s: %s', $colon, 'Transport', $transport));
		splice @block, ($at >= 0 ? $at + 1 : scalar @block), 0, @session;
		push @out, @block;
	} else {
		push @out, "User: $call not found";
	}
	push @out, "" if @list > 1;
}

return (1, @out);
