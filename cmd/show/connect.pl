#
# show active connections
#
# Copyright (c) 2001 Dirk Koopman G1TLH
#
#
#

my $self = shift;
return (1, $self->msg('e5')) if $self->priv < 1;
my @out;
my $count = 0;
my @rows;

foreach my $call (sort keys %Msg::conns) {
	my $r = $Msg::conns{$call};
	my $c = $call;
	my $addr;
	
	if ($c =~ /^Server\s+(\S+)/) {
		$addr = $1;
		$c = "Server";
	} else {
		$addr = "AGW Port ($r->{agwport})" if exists $r->{agwport};
		$addr = "BPQ Stream ($r->{bpqstream})" if exists $r->{bpqstream};

		$addr ||= ($r->{peerhost}//'') . '/' . ($r->{peerport}//'');
		$addr ||= "Unknown";
	}
	my $csort = $r->{csort} || '';
	my $sort = $r->{sort} || '';
	# Presentation only: the SSH connection class is shown like the other modules.
	my $module = ref $r;
	$module = 'DXSSH::Spider' if $module eq 'DXSSH::Spider::Conn';
	push @rows, [$r->{cnum} // '', $c, $addr, $r->{state} // '', $csort, $sort, $module];

	$count++;
}
# One width per column, taken from the header and every row, so that nothing is truncated
# (IPv4, IPv6, ports, SSH states) and header and rows share the same positions.
my @hdr = ('Cnum', 'Call', 'Address/Port', 'State', 'Type', 'Dir.', 'Module');
my @w = (4, 9, 27, 0, 0, 0);
for my $i (0 .. 5) {
	$w[$i] = length $hdr[$i] if length $hdr[$i] > $w[$i];
	for my $row (@rows) {
		$w[$i] = length $row->[$i] if length $row->[$i] > $w[$i];
	}
}
my $line = sub {
	my $l = sprintf("%*s %-*s %-*s %-*s %-*s %-*s %s", $w[0], $_[0], $w[1], $_[1], $w[2], $_[2],
	                $w[3], $_[3], $w[4], $_[4], $w[5], $_[5], $_[6]);
	$l =~ s/\s+$//;
	return $l;
};
push @out, $line->(@hdr);
push @out, map { $line->(@$_) } @rows;
push @out, "$count Connections ($Msg::noconns Allocated)";
# Logical web users are excluded from physical connection counts.
# Read the same snapshot as show/health web.
my $web = DXSupervisor::web();
my @web_rows;
for my $channel (@{$web->{channels} || []}) {
    for my $user (@{$channel->{users} || []}) {
        my $call = $user->{call} || next;
        push @web_rows, sprintf "%-12s %-10s %s", $call,
            ($channel->{call} || ''), ($user->{ip} || '');
    }
}
if (@web_rows) {
    push @out, '';
    push @out, 'Logical Web Users';
    push @out, 'Call         Channel    Remote IP';
    push @out, '------------ ---------- ---------------------------------------';
    push @out, @web_rows;
    push @out, scalar(@web_rows) . ' Logical Web Users';
}
return (1, @out);
