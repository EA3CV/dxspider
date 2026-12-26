#
# module to timed tasks
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

package DXCron;

use DXVars;
use DXUtil;
use DXM;
use DXDebug;
use IO::File;
use DXLog;
use Time::HiRes qw(gettimeofday tv_interval);
use DXSubprocess;

use strict;

use vars qw{@crontab @lcrontab @scrontab $lasttime $lastmin $use_localtime};

my @loaded_sources;
$lasttime = 0;
$lastmin = -1;
$use_localtime = 0;

my $fn = "$main::cmd/crontab";
my $localfn = "$main::localcmd/crontab";

# cron initialisation / reading in cronjobs
sub init
{
	# Track each source independently, including disappearance and re-creation.
	my @sources;
	for my $path ($fn, $localfn) {
		my @st = stat($path);
		if (@st) {
			push @sources, join(':', @st[0,1,7,9,10]);
		} elsif ($!{ENOENT}) {
			push @sources, '';
		} else {
			LogDbg('cron', "DXCron::init cannot stat $path: $!");
			return;
		}
	}
	return if @loaded_sources && $sources[0] eq $loaded_sources[0] && $sources[1] eq $loaded_sources[1];

	# Rebuild both lists in the original order, with absent sources empty.
	# Recompute the global LOCALE from the remaining files.
	my $locale;
	my (@standard, @local);
	{
		local $use_localtime = 0;
		my $ok = eval {
			@standard = cread($fn) if length $sources[0];
			@local = cread($localfn) if length $sources[1];
			1;
		};
		unless ($ok) {
			LogDbg('cron', "DXCron::init reload failed: $@");
			return;
		}
		$locale = $use_localtime;
	}
	@scrontab = @standard;
	@lcrontab = @local;
	@crontab = (@scrontab, @lcrontab);
	$use_localtime = $locale;
	@loaded_sources = @sources;
}

# read in a cron file
sub cread
{
	my $fn = shift;
	my $fh = new IO::File;
	my $line = 0;
	my @out;

	dbg("DXCron::cread reading $fn\n") if isdbg('cron');
	open($fh, $fn) or confess("cron: can't open $fn $!");
	while (my $l = <$fh>) {
		$line++;
		chomp $l;
		next if $l =~ /^\s*#/ or $l =~ /^\s*$/;
		if (my ($ts) = $l =~/^\s*LOCALE\s*=\s*(UTC|LOCAL)/i) {
			$ts = uc $ts;
			if ($ts eq 'UTC') {
				$use_localtime = 0;
			} elsif ($ts eq 'LOCAL') {
				$use_localtime = 1;
			}
			dbg("DXCron: LOCALE set to $ts") if isdbg('cron');
		}
		my ($min, $hour, $mday, $month, $wday, $cmd) = $l =~ /^\s*(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.+)$/;
		next unless defined $min;
		my $ref = bless {};
		my $err = '';

		if (defined $min && defined $hour && defined $cmd) { # it isn't all of them, but should be enough to tell if this is a real line
			$err .= parse($ref, 'min', $min, 0, 59);
			$err .= parse($ref, 'hour', $hour, 0, 23);
			$err .= parse($ref, 'mday', $mday, 1, 31);
			$err .= parse($ref, 'month', $month, 1, 12, "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec");
			$err .= parse($ref, 'wday', $wday, 0, 6, "sun", "mon", "tue", "wed", "thu", "fri", "sat");
			if (!$err) {
				$ref->{cmd} = $cmd;
				push @out, $ref;
				dbg("DXCron::cread: adding $l\n") if isdbg('cron');
			} else {
				$err =~ s/^, //;
				LogDbg('cron', "DXCron::cread: error $err on line $line '$l'");
			}
		} else {
			LogDbg('cron', "DXCron::cread error on line $line '$l'");
			my @s = ($min, $hour, $mday, $month, $wday, $cmd);
			my $s = "line $line splits as " . join(', ', (map {defined $_ ? qq{$_} : q{'undef'}} @s));
			LogDbg('cron', $s);
		}
	}
	close($fh);
	return @out;
}

sub parse
{
	my $ref = shift;
	my $sort = shift;
	my $val = shift;
	my $low = shift;
	my $high = shift;
	my @names = @_;		# month or weekday names, numbered from $low
	my @req;

	# Weekdays also accept 7 as Sunday (the stored value remains 0).
	my $sunday7 = $sort eq 'wday';
	$high = 7 if $sunday7;
	my %name;
	@name{@names} = ($low .. $low + $#names) if @names;

	# A bare wildcard has the original unrestricted representation.
	if ($val eq '*') {
		$ref->{$sort} = 0;
		return '';
	}

	# Expand numbers, inclusive ranges and steps at load time. The
	# scheduler continues to use the same lists of allowed values.
	for my $part (split /,/, $val, -1) {
		my ($first, $last, $step);
		# names (jan, mon ...) are replaced by their numbers before the numeric forms are parsed
		$part =~ s/\A([A-Za-z]{3})(?=\z|-|\/)/exists $name{lc $1} ? $name{lc $1} : $1/e;
		$part =~ s/(?<=-)([A-Za-z]{3})(?=\z|\/)/exists $name{lc $1} ? $name{lc $1} : $1/e;
		if ($part =~ /\A\*\/([0-9]+)\z/) {
			($first, $last, $step) = ($low, $high, $1);
		} elsif ($part =~ /\A([0-9]+)-([0-9]+)(?:\/([0-9]+))?\z/) {
			($first, $last, $step) = ($1, $2, defined($3) ? $3 : 1);
		} elsif ($part =~ /\A[0-9]+\z/) {
			($first, $last, $step) = ($part, $part, 1);
		} else {
			return ", $sort invalid value '$part'";
		}
		return ", $sort step must be positive" unless $step > 0;
		return ", $sort should be between $low and $high" if $first < $low || $first > $high || $last < $low || $last > $high;
		return ", $sort range start exceeds end" if $first > $last;
		for (my $i = 0 + $first; $i <= $last; $i += $step) {
			push @req, $i;
		}
	}
	return ", $sort empty value" unless @req;
	if ($sunday7) {
		my %seen;
		@req = grep { !$seen{$_}++ } map { $_ == 7 ? 0 : $_ } @req;
	}
	$ref->{$sort} = \@req;
	return '';
}

# process the cronjobs
sub process
{
	my $now = $main::systime;
	return if $now-$lasttime < 1;
	
	my ($sec, $min, $hour, $mday, $mon, $wday);
	if ($use_localtime) {
		($sec, $min, $hour, $mday, $mon, $wday) = (localtime($now))[0,1,2,3,4,6];
	} else {
		($sec, $min, $hour, $mday, $mon, $wday) = (gmtime($now))[0,1,2,3,4,6];
	}

	# are we at a minute boundary?
	if ($min != $lastmin) {
		
		# Read changes before evaluating jobs, including a changed LOCALE.
		init();
		($sec, $min, $hour, $mday, $mon, $wday) =
			($use_localtime ? localtime($now) : gmtime($now))[0,1,2,3,4,6];

		$mon += 1;       # months otherwise go 0-11
		my $cron;
		foreach $cron (@crontab) {
			if ((!$cron->{min} || grep $_ eq $min, @{$cron->{min}}) &&
				(!$cron->{hour} || grep $_ eq $hour, @{$cron->{hour}}) &&
				(!$cron->{mday} || grep $_ eq $mday, @{$cron->{mday}}) &&
				(!$cron->{month} || grep $_ eq $mon, @{$cron->{month}}) &&
				(!$cron->{wday} || grep $_ eq $wday, @{$cron->{wday}})	){
				
				if ($cron->{cmd}) {
					my $s = $use_localtime ? "LOCALTIME" : "UTC"; 
					dbg("cron: $s $min $hour $mday $mon $wday -> doing '$cron->{cmd}'") if isdbg('cron');
					eval $cron->{cmd};
					LogDbg('cron', "DXCron::process: error in '$cron->{cmd}': $@") if $@;
				}
			}
		}
	}

	# remember when we are now
	$lasttime = $now;
	$lastmin = $min;
}

# 
# these are simple stub functions to make connecting easy in DXCron contexts
#

# is it locally connected?
sub connected
{
	my $call = uc shift;
	return DXChannel::get($call);
}

# is it remotely connected anywhere (with exact callsign)?
sub present
{
	my $call = uc shift;
	return Route::get($call);
}

# is it remotely connected anywhere (ignoring SSIDS)?
sub presentish
{
	my $call = uc shift;
	my $c = Route::get($call);
	unless ($c) {
		for (1..15) {
			$c = Route::get("$call-$_");
			last if $c;
		}
	}
	return $c;
}

# is it remotely connected anywhere (with exact callsign) and on node?
sub present_on
{
	my $call = uc shift;
	my $ncall = uc shift;
	my $node = Route::Node::get($ncall);
	return ($node) ? grep $call eq $_, $node->users : undef;
}

# is it remotely connected (ignoring SSIDS) and on node?
sub presentish_on
{
	my $call = uc shift;
	my $ncall = uc shift;
	my $node = Route::Node::get($ncall);
	my $present;
	if ($node) {
		$present = grep {/^\Q$call\E/ } $node->users;
	}
	return $present;
}

# last time this thing was connected
sub last_connect
{
	my $call = uc shift;
	return $main::systime if DXChannel::get($call);
	my $user = DXUser::get($call);
	return $user ? $user->lastin : 0;
}

# disconnect a locally connected thing
sub disconnect
{
	my $call =  shift;
	run_cmd("disconnect $call");
}

# start a connect process off
sub start_connect
{
	my $call = shift;
	# connecting is now done in one place - Yeah!
	run_cmd("connect $call");
}

# spawn any old job off
sub spawn
{
	my $line = shift;
	my $t0 = [gettimeofday];

	dbg("DXCron::spawn: $line") if isdbg("cron");
	my $fc = DXSubprocess->new();
	$fc->run(
			 sub {
				 my @res = `$line`;
#				 diffms("DXCron spawn 1", $line, $t0, scalar @res) if isdbg('chan');
				 return @res
			 },
			 sub {
				 my ($fc, $err, @res) = @_; 
				 if ($err) {
					 my $s = "DXCron::spawn: error $err";
					 dbg($s);
					 return;
				 }
				 for (@res) {
					 chomp;
					 dbg("DXCron::spawn: $_") if isdbg("cron");
				 }
				 diffms("by DXCron::spawn", $line, $t0, scalar @res) if isdbg('progress');
			 }
			);
}

sub spawn_cmd
{
	my $line = shift;
	my $t0 = [gettimeofday];

	dbg("DXCron::spawn_cmd run: $line") if isdbg('cron');
	my $fc = DXSubprocess->new();
	$fc->run(
			 sub {
				 ++$main::me->{_nospawn};
				 my @res = $main::me->run_cmd($line);
#				 diffms("DXCron spawn_cmd 1", $line, $t0, scalar @res) if isdbg('chan');
				 return @res;
			 },
			 sub {
				 my ($fc, $err, @res) = @_; 

				 if ($err) {
					 my $s = "DXCron::spawn_cmd: error $err";
					 dbg($s);
				 }
				 for (@res) {
					 chomp;
					 dbg("DXCron::spawn_cmd: $_") if isdbg("cron");
				 }
				 diffms("by DXCron::spawn_cmd", $line, $t0, scalar @res) if isdbg('progress');
			 }
			);
}

# do an rcmd to another cluster from the crontab
sub rcmd
{
	my $call = uc shift;
	my $line = shift;

	# can we see it? Is it a node?
	my $noderef = Route::Node::get($call);
	return  unless $noderef && $noderef->version;

	# send it 
	DXProt::addrcmd($main::me, $call, $line);
}

sub run_cmd
{
	my $line = shift;
	dbg("DXCron::run_cmd: $line") if isdbg('cron');
	my @in = $main::me->run_cmd($line);
	for (@in) {
		s/\s*$//;
		dbg("DXCron::cmd out: $_") if isdbg('cron');
	}
}

1;
__END__
