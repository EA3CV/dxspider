#!/usr/bin/perl
#
# This module impliments the user facing command mode for a dx cluster
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
# 

package DXCommandmode;

#use POSIX;

@ISA = qw(DXChannel);

use 5.10.1;

use POSIX qw(:math_h);
use DXUtil;
use DXChannel;
use DXHealth;
use DXUser;
use DXVars;
use DXDebug;
use DXM;
use DXLog;
use DXLogPrint;
use DXBearing;
use CmdAlias;
use Filter;
use Minimuf;
use DXDb;
use AnnTalk;
use WCY;
use Sun;
use Internet;
use Script;
use QSL;
use DB_File;
use VE7CC;
use DXXml;
use AsyncMsg;
use JSON;
use Time::HiRes qw(gettimeofday tv_interval);

use Mojo::IOLoop;
use DXSubprocess;
use Mojo::UserAgent;
use DXCIDR;
use IO::Socket::IP -register;

use strict;
use vars qw(%Cache %cmd_cache $errstr %aliases $scriptbase %nothereslug
	$maxbadcount $msgpolltime $default_pagelth $cmdimportdir $users $maxusers
    $maxcmdlth $maxcmdcount $cmdinterval
);

%Cache = ();					# cache of dynamically loaded routine's mod times
%cmd_cache = ();				# cache of short names
$errstr = ();					# error string from eval
%aliases = ();					# aliases for (parts of) commands
$scriptbase = "$main::root/scripts"; # the place where all users start scripts go
$maxbadcount = 3;				# no of bad words allowed before disconnection
$msgpolltime = 3600;			# the time between polls for new messages 
$cmdimportdir = "$main::root/cmd_import"; # the base directory for importing command scripts 
                                          # this does not exist as default, you need to create it manually
$users = 0;					  # no of users on this node currently
$maxusers = 0;				  # max no users on this node for this run
$maxcmdlth = 512;				# max length of incoming cmd line (including the command and any arguments
$maxcmdcount = 27;				# max no cmds entering $cmdinterval seconds
$cmdinterval = 20;				# if user enters more than $maxcmdcount in $cmdinterval seconds, they are logged off

#
# obtain a new connection this is derived from dxchannel
#

sub new 
{
	my $self = DXChannel::alloc(@_);

	# routing, this must go out here to prevent race condx
	my $pkg = shift;
	my $call = shift;
	#	my @rout = $main::routeroot->add_user($call, Route::here(1));
	my $ipaddr = alias_localhost($self->hostname || '127.0.0.1');
	DXProt::_add_thingy($main::routeroot, [$call, 0, 0, 1, undef, undef, $ipaddr], );

	# ALWAYS output the user (except if the updates not enabled)
	my $ref = Route::User::get($call);
	if ($ref) {
		$main::me->route_pc16($main::mycall, undef, $main::routeroot, $ref);
		$main::me->route_pc92a($main::mycall, undef, $main::routeroot, $ref) unless $DXProt::pc92_slug_changes || ! $DXProt::pc92_ad_enabled;
	}

	return $self;
}

# this is how a a connection starts, you get a hello message and the motd with
# possibly some other messages asking you to set various things up if you are
# new (or nearly new and slacking) user.

sub start
{ 
	my ($self, $line, $sort) = @_;
	my $user = $self->{user};
	my $call = $self->{call};
	my $name = $user->{name};
	
	# log it
	my $host = $self->{conn}->peerhost;
	$host ||= "AGW Port #$self->{conn}->{agwport}" if exists $self->{conn}->{agwport};
	$host ||= "unknown";
	$self->{hostname} = $host;

	$self->{name} = $name ? $name : $call;
	$self->send($self->msg('l2',$self->{name}));
	$self->send("Capabilities: ve7cc rbn");
	$self->state('prompt');		# a bit of room for further expansion, passwords etc
	$self->{priv} = $user->priv || 0;
	$self->{lang} = $user->lang || $main::lang || 'en';
	my $pagelth = $user->pagelth;
	# A console may suggest a session default, not override user preferences.
	my ($console_page) = $line =~ /\s+page=(\d+)(?=\s|$)/;
	# console.pl sends "local ... page=N"; the client program only its
	# connection type, which is "local" when none is given
	my $console = $line =~ /\Alocal\s(?:.*\s)?page=-?\d+(?:\s|\z)/;
	$line =~ s/\s+page=\d+(?=\s|$)//g;
	if (!defined $pagelth) {
		$pagelth = $default_pagelth;
		if ($self->conn->isa('IntMsg') && defined $console_page) {
			$pagelth = $console_page < 10 && $console_page > 0 ? 10 : $console_page;
		}
	}
	$self->{pagelth} = $pagelth;
	($self->{width}) = $line =~ /\s*width=(\d+)/; $line =~ s/\s*width=\d+//;
	$self->{enhanced} = $line =~ /\s+enhanced/; $line =~ s/\s*enhanced//;
	if ($line =~ /host=/) {
		my ($h) = $line =~ /host=(\d+\.\d+\.\d+\.\d+)/;
		$line =~ s/\s*host=\d+\.\d+\.\d+\.\d+// if $h;
		unless ($h) {
			($h) = $line =~ /host=([\da-f:]+)/i;
			$line =~ s/\s*host=[\da-f:]+//i if $h;
		}
		$self->{hostname} = $h if $h;
	}
	# without a width from the client use the one saved by set/width
	$self->{width} = $user->width unless $self->{width};
	$self->{width} = 80 unless $self->{width} && $self->{width} > 80;
	$self->{consort} = $line;	# save the connection type

	LogDbg('DXCommand', "$self->{dcall} connected from $self->{hostname} cols $self->{width}" . ($self->{enhanced}?" enhanced":'') . " transport=" . ($self->{consort} || "unknown"));

	# set some necessary flags on the user if they are connecting
	$self->{beep} = $user->wantbeep;
	$self->{ann} = $user->wantann;
	$self->{wwv} = $user->wantwwv;
	$self->{wcy} = $user->wantwcy;
	$self->{talk} = $user->wanttalk;
	$self->{wx} = $user->wantwx;
	$self->{dx} = $user->wantdx;
	$self->{logininfo} = $user->wantlogininfo;
	$self->{ann_talk} = $user->wantann_talk;
	$self->{wantrbn} = $user->wantrbn;
	$self->{here} = 1;
	$self->{prompt} = $user->prompt if $user->prompt;
	$self->{lastmsgpoll} = 0;
	$self->{rbnseeme} = $user->rbnseeme;
	RBN::add_seeme($call) if $self->{rbnseeme};
	
	# sort out new dx spot stuff
	$user->wantdxcq(0) unless defined $user->{wantdxcq};
	$user->wantdxitu(0) unless defined $user->{wantdxitu};	
	$user->wantusstate(0) unless defined $user->{wantusstate};
	
	# sort out registration
	if ($main::reqreg == 2) {
		$self->{registered} = !$user->registered;
	} else {
		$self->{registered} = $user->registered;
	} 

	# establish slug queue, if required
	$self->{sluggedpcs} = [];
	$self->{isslugged} = $DXProt::pc92_slug_changes + $DXProt::last_pc92_slug + 5 if $DXProt::pc92_slug_changes;
	$self->{isslugged} = 0 if $self->{priv} || $user->registered || ($user->homenode && $user->homenode eq $main::mycall);

	# send the relevant MOTD
	$self->send_motd;

	# sort out privilege reduction
	# Client-supplied host= and PROXY metadata cannot authorize local privilege.
	# Nor can a callsign alone (telnet, ax25): a password must have been
	# checked, or this is console.pl on the internal port of this host.
	$self->{priv} = 0 unless $self->conn->{usedpasswd}
		|| ($console && $self->conn->isa('IntMsg') && ExtMsg::_direct_local($self->conn));

	
	Filter::load_dxchan($self, 'spots', 0);
	Filter::load_dxchan($self, 'wwv', 0);
	Filter::load_dxchan($self, 'wcy', 0);
	Filter::load_dxchan($self, 'ann', 0);
	Filter::load_dxchan($self, 'rbn', 0);
	
	# clean up qra locators
	my $qra = $user->qra;
	$qra = undef if ($qra && !DXBearing::is_qra($qra));
	unless ($qra) {
		my $lat = $user->lat;
		my $long = $user->long;
		$user->qra(DXBearing::lltoqra($lat, $long)) if (defined $lat && defined $long);  
	}

	# decide on echo
	my $echo = $user->wantecho;
	unless ($echo) {
		$self->send_now('E', "0");
		$self->send($self->msg('echow'));
		$self->conn->echo($echo) if $self->conn->can('echo');
	}
	
	$self->tell_login('loginu');
	DXHealth::connection_up($self, 'user');
	$self->tell_buddies('loginb');

	# is this a bad ip address?
	my $security_ip = $self->conn->peerhost;
	if (is_ipaddr($security_ip)) {
		$self->{badip} = DXCIDR::find($security_ip);
	}
	
	# do we need to send a forward/opernam?
	my $lastoper = $user->lastoper || 0;
	my $homenode = $user->homenode || ""; 
	if ($homenode eq $main::mycall && $main::systime >= $lastoper + $DXUser::lastoperinterval) {
		run_cmd($main::me, "forward/opernam $call");
		$user->lastoper($main::systime + ((int rand(10)) * 86400));
	}

	# run a script send the output to the punter
	my $script = new Script(lc $call) || new Script('user_default');
	$script->run($self) if $script;

	# send cluster info
	$self->send($self->run_cmd("show/cluster"));

	# send prompts for qth, name and things
	$self->send($self->msg('namee1')) if !$user->name;
	$self->send($self->msg('qthe1')) if !$user->qth;
	$self->send($self->msg('qll')) if !$user->qra || (!$user->lat && !$user->long);
	$self->send($self->msg('hnodee1')) if !$user->homenode;
	$self->send($self->msg('m9')) if DXMsg::for_me($call);

	# send out any buddy messages for other people that are online
	foreach my $call (@{$user->buddies}) {
		my $ref = Route::User::get($call);
		if ($ref) {
			foreach my $node ($ref->parents) {
				$self->send($self->msg($node eq $main::mycall ? 'loginb' : 'loginbn', $call, $node));
			} 
		}
	}

	$self->lastmsgpoll($main::systime);
	$self->{user_interval} = $self->user->user_interval || $main::user_interval; # allow user to change idle time between prompts
	$self->prompt;

	$self->{cmdintstart} = 0; # set when systime > this + cmdinterval and a command entered, cmdcount set to 0
	$self->{cmdcount} = 0;		   # incremented on a coming in. If this value > $maxcmdcount, disconnect

}

#
# This is the normal command prompt driver
#

sub normal
{
	my $self = shift;
	my $cmdline = shift;
	my @ans;
	my @bad;

	# save this for them's that need it
	my $rawline = $cmdline;
	
	# remove leading and trailing spaces
	$cmdline =~ s/^\s*(.*)\s*$/$1/;
	
	if ($self->{state} eq 'page') {
		my $i = $self->{pagelth}-5;
		my $ref = $self->{pagedata};
		my $tot = @$ref;
		
		# abort if we get a line starting in with a
		if ($cmdline =~ /^a/io) {
			undef $ref;
			$i = 0;
		}
        
		# send a tranche of data
		for (; $i > 0 && @$ref; --$i) {
			my $line = shift @$ref;
			$line =~ s/\s+$//o;	# why am having to do this? 
			$self->send($line);
		}
		
		# reset state if none or else chuck out an intermediate prompt
		if ($ref && @$ref) {
			$tot -= $self->{pagelth};
			$self->send($self->msg('page', $tot));
		} else {
			$self->state('prompt');
		}
	} elsif ($self->{state} eq 'sysop') {
		my $passwd = $self->{user}->passwd;
		if ($passwd) {
			my @pw = grep {$_ !~ /\s/} split //, $passwd;
			my @l = @{$self->{passwd}};
			# the characters are literal; filler between them is allowed
			my $str = join '.*', map { quotemeta($pw[$_] // '') } @l;
			if (@pw && $cmdline =~ /$str/) {
				$self->{priv} = $self->{user}->priv;
			} else {
				$self->send($self->msg('sorry'));
			}
		} else {
			$self->send($self->msg('sorry'));
		}
		delete $self->{passwd};
		$self->state('prompt');
	} elsif ($self->{state} eq 'passwd') {
		my $passwd = $self->{user}->passwd;
		if ($passwd && $cmdline eq $passwd) {
			$self->send($self->msg('pw1'));
			$self->state('passwd1');
		} else {
			$self->conn->{echo} = $self->conn->{decho};
			delete $self->conn->{decho};
			$self->send($self->msg('sorry'));
			$self->state('prompt');
		}
	} elsif ($self->{state} eq 'passwd1') {
		$self->{passwd} = $cmdline;
		$self->send($self->msg('pw2'));
		$self->state('passwd2');
	} elsif ($self->{state} eq 'passwd2') {
		my $confirmed = defined($self->{passwd}) && $cmdline eq $self->{passwd};
		delete $self->{passwd};
		if ($confirmed) {
			my ($saved, $changed) = $self->{user}->change_password($cmdline);
			if ($saved) {
				$self->send($self->msg('pw3'));
				Web::revoke_password_session($self->{user}->call, $self)
					if $changed && defined &Web::revoke_password_session;
			} else { $self->send('Password update failed'); }
		} else {
			$self->send($self->msg('pw4'));
		}
		$self->conn->{echo} = $self->conn->{decho};
		delete $self->conn->{decho};
		$self->state('prompt');
	} elsif ($self->{state} eq 'talk' || $self->{state} eq 'chat') {
		if ($cmdline =~ m{^(?:/EX|/ABORT)}i) {
			for (@{$self->{talklist}}) {
				if ($self->{state} eq 'talk') {
					$self->send_talks($_,  $self->msg('talkend'));
				} elsif ($self->{state} eq 'chat') {
					$self->send_talks($_,  $self->msg('chatend'));
				} else {
					$self->local_send('C', $self->msg('chatend', $_));
				}
			}
			$self->state('prompt');
			delete $self->{talklist};
		} elsif ($cmdline =~ m|^[/\w\\]+|) {
			$cmdline =~ s|^/||;
			my $sendit = ($cmdline = unpad($cmdline));
			if (@bad = BadWords::check($cmdline)) {
				$self->badcount(($self->badcount||0) + @bad);
				LogDbg('DXCommand', "$self->{dcall} swore: '$cmdline' with badwords: '" . join(',', @bad) . "'");
			} else {
				my $c;
				my @in;
				if (($c) = $cmdline =~ /^cmd\s+(.*)$/) {
					@in = $self->run_cmd($c);
					$self->send_ans(@in);
				} else {
					push @in, $cmdline;
					if ($sendit && $self->{talklist} && @{$self->{talklist}}) {
						foreach my $l (@in) {
							for (@{$self->{talklist}}) {
								if ($self->{state} eq 'talk') {
									$self->send_talks($_, $l);
								} else {
									$self->send_chats($_, $l)
								}
							}
						}
					}
				}
			}
			$self->send($self->{state} eq 'talk' ? $self->talk_prompt : $self->chat_prompt);
		} elsif ($self->{talklist} && @{$self->{talklist}}) {
			# send what has been said to whoever is in this person's talk list
			if (@bad = BadWords::check($cmdline)) {
				$self->badcount(($self->badcount||0) + @bad);
				LogDbg('DXCommand', "$self->{dcall} swore: '$cmdline' with badwords: '" . join(',', @bad) . "'");
			} else {
				for (@{$self->{talklist}}) {
					if ($self->{state} eq 'talk') {
						$self->send_talks($_, $rawline);
					} else {
						send_chats($self, $_, $rawline);
					}
				}
			}
			$self->send($self->talk_prompt) if $self->{state} eq 'talk';
			$self->send($self->chat_prompt) if $self->{state} eq 'chat';
		} else {
			# for safety
			$self->state('prompt');
		}
	} elsif (my $func = $self->{func}) {
		no strict 'refs';
		my @ans;
		if (ref $self->{edit}) {
			eval { @ans = $self->{edit}->$func($self, $rawline)};
		} else {
			eval {	@ans = &{$self->{func}}($self, $rawline) };
		}
		if ($@) {
			$self->send_ans("Syserr: on stored func $self->{func}", $@);
			delete $self->{func};
			$self->state('prompt');
			undef $@;
		}
		$self->send_ans(@ans);
	} else {
#		if (@bad = BadWords::check($cmdline)) {
#			$self->badcount(($self->badcount||0) + @bad);
#			LogDbg('DXCommand', "$self->{dcall} swore: '$cmdline' with badwords: '" . join(',', @bad) . "'");
		#		} else {
		my @cmd = split /\s*\\n\s*/, $cmdline;
		foreach my $l (@cmd) {

			# rate limiting code
			
			if (($self->{cmdintstart} + $cmdinterval <= $main::systime) || $self->{inscript}) {
				$self->{cmdintstart} = $main::systime;
				$self->{cmdcount} = 1;
				dbg("$self->{dcall} started cmdinterval") if isdbg('cmdcount');
			} else {
				if (++$self->{cmdcount} > $maxcmdcount) {
					LogDbg('baduser', qq{User $self->{dcall} sent $self->{cmdcount} (>= $maxcmdcount) cmds in $cmdinterval seconds starting at } . atime($self->{cmdintstart}) . ", disconnected" );
					$self->disconnect;
					return;		# do not run the rest of the commands on a closed channel
				}
				dbg("$self->{dcall} cmdcount = $self->{cmdcount} in $cmdinterval secs") if isdbg('cmdcount');
			}
			$self->send_ans(run_cmd($self, $l));
		}
#		}
	} 

	# check for excessive swearing
	if ($maxbadcount && $self->{badcount} && $self->{badcount} >= $maxbadcount) {
		LogDbg('DXCommand', "$self->{dcall} logged out for excessive swearing");
		$self->disconnect;
		return;
	}

	# send a prompt only if we are in a prompt state
	$self->prompt() if $self->{state} =~ /^prompt/o;
}


sub special_prompt
{
	my $self = shift;
	my $prompt = shift;
	my @call;
	for (@{$self->{talklist}}) {
		my ($to, $via) = /(\S+)>(\S+)/;
		$to = $_ unless $to;
		push @call, $to;
	}
	return $self->msg($prompt, join(',', @call));
}

sub talk_prompt
{
	my $self = shift;
	return $self->special_prompt('talkprompt');
}

sub chat_prompt
{
	my $self = shift;
	return $self->special_prompt('chatprompt');
}

#
# send a load of stuff to a command user with page prompting
# and stuff
#

sub send_ans
{
	my $self = shift;
	
	if ($self->{pagelth} && @_ > $self->{pagelth}) {
		my $i;
		for ($i = $self->{pagelth}; $i-- > 0; ) {
			my $line = shift @_;
			$line =~ s/\s+$//o;	# why am having to do this? 
			$self->send($line);
		}
		$self->{pagedata} =  [ @_ ];
		$self->state('page');
		$self->send($self->msg('page', scalar @_));
	} else {
		for (@_) {
			if (defined $_) {
				$self->send($_);
			} else {
				$self->send('');
			}
		}
	} 
}

# 
# this is the thing that preps for running the command, it is done like this for the 
# benefit of remote command execution
#

# Display only a command-shaped token in a known command namespace.
# Match the parser's namespace abbreviations (at least two letters) and
# nested command names. Free-form text may be a misplaced credential;
# never echo arguments or enable recall for an unresolved command.
sub _web_unknown_command_display
{
    my ($line) = @_;
    my ($name) = split /\s+/, ($line // ''), 2;
    return '[REDACTED]' unless defined $name &&
        $name =~ m{\A([a-z]{2,48})(?:/[a-z][a-z0-9_]{0,47}){1,2}(?:/\d{1,48})?\z}i;
    my $namespace = lc $1;
    return '[REDACTED]' unless grep { index($_, $namespace) == 0 }
        qw(accept clear create crontab delete disable enable forward get load reject remove request set show stat unset);
    return $name;
}

# Resolve a command word and its arguments to a command file exactly as run_cmd
# runs it: alias first, then exact names, then abbreviations, local_cmd before cmd.
# Returns ($cmd, $args, $path, $fcmd); $path and $fcmd are undefined if no command
# matches. Shared by run_cmd and debug_input_text so the two cannot diverge.
sub resolve_command
{
	my ($cmd, $args) = @_;
	my ($path, $fcmd);
	$args = "" unless defined $args;

	my $acmd = CmdAlias::get_cmd($cmd);
	if ($acmd) {
		($cmd, $args) = split /\s+/, "$acmd $args", 2;
		$args = "" unless defined $args;
		dbg("cmd: aliased $cmd") if isdbg('command');
	}

	# first expand out the entry to a command
	# Exact command names take precedence over abbreviations in either tree.
	($path, $fcmd) = search_exact($main::localcmd, $cmd, "pl");
	($path, $fcmd) = search_exact($main::cmd, $cmd, "pl") unless $path && $fcmd;
	($path, $fcmd) = search($main::localcmd, $cmd, "pl") unless $path && $fcmd;
	($path, $fcmd) = search($main::cmd, $cmd, "pl") unless $path && $fcmd;
	return ($cmd, $args, $path, $fcmd);
}

# Commands whose arguments are passwords (resolved name, not the typed word).
sub is_sensitive_command
{
	my $fcmd = shift;
	return defined($fcmd) && $fcmd =~ m{\A(?:set|unset)/(?:password|passphrase)\z}i ? 1 : 0;
}

# Commands that open a password dialogue (sysop, and set/password without a
# callsign): the next line the user sends is the password.
sub starts_password_dialogue
{
	my ($fcmd, $args) = @_;
	return 0 unless defined $fcmd;
	return 1 if lc($fcmd) eq 'sysop';
	return lc($fcmd) eq 'set/password' && (!defined $args || $args !~ /\S/) ? 1 : 0;
}

# Text of one typed command for the chan debug trace, and whether the commands that
# follow it on the same line are "strict" (see below). A sensitive command keeps its
# resolved name and, where its syntax identifies it unambiguously, the target callsign:
# set/password and set/passphrase take "<callsign> <password>" (only a first word shaped
# like a callsign is kept), unset/password and unset/passphrase take callsigns only (any
# other word could be a mistyped password). Everything else is masked. A sensitive command
# that run_cmd rejects for its length is masked like one that runs. Normal commands are
# never hidden.
# In strict mode (after a command that opens a password dialogue, or after a failed
# resolution) only a command that run_cmd really runs stays visible: a word that is not a
# recognised command, is not valid, is over the length limit or cannot be resolved could
# be the password, so the whole segment is masked.
sub _debug_command_text
{
	my ($seg, $strict) = @_;
	my $s = $seg;
	$s =~ s/^\s+//;
	return ($seg, $strict) unless length $s;
	my ($cmd, $args) = split /\s+/, $s, 2;
	$args = "" unless defined $args;
	$cmd =~ s|//+|/|g;

	# run_cmd rejects a command word like this without resolving it
	return ($strict ? ('********', 1) : ($seg, 0)) if $cmd =~ m|\.| || $cmd !~ m|^\w+(?:/\w+){0,2}(?:/\d+)?$|;
	my $toolong = length $s > $maxcmdlth;			# rejected by run_cmd, but still resolved here

	my @r;
	my $ok = do { local $@; eval { @r = resolve_command($cmd, $args); 1 } };
	isdbg('chan');				# resolution may have reset the debug label; restore it for the caller
	return (($strict ? '********' : length($args) ? "$cmd ********" : $seg), 1) unless $ok;

	my ($rcmd, $rargs, $path, $fcmd) = @r;
	my $known = $path && defined $fcmd;
	return ('********', 1) if $strict && (!$known || $toolong);

	# a command rejected for its length does not run, so it opens no dialogue;
	# strict mode, once entered, lasts to the end of the line
	my $dialogue = $known && !$toolong ? starts_password_dialogue($fcmd, $rargs) : 0;
	$dialogue ||= $strict ? 1 : 0;
	return ($seg, $dialogue) unless $known && is_sensitive_command($fcmd);

	my $name = lc $fcmd;
	return ($name, $dialogue) unless $rargs =~ /\S/;
	my @w = split ' ', $rargs;
	if ($name =~ m{\Aunset/}) {
		my @t;
		for my $w (@w) {
			my $t = is_callsign(uc $w) ? $w : '********';
			push @t, $t unless $t eq '********' && @t && $t[-1] eq '********';
		}
		return ("$name @t", $dialogue);
	}
	return ("$name ********", $dialogue) unless is_callsign(uc $w[0]);
	return (@w > 1 ? "$name $w[0] ********" : "$name $w[0]", $dialogue);
}

# Text of an input line for the chan debug trace (user channels, password display
# off): password dialogue lines are fully masked, and so are the arguments of
# sensitive commands. Normal commands stay readable. Which lines can run commands
# follows normal(): talk and chat run one only after "cmd"; every other state is
# resolved, so a command typed while paging, or in a stored-function state, that
# resolves to a sensitive command is masked as well.
sub debug_input_text
{
	my ($self, $line) = @_;
	my $state = $self->{state} // '';
	return '********' if $state =~ /\A(?:passwd[12]?|sysop)\z/;

	if ($state eq 'talk' || $state eq 'chat') {
		my $c = $line;
		$c =~ s/^\s+//;
		$c =~ s|^/||;
		return $line unless $c =~ /^(cmd\s+)(.*)$/s;
		my ($head, $body) = ($1, $2);
		my ($text) = _debug_command_text($body, 0);
		return $head . $text;
	}

	# Several commands may share a line, separated by a literal \n (see normal), and
	# normal() runs all of them. Once a command opens a password dialogue (or its
	# resolution failed) the rest of the line is strict: a command that is really run
	# stays visible, anything else could be the password and is masked.
	my ($n, $strict, @out) = (0, 0);
	for my $part (split /(\s*\\n\s*)/, $line) {
		if ($n++ % 2) {
			push @out, $part;			# the separator
		} else {
			my ($text, $next) = _debug_command_text($part, $strict);
			$strict = $next;
			push @out, $text;
		}
	}
	return join '', @out;
}

sub run_cmd
{
	my $self = shift;

	# DXCSS: transient result used only by run_cmd_with_status() during committed replay.
	# Existing run_cmd() callers and its return value remain unchanged.
	delete $self->{_dxcss_last_cmd_ok};
	my $user = $self->{user};
	my $call = $self->{call};
	my $dcall = $self->{dcall};
	my $cmdline = shift;
	my @ans;
	
	return () if length $cmdline == 0;

	# leading white space must not make the command name empty
	$cmdline =~ s/^\s+(?=\S)//;
	
	# split the command line up into parts, the first part is the command
	my ($cmd, $args) = split /\s+/, $cmdline, 2;
	$args = "" unless defined $args;
		
	if ($cmd) {

		# strip out // on command only
		$cmd =~ s|//+|/|g;

		# check for length of whole command line and any invalid characters
		if (length $cmdline > $maxcmdlth || $cmd =~ m|\.| || $cmd !~ m|^\w+(?:/\w+){0,2}(?:/\d+)?$|) {
			LogDbg('DXCommand', "cmd: $self->{dcall} - invalid characters in '$cmd'");
			return $self->_error_out('e40');
		}

		my ($path, $fcmd);
			
		dbg("cmd: '$cmd'") if isdbg('command');

		($cmd, $args, $path, $fcmd) = resolve_command($cmd, $args);
		my $sensitive_cmd = is_sensitive_command($fcmd);
        if ($self->{_web_command_capture} && !$self->{_web_command_display_set}++) {
            $self->{_web_command_display} = $path && defined($fcmd)
                ? ($sensitive_cmd ? "$fcmd [REDACTED]" : $cmdline) : _web_unknown_command_display($cmdline);
            $self->{_web_command_recall} = $path && defined($fcmd) && !$sensitive_cmd ? 1 : 0;
        }
        my $log_args = !defined($fcmd) || !$path || $sensitive_cmd ? '[REDACTED]' : $args;
		dbg("cmd: search '$cmd '-> $fcmd (path: $path) $log_args") if isdbg('command');
		
		if ($path && $cmd) {
			dbg("cmd: path $cmd cmd: $fcmd") if isdbg('command');
			
			$@ = '';	# a cached command does no eval: do not return an earlier error
			my $package = find_cmd_name($path, $fcmd);
			return ($@) if $@;
				
			if ($package && $self->can("${package}::handle")) {
				no strict 'refs';
				dbg("cmd: package $package") if isdbg('command');
#				Log('cmd', "$self->{dcall} on $self->{hostname} : '$cmd $args'");
				my $t0 = [gettimeofday];
#                eval { @ans = &{"${package}::handle"}($self, $args) };

                # DXCSS: intercept synchronised administrative commands after normal
                # DXSpider command resolution and before the handler mutates local state.
                # If DxCSS does not handle the command, normal DXSpider execution continues.
                my $dxc_handled = 0;
                if (defined &DXCluster::command) {
                    my @dxc = DXCluster::command($self, $fcmd, $args);
                    if (@dxc && $dxc[0]) {
                        $dxc_handled = 1;
                        shift @dxc;
                        @ans = @dxc;
                    }
               }

                unless ($dxc_handled) {
                    # Scope the resolved native command to this handler only.
                    local $self->{_native_voluntary_close} =
                        $fcmd eq 'bye' && $path eq $main::cmd &&
                        !$self->inscript && !$self->remotecmd;
                    eval { @ans = &{"${package}::handle"}($self, $args) };
                }
#				eval { @ans = &{"${package}::handle"}($self, $args) };
				if ($@) {
					# DXCSS: a handler exception is an unsuccessful committed command result.
					$self->{_dxcss_last_cmd_ok} = 0;
                    return ('Password command failed') if $sensitive_cmd;
					DXDebug::dbgprintring(25);
					return (DXDebug::shortmess($@));
				}
				if (isdbg('progress')) {
					my $msecs = _diffms($t0);
					my $s = "CMD: '$cmd $log_args' by $dcall ip: $self->{hostname} ${msecs}mS";
					dbg($s) if $cmd !~ /^(?:echo|blank)/ || isdbg('echo');     # cut down a bit on HRD and other clients' noise
				}
			} else {
				dbg("cmd: $package not present") if isdbg('command');
				return $self->_error_out('e1');
			}
		} else {
			LogDbg('DXCommand', "$self->{dcall} cmd: '$cmd' not found");
			return $self->_error_out('e1');
		}
	}
	
	my $ok = shift @ans;
	# DXCSS: preserve the handler status for run_cmd_with_status(); run_cmd() still
	# returns only the normal DXSpider response lines.
	$self->{_dxcss_last_cmd_ok} = $ok ? 1 : 0;
	if ($ok) {
		delete $self->{errors};
	} else {
		if ($self != $main::me && ++$self->{errors} > $DXChannel::maxerrors) {
			$self->send($self->msg('e26'));
			$self->disconnect;
			return ();
		} 
	}
	return map {s/([^\s])\s+$/$1/; $_} @ans;
}

# DXCSS: status-preserving wrapper used exclusively when DxCSS applies a
# committed command. Normal DXSpider callers continue to use run_cmd().
sub run_cmd_with_status
{
	my ($self, $line) = @_;
	delete $self->{_dxcss_last_cmd_ok};
	my @out = run_cmd($self, $line);
	my $ok = exists $self->{_dxcss_last_cmd_ok} ? $self->{_dxcss_last_cmd_ok} : undef;
	return ($ok, @out);
}

#
# This is called from inside the main cluster processing loop and is used
# for despatching commands that are doing some long processing job
#
sub process
{
	my $t = time;
	my @dxchan = DXChannel::get_all();
	my $dxchan;

	$users = 0;
	foreach $dxchan (@dxchan) {
		next unless $dxchan->is_user;  
	
		# send a outstanding message prompt if required
		if ($t >= $dxchan->lastmsgpoll + $msgpolltime) {
			$dxchan->send($dxchan->msg('m9')) if DXMsg::for_me($dxchan->call);
			$dxchan->lastmsgpoll($t);
		}
		
		# send a prompt if no activity out on this channel
		if ($t >= $dxchan->t + ($dxchan->{user_interval} || 11*60)) {
			$dxchan->prompt() if $dxchan->{state} =~ /^prompt/o;
			$dxchan->t($t);
		}
		++$users;
		$maxusers = $users if $users > $maxusers;

		if ($dxchan->{isslugged} && $main::systime > $dxchan->{isslugged}) {
			foreach my $ref (@{$dxchan->{sluggedpcs}}) {
				if ($ref->[0] == 61) {
					unless (Spot::dup_find(@{$ref->[2]})) {
						Spot::dup_new(@{$ref->[2]});
						DXProt::send_dx_spot($dxchan, $ref->[1], @{$ref->[2]});
					} else {
						dbg("DXCommand: process slugged spot $ref->[1] is a dupe, ignored" );
					}
				}
			}

			$dxchan->{isslugged} = 0;
			$dxchan->{sluggedpcs} = [];
		}
	}

	import_cmd();
}

#
# finish up a user context
#
sub disconnect
{
	my $self = shift;
	my $call = $self->call;

	return if $self->{disconnecting}++;

	delete $self->{senddbg};
	RBN::del_seeme($call);

	my $uref = Route::User::get($call);
	my @rout;
	if ($uref) {
#		@rout = $main::routeroot->del_user($uref);
		@rout = DXProt::_del_thingy($main::routeroot, [$call, 0]);

		# dbg("B/C PC17 on $main::mycall for: $call") if isdbg('route');

		# issue a pc17 to everybody interested
		$main::me->route_pc17($main::mycall, undef, $main::routeroot, $uref);
		$main::me->route_pc92d($main::mycall, undef, $main::routeroot, $uref) unless $DXProt::pc92_slug_changes || ! $DXProt::pc92_ad_enabled;
	} else {
		confess "trying to disconnect a non existant user $self->{dcall}";
	}

	# I was the last node visited
    $self->user->node($main::mycall);
		
	# send info to all logged in thingies
	$self->tell_login('logoutu');
	DXHealth::connection_down($self, 'user');
	$self->tell_buddies('logoutb');

	LogDbg('DXCommand', "$self->{dcall} disconnected transport=" . ($self->{consort} || "unknown"));

	# Optional transport notification, after native logout processing.
	if ($self->{_native_voluntary_close} && $self->is_user &&
	    $self->{conn} && $self->{conn}->can('mark_voluntary_close')) {
		$self->{conn}->mark_voluntary_close;
	}
	$self->SUPER::disconnect;
}

#
# short cut to output a prompt
#

sub prompt
{
	my $self = shift;

	return if $self->{gtk};		# 'cos prompts are not a concept that applies here
	
	my $call = $self->call;
	my $date = cldate($main::systime);
	my $time = ztime($main::systime);
	my $prompt = $self->{prompt} || $self->msg('pr');

	$call = "($call)" unless $self->here;
	$prompt =~ s/\%C/$call/g;
	$prompt =~ s/\%D/$date/g;
	$prompt =~ s/\%T/$time/g;
	$prompt =~ s/\%M/$main::mycall/g;
	
	$self->send($prompt);
}

# broadcast a message to all users [except those mentioned after buffer]
sub broadcast
{
	my $pkg = shift;			# ignored
	my $s = shift;				# the line to be rebroadcast
	
    foreach my $dxchan (DXChannel::get_all()) {
		next unless $dxchan->is_user; # only interested in user channels  
		next if grep $dxchan == $_, @_;
		$dxchan->send($s);			# send it
	}
}

# gimme all the users
sub get_all
{
	goto &DXChannel::get_all_users;
}

# run a script for this user
sub run_script
{
	my $self = shift;
	my $silent = shift || 0;
	
}

#
# Resolve an exact command without consulting the abbreviation cache.
# A nested command is exact only when every path component matches.
sub search_exact
{
    my ($path, $command, $suffix) = @_;
    return () unless defined $path && defined $command && defined $suffix;
    return () unless $command =~ /\A\w+(?:\/\w+)*\z/;
    return () unless -f "$path/$command.$suffix";
    return ($path, lc $command);
}

# search for the command in the cache of short->long form commands
#

sub search
{
	my ($path, $short_cmd, $suffix) = @_;
	my ($apath, $acmd);
	
	# commands are lower case
	$short_cmd = lc $short_cmd;
	dbg("command: $path $short_cmd\n") if isdbg('command');

	# do some checking for funny characters
	return () if $short_cmd =~ /\/$/;

	# DXReg: only the complete leaf names register/registered are accepted
	# under show (the show directory itself may still be abbreviated).
	# Check before the abbreviation cache, for local_cmd and cmd alike.
	my ($dir_part, $leaf_part) = split m{/}, $short_cmd, 3;
	if (defined $leaf_part && $short_cmd !~ m{/.*/} &&
	    length($dir_part) && index('show', $dir_part) == 0 &&
	    length($leaf_part) &&
	    (index('register', $leaf_part) == 0 ||
	     index('registered', $leaf_part) == 0) &&
	    $leaf_part ne 'register' && $leaf_part ne 'registered') {
		return ();
	}

	# return immediately if we have it
	($apath, $acmd) = split ',', $cmd_cache{$short_cmd} if $cmd_cache{$short_cmd};
	if ($apath && $acmd) {
		dbg("cached $short_cmd = ($apath, $acmd)\n") if isdbg('command');
		return ($apath, $acmd);
	}
	
	# if not guess
	my @parts = split '/', $short_cmd;
	my $dirfn;
	my $curdir = $path;
	
        while (my $p = shift @parts) {
                opendir(D, $curdir) or confess "can't open $curdir $!";
                my @ls = readdir D;
                closedir D;

                # if this isn't the last part
                if (@parts) {
                        my $found;
                        foreach my $l (sort @ls) {
                                next if $l =~ /^\./;
                                if ((-d "$curdir/$l") && $p eq substr($l, 0, length $p)) {
                                        dbg("got dir: $curdir/$l\n") if isdbg('command');
                                        $dirfn .= "$l/";
                                        $curdir .= "/$l";
                                        $found++;
                                        last;
                                }
                        }
                        # only proceed if we find the directory asked for
                        return () unless $found;
                } else {
                        foreach my $l (sort @ls) {
                                next if $l =~ /^\./;
                                next unless $l =~ /\.$suffix$/;
                                if ($p eq substr($l, 0, length $p)) {
                                        $l =~ s/\.$suffix$//;
                                        $dirfn = "" unless $dirfn;
                                        $cmd_cache{$short_cmd} = join(',', ($path, "$dirfn$l")); # cache it
                                        dbg("got path: $path cmd: $dirfn$l\n") if isdbg('command');
                                        return ($path, "$dirfn$l");
                                }
                        }
                }
        }

	return ();  
}  

# clear the command name cache
sub clear_cmd_cache
{
	no strict 'refs';
	
	for my $k (keys %Cache) {
		unless ($k =~ /cmd_cache/) {
			dbg("Undefining cmd $k") if isdbg('command');
			undef $DXCommandmode::{"${k}::"};
		}
	}
	%cmd_cache = ();
	%Cache = ( cmd_clear_cmd_cache  => $Cache{cmd_clear_cmd_cache} );
}

#
# the persistant execution of things from the command directories
#
#
# This allows perl programs to call functions dynamically
# 
# This has been nicked directly from the perlembed pages
#
#require Devel::Symdump;  

sub valid_package_name {
	my $string = shift;
	$string =~ s|([^A-Za-z0-9_/])|sprintf("_%2x",unpack("C",$1))|eg;
	
	$string =~ s|/|_|g;
	return "cmd_$string";
}

# 
# this bit of magic finds a command in the offered directory
sub find_cmd_name {
	my $path = shift;
	my $cmdname = shift;
	my $package = valid_package_name($cmdname);
	my $filename = "$path/$cmdname.pl";
	my $mtime = -M $filename;
	
	# return if we can't find it
	$errstr = undef;
	unless (defined $mtime) {
		$errstr = DXM::msg($main::lang || 'en', 'e1');
		return undef;
	}
	
	if(exists $Cache{$package} && exists $Cache{$package}->{mtime} && $Cache{$package}->{mtime} <= $mtime) {
		#we have compiled this subroutine already,
		#it has not been updated on disk, nothing left to do
		#print STDERR "already compiled $package->handler\n";
		dbg("find_cmd_name: $package cached") if isdbg('command');
	} else {

		my $sub = readfilestr($filename);
		unless ($sub) {
			$errstr = "Syserr: can't open '$filename' $!";
			return undef;
		};
		
		#wrap the code into a subroutine inside our unique package
		my $eval = qq(package DXCommandmode::$package; use 5.10.1; use POSIX qw{:math_h}; use DXLog; use DXDebug; use DXUser; use DXUtil; our \@ISA = qw{DXCommandmode}; );


		if ($sub =~ m|\s*sub\s+handle\n|) {
			$eval .= $sub;
		} else {
			$eval .= qq(sub handle { $sub });
		}
		
		if (isdbg('eval')) {
			my @list = split /\n/, $eval;
			for (@list) {
				dbg($_ . "\n") if isdbg('eval');
			}
		}
		
		# get rid of any existing sub and try to compile the new one
		no strict 'refs';

		if (exists $Cache{$package}) {
			dbg("find_cmd_name: Redefining $package") if isdbg('command');
			undef $DXCommandmode::{"${package}::"};
			delete $Cache{$package};
		} else {
			dbg("find_cmd_name: Defining $package") if isdbg('command');
		}

		eval $eval;

		$Cache{$package} = {mtime => $mtime } unless $@;
	}

	return "DXCommandmode::$package";
}

sub send
{
	my $self = shift;
	if ($self->{gtk}) {
		for (@_) {
			$self->SUPER::send(dd(['cmd',$_]));
		}
	} else {
		$self->SUPER::send(@_);
	}
}

sub local_send
{
	my ($self, $let, $buf) = @_;
	if ($self->{state} eq 'prompt' || $self->{state} eq 'talk' || $self->{state} eq 'chat') {
		if ($self->{enhanced}) {
			$self->send_later($let, $buf);
		} else {
			$self->send($buf);
		}
	} else {
		$self->delay($buf);
	}
}


# send an announce
sub announce
{
	my $self = shift;
	my $line = shift;
	my $isolate = shift;
	my $to = shift;
	my $target = shift;
	my $text = shift;
	my ($filter, $hops);

	if (!$self->{ann_talk} && $to ne $self->{call}) {
		my $call = AnnTalk::is_talk_candidate($_[0], $text);
		return if $call;
	}

	if ($self->{annfilter}) {
		($filter, $hops) = $self->{annfilter}->it(@_ );
		return unless $filter;
	}

	unless ($self->{ann}) {
		return if $_[0] ne $main::myalias && $_[0] ne $main::mycall;
	}
	return if $target eq 'SYSOP' && $self->{priv} < 5;
	my $buf;
	if ($self->{gtk}) {
		$buf = dd(['ann', $to, $target, $text, @_])
	} else {
		$buf = "$to$target de $_[0]: $text";
		#$buf =~ s/\%5E/^/g;
		$buf .= "\a\a" if $self->{beep};
	}
	$self->local_send($target eq 'WX' ? 'W' : 'N', $buf);
}

# send a talk message here
sub talk
{
	my ($self, $from, $to, $via, $line, $onode) = @_;
	$line =~ s/^\#\d+ //;
	$line =~ s/\\5E/\^/g;
	if ($self->{talk}) {
		if ($self->{gtk}) {
			$self->local_send('T', dd(['talk',$to,$from,$via,$line]));
		} else {
			$self->local_send('T', "$to de $from: $line");
		}
	}
	Log('talk', $to, $from, '<' . ($onode || '*'), $line);
}

# send a chat
sub chat
{
	my $self = shift;
	my $line = shift;
	my $isolate = shift;
	my $target = shift;
	my $to = shift;
	my $text = shift;
	my ($filter, $hops);

	return unless $self->user->in_group($target);
	
	$text =~ s/^\#\d+ //;
	my $buf;
	if ($self->{gtk}) {
		$buf = dd(['chat', $to, $target, $text, @_])
	} else {
		$buf = "$target de $_[0]: $text";
		#$buf =~ s/\%5E/^/g;
		$buf .= "\a\a" if $self->{beep};
	}
	$self->local_send('C', $buf);
}

# send out the talk messages taking into account vias and connectivity
sub send_talks
{
	my ($self, $target, $text) = @_;
	
	my $msgid = DXProt::nextchatmsgid();
	$text = "#$msgid $text";
	my $ipaddr = alias_localhost($self->hostname || '127.0.0.1');
	$main::me->normal(DXProt::pc93($target, $self->{call}, undef, $text, undef, $ipaddr));	

}

sub send_chats
{
	my $self = shift;
	my $target = shift;
	my $text = shift;

	my $msgid = DXProt::nextchatmsgid();
	$text = "#$msgid $text";
	my $ipaddr = alias_localhost($self->hostname || '127.0.0.1');
	$main::me->normal(DXProt::pc93($target, $self->{call}, undef, $text, undef, $ipaddr));
}


sub format_dx_spot
{
	my $self = shift;

	my $t = ztime($_[2]);
	my ($slot1, $slot2) = ('', '');
	
	my $clth = 30 + $self->{width} - 80;    # allow comment to grow according the screen width 
	my $c = $_[3];
	$c =~ s/\t/ /g;
	my $comment = substr (($c || ''), 0, $clth);
	$comment .= ' ' x ($clth - (length($comment)));

	if ($self->{user}) {		# to allow the standalone program 'showdx' to work
		if (!$slot1 && $self->{user}->wantgrid) {
			my $ref = DXUser::get_current($_[1]);
			if ($ref && $ref->qra) {
				$slot1 = ' ' . substr($ref->qra, 0, 4);
			}
		}
		if (!$slot1 && $self->{user}->wantusstate) {
			$slot1 = " $_[12]" if $_[12];
		}
		unless ($slot1) {
			if ($self->{user}->wantdxitu) {
				$slot1 = sprintf(" %2d", $_[8]) if defined $_[8]; 
			}
			elsif ($self->{user}->wantdxcq) {
				$slot1 = sprintf(" %2d", $_[9]) if defined $_[9];
			}
		}
		$comment = substr($comment, 0,  $clth-length($slot1)) . $slot1 if $slot1;
	
		if (!$slot2 && $self->{user}->wantgrid) {
			my $origin = $_[4];
			$origin =~ s/-#$//;	# sigh......
			my $ref = DXUser::get_current($origin);
			if ($ref && $ref->qra) {
				$slot2 = ' ' . substr($ref->qra, 0, 4);
			}
		}
		if (!$slot2 && $self->{user}->wantusstate) {
			$slot2 = " $_[13]" if $_[13];
		}
		unless ($slot2) {
			if ($self->{user}->wantdxitu) {
				$slot2 = sprintf(" %2d", $_[10]) if defined $_[10]; 
			}
			elsif ($self->{user}->wantdxcq) {
				$slot2 = sprintf(" %2d", $_[11]) if defined $_[11]; 
			}
		}
	}

	my $o = sprintf("%-9s", $_[4] . ':');
	my $qrg = sprintf "%8.1f", $_[0];
	if (length $qrg >= 9) {
		while (length($o)+length($qrg) > 17 && $o =~ / $/) {
			chop $o;
		}
	}
	my $spot = sprintf "%-12s", $_[1];
	my $front = "DX de $o $qrg  $spot";
	while (length($front) > 38 && $front =~ /  $/) {
		chop $front;
	}

	
	return sprintf "$front %-s $t$slot2", $comment;
}


# send a dx spot to the user
sub dx_spot
{
	my $self = shift;
	my $line = shift;
	my $isolate = shift;
	return unless $self->{dx};

	my ($filter, $hops);

	if ($self->{spotsfilter}) {
		($filter, $hops) = $self->{spotsfilter}->it(@_ );
		return unless $filter;
	}

	my $nossid = barecall($_[4]);
	
	# if required (default: no) remove all FTx spots that are (or appear to be) autogenerated
	if (exists $self->user->{autoftx} && $self->user->{autoftx} == 0 && $_[3] =~ /^\s*FT[48]\s+(?:db|hz|sent|rcvd)?[\-\+]?\d+\s*(?:db|hz)?/i) {
		dbg($line) if isdbg('userftx');
		dbg("Drop Auto FTx Spot by $nossid '$_[5]' for $self->{dcall}") if isdbg('userftx');
		return;
	}
	# Same as above but drop anything with an FT[48] in the comment
	if (exists $self->user->{ftx} && $self->user->{ftx} == 0 && $_[3] =~ /\bFT[48]\b/i) {
		dbg($line) if isdbg('userftx');
		dbg("Drop FTx Spot by $nossid '$_[5]' for $self->{dcall}") if isdbg('userftx');
		return;
	}

	dbg('spot: "' . join('","', @_) . '"') if isdbg('dxspot');

	my $buf;
	if ($self->{ve7cc}) {
		$buf = VE7CC::dx_spot($self, @_);
	} elsif ($self->{gtk}) {
		my ($dxloc, $byloc);

		my $ref = DXUser::get_current($nossid);
		if ($ref) {
			$byloc = $ref->qra;
			$byloc = substr($byloc, 0, 4) if $byloc;
		}

		my $spot = $_[1];
		$spot =~ s|/\w{1,4}$||;
		$ref = DXUser::get_current($spot);
		if ($ref) {
			$dxloc = $ref->qra;
			$dxloc = substr($dxloc, 0, 4) if $dxloc;
		}
		$buf = dd(['dx', @_, ($dxloc||''), ($byloc||'')]);
		
	} else {
		$buf = $self->format_dx_spot(@_);
		$buf .= "\a\a" if $self->{beep};
		#$buf =~ s/\%5E/^/g;
	}

	$self->local_send('X', $buf);
}

sub wwv
{
	my $self = shift;
	my $line = shift;
	my $isolate = shift;
	my ($filter, $hops);

	return unless $self->{wwv};
	
	if ($self->{wwvfilter}) {
		($filter, $hops) = $self->{wwvfilter}->it(@_[6..$#_] );
		return unless $filter;
	}

	my $buf;
	if ($self->{gtk}) {
		$buf = dd(['wwv', @_])
	} else {
		$buf = "WWV de $_[6] <$_[1]>:   SFI=$_[2], A=$_[3], K=$_[4], $_[5]";
		$buf .= "\a\a" if $self->{beep};
	}
	
	$self->local_send('V', $buf);
}

sub wcy
{
	my $self = shift;
	my $line = shift;
	my $isolate = shift;
	my ($filter, $hops);

	return unless $self->{wcy};
	
	if ($self->{wcyfilter}) {
		($filter, $hops) = $self->{wcyfilter}->it(@_ );
		return unless $filter;
	}

	my $buf;
	if ($self->{gtk}) {
		$buf = dd(['wcy', @_])
	} else {
		$buf = "WCY de $_[10] <$_[1]> : K=$_[4] expK=$_[5] A=$_[3] R=$_[6] SFI=$_[2] SA=$_[7] GMF=$_[8] Au=$_[9]";
		$buf .= "\a\a" if $self->{beep};
	}
	$self->local_send('Y', $buf);
}

# broadcast debug stuff to all interested parties
our $in_broadcast_debug;		# re-entrancy guard: dbg -> callback -> send_later -> dbg

sub broadcast_debug
{
	my $s = shift;				# the line to be rebroadcast

	# lines logged while rebroadcasting are not rebroadcast again;
	# local releases the guard even if send_later dies
	return if $in_broadcast_debug;
	local $in_broadcast_debug = 1;

	foreach my $dxchan (DXChannel::get_all_users) {
		next unless $dxchan->{enhanced} && $dxchan->{senddbg};
		if ($dxchan->{gtk}) {
			$dxchan->send_later('L', dd(['db', $s]));
		} else {
			$dxchan->send_later('L', $s);
		}
	}
}

sub do_entry_stuff
{
	my $self = shift;
	my $line = shift;
	my @out;
	
	if ($self->state eq 'enterbody') {
		my $loc = $self->{loc} || confess "local var gone missing" ;
		if ($line eq "\032" || $line eq '%1A' || uc $line eq "/EX") {
			no strict 'refs';
			push @out, &{$loc->{endaction}}($self);          # like this for < 5.8.0
			$self->func(undef);
			$self->state('prompt');
		} elsif ($line eq "\031" || uc $line eq "/ABORT" || uc $line eq "/QUIT") {
			push @out, $self->msg('m10');
			delete $loc->{lines};
			delete $self->{loc};
			$self->func(undef);
			$self->state('prompt');
		} else {
			push @{$loc->{lines}}, length($line) > 0 ? $line : " ";
			# i.e. it ain't and end or abort, therefore store the line
		}
	} else {
		confess "Invalid state $self->{state}";
	}
	return @out;
}

sub store_startup_script
{
	my $self = shift;
	my $loc = $self->{loc} || confess "local var gone missing" ;
	my @out;
	my $call = $loc->{call} || confess "callsign gone missing";
	confess "lines array gone missing" unless ref $loc->{lines};
	my $r = Script::store($call, $loc->{lines});
	if (defined $r) {
		if ($r) {
			push @out, $self->msg('m19', $call, $r);
		} else {
			push @out, $self->msg('m20', $call);
		}
	} else {
		push @out, "error opening startup script $call $!";
	} 
	return @out;
}

# Import any commands contained in any files in import_cmd directory
#
# If the filename has a recogisable callsign as some delimited part
# of it, then this is the user the command will be run as. 
#
sub import_cmd
{
	# are there any to do in this directory?
	return unless -d $cmdimportdir;
	unless (opendir(DIR, $cmdimportdir)) {
		LogDbg('err', "can\'t open $cmdimportdir $!");
		return;
	} 

	my @names = readdir(DIR);
	closedir(DIR);
	my $name;

	return unless @names;
	
	foreach $name (@names) {
		next if $name =~ /^\./;

		my $s = Script->new($name, $cmdimportdir);
		if ($s) {
			LogDbg('DXCommand', "Run import cmd file $name");
			my @cat = split /[^A-Za-z0-9]+/, $name;
			my ($call) = grep {is_callsign(uc $_)} @cat;
			$call ||= $main::mycall;
			$call = uc $call;
			my @out;
			
			
			$s->inscript(0);	# switch off script checks
			
			if ($call eq $main::mycall) {
				@out = $s->run($main::me, 1);
			} else {
				my $dxchan = DXChannel::get($call);
			    if ($dxchan) {
					@out = $s->run($dxchan, 1);
				} else {
					my $u = DXUser::get($call);
					if ($u) {
						$dxchan = $main::me;
						my $old = $dxchan->{call};
						my $priv = $dxchan->{priv};
						my $user = $dxchan->{user};
						$dxchan->{call} = $call;
						$dxchan->{priv} = $u->priv;
						$dxchan->{user} = $u;
						@out = $s->run($dxchan, 1);
						$dxchan->{call} = $old;
						$dxchan->{priv} = $priv;
						$dxchan->{user} = $user;
					} else {
						LogDbg('err', "Trying to run import cmd for non-existant user $call");
					}
				}
			}
			unless ($s->erase) {
				LogDbg('err', "Cannot remove $cmdimportdir/$name, its commands will run again: $!");
			}
			for (@out) {
				LogDbg('DXCommand', "Import cmd $name/$call}: $_");
			}
		} else {
			# keep the file: it may hold commands that have not been run
			LogDbg('err', "Failed to open $cmdimportdir/$name $!");
		}
	}
}

sub print_find_reply
{
	my ($self, $node, $target, $flag, $ms) = @_;
	my $sort = $flag == 2 ? "External" : "Local";
	$self->send("$sort $target found at $node in $ms ms" );
}

# send the most relevant motd
sub send_motd
{
	my $self = shift;
	my $motd;

	unless ($self->isregistered) {
		$motd = "${main::motd}_nor_$self->{lang}";
		$motd = "${main::motd}_nor" unless -e $motd;
	}
	$motd = "${main::motd}_$self->{lang}" unless $motd && -e $motd;
	$motd = $main::motd unless $motd && -e $motd;
	if ($self->conn->ax25) {
		if ($motd) {
			$motd = "${motd}_ax25" if -e "${motd}_ax25";
		} else {
			$motd = "${main::motd}_ax25" if -e "${main::motd}_ax25";
		}
	}
	$self->send_file($motd) if -e $motd;
}

# Punt off a long running command into a separate process
#
# This is called from commands to run some potentially long running
# function. The process forks and then runs the function and returns
# the result back to the cmd. 
#
# NOTE: this merely forks the current process and then runs the cmd in that (current) context.
#       IT DOES NOT START UP SOME NEW PROGRAM AND RELIES ON THE FACT THAT IT IS RUNNING DXSPIDER 
#       THE CURRENT CONTEXT!!
# 
# call: $self->spawn_cmd($original_cmd_line, \<function>, [cb => sub{...}], [prefix => "cmd> "], [progress => 0|1], [args => [...]]);
sub spawn_cmd
{
	my $self = shift;
	my $line = shift;
	my $cmdref = shift;
	my $call = $self->{call};
	my %args = @_;
	my @out;
	
	my $cb = delete $args{cb};
	my $prefix = delete $args{prefix};
	my $progress = delete $args{progress};
	my $args = delete $args{args} || [];
	my $t0 = [gettimeofday];

	no strict 'refs';

	# just behave normally if something has set the "one-shot" _nospawn in the channel
	if ($self->{_nospawn} || $main::is_win == 1) {
		eval { @out = $cmdref->(@$args); };
		if ($@) {
			DXDebug::dbgprintring(25);
			push @out, DXDebug::shortmess($@);
		}
		return @out;
	}
	
	my $fc = DXSubprocess->new;
#	$fc->serializer(\&encode_json);
#	$fc->deserializer(\&decode_json);
	$fc->run(
			 sub {
				 my $subpro = shift;
				 if (isdbg('progress')) {
					 my $s = qq{$self->{dcall} line: "$line"};
					 $s .= ", args: " . join(', ', map { defined $_ ? qq{'$_'} : q{'undef'} } @$args) if $args && @$args;
					 dbg($s);
				 }
				 eval {
					 ++$self->{_in_sub_process};
					 dbg "\$self->{_in_sub_process} = $self->{_in_sub_process}";
					 @out = $cmdref->(@$args);
					 --$self->{_in_sub_process} if $self->{_in_sub_process} > 0;
				 };
				 if ($@) {
					 DXDebug::dbgprintring(25);
					 push @out, DXDebug::shortmess($@);
				 }
				 return @out;
			 },
#			 $args,
			 sub {
				 my ($fc, $err, @res) = @_; 
				 my $dxchan = DXChannel::get($call);
				 return unless $dxchan && $dxchan == $self;

				 if ($err) {
					 my $s = "DXProt::spawn_cmd: call $self->{dcall} error $err";
					 dbg($s) if isdbg('chan');
					 $dxchan->send($s);
					 return;
				 }
				 if ($cb) {
					 # transform output if required
					 @res = $cb->($dxchan, @res);
				 }
				 if (@res) {
					 if (defined $prefix) {
						 $dxchan->send(map {"$prefix$_"} @res);
					 } else {
						 $dxchan->send(@res);
					 }
				 }
				 diffms("by $self->{dcall}", $line, $t0, scalar @res) if isdbg('progress');
			 });
	
	return @out;
}

sub user_count
{
    return ($users, $maxusers);
}


1;
__END__
