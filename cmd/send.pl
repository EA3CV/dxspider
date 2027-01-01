#
# send a message
#
# this should handle
#
# send <call> [<call> .. ]
# send private <call> [<call> .. ]
# send private rr <call> [<call> .. ]
# send rr <call> [<call> .. ]
# send noprivate <call> [<call> .. ]
# send b <call> [<call> .. ]
# send copy <call> [<call> .. ]
# send copy rr <call> [<call> .. ]
# 
# Copyright (c) Dirk Koopman G1TLH
#
#
#
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->remotecmd || $self->inscript;
return (1, $self->msg('e36')) unless $self->state =~ /^prompt/;

# Special local registration wizard; other SP commands remain unchanged.
if (uc(($line // '') =~ s/^\s+|\s+$//gr) eq 'REGISTER') {
    return (1, 'Registration subsystem is not enabled')
        unless $main::reg_enable && DXReg::ready();
    return DXReg::sp_register_start($self);
}

my @out;
my $loc = $self->{loc} = {};
my $notincalls = 1;
my @to;

# set up defaults
$loc->{private} = '1';
$loc->{rrreq} = '0';

# $DB::single = 1;

if ($self->state eq "prompt") {

	my @f = split /([\s\@\$,])/, $line;
	@f = map {s/\s+//g; length $_ ? $_ : ()} @f;
	@f = grep {$_ ne ','} @f;
	
	# any thing after send?
	return (1, $self->msg('e6')) if !@f;
	return (1, $self->msg('e28')) unless $self->isregistered || uc $f[0] eq $main::myalias;

	my %expanded;				# distribution lists already expanded
	while (@f) {
		my $f = uc shift @f;

		# first deal with copies
		if ($f eq 'C' || $f eq 'CC' || $f eq 'COPY') {
			my $rr = '0';
			if (@f && uc $f[0] eq 'RR') {
				shift @f;
				$rr = '1';
			}
			
			if (@f) {
				my $m = shift @f;
				my $oref = DXMsg::get($m);
				return (0, $self->msg('m4', $m)) unless $oref;
				# same access rule as read.pl
				return (0, $self->msg('read3', $m))
					if $self->priv < 5 && $oref->private && $oref->to ne $self->call && $oref->from ne $self->call;
				return (1, "Local administrative messages cannot be copied") if $oref->{local_only};
				return (0, $self->msg('m16')) unless @f;
				my $obody = $oref->try_read_msg_body;
				return (0, "Msg $m: message file cannot be read, no copy made") unless $obody;

				# separate copy to everyone listed
				while (@f) {
					my $newcall = uc shift @f;
					# callsigns, bulletin addresses and SYSOP, as before; not on the bad list
					unless (($newcall eq 'SYSOP' || is_callsign($newcall) || DXMsg::valid_bull_addr($newcall))
							&& !grep($_ eq $newcall, @DXMsg::badmsg)) {
						push @out, $self->msg('m3', $newcall);
						next;
					}
					my $msgno = DXMsg::next_transno('Msgno');
					my $newsubj = "CC: " . $oref->subject;
					my $nref = DXMsg->alloc($msgno, 
											$newcall, 
											$self->call,  
											$main::systime, 
											'1',  
											$newsubj, 
											$main::mycall,
											'0',
											$rr);
					my @list;
					my $from = $oref->from;
					my $to = $oref->to;
					my $date = cldate($oref->t);
					my $time = ztime($oref->t);
					my $buf = "Original from: $from To: $to Date: $date $time";
					push @list, $buf; 
					push @list, @$obody;
					if ($nref->dump_it('')) {
						push @out, $self->msg('e2', "Copy to $newcall not saved: rejected by the bad message rules");
						next;
					}
					$nref->store(\@list);
					$nref->add_dir();
					push @out, $self->msg('m2', $oref->msgno, $newcall);
				} 
			}
			DXMsg::queue_msg();
			return (1, @out);
		}

		# private / noprivate / rr
		if ($notincalls && ($f eq 'B' || $f =~ /^NOP/oi)) {
			$loc->{private} = '0';
		} elsif ($notincalls && ($f eq 'P' || $f =~ /^PRI/oi)) {
			;
		} elsif ($notincalls && ($f eq 'RR')) {
			$loc->{rrreq} = '1';
		} elsif ($f eq '<' && @f) {     # this is bbs syntax  for from call
			my $from = uc shift @f;
			# a sender other than the user's own call needs privilege 9
			if ($from ne uc $self->call && $self->priv < 9) {
				delete $self->{loc};
				return (1, $self->msg('e5'));
			}
			$loc->{from} = $from;
		} elsif (($f =~ /^[\@\.\#\$]$/ || $f eq '.#') && @f) {       # this is bbs syntax, for send it 'to node'
			shift @f;
		} elsif ($f =~ /^\$/) {     # this is bbs syntax  for a bid
			next;
		} elsif ($f =~ /^<(\S+)/) {     # this is bbs syntax  for from call
			my $from = $1;
			if ($from ne uc $self->call && $self->priv < 9) {
				delete $self->{loc};
				return (1, $self->msg('e5'));
			}
			$loc->{from} = $from;
		} elsif ($f =~ /^\$\S+/) {     # this is bbs syntax  for bid
			;
		} else {

			# callsign ?
			$notincalls = 0;

#			$DB::single = 1;
			
			# is this callsign a distro?
			# but be careful about messages to 'sysop'
			if ($self->priv < 5 && $f eq 'SYSOP') {
				push @to, $main::myalias;
				$loc->{private} = 1;
			} else {
				my $fn = "$main::root/msg/distro/$f.pl";
				# a name with a directory separator is never a list
				my $list = $f !~ m{[/\0]} && -e $fn;
				if ($list && $expanded{$f}++) {
					# a list is expanded only once, so that loops end. A name which
					# is also a callsign stays as an ordinary recipient.
					next unless is_callsign($f) && !grep($_ eq $f, @to);
				} elsif ($list) {
					my $fh = new IO::File $fn;
					if ($fh) {
						local $/ = undef;
						my $s = <$fh>;
						$fh->close;
						my @call;
						@call = eval $s;
						return (1, "Error in Distro $f.pl:", $@) if $@;
						if (@call > 0) {
							push @f, @call;
							next;
						}
					}
				}
			}

			if (($loc->{private} && is_callsign($f)) || (!$loc->{private} && DXMsg::valid_bull_addr($f))) {
				if (grep $_ eq $f, @DXMsg::badmsg) {
					push @out, $self->msg('m3', $f);
				} else {
					push @to, $f;
				}
			} else {
				push @out, $self->msg('m3', $f);
			}
		}
	}

	# check we have some callsigns
	if (@to) {
		$loc->{to} = \@to;
	} else {
		delete $self->{loc};
		return (1, @out, $self->msg('e6'));
	}
	$loc->{from} ||= $self->call;
	unless (is_callsign($loc->{from})) {
		delete $self->{loc};
		return (1, $self->msg('e22', $loc->{from}));
	}

	# find me and set the state and the function on my state variable to
	# keep calling me for every line until I relinquish control
	$self->func("DXMsg::do_send_stuff");
	$self->state('send1');
	push @out, $self->msg('m1');
} else {
	push @out, $self->msg('m17', $self->state);
}

return (1, @out);
