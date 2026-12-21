#
# The master SQL module
#
#
#
# Copyright (c) 2006 Dirk Koopman G1TLH
#

package DXSql;

use strict;

use DXDebug;

use vars qw($active);
$active = 0;

sub init
{
	my $dsn = shift;
	return unless $dsn;
	return $active if $active;
	
	eval { 
		require DBI;
	};
	unless ($@) {
		import DBI;
		$active++;
	}
	undef $@;
	return $active;
} 

sub new
{
	my $class = shift;
	my $dsn = shift;
	my $self;
	
	return undef unless $active;
	my $dbh;
	my ($style) = $dsn =~ /^dbi:(\w+):/;
	my $newclass = "DXSql::$style";
	eval "require $newclass";
	if ($@) {
		$active = 0;
		return undef;
	}
	return bless {}, $newclass;
}

sub connect
{
	my $self = shift; 
	my $dsn = shift;
	my $user = shift;
	my $passwd = shift;
	
	my $dbh;
	eval {
		no strict 'refs';
		$dbh = DBI->connect($dsn, $user, $passwd);
		dbg "DXSql $dsn " . $dbh? "connected" : "NOT connected" if isdbg('dxsql');
	};
	unless ($dbh) {
		$active = 0;
		return undef;
	}
	$self->{dbh} = $dbh;
	return $self;
}

sub finish
{
	my $self = shift;
	$self->{dbh}->disconnect;
} 

sub do
{
	my $self = shift;
	my $s = shift;
	my $r = $self->{dbh}->do($s, undef, @_);
	die "DXSql do failed: " . ($self->{dbh}->errstr || 'unknown SQL error')
		unless defined $r;
	return $r;
}

sub begin_work
{
	$_[0]->{dbh}->begin_work;
}

sub commit
{
	$_[0]->{dbh}->commit;
}

sub rollback
{
	$_[0]->{dbh}->rollback;
}

sub quote
{
	return $_[0]->{dbh}->quote($_[1]);
}

sub prepare
{
	return $_[0]->{dbh}->prepare($_[1]);
}

sub spot_insert_prepare
{
	my $self = shift;
	return $self->prepare('insert into spot values(?' . ',?' x 15 . ')');
}

sub spot_insert
{
	my $self = shift;
	my $spot = shift;
	my $sth = shift;
	
	if ($sth) {
		push @$spot, undef while  @$spot < 15;
		pop @$spot while @$spot > 15;
		my $r = $sth->execute(undef, @$spot);
		die "DXSql spot insert failed: " . ($sth->errstr || 'unknown SQL error')
			unless defined $r;
		return $r;
	} else {
		my $s = "insert into spot values(NULL,";
		$s .= sprintf("%.1f,", $spot->[0]);
		$s .= $self->quote($spot->[1]) . "," ;
		$s .= $spot->[2] . ',';
		$s .= (length $spot->[3] ? $self->quote($spot->[3]) : 'NULL') . ',';
		$s .= $self->quote($spot->[4]) . ',';
		$s .= $spot->[5] . ',';
		$s .= $spot->[6] . ',';
		$s .= (length $spot->[7] ? $self->quote($spot->[7]) : 'NULL') . ',';
		$s .= $spot->[8] . ',';
		$s .= $spot->[9] . ',';
		$s .= $spot->[10] . ',';
		$s .= $spot->[11] . ',';
		$s .= (length $spot->[12] ? $self->quote($spot->[12]) : 'NULL') . ',';
		$s .= (length $spot->[13] ? $self->quote($spot->[13]) : 'NULL') . ',';
		$s .= (length $spot->[14] ? $self->quote($spot->[14]) : 'NULL') . ')';
		return $self->do($s);
	}
}

sub spot_search
{
	my $self = shift;
	my ($expr, $dayfrom, $dayto, $from, $to, $hint, $dofilter, $dxchan) = @_;
	$dayfrom ||= 0;
	$from ||= 0;
	$to ||= $Spot::defaultspots;
	$to = $from + $Spot::maxspots
		if $to - $from > $Spot::maxspots || $to - $from <= 0;
	return () if $Spot::maxdays <= 0;
	my $last = $dayfrom + $Spot::maxdays - 1;
	$dayto = $last if !defined($dayto) || $dayto eq '' || $dayto < $dayfrom || $dayto > $last;

	# The filter grammar is Perl, not SQL. Restrict by UTC calendar days
	# in SQL, then use the same predicate as the file/cache search. Never
	# approximate regular expressions or Boolean precedence with SQL LIKE.
	$expr ||= '1';
	my $unfiltered = $expr eq '1' && !($dofilter && $dxchan && $dxchan->{spotsfilter});
	require Filter;
	my ($ecode, $err) = Filter::compile_expr($expr);
	die "DXSql spot predicate: $err" unless $ecode;
	my $midnight = int(time() / 86400) * 86400;
	my @bind = ($midnight - $dayto * 86400, $midnight - $dayfrom * 86400 + 86400);
	my $sql = q{select freq,spotcall,time,comment,spotter,spotdxcc,spotterdxcc,
origin,spotitu,spotcq,spotteritu,spottercq,spotstate,spotterstate,ipaddr from spot
where time >= ? and time < ? order by time desc, rowid desc};
	# Only push the result limit into SQL when no Perl filtering is needed.
	my $offset = $from > 0 ? $from - 1 : 0;
	if ($unfiltered) {
		$sql .= ' limit ? offset ?';
		push @bind, $to - $offset, $offset;
	}
	dbg("DXSql spot search: $sql") if isdbg('search');
	my $sth = $self->prepare($sql) or die 'DXSql spot search prepare failed';
	my @out;
	my $ok = eval {
		$sth->execute(@bind) or die 'DXSql spot search execute failed';
		my $count = $unfiltered ? $offset : 0;
		while (my $r = $sth->fetchrow_arrayref) {
			if ($dofilter && $dxchan && $dxchan->{spotsfilter}) {
				my ($gotone, undef) = $dxchan->{spotsfilter}->it(@$r);
				next unless $gotone;
			}
			next unless &$ecode($r);
			++$count;
			next if $count < $from;
			push @out, [@$r];
			last if $count >= $to;
		}
		die 'DXSql spot search fetch failed' if $sth->err;
		1;
	};
	my $error = $@;
	my $finished = eval { $sth->finish };
	die $error unless $ok;
	die 'DXSql spot search finish failed' unless $finished;
	return @out;
}

1;

