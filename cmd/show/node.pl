#
# show/node [<node> | <node> ] 
# 
# This command either lists all nodes known about 
# or the ones specified on the command line together
# with some information that is relavent to them 
#
# This command isn't and never will be compatible with AK1A
#
# A special millenium treat just for G4PDQ
#
# Copyright (c) 2000 Dirk Koopman G1TLH
#
#
#

my ($self, $line) = @_;
return (1, $self->msg('e5')) unless $self->priv >= 1;

my @call = map {uc $_} split /\s+/, $line; 
my @out;
my $count;
my $call;

# search thru the user for nodes
if (@call == 0) {
	@call = map {$_->call} DXChannel::get_all_nodes();
} elsif (uc $call[0] eq 'ALL') {
	shift @call;
	if (DXUser::using_database()) {
		my $sth = $DXUser::dbh->prepare(q{select * from users where data not like '%"sort":"U"%'});
		my $r;
		$r = $sth->execute;
		while ($r =$sth->fetch) {
			my ($k, $d) =@$r;
			if ($d !~ m{"sort":"U"}) {
				push @call, $k;       # possible candidate
			}
		}
	} else {
		my ($action, $key, $data) = (0,0,0);
		for ($action = DXUser::R_FIRST, $count = 0; !$DXUser::dbm->seq($key, $data, $action); $action = DXUser::R_NEXT) {
			if (is_callsign($key)) {
				push @call, $key;
			}
		}
	}
}

# Columns: Node Call | Sort | Version | Build | Branch | OS | Arch. Presentation only: nothing is stored and
# DXUser->sort, the route and the PC92 handling are not touched. '-' is shown for a missing datum.
#  Sort    the software family: swfamily as announced in the IDENTIFICATION of a PC92 K (DXSpider, ARC...);
#          without it, the legacy VERSION code (below); any other code is Unknown. A node type that has been
#          configured (AR-Cluster, CC Cluster...) keeps its own label.
#  Version from the legacy VERSION code (DXSpider 5455/5457/5500 -> 1.55/1.57/2.0; ARC 5960/5970 -> 6.6/6.7);
#          any other code is shown as received (5499 stays 5499); without a code, a generic swversion.
#          The DXSpider formula is never applied to another family. A Git VERSION_ID is never shown here.
#  Build   the BUILD field of the PC92 K; a trailing ".0" is removed (108.0 is shown as 108).
#  Branch  the Git branch (the part before '/'), only for DXSpider.
#  OS, Arch  swos and swarch.
# Widths are fixed so that a long value never moves a column: Node Call 11, Sort 10, Version 8, Build 8,
# Branch 12, OS 16; a longer value is cut and ends in "~". Arch is the last column.
my %legacy_family = (3397 => 'CCC', 5401 => 'Unknown', 5455 => 'Spider', 5457 => 'Spider', 5500 => 'Spider',
                     5960 => 'ARC', 5970 => 'ARC', 5499 => 'ARC', 9999 => 'Experim');
my %legacy_arc_version = (5960 => '6.6', 5970 => '6.7');
my @colw = (11, 10, 8, 8, 12, 16);
my $cut = sub { my ($v, $n) = @_; return length($v) > $n ? substr($v, 0, $n - 1) . '~' : $v };
my $cols = sub { my @f = map { (defined $_ && length $_) ? $_ : '-' } @_;
	return ((map { sprintf('%-*s', $colw[$_], $cut->($f[$_], $colw[$_])) } 0 .. 5), $cut->($f[6], 16)) };

foreach $call (sort @call) {
	my $clref = Route::Node::get($call);
	my $uref = DXUser::get_current($call);
	my ($sort, $ver);

	push @out, $self->msg('snode1') unless @out > 0;
	if ($uref) {
		$sort = "Spider" if $uref->is_spider || ($clref && $clref->do_pc9x);
		$sort = "Clx   " if $uref->is_clx;
		$sort = "User  " if $uref->is_user;
		$sort = "BBS   " if $uref->is_bbs;
		$sort = "DXNet " if $uref->is_dxnet;
		$sort = "ARClus" if $uref->is_arcluster;
		$sort = 'CCClus' if $uref->is_ccluster;
		$sort = "AK1A  " if !$sort && $uref->is_ak1a;
		$sort = "Unknwn" unless $sort;
	} else {
		push @out, $self->msg('snode3', $call);
		next;
	}
	$sort =~ s/\s+\z//;
	my ($sfam, $sver, $gbranch, $os, $arch);
	if ($clref) {
		my ($f, $v, $o, $a, $b) = ($clref->swfamily, $clref->swversion, $clref->swos, $clref->swarch, $clref->gitbranch);
		$sfam = $f if defined $f && length $f;
		$sver = $v if defined $v && length $v;
		$os = $o if defined $o && length $o;
		$arch = $a if defined $a && length $a;
		$gbranch = $b if defined $b && length $b && $b ne 'none';
	}
	my ($cver, $cbuild, $cbranch);
	if ($call eq $main::mycall) {
		$sort = 'DXSpider';
		$cver = $main::version;
		$cbuild = $main::build;
		$cbranch = $main::gitbranch if defined $main::gitbranch && $main::gitbranch ne 'none';
	} else {
		$ver = $clref->version if $clref && $clref->version;
		$ver ||= $uref->version if $uref->version;
		if ($uref->is_spider || ($clref && ($clref->do_pc9x || defined $sfam))) {
			my $k = defined $ver && $ver =~ /\A[0-9]+(?:\.[0-9]+)?\z/ ? $ver + 0 : -1;
			my $fam = defined $sfam ? $sfam : ($legacy_family{$k} || 'Unknown');
			if ($k > 0) {
				if (($legacy_family{$k} || '') eq 'Spider') {		# the DXSpider formula only applies to DXSpider
					$cver = sprintf('%.2f', $k / 100 - 53);
					$cver =~ s/(\.[0-9])0\z/$1/;
				} elsif ($legacy_arc_version{$k}) {
					$cver = $legacy_arc_version{$k};
				} else {
					$cver = $ver;					# as received, without conversion
				}
			} elsif (defined $sver && $sver !~ m{[/\[]}) {
				$cver = $sver;						# no VERSION code: a generic VERSION_ID, never a Git one
			}
			if ($clref && $clref->build) {
				$cbuild = $clref->build;
			} elsif ($uref->build) {
				$cbuild = $uref->build;
			}
			if ($fam eq 'DXSpider') {
				$cbranch = $gbranch;
				$cbranch = $1 if !defined $cbranch && defined $sver && $sver =~ m{\A([A-Za-z0-9]{1,12})/};
				$cbranch =~ s{/.*}{}s if defined $cbranch;
			}
			$sort = $fam if $sort eq 'Spider';				# a configured node type keeps its label
		} else {
			my ($major, $minor, $subs) = unpack("AAA*", $ver) if $ver;
			$cver = "$major\-$minor.$subs" if $ver;
		}
	}
	$cbuild =~ s/\A([0-9]+)\.0+\z/$1/ if defined $cbuild;			# a numeric build shows without a trailing ".0"
	push @out, $self->msg('snode2', $cols->($call, $sort, $cver, $cbuild, $cbranch, $os, $arch));
    ++$count;
}

return (1, @out, $self->msg('rec', $count));




