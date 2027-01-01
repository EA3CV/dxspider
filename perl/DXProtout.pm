#!/usr/bin/perl
#
# This module impliments the outgoing PCxx generation routines
#
# These are all the namespace of DXProt and are separated for "clarity"
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
#

package DXProt;

@ISA = qw(DXChannel);

use DXUtil;
use DXM;
use DXDebug;

use strict;
use DXHealth;

use vars qw($sentencelth $pc19_version $pc9x_nodupe_first_slot $pc92c_ipaddr_enable);

$sentencelth = 180;
$pc9x_nodupe_first_slot = 1;

#
# All the PCxx generation routines
#

# create a talk string ($from, $to, $via, $text)
sub pc10
{
	my ($from, $to, $via, $text, $origin) = @_;
	my ($user1, $user2);
	if ($via && $via ne $to && $via ne '*') {
		$user1 = $via;
		$user2 = $to;
	} else {
		$user2 = ' ';
		$user1 = $to;
	}
	$origin ||= $main::mycall;
	$text = unpad($text);
	$text = ' ' unless $text && length $text > 0;
	$text =~ s/\^/~/g;
	return "PC10^$from^$user1^$text^*^$user2^$origin^~";
}

# create a dx message (call, freq, dxcall, text) see also pc61
sub pc11
{
	my ($mycall, $freq, $dxcall, $text) = @_;
	my $hops = get_hops(11);
	my $t = time;
	$text = ' ' if !$text;
	$text =~ s/\^/~/g;
	return sprintf "PC11^%.1f^$dxcall^%s^%s^$text^$mycall^$main::mycall^$hops^~", $freq, cldate($t), ztime($t);
}

# create a dx message (call, freq, dxcall, text, $ipaddr) see also pc11
sub pc61
{
	my ($mycall, $freq, $dxcall, $text, $ipaddr) = @_;
	my $hops = get_hops(61) || get_hops(11);
	my $t = time;
	$text = ' ' if !$text;
	$text =~ s/\^/~/g;
	$ipaddr = alias_localhost($ipaddr) if defined $ipaddr;
	return sprintf "PC61^%.1f^$dxcall^%s^%s^$text^$mycall^$main::mycall^$ipaddr^$hops^~", $freq, cldate($t), ztime($t);
}

# create an announce message
sub pc12
{
	my ($call, $text, $tonode, $sysop, $wx, $origin) = @_;
	my $hops = get_hops(12);
	$text ||= ' ';
	$text =~ s/\^/~/g;
	$tonode ||= '*';
	$sysop ||= ' ';
	$wx ||= '0';
	$origin ||= $main::mycall;
	return "PC12^$call^$tonode^$text^$sysop^$origin^$wx^$hops^~";
}

#
# add one or more users (I am expecting references that have 'call',
# 'conf' & 'here' method)
#
# this will create a list of PC16 with up pc16_max_users in each
# called $self->pc16(..)
#
sub pc16
{
	my $node = shift;
	my $ncall = $node->call;
	my @out;

	my $s = "";
	for (@_) {
		next unless $_;
		my $ref = $_;
		my $str = sprintf "^%s %s %d", $ref->call, $ref->conf ? '*' : '-', $ref->here;
		if (length($s) + length($str) > $sentencelth) {
			push @out, "PC16^$ncall" . $s . sprintf "^%s^", get_hops(16);
			$s = "";
		}
		$s .= $str;
	}
	push @out, "PC16^$ncall" . $s . sprintf "^%s^", get_hops(16);
	return @out;
}

# remove a local user
sub pc17
{
	my @out;
	while (@_) {
		my $node = shift;
		my $ref = shift;
		my $hops = get_hops(17);
		my $ncall = $node->call;
		my $ucall = $ref->call;
		push @out, "PC17^$ucall^$ncall^$hops^";
	}
	return @out;
}

# Request init string
sub pc18
{
	my $flags = shift;
	return "PC18^DXSpider Version: $main::version Build: $main::build Git: $main::gitbranch/$main::gitversion$flags^$DXProt::myprot_version^";
}

#
# add one or more nodes
#
sub pc19
{
	my @out;
	my @in;

	my $s = "";
	for (@_) {
		next unless $_;
		my $ref = $_;
		my $call = $ref->call;
		my $here = $ref->here;
		my $conf = $ref->conf;
		my $version = $ref->version;
		$version = $pc19_version unless $version =~ /^\d\d\d\d$/;

		my $str = "^$here^$call^$conf^$version";
		if (length($s) + length($str) > $sentencelth) {
			push @out, "PC19" . $s . sprintf "^%s^", get_hops(19);
			$s = "";
		}
		$s .= $str;
	}
	push @out, "PC19" . $s . sprintf "^%s^", get_hops(19);
	return @out;
}

# end of Rinit phase
sub pc20
{
	return 'PC20^';
}

# delete a node
sub pc21
{
	my @out;
	while (@_) {
		my $node = shift;
		my $hops = get_hops(21);
		my $call = $node->call;
		push @out, "PC21^$call^Gone^$hops^";
	}
	return @out;
}

# end of init phase
sub pc22
{
	return 'PC22^';
}

# here status
sub pc24
{
	my $self = shift;
	my $call = $self->call;
	my $flag = $self->here ? '1' : '0';
	my $hops = shift || get_hops(24);

	return "PC24^$call^$flag^$hops^";
}


# create a merged dx message (freq, dxcall, t, text, spotter, orig-node)
sub pc26
{
	my ($freq, $dxcall, $t, $text, $spotter, $orignode) = @_;
	$text = ' ' unless $text;
	$orignode = $main::mycall unless $orignode;
	return sprintf "PC26^%.1f^$dxcall^%s^%s^$text^$spotter^$orignode^ ^~", $freq, cldate($t), ztime($t);
}

# create a merged WWV spot (logger, t, sfi, a, k, forecast, orig-node)
sub pc27
{
	my ($logger, $t, $sfi, $a, $k, $forecast, $orignode) = @_;
	return sprintf "PC27^%s^%-2.2s^$sfi^$a^$k^$forecast^$logger^$orignode^ ^~", cldate($t), ztime($t);
}

# message start (fromnode, tonode, to, from, t, private, subject, origin)
sub pc28
{
	my ($tonode, $fromnode, $to, $from, $t, $private, $subject, $origin, $rr) = @_;
	my $date = cldate($t);
	my $time = ztime($t);
	$private = $private ? '1' : '0';
	$rr = $rr ? '1' : '0';
	$subject ||= ' ';
	return "PC28^$tonode^$fromnode^$to^$from^$date^$time^$private^$subject^ ^5^$rr^ ^$origin^~";
}

# message text (from and to node same way round as pc29)
sub pc29
{
	my ($fromnode, $tonode, $stream, $text) = @_;
	$text = ' ' unless defined $text && length $text > 0;
	$text =~ s/\^/~/g;			# remove ^
	return "PC29^$fromnode^$tonode^$stream^$text^~";
}

# subject acknowledge (will have to and from node reversed to pc28)
sub pc30
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC30^$fromnode^$tonode^$stream^";
}

# acknowledge this tranche of lines (to and from nodes reversed to pc29 and pc28
sub pc31
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC31^$fromnode^$tonode^$stream^";
}

#  end of message from the sending end (pc28 node order)
sub pc32
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC32^$fromnode^$tonode^$stream^";
}

# acknowledge end of message from receiving end (opposite pc28 node order)
sub pc33
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC33^$fromnode^$tonode^$stream^";
}

# remote cmd send
sub pc34
{
	my($fromnode, $tonode, $msg) = @_;
	return "PC34^$tonode^$fromnode^$msg^~";
}

# remote cmd reply
sub pc35
{
	my($fromnode, $tonode, $msg) = @_;
	return "PC35^$tonode^$fromnode^$msg^~";
}

# send all the DX clusters I reckon are connected
sub pc38
{
	return join '^', "PC38", map {$_->call} Route::Node::get_all();
}

# tell the local node to discconnect
sub pc39
{
	my ($call, $reason) = @_;
	my $hops = get_hops(39);
	$reason = "Gone." if !$reason;
	return "PC39^$call^$reason^$hops^";
}

# cue up bulletin or file for transfer
sub pc40
{
	my ($to, $from, $fn, $bull) = @_;
	$bull = $bull ? '1' : '0';
	return "PC40^$to^$from^$fn^$bull^5^";
}

# user info
sub pc41
{
	my $call = shift;
	$call = shift if ref $call;

	my $sort = shift || '0';
	my $info = shift || ' ';
	$info =~ s/\^/~/g;			# remove ^, as the other generators do
	my $hops = shift || get_hops(41);
	return "PC41^$call^$sort^$info^$hops^~";
}

# abort message
sub pc42
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC42^$fromnode^$tonode^$stream^";
}

# remote db request
sub pc44
{
	my ($fromnode, $tonode, $stream, $db, $req, $call) = @_;
	$db = uc $db;
	return "PC44^$tonode^$fromnode^$stream^$db^$req^$call^";
}

# remote db data
sub pc45
{
	my ($fromnode, $tonode, $stream, $data) = @_;
	return "PC45^$tonode^$fromnode^$stream^$data^";
}

# remote db data complete
sub pc46
{
	my ($fromnode, $tonode, $stream) = @_;
	return "PC46^$tonode^$fromnode^$stream^";
}

# bull delete
sub pc49
{
	my ($from, $subject) = @_;
	my $hops = get_hops(49);
	return "PC49^$from^$subject^$hops^~";
}

# periodic update of users, plus keep link alive device (always H99)
sub pc50
{
	my $self = shift;
	my $call = $self->call;
	my $n = shift || '0';
	my $hops = shift || 'H99';
	return "PC50^$call^$n^$hops^";
}

# generate pings
sub pc51
{
	my ($to, $from, $val) = @_;
	return "PC51^$to^$from^$val^";
}

# clx remote cmd send
sub pc84
{
	my($fromnode, $tonode, $call, $msg) = @_;
	return "PC84^$tonode^$fromnode^$call^$msg^~";
}

# clx remote cmd reply
sub pc85
{
	my($fromnode, $tonode, $call, $msg) = @_;
	return "PC85^$tonode^$fromnode^$call^$msg^~";
}

# spider route broadcasts
#

# new spot format
sub pc91
{
	my ($mycall, $freq, $dxcall, $text, $ipaddr) = @_;
	my $hops = get_hops(91) || get_hops(61) || get_hops(11);
	my $t = $main::systime;
	$text ||= '';
	$text =~ s/\^/~/g;
	return "PC91^$main::mycall^" . gen_pc9x_t() . sprintf "^%.1f^$dxcall^%s^%s^$text^$mycall^$ipaddr^$hops^~", $freq, cldate($t), ztime($t);
}

sub _gen_pc92
{
	my $sort = shift;
	my $ext = shift;
	my $id = gen_pc9x_t();
	# The common generator also serves other PC families. A/C/D must never
	# emit an invalid .1000+ suffix (the ordinal is 1-999, spec v0.18 8.2). Drop excess local
	# announcements without delaying the real-time event loop; do not fabricate a future timestamp.
	return undef if $sort =~ /\A[ACD]\z/ && $id =~ /\.(\d+)\z/ && $1 > 999;
	my $s = "PC92^$main::mycall^$id^$sort";
	# Reserve field 4 explicitly for A/C/D. The origin is in the header.
	# Preserve ORIGIN as OBJECT1 in C; omit redundant ORIGIN in A/D.
	shift if ($sort eq 'A' || $sort eq 'D') && @_ && $_[0]->call eq $main::mycall;
	# Never emit an empty A/D, or a C without ORIGIN as OBJECT1.
	return undef if ($sort eq 'A' || $sort eq 'D') && !@_;
	return undef if $sort eq 'C' && (!@_ || !ref($_[0]) || $_[0]->call ne $main::mycall);
	$s .= '^' if $sort eq 'A' || $sort eq 'C' || $sort eq 'D';
	my $ext0 = $ext; my @enc;
	for (@_) {
		push @enc, _encode_pc92_call($_, $ext);
		$ext = 0 unless $sort eq 'A';				# only the first slot has an ext except A
		$ext = 2 if $pc92c_ipaddr_enable && ($sort eq 'A' || $sort eq 'C');
	}
	# A C whose ORIGIN object is the v2.0 form needs an IP on every other object; if one has none, the whole
	# C is announced in the Old form (an Old C has optional IP positions). No object is dropped or invented.
	if ($sort eq 'C' && @enc && $enc[0] =~ /\A[0-7][^:]+(?::[^:]*){3}\z/ && grep { !/\A[0-7][^:]+:[^:]+\z/ } @enc[1 .. $#enc]) {
		$enc[0] = _encode_pc92_call($_[0], $ext0, 1);
	}
	$s .= '^' . join('^', @enc) if @enc;
	return $s . '^H99^';
}

sub gen_pc92_with_time
{
	my $call = shift;
	my $sort = shift;
	my $t = shift;
	return undef unless defined $t && $t =~ /\A(?:0|[1-9][0-9]{0,4})(?:\.(?!0+\z)[0-9]{1,3})?\z/ && $t < 86400;
	my $ext = $sort eq 'D' ? 0 : $sort eq 'A' ? 2 : 1;
	my $s = "PC92^$call^$t^$sort";
	# Reserve field 4 explicitly for A/C/D. The origin is in the header.
	# Preserve ORIGIN as OBJECT1 in C; omit redundant ORIGIN in A/D.
	shift if ($sort eq 'A' || $sort eq 'D') && @_ && $_[0]->call eq $call;
	return undef if ($sort eq 'A' || $sort eq 'D') && !@_;
	return undef if $sort eq 'C' && (!@_ || !ref($_[0]) || $_[0]->call ne $call);
	$s .= '^' if $sort eq 'A' || $sort eq 'C' || $sort eq 'D';
	for (@_) {
		$s .= "^" . _encode_pc92_call($_, $ext);
		$ext = 0 unless $sort eq 'A';
	}
	return $s . '^H99^';
}

# add a local one
sub pc92a
{
	# A, C and K state the public address of the origin (spec v0.18 9.3.1): without one, and without
	# RADIO evidence, the packet is not generated (diagnosed; discovery retries and schedules it).
	return undef unless _pc92_origin_ip_known('PC92 A');
	my $l = _gen_pc92('A', 2, @_);
	return undef unless defined $l;
	DXHealth::pc92_generated_line($l);
	return $l;
}

# delete a local one
sub pc92d
{
	my $l = _gen_pc92('D', 0, @_);
	return undef unless defined $l;
	DXHealth::pc92_generated_line($l);
	return $l;
}

# send a config
sub pc92c
{
	# With $pc92c_ipaddr_enable = 0 (set explicitly) the C carries no address and does not need one.
	return undef if $pc92c_ipaddr_enable && !_pc92_origin_ip_known('PC92 C');
	my $l = _gen_pc92('C', $pc92c_ipaddr_enable ? 3 : 1, @_);	# the origin's NODE: VERSION:BUILD:IP, or the Old form when an object has no IP (see _gen_pc92)
	return undef unless defined $l;
	DXHealth::pc92_generated_line($l);
	return $l;
}

# send a keep alive
sub pc92k
{
	my $nref = shift;
	my $ipaddr = shift;

	return undef unless _pc92_origin_ip_known('PC92 K');
	# PC92^ORIGIN^ID^K^NODE^NODES^USERS^IP^IDENTIFICATION^H99^ (specification v0.18, 8.2)
	my $s = "PC92^$main::mycall^" . gen_pc9x_t() . "^K";
	# NODE = FLAGS CALLSIGN[:[VERSION][:BUILD]]: the origin's own version and build, with the K layout
	# (ext bit 4) that keeps an empty VERSION position when only BUILD is known.
	$s .= "^" . _encode_pc92_call($nref, 1 | 4);
	# NODES and USERS are announced quantities, 0-9999 without leading zeros.
	for my $n (scalar($nref->nodes), scalar($nref->users)) {
		$n = 0 unless defined $n && $n =~ /\A[0-9]+\z/;
		$s .= "^" . ($n > 9999 ? 9999 : $n + 0);
	}
	# Field 7 is the public IP of the originating node, not its listener; RADIO only with the
	# evidence required by 9.3.1; otherwise empty (diagnosed in the debug log), never invented.
	# Without an IP there is no IDENTIFICATION either: the K is then the Old form.
	my $ip = _pc92_gen_ip($nref, $main::mycall);
	$s .= "^" . (defined $ip ? $ip : '');
	my $ident = defined $ip ? _pc92_identification() : undef;
	$s .= "^$ident" if defined $ident;
	my $l = $s . '^H99^';
	DXHealth::pc92_generated_line($l);
	return $l;
}

sub _pc92_origin_ip_known
{
	require DXPublicIP;
	return DXPublicIP::origin_address_known($_[0]);
}

# IDENTIFICATION of the K packet (specification v0.18, 8.5): FAMILY:VERSION_ID:OS:ARCH, built only
# from what this node really knows (its Git description or its version, and the platform it runs on).
# FAMILY and VERSION_ID are mandatory, and OS and ARCH go together or not at all: no empty position is
# ever sent. A value that does not fit the grammar is omitted, never altered or invented; without a
# valid VERSION_ID there is no IDENTIFICATION.
sub _pc92_platform
{
	my ($pc92_os, $pc92_arch);
	my %os = (linux => 'Linux', MSWin32 => 'Windows', freebsd => 'FreeBSD', darwin => 'Darwin');
	my $o = $os{$^O} // $^O;
	$o =~ s/[^A-Za-z0-9]//g;
	$pc92_os = $o if length($o) && length($o) <= 16;
	my $m = eval { require POSIX; (POSIX::uname())[4] };
	$m = $ENV{PROCESSOR_ARCHITECTURE} if (!defined $m || !length $m) && $^O eq 'MSWin32';
	if (defined $m && length $m) {
		my %arch = (x86_64 => 'x64', amd64 => 'x64', aarch64 => 'ARM64', arm64 => 'ARM64', i386 => 'x86', i486 => 'x86',
			i586 => 'x86', i686 => 'x86', x86 => 'x86', armv7l => 'ARMv7', armv7 => 'ARMv7', riscv64 => 'riscv64');
		my $a = $arch{lc $m} // $m;
		$a =~ s/[^A-Za-z0-9]//g;
		$pc92_arch = $a if length($a) && length($a) <= 16;
	}
	return ($pc92_os, $pc92_arch);
}

sub _pc92_identification
{
	my ($pc92_os, $pc92_arch) = _pc92_platform();
	my $vid = '';
	my $branch = (defined $main::gitbranch && $main::gitbranch =~ /\A[A-Za-z0-9]{1,12}\z/ && $main::gitbranch ne 'none') ? $main::gitbranch : '';
	my ($commit, $status) = ('', '');
	if (defined $main::gitversion && $main::gitversion =~ /\A([0-9a-fA-F]+)(?:\[([A-Za-z])\])?\z/) {
		# the format carries exactly eight hexadecimals: longer abbreviations are cut, shorter ones are omitted
		($commit, $status) = (length($1) >= 8 ? substr($1, 0, 8) : '', defined $2 ? $2 : '');
	}
	if (length($commit) || length($status) || length($branch)) {
		# a Git description known to this node: BRANCH[/COMMIT][[STATUS]]
		$vid = $branch;
		$vid .= "/$commit" if length $commit;
		$vid .= "[$status]" if length $status;
	} elsif (defined $main::version && $main::version =~ /\A[A-Za-z0-9._-]{1,24}\z/) {
		$vid = $main::version;			# no Git data: the generic version
	}
	# VERSION_ID is mandatory and OS and ARCH go together or not at all; without a valid form there is no IDENTIFICATION
	return undef unless length $vid;
	my $s = "DXSpider:$vid";
	$s .= ":$pc92_os:$pc92_arch" if defined $pc92_os && defined $pc92_arch;
	return $s;
}

# send a 'find' message
sub pc92f
{
	my $target = shift;
	my $from = shift;
	return "PC92^$main::mycall^" . gen_pc9x_t() . "^F^$from^$target^H99^"
}

# send a 'reply' message
sub pc92r
{
	my $to = shift;
	my $target = shift;
	my $flag = shift;
	my $ms = shift;
	return "PC92^$main::mycall^" . gen_pc9x_t() . "^R^$to^$target^$flag^$ms^H99^"
}

sub pc93
{
	my $to = shift;				# *, callsign, chat group name, sysop
	my $from = shift;			# from user callsign
	my $via = shift || '*';			# *, node call
	my $line = shift;			# the text
	my $origin = shift;			# this will be present on proxying from PC10
	my $ipaddr = shift;

	$line = unpad($line);
	$line =~ s/\^/~/g;		# remove any ^ characters
	my $s = "PC93^$main::mycall^" . gen_pc9x_t() . "^$to^$from^$via^$line";
	$s .= "^$origin" if $origin;
	# Our own node's optional address is not a client transport address.
	# This field is caret-delimited; the receiver validates literal IPs.
	my $own = !$origin && $from eq $main::mycall;
	if ($own) {
		require DXPublicIP;
		$ipaddr = DXPublicIP::public_address();
	}
	if ($ipaddr) {
		$s .= '^' unless $origin;
		if ($own) { $s .= "^$ipaddr" }
		else {
			$ipaddr =~ s/:/,/g;
			$s .= "^" . _encode_maybe_rfc1918_ip($ipaddr);
		}
	}
	$s .= "^H99^";
	return $s;
}

sub _encode_maybe_rfc1918_ip
{
    my $ipaddr = shift;
    return alias_localhost($ipaddr);
}
1;
__END__



