#!/usr/bin/env perl
#
# This is the DX cluster 'daemon'. It sits in the middle of its little
# web of client routines sucking and blowing data where it may.
#
# Hence the name of 'spider' (although it may become 'dxspider')
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
#

package main;

require 5.16.1;

use warnings;

use vars qw($root $is_win $systime $lockfn @inqueue $starttime $lockfn @outstanding_connects
			$zombies @listeners $lang $myalias @debug $userfn $clusteraddr
			$clusterport $mycall $decease $routeroot $me $reqreg $bumpexisting
			$allowdxby $dbh $dsn $dbuser $dbpass $do_xml $systime_days $systime_daystart
			$can_encode $maxconnect_user $maxconnect_node $idle_interval $log_flush_interval
			$broadcast_debug $yes $no $user_interval $debug_show_passwords
		   );

#$lang = 'en';					# default language
#$clusteraddr = '127.0.0.1';		# cluster tcp host address - used for things like console.pl
#$clusterport = 27754;			# cluster tcp port
#$yes = 'Yes';					# visual representation of yes
#$no = 'No';						# ditto for no
#$user_interval = 11*60;			# the interval between unsolicited prompts if no traffic

package main;

# set default paths, these should be overwritten by DXVars.pm
use vars qw($data $system $cmd $localcmd $userfn $clusteraddr $clusterport $yes $no $user_interval $lang $local_data);

$lang = 'en';                   # default language
$yes = 'Yes';                   # visual representation of yes
$no = 'No';                     # ditto for no
$user_interval = 11*60;         # the interval between unsolicited prompts if no traffic


# make sure that modules are searched in the order local then perl
BEGIN {
	umask 002;
	$SIG{'__WARN__'} = sub { warn $_[0] if $DOWARN };
			
	# take into account any local::lib that might be present
	eval {
		require local::lib;
	};
	unless ($@) {
#		import local::lib;
		import local::lib qw(/spider/perl5lib);
	} 

	# root of directory tree for this system
	$root = "/spider";
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};

	unshift @INC, "$root/perl5lib" unless grep {$_ eq "$root/perl5lib"} @INC;
	unshift @INC, "$root/perl";	# this IS the right way round!
	unshift @INC, "$root/local";

	# do some validation of the input
	die "The directory $root doesn't exist, please RTFM" unless -d $root;
	die "$root/local doesn't exist, please RTFM" unless -d "$root/local";
	die "$root/local/DXVars.pm doesn't exist, please RTFM" unless -e "$root/local/DXVars.pm";

	# create some directories
	mkdir "$root/local_cmd", 02774 unless -d "$root/local_cmd";

	# locally stored data lives here
	$local_data = "$root/local_data";
	mkdir $local_data, 02774 unless -d $local_data;
	mkdir "$local_data/tmp", 02774 unless -d "$local_data/tmp";
	$data = "$root/data";
	$system = "$root/sys";
	$cmd = "$root/cmd";
	$localcmd = "$root/local_cmd";
	$userfn = "$data/users";

	# Check for another running cluster and record our pid as one operation.
	# The flock is only held while doing that, so subprocesses never inherit it
	# and other programs use the file exactly as before.
	$lockfn = "$root/local_data/cluster.lck";       # lock file name
	{
		require Fcntl;
		require Errno;
		my $lfh;
		for (1..10) {
			open($lfh, '+>>', $lockfn) or die "Can't open Lockfile ($lockfn) $!";
			flock($lfh, Fcntl::LOCK_EX()) or die "Can't lock Lockfile ($lockfn) $!";
			# Native Windows stat results for handles and paths are not comparable here.
			# Keep the exclusive lock; retain the identity check on other platforms.
			last if $^O eq 'MSWin32';
			my @held = stat($lfh);
			my @named = stat($lockfn);
			last if @named && $held[0] == $named[0] && $held[1] == $named[1];
			close $lfh;			# removed while we were waiting for it
			undef $lfh;
		}
		die "Can't obtain Lockfile ($lockfn)\n" unless $lfh;
		seek($lfh, 0, 0);
		my $pid = <$lfh>;
		if ($pid) {
			chomp $pid;
			if (kill 0, $pid) {
				warn "Lockfile ($lockfn) and process $pid exist, another cluster running?\n";
				exit 1;
			} elsif ($! == Errno::EPERM()) {
				# it exists but belongs to someone else: never take over its data
				warn "Sysop: no permission to check process $pid in lockfile ($lockfn); the lockfile is kept.\n",
					"If no cluster is using this data, remove the lockfile and start again.\n";
				exit 1;
			}
		}
		truncate($lfh, 0) or die "Can't truncate Lockfile ($lockfn) $!";
		print $lfh "$$\n";
		close $lfh or die "Can't write Lockfile ($lockfn) $!";
	}

	$is_win = ($^O =~ /^MS/ || $^O =~ /^OS-2/) ? 1 : 0; # is it Windows?
	$systime = time;

	# copy across initial data files to data in "update mode" preserving mod times
	unless ($is_win) {
		my $initial = "$root/initial_data";
		if (!-d $data) {
			print STDERR "Initial data copy: destination directory $data is missing\n";
		} elsif (opendir(my $dh, $initial)) {
			my @source = map { "$initial/$_" } sort grep { !/^\./ } readdir $dh;
			closedir $dh;
			if (@source) {
				my $status = system('cp', '-up', '--', @source, $data);
				print STDERR "Initial data copy failed ($status): $initial -> $data\n" if $status != 0;
			} else {
				print STDERR "Initial data copy: no entries in $initial\n";
			}
		} else {
			print STDERR "Initial data copy: cannot open $initial: $!\n";
		}
	}
}


use DXVars;
use SysVar;

# order here is important - DXDebug snarfs Carp et al so that Mojo errors go into the debug log
use Mojolicious 7.26;
use Mojo::IOLoop;
$DOWARN = 1;

use Msg;
use IntMsg;
use Internet;
use Listeners;
use ExtMsg;
use AGWConnect;
use AGWMsg;
use DXLog;
use DXLogPrint;
use DXUtil;
use DXChannel;
use DXHealth;
use DXUser;
use DXM;
use DXCommandmode;
use DXProtVars;
use DXProtout;
use DXProt;
use DXMsg;
use DXCron;
use DXConnect;
use DXBearing;
use DXDb;
use DXHash;
use DXDupe;
use Script;
use Prefix;
use Spot;
use Bands;
use Keps;
use Minimuf;
use Sun;
use Geomag;
use CmdAlias;
use Filter;
use AnnTalk;
use BBS;
use WCY;
use BadWords;
use DXTimer;
use Route;
use Route::Node;
use Route::User;
use Editable;
use Mrtg;
use USDB;
use UDPMsg;
use QSL;
use DXXml;
use DXSql;
use IsoTime;
use BPQMsg;

use DXCIDR;
use DXDebug;

use Web;
use RBN;

use Data::Dumper;
use IO::File;
use Sys::Hostname;
use Fcntl ':flock';
use POSIX ":sys_wait_h";

use strict;

use Local;

$lang //= 'en';					# default language
$clusteraddr //= '127.0.0.1';   # cluster tcp host address - used for things like console.pl
$clusterport //= 27754;			# cluster tcp port
$yes //= 'Yes';					# visual representation of yes
$no //= 'No';				    # ditto for no
$user_interval //= 11*60;		# the interval between unsolicited prompts if no traffic

@inqueue = ();					# the main input queue, an array of hashes
$systime = 0;					# the time now (in seconds)
$starttime = 0;                 # the starting time of the cluster
@outstanding_connects = ();     # list of outstanding connects
@listeners = ();				# list of listeners
$reqreg = 0;					# 1 = registration required, 2 = deregister people
$bumpexisting = 1 unless defined $bumpexisting;	# 1 = allow new connection to disconnect old, 0 - don't allow it
$debug_show_passwords = 0 unless defined $debug_show_passwords;	# 1 = chan debug shows password input (local debug only, never rebroadcast)
our $dxssh_manager;              # optional managed SSH listener
our $allowmultiple = $main::allowmultiple // 0;				# This is used in conjunction with $bumpexisting, in a rather weird way.
our $min_reconnection_rate = $main::min_reconnection_rate // 5*60;		# minimum value of seconds between connections per user to allow co-existing users
our $max_ssid = $main::max_ssid // 15;					# highest ssid to be searched for a spare one on multiple connections

# If $allowmultiple > 0 and the $reconnection_rate is some value of seconds
# based on the average connection time calculated from the $user->conntimel entries / frequency is
# less than $reconnection_rate then we assume that there is more than one device (probably HRD) trying
# to connect "at once". In which case we probe for a spare SSID for a user callsign to allow up to 
# $allowmultiple connections per callsign. 

$allowdxby = 0 unless defined $allowdxby;					# 1 = allow "dx by <othercall>", 0 - don't allow it
$maxconnect_user = 12 unless defined $maxconnect_user;			# the maximum no of concurrent connections a base callsign can have on the cluster at a time
                                                    # NOTE: this IGNORES SSIDs which are stripped off. 
$maxconnect_node = 0 unless defined $maxconnect_node;			# Ditto but for nodes. In either case if a new incoming connection
								# takes the no of references in the routing table above these numbers
								# then the connection is refused. This only affects INCOMING connections.
$idle_interval = 0.500 unless defined $idle_interval;	        # the wait between invocations of the main idle loop processing.
$log_flush_interval = 2 unless defined $log_flush_interval;		# interval to wait between log flushes

our $ending = 0;					# signal that we are ending;
our $exit_status = 0;				# status that cease() exits with
our $broadcast_debug;			# allow broadcasting of debug info down "enhanced" user connections
our $clssecs;					# the amount of cpu time the DXSpider process have consumed
our $cldsecs;					# the amount of cpu time any child processes have consumed
our $allowslashcall;			# Allow / in connecting callsigns (ie PA0/G1TLH, or even PA0/G1TLH/2) 

our @localhost_names = qw(127.0.0.1 ::1); # all ip addresses that will need to be aliased below (ipv4 or ipv6)

our $localhost_alias_ipv4;		# these are the IPV4 & 6 aliases for localhost connected clients
our $localhost_alias_ipv6;		# for things (PC92, PC61 etc) that expose IP addresses. These *may*
                                # be set by Msg.pm stuff if they are left undefined but, if you need
                                # certanty then set/var them in the startup file.

our $save_route_cache;			# save and restore route cache on restart. Probably only useful for G1TLH testing
our $local_ipaddr;
our $io_disconnected;
our $tmlinterval = 30;	        # if there are connection attempts within this interval then start the login delay process
our $tmladd = 60;		        # Add this value to $user->nextlogin
our $tmlgeometric = 0;	        # Rather than add  linearly, add ($user->nextlogin + $tmladd) * 2 instead
our $tmlmaxdelay = 3600; 		# don't allow the delay to get beyond (default) 1 hour

our %tmlinplay;					# callsigns with an active TML deadline
our %tmlrecent;                 # recent completed local sessions, not DXUser connlist

 
use vars qw($version $subversion $build $gitversion $gitbranch);

# send a (admin) message / snottogram to a connected callsign 
# send a message to call on conn and disconnect
sub already_conn
{
	my ($conn, $call, $mess) = @_;

	dbg("already_conn nextlogin $call $mess") if isdbg('new');
	$conn->disable_read(1);
	dbg("-> D $call $mess disconnecting") if isdbg('chan');
	$conn->send_now("D$call|$mess");
	$conn->sleep(2);
	$conn->disconnect;
}

# handle incoming messages
sub new_channel
{
	my ($conn, $msg) = @_;
	# A rejected admission must not be re-entered by queued input.
	return if $conn->{disconnecting} || $conn->{disable_read};
	my ($sort, $call, $line) = DXChannel::decode_input(0, $msg);
	return unless defined $sort;

	dbg("new_channel sort: $sort, call: $call, line: $line") if isdbg('new') && isdbg('chan');

	my ($dxchan, $user);

	# check for bad IP addresses
	my $host = $conn->peerhost;
	unless ($conn->isa('IntMsg')) {
		# VPN provenance is checked independently; the generic union is unchanged.
		my $vpn = DXCIDR::find_vpn($host);
		if ($vpn || DXCIDR::find($host)) {
			eval { DXHealth::connection_badip($call); 1 };
			if ($vpn) {
				LogDbg('*', "$call on $host is from badip.vpn, disconnected");
				# D frame follows the existing admission message convention.
				# Explicit UTF-8 bytes keep the socket write byte-oriented.
				eval { $conn->send_now("D$call|Sorry, we don\xE2\x80\x99t accept connections from VPNs, goodbye"); 1 };
			} else {
				LogDbg('*', "$call on $host is from a badip $host, disconnected");
			}
			$conn->disconnect;
			return;
		}
	}
	
    # Console (IntMsg) duplicate admission. Unlike ExtMsg, console.pl
    # sends an A frame directly and has no telnet password state machine.
    # Only the already-trusted local internal connection can negotiate.
    if ($conn->isa('IntMsg') && $conn->{session_console_pending}) {
        my $pending = $conn->{session_console_pending};
        if ($sort eq 'I' && $call eq $pending->{call}) {
            # console.pl sends setup commands immediately after its A frame;
            # they are not responses to the takeover question.
            return if $line =~ m{^set/(?:page|nobeep)\b}i;
            my $yes = $line =~ /^\s*(?:Y|YES)\s*$/i;
            delete $conn->{session_console_pending};
            Mojo::IOLoop->remove($pending->{timer}) if defined $pending->{timer};
            if ($yes && DXChannel::get($call) &&
                DXChannel::get($call) == $pending->{old}) {
                $conn->{session_takeover_verified} = 1;
                $conn->{session_takeover_target} = $pending->{old};
                LogDbg('*', "$call console takeover confirmed");
                return new_channel($conn, $pending->{admission});
            }
            already_conn($conn, $call,
                         "Existing session preserved. Console connection cancelled.");
            return;
        }
        return; # no other commands are accepted while negotiating
    }

    if ($conn->isa('IntMsg') && $sort eq 'A' && !is_webcall($call) && !$conn->{session_takeover_verified}) {
        my $ncall = normalise_call($call);
        my $old = DXChannel::get($ncall);
        my $peer = $conn->peerhost || '';
        if ($old && $old->is_user &&
            ($peer eq '127.0.0.1' || $peer eq '::1')) {
            $conn->{session_console_pending} = {
                call => $ncall, old => $old, admission => $msg
            };
            my $pending = $conn->{session_console_pending};
            $conn->send_now("I$ncall|Another session for $ncall is already connected. Disconnect the existing session and continue? (Y/N):");
            $pending->{timer} = Mojo::IOLoop->timer(60 => sub {
                return unless $conn->{session_console_pending} &&
                              $conn->{session_console_pending} == $pending;
                delete $conn->{session_console_pending};
                already_conn($conn, $ncall, 'Session takeover timed out. Existing session preserved.');
            });
            return;
        }
    }

	if (is_webcall($call) && $conn->isa('IntMsg')) {
		my $newcall = find_next_webcall();
		unless ($newcall) {
			already_conn($conn, $call, "Maximum no of web connected connects ($Web::maxssid) exceeded");
			return;
		}

		#		$call = base_call($newcall);
		$call = $newcall;
				
		$user = DXUser::get_current($call);
		unless ($user) {
			$user = DXUser->new($call);
			$user->sort('W');
			$user->wantbeep(0);
			$user->name('web');
			$user->qth('on the web');
			$user->homenode($main::mycall);
			$user->lat($main::mylatitude);
 			$user->long($main::mylongitude);
			$user->qra($main::mylocator);
		}
		$user->startt($systime);	
		$conn->conns($call);
		$dxchan = Web->new($call, $conn, $user);
		$dxchan->enhanced(1);
		$dxchan->ve7cc(1);
		$msg =~ s/^A#WEB\|/A$call|/;
		$conn->send_now("C$call");
	} else {
		# "Normal" connections

		# Count every normal incoming login attempt before validation/throttling.
		eval { DXHealth::connection_attempt($call); 1 };

		# normalise calls like G1TST-0/G1TST-00/G1TST-01 to G1TST and G1TST-1 respectively
		my $ncall = normalise_call($call);
		if ($call ne $ncall) {
			LogDbg('*', "new_channel login invalid $call converted to $ncall");
			$msg =~ s/$call/$ncall/;
			$call = $ncall;
		}
		# is it a valid callsign (in format)?
		unless ($call !~ /^Q/i && is_callsign($call)) {
       		already_conn($conn, $call, DXM::msg($lang, "illcall", $call));
			return;
		}

		my $basecall = $call;
		$basecall =~ s/-\d+$//;	# remember this for later multiple user processing, it's used for other stuff than checking lockout status

		# is he locked out ?
		my $lock;
		$conn->conns($call);
		$user = DXUser::get_current($call);
		if ($user) {
			# make sure we act on any locked status that the actual incoming call has.
			$lock = $user->lockout if exists $user->{lockout};
		}
		
		if ($basecall ne $call && !defined $lock) {
			# if there isn't a SSID on the $call, then try the base
			my $luser = DXUser::get_current($basecall);
			$lock = $luser->lockout if $luser;
		}
		
		# now deal with the lock
		if ($lock) {
			LogDbg('*', "$call on $host is locked out, disconnected");
#			already_conn($call, "$call on $host is locked out, disconnected");
			$conn->disconnect;
			return;
		}

		# Do the same sort of thing for "badspotters"
		# Note: we are treating "badspotters" as "badusers" as well.
		my $buser = $user || DXUser::get_current($basecall);
		if ($buser && $buser->is_user ) {
			if ($DXProt::badspotter->in($call) || $DXProt::badspotter->in($basecall)) {
				LogDbg('*', "$call on $host is in badspotter, disconnected");
				$conn->disconnect;
				return;
			}
		} elsif ($buser  && $buser->is_node) {
			# And also badnodes....
			if ($DXProt::badnode->in($call) || $DXProt::badnode->in($basecall)) {
				LogDbg('*', "$call on $host is in badnode, disconnected");
				$conn->disconnect;
				return;
			}
		} else {
			# dunno, could be anyone, but if they are in my little lists then Byyyeeeee
				if ($DXProt::badspotter->in($call) || $DXProt::badspotter->in($basecall)) {
					LogDbg('*', "$call on $host is in badspotter, disconnected");
					$conn->disconnect;
					return;
				}
				if ($DXProt::badnode->in($call) || $DXProt::badnode->in($basecall)) {
					LogDbg('*', "$call on $host is in badnode, disconnected");
					$conn->disconnect;
					return;
			}
		}

	   
        # Consume the external login marker; never trust a raw A frame.
        my $external_login = delete $conn->{session_external_login};
        my $external_takeover = $conn->isa('ExtMsg') && !$conn->{outgoing} &&
            $sort eq 'A' && defined($external_login) && $external_login eq $call &&
            (!$main::passwdreq && !($user && $user->passwd) || $conn->{usedpasswd});

        # A confirmed local-console takeover is not an ordinary reconnect.
        # Bind the exception to the exact still-current human channel.
        my $takeover = $conn->isa('IntMsg') &&
            (($conn->peerhost || '') eq '127.0.0.1' || ($conn->peerhost || '') eq '::1') &&
            $conn->{session_takeover_verified} && $conn->{session_takeover_target} &&
            DXChannel::get($call) && DXChannel::get($call) == $conn->{session_takeover_target} &&
            DXChannel::get($call)->is_user;

        # Only the configured privileged SYSOP on the trusted internal
        # loopback listener may bypass rapid reconnect throttling.
        my $local_sysop_console = $conn->isa('IntMsg') &&
            ($conn->{sort} || '') eq 'Incoming' && $sort eq 'A' &&
            ($host eq '127.0.0.1' || $host eq '::1') &&
            (($conn->sockhost || '') eq '127.0.0.1' || ($conn->sockhost || '') eq '::1') &&
            $line =~ /^local(?:\s|$)/ && $call eq $myalias &&
            $user && $user->is_user && ($user->priv || 0) == 9;

		# Local channel already using this call and the spare-SSID decision for it.
		# Computed once, before TML: the TML exemption and the duplicate handling
		# below use the same result, so the two cannot diverge. Nothing is written.
		$dxchan = DXChannel::get($call);
		my $newcall = $call;
		my ($replace, $dup_reject, $replace_operational);
		if ($dxchan) {
			# SSH keeps the exact authenticated call: it never receives a spare SSID.
			if (!$takeover && $allowmultiple && $user && $user->is_user && ($conn->{csort} || '') ne 'ssh') {
				# determine whether we are a candidate, have we flip-flopped frequently enough?
				my @lastconns;
				@lastconns = @{$user->connlist} if $user->connlist;
				my $allow = 0;
				if (@lastconns >= $DXUser::maxconnlist) {
					$allow = $lastconns[-1]->[0] - $lastconns[0]->[0] < $min_reconnection_rate;
				}
				# search for a spare ssid
			L1:	for (my $count = $call =~ /-\d+$/?0:1; $allow && $count < $allowmultiple; ) { # remember we have one call already
					my $lastid = 1;
					for (; $lastid < $max_ssid && $count < $allowmultiple; ++$lastid) {
						my $chan = DXChannel::get("$basecall-$lastid");
						if ($chan) {
							++$count;
							next;
						}
						# we have a free call-ssid, save it
						$newcall = "$basecall-$lastid";
						last L1;
					}
				}
			}
			# An operational user session: connected, not closing, past start() (state
			# is no longer the initial 0) and authenticated by its own transport:
			# telnet (ExtMsg) needs no password or used it; AX.25 identifies by call
			# alone; the internal console port (IntMsg) has no password dialogue.
			my $econn = $dxchan->conn;
			my $operational = $user && $user->is_user && $dxchan->is_user &&
				ref $econn && !$dxchan->{disconnecting} && $dxchan->{state} &&
				($econn->{usedpasswd} || (!$main::passwdreq && !$user->passwd) ||
				 !$econn->isa('ExtMsg') || ($econn->{csort} || '') eq 'ax25');
			# An explicit, verified console takeover replaces the session. A completed
			# external (telnet) login replaces a session that is not operational, and
			# an operational one only when $bumpexisting allows a new connection to
			# disconnect the old (the historical default). Otherwise the operational
			# session is preserved and the duplicate is rejected.
			my $console_replace = $takeover && $conn->{session_takeover_target} == $dxchan;
			my $bump = !$console_replace && $external_takeover && $dxchan->is_user &&
				$user && $user->is_user && ($bumpexisting || !$operational);
			$replace = $console_replace || $bump;
			# Only the replacement of an OPERATIONAL session allowed by $bumpexisting:
			# its close must not be recorded as a quick TML cycle.
			$replace_operational = $bump && $operational && $bumpexisting;
			# A user attempt that will be rejected as a plain duplicate: same full
			# call, no other SSID, no replacement, existing session operational.
			$dup_reject = $operational && $call eq $newcall && !$replace;
		}

		# TML observes completed local channels only. DXUser connlist also
		# records network presence/IP history and is not a local login counter.
		# A duplicate that is rejected without disturbing the live session is not
		# an admission attempt: it neither counts nor extends or creates a penalty.
		if ($tmlinterval && $user && !$takeover && !$local_sysop_console && !$dup_reject) {
			my $nextlogin = $user->{nextlogin} || 0;
			my $atmax = $user->{nextloginatmax} || 0;
			my $recent = $tmlrecent{$call} || [];
			my $n = @$recent;
			my $firstconn = $n ? $recent->[0][0] : 0;
			my $lastconn = $n ? $recent->[-1][1] : 0;
			dbg(sprintf "$call on $host nextlogin: next: %s atmax: %s no conns: $n start: %s last in: %s", htime($nextlogin), htime($atmax), htime($firstconn), htime($lastconn)) if isdbg('chan');

			if ($nextlogin > $systime) {
				if ($atmax == $nextlogin && $atmax) {
					# At the cap, retries neither extend the deadline nor write history.
					$tmlinplay{$call} = $nextlogin;
					my $diff = $systime - $nextlogin;
					dbg(sprintf "$call on $host nextlogin max $call nextlogin %s still greater than systime %s ($diff secs), disconnect and wait", htime($nextlogin), htime($systime)) if isdbg('chan');
					eval { DXHealth::connection_rapid_throttled($call); 1 };
					if ($conn->isa('IntMsg')) {
						already_conn($conn, $call, "Login delayed until " . htime($nextlogin));
					} else {
						$conn->disconnect;
					}
					return;
				}
				my $l = $nextlogin - $systime;
				$l = ($tmlgeometric ? $l * 2 : $l) + $tmladd + $tmlinterval;
				$l = $tmlmaxdelay if $l >= $tmlmaxdelay;
				$user->{nextlogin} = $systime + $l;
				$user->{nextloginatmax} = $l >= $tmlmaxdelay ? $user->{nextlogin} : 0;
				dbg(sprintf "$call on $host nextlogin \$nextlogin > \$systime  $call nextlogin: %s systime: %s", htime($nextlogin), htime($systime)) if isdbg('chan');
				$tmlinplay{$call} = $user->{nextlogin};
				$user->put(preserve_lastseen => 1);
				eval { DXHealth::connection_rapid_throttled($call); 1 };
				LogDbg('*', sprintf("$call on $host nextlogin \$nextlogin > \$systime $call logging in too quickly, banned for $l seconds until %s CLOSING", htime($user->{nextlogin})));
				already_conn($conn, $call, "new_channel nextlogin $call on $host is not allowed to login for another $l secs, disconnected");
				return;
			}

			dbg(sprintf "$call on $host nextlogin $call lastconns: $n nextlogin: %s systime: %s", htime($nextlogin), htime($systime)) if isdbg('chan');
			if ($DXUser::maxconnlist > 0 && $n >= $DXUser::maxconnlist) {
				# Keep the original first-start to last-end criterion and quiet interval.
				my $diff = $lastconn - $firstconn;
				dbg(sprintf "$call on $host nextlogin check connlist $call nextlogin: %s first: %s last: %s av: $diff tmlinterval: $tmlinterval systime: %s", htime($nextlogin), htime($firstconn), htime($lastconn)) if isdbg('chan');
				if ($diff >= 0 && $diff < $tmlinterval && $systime >= $lastconn && $systime - $lastconn < $tmlinterval) {
					my $l = $diff + $tmlinterval;
					$l = $tmlmaxdelay if $l >= $tmlmaxdelay;
					$user->{nextlogin} = $systime + $l;
					$user->{nextloginatmax} = $l >= $tmlmaxdelay ? $user->{nextlogin} : 0;
					$tmlinplay{$call} = $user->{nextlogin};
					delete $tmlrecent{$call}; # these completed sessions have been penalised
					$user->put(preserve_lastseen => 1);
					eval { DXHealth::connection_rapid_throttled($call); 1 };
					LogDbg('*', sprintf("$call on $host nextlogin $call  tmlinterval: $tmlinterval secs diff: $diff secs login delayed for $l secs till %s CLOSING", htime($user->{nextlogin})));
					if ($conn->isa('IntMsg')) {
						already_conn($conn, $call, "Login delayed until " . htime($user->{nextlogin}));
					} else {
						$conn->disconnect;
					}
					return;
				}
			}
		}
		

		# A locally routed user without a DXChannel is a logical web
		# presence. DXUser is persistent identity, not online presence.
		# Check before creating the telnet channel. Remote routes are
		# not children of routeroot and must not be rejected here.
		if ($main::routeroot->is_user($call) && !DXChannel::get($call)) {
			LogDbg('*', "$call on $host already connected through local Web, disconnected");
			already_conn($conn, $call, DXM::msg($lang, 'conother', $call, $main::mycall));
			return;
		}

		# set up the basic channel info for "Normal" Users
		# is there one already connected to me - locally?
		# ($dxchan, $newcall and $replace were computed before the TML check)
		if ($dxchan) {
			my $existing_host = (ref $dxchan->conn ? $dxchan->conn->peerhost : "") || "local";
			my $new_host = $conn->peerhost;
			if ($user && $user->is_node) {
				already_conn($conn, $call, DXM::msg($lang, 'conother', $call, $main::mycall));
				return;
			}
			# (the spare-SSID search now runs before the TML check)

			# handle "normal" (non-multiple) connections in the existing way
			if ($call eq $newcall) {
				# Console confirmation or completed external login only.
				# Preserve node channels and normal multiple-SSID admission.
				if ($replace) {
                    # Check the projected connection count before eviction.
                    if ($conn->{sort} && $conn->{sort} =~ /^I/) {
                        my ($count, @calls) = Route::basecall_no($call);
                        --$count if $main::routeroot->is_user($call);
                        my $m = $maxconnect_user;
                        if ($user) { my $um = $user->maxconnect; $m = $um if defined $um; }
                        if ($m && $count > $m + $allowmultiple) {
                            already_conn($conn, $call, DXM::msg($lang, 'contomany', $call, $m, join(' ', @calls)));
                            return;
                        }
                    }
					delete $conn->{session_takeover_verified};
					delete $conn->{session_takeover_target};
					LogDbg('*', "existing $call on $existing_host session takeover from $new_host accepted");
					# Web::UserChannel recognises the original text as a replacement reason.
					if ($dxchan->isa('Web::UserChannel')) {
						$dxchan->send_now('D', "Another authenticated session for $call has replaced this connection.");
					} else {
						$dxchan->send_now('D', "Another authenticated session for $call ($new_host) has replaced this connection ($existing_host).");
					}
					# The close of an operational session replaced under $bumpexisting is
					# not a quick login cycle: do not feed it to the TML history.
					delete $dxchan->{tml_counted_call} if $replace_operational;
					$dxchan->disconnect;
                    if (DXChannel::get($call) || $main::routeroot->is_user($call)) {
                        LogDbg('*', "$call session takeover: old session release incomplete");
                        already_conn($conn, $call, 'Existing session could not be released. Connection cancelled.');
                        return;
                    }
				} else {
					LogDbg('duplogin', "$call on $existing_host - duplicate login from $new_host rejected; existing channel preserved") if isdbg('duplogin');
					already_conn($conn, $call, "Another session on $existing_host for $call from $new_host is already connected. Existing session preserved.");
					return;
				}
			}

			# make sure that the conn has the (possibly) new callsign
			$conn->conns($newcall);
			$msg =~ s/$call/$newcall/;
		}

		# (fairly) politely disconnect people that are connected to too many other places at once
		if ($conn->{sort} && $conn->{sort} =~ /^I/ ) {
			my ($callcount, @calls) = Route::basecall_no($call);
			my $m = $maxconnect_user;;
			if ($user && $user->is_node  ) {
			    $m = $maxconnect_node;
			} elsif ($user) {
			    # the user's own limit when defined, as Web.pm does; the system default otherwise
			    my $um = $user->maxconnect;
			    $m = $um if defined $um;
			}
			if ($m && $callcount > $m+$allowmultiple) {
				LogDbg('*', "$call has too many connections ($callcount > $m) disconnected");
				DXHealth::connection_too_many($call, eval { $conn->peerhost } || '', $m, $callcount);
				already_conn($conn, $call, DXM::msg($lang, 'contomany', $call, $m, join(' ', @calls)));
				return;
			}
		}
		
		if ($user) {
			unless ($user->{lang}) {
				$user->{lang} = $main::lang; # to autoupdate old systems
				$user->put;
			}
			$user->get_current($call);       # make sure we have the latest one
		} else {
			$user = DXUser->new($call);
		}

		# create the channel
		# NOTE we are SHARING the same $user if $allowmultiple is > 1
		
		$user->startt($systime); # mark the start time of this connection
		if ($user->is_node) {
			$dxchan = DXProt->new($call, $conn, $user);	
		} elsif ($user->is_rbn) {
			$dxchan = RBN->new($newcall, $conn, $user);
		} elsif ($user->is_user) {
			$dxchan = DXCommandmode->new($newcall, $conn, $user);
			# Store the admission decision on the actual accepted channel.
			$dxchan->{tml_local_sysop_console} = 1 if $local_sysop_console && $newcall eq $myalias;
		} else {
			die "Invalid sort of user on $call = $sort";
		}
		# Only a normal admitted channel may contribute a completed TML session.
		# Keep the original admission identity (before multiple-SSID allocation).
		$dxchan->{tml_admission_call} = $call unless $local_sysop_console;
		# Reaching this point means the incoming normal connection was accepted
		# and a real DXSpider channel was constructed.
		eval { DXHealth::connection_incoming_success($newcall); 1 };
	}
	

	# set callbacks
	$conn->set_error(sub {my $err = shift; LogDbg('*', "Comms error '$err' received for call $dxchan->{call}"); $dxchan->disconnect(1);});
	$conn->set_on_eof(sub {$dxchan->disconnect});
	$conn->set_rproc(sub {my ($conn,$msg) = @_; $dxchan->rec($msg);});
	if ($sort eq 'W') {
		$dxchan->enhanced(1);
		$dxchan->sort('W');
	}
	$dxchan->rec($msg);
}

# Called once when an admitted, started local channel disconnects.
sub tml_note_disconnect
{
	my ($call, $started) = @_;
	return unless $tmlinterval && $DXUser::maxconnlist > 0 && defined $started && $started <= $systime;
	my $recent = $tmlrecent{$call} ||= [];
	@$recent = () if @$recent && $systime - $recent->[-1][1] >= $tmlinterval;
	push @$recent, [$started, $systime];
	shift @$recent while @$recent > $DXUser::maxconnlist;
}

sub clear_tml_stuff
{
	# called by per_5sec() below
	# Keep only recent local histories in memory; no database scan is needed.
	for my $call (keys %tmlrecent) {
		my $recent = $tmlrecent{$call};
		delete $tmlrecent{$call} if !$tmlinterval || !@$recent || $systime - $recent->[-1][1] >= $tmlinterval;
	}
	
	# handle clearing out of tml stuff
	foreach my $call (keys %tmlinplay) {
		my $t = $tmlinplay{$call};
		if ($t > 0 && $t <= $systime) {
			my $user = DXUser::get_current($call);
			unless ($user) {
				# the user record has gone: drop the obsolete entry (debug only, once)
				dbg("clear_tml_stuff: $call has no user record, entry removed") if isdbg('chan');
				delete $tmlinplay{$call};
				next;
			}
			# The SYSOP may have set an unrelated later deadline.
			if (($user->{nextlogin} || 0) > $systime) {
				delete $tmlinplay{$call};
				next;
			}
			my $nextpossible = $systime;
			LogDbg('*', sprintf("clear_tml_stuff: $call with nextlogin at %s cleared at %s next possible at %s", htime($user->nextlogin), htime($systime), htime($nextpossible)) );
			$user->{nextlogin} = 0;
			$user->{nextloginatmax} = 0;
			$user->put(preserve_lastseen => 1);
			delete $tmlinplay{$call};
		} else {
		#	dbg(sprintf "nextlogin call: $call time: %s atmax: %s", htime($user->{nextlogin} || 0), htime($user->{nextuseratmax} || 0)) if isdbg('chan');
		}
	}		
}


sub login
{
	return \&new_channel;
}

my $ceasing;

# cease running this program, close down all the connections nicely
sub cease
{
	my $dxchan;

	cluck("ceasing") if $ceasing; 
	
	return if $ceasing++;

	dbg("DXSpider Ceasing");
	
	unless ($is_win) {
		$SIG{'TERM'} = 'IGNORE';
		$SIG{'INT'} = 'IGNORE';
	}

	dbg("DXSpider Ending $ending");

	unless ($io_disconnected++) {

		# disconnect users
		foreach $dxchan (DXChannel::get_all_users) {
			$dxchan->disconnect;
		}

		# disconnect nodes
		foreach $dxchan (DXChannel::get_all_nodes) {
			next if $dxchan == $main::me;
			$dxchan->disconnect(2);
		}
		$main::me->disconnect;
	}
	if (defined &Local::finish) {
		eval {
			Local::finish();   # end local processing
		};
		dbg("Local::finish error $@") if $@;
	}


	# disconnect AGW
	AGWMsg::finish();
	BPQMsg::finish();

	# disconnect UDP customers
	UDPMsg::finish();

	# end everything else
	QSL::finish();
	RBN::finish();
	DXDupe::finish();

	# close all databases
	DXDb::closeall();

		# Write route cache
	Route::write_cache() if $save_route_cache;
	
	$dxssh_manager->stop if $dxssh_manager;
	# close all listeners
	foreach my $l (@listeners) {
		$l->close_server;
	}

	Mojo::IOLoop->stop_gracefully if --$ending <= 0;

	DXUser::finish();

	LogDbg('cluster', "DXSpider v$version build $build (git: $gitbranch/$gitversion) using perl $^V on $^O ended");
	dbg("bye bye everyone - bye bye");
	dbgclose();
	Logclose();

	unlink $lockfn;
	exit($exit_status || 0);
}

# the reaper of children
sub reap
{
	my $cpid;
	while (($cpid = waitpid(-1, WNOHANG)) > 0) {
		my $status = $?;
		dbg("cpid: $cpid") if isdbg('reap');
#		Msg->pid_gone($cpid);
		$dxssh_manager->reaped($cpid, $status) if $dxssh_manager;
		$zombies-- if $zombies > 0;
	}
	dbg("cpid: $cpid") if isdbg('reap');
}

# this is where the input queue is dealt with and things are dispatched off to other parts of
# the cluster

sub uptime
{
	my $t = $systime - $starttime;
	my $days = int $t / 86400;
	$t -= $days * 86400;
	my $hours = int $t / 3600;
	$t -= $hours * 3600;
	my $mins = int $t / 60;
	return sprintf "%d %02d:%02d", $days, $hours, $mins;
}

sub AGWrestart
{
	AGWMsg::init(\&new_channel);
}

sub setup_start
{
	#############################################################
	#
	# The start of the main line of code
	#
	#############################################################

	chdir $root;
	
	$starttime = $systime = time;
	$systime_days = int ($systime / 86400);
	$systime_daystart = $systime_days * 86400;
	$lang = 'en' unless $lang;

	unless ($DB::VERSION) {
		$SIG{INT} = $SIG{TERM} = \&cease;
	}

	# open the debug file, set various FHs to be unbuffered
	dbginit(undef, $broadcast_debug ? \&DXCommandmode::broadcast_debug : undef);
	foreach (@debug) {
		dbgadd($_);
	}
	STDOUT->autoflush(1);

	# log our path
	dbg "Perl path: " . join(':', @INC);
	
	# try to load Encode and Git
	{
		local $^W = 0;
		my $w = $SIG{__DIE__};
		$SIG{__DIE__} = 'IGNORE';
		eval { require Encode; };
		unless ($@) {
			import Encode;
			$can_encode = 1;
		}

		$gitbranch = 'none';
		$gitversion = 'none';
		
		# determine the real Git build number and branch
		my $desc;
		eval {$desc = `git --git-dir=$root/.git describe --long --abbrev=8`};
		if (!$@ && $desc) {
			my ($v, $s, $b, $g) = $desc =~ /^([\d\.]+)(?:\.(\d+))?-(\d+)-g([0-9a-f]+)/;
			$version = $v;
			my $subversion = $s || 0; # not used elsewhere
			$build = $b || 0;
			$gitversion = "$g\[r]";
		}
		if (!$@) {
			my @branch;

			eval {@branch = `git --git-dir=$root/.git branch`};
			unless ($@) {
				for (@branch) {
					my ($star, $b) = split /\s+/;
					if ($star eq '*') {
						$gitbranch = $b;
						last;
					}
				}
			}
		}

		$SIG{__DIE__} = $w;
	}

	unless ($is_win) {
		$SIG{HUP} = 'IGNORE';
		$SIG{CHLD} = sub { $zombies++ };

		$SIG{PIPE} = sub { 	dbg("Broken PIPE signal received"); };
		$SIG{IO} = sub { 	dbg("SIGIO received"); };
		$SIG{WINCH} = $SIG{STOP} = $SIG{CONT} = 'IGNORE';
		$SIG{KILL} = 'DEFAULT';	# as if it matters....

		# catch the rest with a hopeful message
		for (keys %SIG) {
			if (!$SIG{$_}) {
				#		dbg("Catching SIG $_") if isdbg('chan');
				$SIG{$_} = sub { my $sig = shift;	DXDebug::confess("Caught signal $sig");  };
			}
		}
	}


	# banner
	my ($year) = (gmtime)[5];
	$year += 1900;
	LogDbg('cluster', "DXSpider v$version build $build (git: $gitbranch/$gitversion) using perl $^V on $^O started");
	LogDbg('cluster', "Copyright (c) 1998-$year Dirk Koopman G1TLH");
	LogDbg('cluster', "Capabilities: ve7cc rbn");

	# prime some signals
	unless ($DB::VERSION) {
		$SIG{INT} = $SIG{TERM} = sub { $ending = 3; };
	}


	# setup location of motd & issue
	localdata_mv($motd);
	$motd = localdata($motd);
	localdata_mv("issue");

	# Install new DXReg template defaults without overwriting local customisations.
	localdata_cp_missing("reg_templates");

	# try to load XML::Simple
	DXXml::init();


	# load Prefixes
	dbg("loading prefixes ...");
	dbg(USDB::init());
	my $r = Prefix::init();
	confess $r if $r;

	# load band data
	dbg("loading band data ...");
	Bands::load();

	# initialise User file system
	dbg("loading user file system ...");
	DXUser::init(4);			# version 4 == json format

	Filter::init();				# doesn't do much, but has to be done


	# look for the sysop and the alias user and complain if they aren't there
	{
		die "\$myalias \& \$mycall are the same ($mycall)!, they must be different (hint: make \$mycall = '${mycall}-2';). Oh and don't forget to rerun create_sysop.pl!" if $mycall eq $myalias;
		my $ref = DXUser::get($mycall);
		die "\$mycall missing, run the create_sysop.pl script and please RTFM" unless $ref && $ref->priv == 9;
		my $oldsort = $ref->sort;
		if ($oldsort ne 'S') {
			$ref->sort('S');
			dbg("Resetting node type from $oldsort -> DXSpider ('S')");
		}
		$ref = DXUser::get($myalias);
		die "\$myalias missing, run the create_sysop.pl script and please RTFM" unless $ref && $ref->priv == 9;
		$oldsort = $ref->sort;
		if ($oldsort ne 'U') {
			$ref->sort('U');
			dbg("Resetting sysop user type from $oldsort -> User ('U')");
		}
	}

	# make sure that mycall, myalias and homenode are upper case;
	my $flag = 0;
	if ($mycall =~ /[a-z]/) {
		LogDbg('err', "\$mycall '$mycall' contains lower case letters, correcting");
		$mycall = uc $mycall;
		++$flag;
	}
	if ($myalias =~ /[a-z]/) {
		LogDbg('err', "\$myalias '$myalias' contains lower case letters, correcting");
		$myalias = uc $myalias;
		++$flag;
	}
	if ($flag) {
		LogDbg('err', "DXVars.pm has $flag errors. See above. Please edit DXVars.pm to correct");
		sleep 10;
	}
	
	# read any route cache there might be
	Route::read_cache() if $save_route_cache;
	
	# Resolve the public address before any listener or routing announcement.
	# A failed HTTPS lookup leaves the public address unknown.
	require DXPublicIP;
	DXPublicIP::init_startup() unless $DXProt::disable_set_external_ip;

	# start listening for incoming messages/connects
	dbg("starting listeners ...");
	my $conn = IntMsg->new_server($clusteraddr, $clusterport, \&login);
	$conn->conns("Server $clusteraddr/$clusterport using IntMsg");
	push @listeners, $conn;
	dbg("Internal port: $clusteraddr $clusterport using IntMsg");
	foreach my $l (@main::listen) {
		no strict 'refs';
		next if ($l->[2] || '') eq 'SSH';
		my $pkg = $l->[2] || 'ExtMsg';
		my $login = $l->[3] || 'login';

		$conn = $pkg->new_server($l->[0], $l->[1], \&{"${pkg}::${login}"});
		$conn->conns("Server $l->[0]/$l->[1] using ${pkg}::${login}");
		dbg("External Port: $l->[0] $l->[1] using ${pkg}::${login}");
		push @listeners, $conn;
	}

	# SSH is opt-in via Listeners.pm; no FFI loaded in the core.
	my @ssh = grep { ($_->[2] || '') eq 'SSH' } @main::listen;
	if (@ssh) {
		eval {
			require DXSSH::Manager;
			$dxssh_manager = DXSSH::Manager->new($root, \@ssh);
			$dxssh_manager->tick;
		};
		dbg("DXSSH disabled: $@") if $@;
	}

	dbg("AGW Listener") if $AGWMsg::enable;
	AGWrestart();

	dbg("BPQ Listener") if $BPQMsg::enable;
	BPQMsg::init(\&new_channel);

	dbg("UDP Listener") if $UDPMsg::enable;
	UDPMsg::init(\&new_channel);

	# start dupe system
	dbg("Starting Dupe system");
	DXDupe::init();

	# read in system messages
	dbg("Read in Messages");
	DXM->init();

	# read in command aliases
	dbg("Read in Aliases");
	CmdAlias->init();

	# initialise the protocol engine
	dbg("Start Protocol Engines ...");
	DXProt->init();

	# initialise registration subsystem
	DXReg::init();

	# read startup script
	my $script = new Script "startup";
	$script->run($main::me) if $script;


	# initialise the Geomagnetic data engine
	dbg("Start WWV system");
	Geomag->init();
	dbg("Start WCY system");
	WCY->init();
	dbg("Start Announce and Talk system");
	AnnTalk::init();			# initialise announce cache
   

	# put in a DXCluster node for us here so we can add users and take them away
	$routeroot = Route::Node->new($mycall, $version*100+5300, Route::here($main::me->here)|Route::conf($main::me->conf));
	$routeroot->build($main::build);
	$routeroot->do_pc9x(1);
	$routeroot->via_pc92(1);
	DXPublicIP::sync_consumers();

	# make sure that there is a routing OUTPUT node default file
	#unless (Filter::read_in('route', 'node_default', 0)) {
	#	my $dxcc = $main::me->dxcc;
	#	$Route::filterdef->cmd($main::me, 'route', 'accept', "node_default call $mycall" );
	#}

	# try to load the spot database if present
	if (DXSql::init($dsn)) {
		$dbh = DXSql->new($dsn);
		$dbh = $dbh->connect($dsn, $dbuser, $dbpass) if $dbh;
	}

	# initial the Spot stuff, which uses the database opened above
	dbg("Starting DX Spot system");
	Spot->init();


	# read in any existing message headers and clean out old crap
	dbg("Reading existing Message/Bulletine headers ...");
	DXMsg->init();
	DXMsg::clean_old();

	# read in any cron jobs
	dbg("Reading cron jobs ...");
	DXCron->init();

	# read in database desriptors
	dbg("Reading database descriptors ...");
	DXDb::load();

	dbg("Starting RBN ...");
	RBN::init();

	# starting local stuff
	dbg("Starting DXQsl system");
	# a QSL database that cannot be opened must not stop the node
	unless (eval { QSL::init(1); 1 }) {
		my $err = $@ || 'unknown error';
		chomp $err;
		LogDbg('err', "QSL system disabled, the node continues without it: $err");
	}

	# load bad words
	{
		my ($status, @details) = BadWords::init();
		$status =~ s/^BadWords\s+\S+:/BadWords:/;
		dbg($status eq 'BadWords: READY' ? $status : join('; ', $status, @details));
	}

	# get any bad IPs 
	DXCIDR::init();

	dbg("Doing local initialisations ...");
	if (defined &Local::init) {
		eval {
			Local::init();
		};
		dbg("Local::init error $@") if $@;
	}

	$local_ipaddr = find_local_ipaddr();
	push @localhost_names, $local_ipaddr if $local_ipaddr;

	# this, such as it is, is the main loop!
	dbg("Orft we jolly well go ...");

	#open(DB::OUT, "|tee /tmp/aa");
}

sub check_ipaddr_call
{
	my $conn = shift;
	my $call = shift;

	return 1;
}

sub idle_loop
{
	BPQMsg::process();
#	DXCommandmode::process(); # process ongoing command mode stuff
#	DXProt::process();		# process ongoing ak1a pcxx stuff

	if (defined &Local::process) {
		eval {
			Local::process();	# do any localised processing
		};
		dbg("Local::process error $@") if $@;
	}

}


sub per_sec
{
	my $timenow = time;

	cease(0) if $ending; 

	reap() if $zombies;
	$dxssh_manager->tick if $dxssh_manager;
	$systime = $timenow;
	my $days = int ($systime / 86400);
	if ($systime_days != $days) {
		$systime_days = $days;
		$systime_daystart = $days * 86400;
	}
	IsoTime::update($systime);
	DXCommandmode::process(); # process ongoing command mode stuff
	DXProt::process();		# process ongoing ak1a pcxx stuff
	DXXml::process();
	DXConnect::process();
	DXMsg::process();
	DXDb::process();
	DXUser::process();
	IsoTime::update($systime);
	DXConnect::process();
	DXUser::process();
	AGWMsg::process();
	DXCron::process();			# do cron jobs
	DXPublicIP::poll();			# bounded asynchronous public IP refresh/retry
	RBN::process();

	DXTimer::handler();
	DXLog::flushall();
	clear_tml_stuff();
	
}

sub per_5_sec
{
	DXDupe::clean();
}

sub per_10_sec
{
#	DXDupe::clean();
}

sub per_minute
{
	RBN::per_minute();
}

sub per_5_minute
{
#	DXProt::evey_5_minutes();
}

sub per_10_minute
{
	RBN::per_10_minute();
	Route::write_cache() if $save_route_cache;
}

sub per_hour
{
	RBN::per_hour();
}

sub per_day
{

}

sub start_node
{
	dbg("Before Web::start_node");

	Mojo::IOLoop->start unless Mojo::IOLoop->is_running;

	dbg("After Web::start_node");

}

setup_start();

my $main_loop = Mojo::IOLoop->recurring($idle_interval => \&idle_loop);
my $log_flush_loop = Mojo::IOLoop->recurring($log_flush_interval => \&DXLog::flushall);
my $cpusecs_loop = Mojo::IOLoop->recurring(5 => sub {my @t = times; $clssecs = $t[0]+$t[1]; $cldsecs = $t[2]+$t[3]});
my $persec =  Mojo::IOLoop->recurring(1 => \&per_sec);
my $per5sec =  Mojo::IOLoop->recurring(5 => \&per_5_sec);
my $per10sec =  Mojo::IOLoop->recurring(10 => \&per_10_sec);
my $permin =  Mojo::IOLoop->recurring(60 => \&per_minute);
my $per5min =  Mojo::IOLoop->recurring(600 => \&per_5_minute);
my $per10min =  Mojo::IOLoop->recurring(600 => \&per_10_minute);
my $perhour =  Mojo::IOLoop->recurring(3600 => \&per_hour);
my $perday =  Mojo::IOLoop->recurring(86400 => \&per_day);

start_node();

cease(0);

sub END
{
	# keep the status of an abnormal exit (confess, croak or die); $? has to be
	# read before cease() does anything else
	my $status = $?;
	unless ($ceasing) {
		$exit_status = $status if $status;
		print "DXSpider Ending\n";
		cease();
	}
}

