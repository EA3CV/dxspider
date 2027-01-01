package DXSSH::Spider;
use strict;
use warnings;
no warnings 'once';
use ExtMsg;
use Mojo::IOLoop;
use Mojo::IOLoop::Server;
use Mojo::IOLoop::Stream;
use DXUtil;
use DXDebug;
use DXSSH::Wire qw(frame take_frame password_to_wire password_from_wire privkey_to_wire pubkey_normalize valid_ip valid_host private_dir socket_path LIMIT QUEUE_LIMIT);
use Scalar::Util qw(weaken);
our $runtime;
our $listener;
our $node_key_state;   # 'ok' | 'absent' | 'inconsistent' | 'error' (set by DXSSH::Manager at startup; unset = not prepared)
sub start {
    my ($dir)=@_;
    die "DXSSH: already enabled\n" if $listener;
    my $path=socket_path($dir,'in.sock',0);
    my $srv=Mojo::IOLoop::Server->new;
    my $l=bless {server=>$srv,path=>$path,pending=>{},serial=>0},'DXSSH::Spider::Listener';
    my $weak=$l; weaken($weak);
    $srv->on(accept=>sub { my ($server,$handle)=@_; $weak ? $weak->accept($handle) : close($handle); });
    my $old=umask(0077);
    my $ok=eval { $srv->listen(path=>$path,backlog=>32); 1 }; umask($old);
    die "DXSSH: cannot create incoming socket\n" unless $ok;
    my @s=lstat($path); $l->{identity}=[$s[0],$s[1]];
    unless(chmod 0600,$path){$l->close_server; die "DXSSH: cannot protect incoming socket\n";}
    unless(eval{ $srv->start; 1 }){ $l->close_server; die "DXSSH: incoming listener start failed\n"; }
    $runtime=$dir; $listener=$l;
    return $l;
}
# SSH connection-script parser. No sockets, no logging, no credentials in errors.
# Parse the SSH branch only. The native interpreter must retain ownership of
# all other transports. The input array is not modified, even on failure.
sub _parse_connect_spec {
    my ($args, $remaining, $default_call) = @_;
    die "DXSSH: invalid parser input\n" unless defined $args && ref($remaining) eq 'ARRAY';
    $args =~ s/\r?\n\z//;
    $args =~ s/\r\z//;
    my ($host, $port) = $args =~ /\A[ \t]*([A-Za-z0-9._:%-]+)(?:[ \t]+([0-9]{1,5}))?[ \t]*\z/;
    die "DXSSH: invalid host or port\n" unless valid_host($host);
    $port = 22 unless defined $port;
    die "DXSSH: invalid port\n" unless $port >= 1 && $port <= 65535;
    my @lines;
    for my $original (@$remaining) {
        my $line = $original;
        die "DXSSH: invalid script line\n" if !defined($line) || ref($line);
        $line =~ s/(?:\r\n|\n|\r)\z//;
        next if $line =~ /\A\s*(?:\#.*)?\z/;
        push @lines, $line;
    }
    # Match the documented expect/send idiom, not arbitrary remote shell chat.
    my $login_line = shift @lines // '';
    my ($expect_login, $login) = _pair($login_line);
    die "DXSSH: login instruction required\n" unless defined($login) && $expect_login =~ /\A(?:login|ogin)\s*:?\s*\z/i;
    die "DXSSH: invalid login callsign\n" unless DXUtil::is_callsign(uc $login);
    # Authentication method. "auth key" takes the place of the password pair and selects the node's own key pair; "auth password"
    # is an explicit synonym of the historical form and is followed by the usual password pair. Without an auth line the script
    # means exactly what it always meant. With "auth key" no password is accepted or tried.
    my $auth = 'password';
    my $pass_line = shift @lines // '';
    if ($pass_line =~ /\A[ \t]*auth[ \t]+(key|password)[ \t]*\z/i) {
        $auth = lc $1;
        $pass_line = $auth eq 'password' ? (shift(@lines) // '') : '';
    }
    my $password;
    if ($auth eq 'key') {
        die "DXSSH: password not allowed with auth key\n" if @lines && defined((_pair($lines[0]))[1]);
    } else {
        my ($expect_pass, $pw) = _pair($pass_line);
        die "DXSSH: password instruction required\n" unless defined($pw) && $expect_pass =~ /\A(?:password|assword|passwd|ssword|word)\s*:?\s*\z/i;
        die "DXSSH: nonempty password required\n" unless length($pw) && $pw !~ /[\x00\r\n]/;
        $password = $pw;
    }
    my $remote = $default_call;
    if (@lines) {
        my $line = shift @lines;
        my ($call, $sort) = $line =~ /\A\s*client[ \t]+(\S+)(?:[ \t]+(\S+))?[ \t]*\z/i;
        die "DXSSH: unsupported instruction after credentials\n" unless defined $call;
        die "DXSSH: invalid client transport\n" if defined($sort) && lc($sort) ne 'ssh' && lc($sort) ne 'telnet';
        $remote = $call;
    }
    die "DXSSH: unexpected instructions after client\n" if @lines;
    die "DXSSH: invalid remote callsign\n" unless defined($remote) && DXUtil::is_callsign(uc $remote);
    return { host => $host, port => 0+$port, login => $login, password => $password, auth => $auth,
             remote_call => uc($remote), transport => 'ssh' };
}
sub _pair {
    my ($line) = @_;
    return $line =~ /\A[ \t]*'([^'\r\n]*)'[ \t]+'([^'\r\n]*)'[ \t]*\z/;
}

sub outgoing {
    my ($conn,$args)=@_;
    # Parse immediately; no credentials pass through native chat or raw tracing.
    die "DXSSH: transport disabled\n" unless $runtime && $listener;
    my $path=socket_path($runtime,'out.sock',1);
    my $spec=_parse_connect_spec($args,$conn->{cmd},$conn->{call});
    my $target=DXUtil::normalise_call($spec->{remote_call});
    my $u=DXUser::get_current($target);
    die "DXSSH: outgoing requires a configured node\n" unless $u &&
        ($u->{call}//'') eq $target && $u->is_node && !$u->lockout;
    die "DXSSH: node already connected\n" if DXChannel::get($target);
    # Explicit client line may confirm, never redirect, the target.
    die "DXSSH: client identity differs from target\n" unless $target eq $conn->{call};
    my $req;
    if (($spec->{auth}//'password') eq 'key') {
        # The node's own pair, prepared at startup. Nothing else is ever tried when the script asks for a key.
        my (undef,$priv)=DXUser::ssh_node_keys();
        die "DXSSH: node key unavailable\n" unless ($node_key_state//'') eq 'ok' && defined($priv) && DXSSH::Wire::privkey_valid($priv);
        $req=frame({v=>1,op=>'connect',host=>$spec->{host},port=>$spec->{port},login=>$spec->{login},auth=>'key',key=>privkey_to_wire($priv)});
        undef $priv;
    } else {
        $req=frame({v=>1,op=>'connect',host=>$spec->{host},port=>$spec->{port},login=>$spec->{login},password=>password_to_wire(delete $spec->{password})});
    }
    my $login=$spec->{login};
    delete $conn->{cmd};
    bless $conn,'DXSSH::Spider::Conn';
    # Real authentication method of this link, for reports ($spec->{auth} is always 'key' or 'password').
    $conn->{authmethod} = (($spec->{auth} // 'password') eq 'key') ? 'publickey' : 'password';
    $conn->{state}='SX_TX'; $conn->{csort}='ssh'; $conn->{sort}='Outgoing';
    $conn->{observed_peer_login}=uc $login;
    DXDebug::dbg("DXSSH outgoing $target to [$spec->{host}]:$spec->{port}");
    $conn->{ssh_wire}=''; $conn->{ssh_buffer}='';
    # Native timeout and disconnect commands remain authoritative.
    # Never call Msg::connect with the Unix socket, since it is not a TCP peer.
    my $w=$conn; weaken($w);
    $conn->{ssh_client_id}=Mojo::IOLoop->client({path=>$path,timeout=>5}=>sub{
        my ($loop,$err,$stream)=@_;
        unless($w && !$w->{disconnecting}){ $stream->close if $stream; return; }
        delete $w->{ssh_client_id};
        if($err || !$stream){ $req=''; $w->_setup_failure('ipc_unavailable'); $w->disconnect; return; }
        my $ok=eval { local $SIG{__DIE__}='DEFAULT'; $w->_attach($stream); $stream->write($req); 1 }; $req='';
        unless ($ok) { $w->_setup_failure('ipc_invalid'); $w->disconnect; }
    });
    return 1;
}

package DXSSH::Spider::Listener;
use strict;
use warnings;
use Scalar::Util qw(weaken);
sub accept {
    my ($l,$handle)=@_;
    if(keys(%{$l->{pending}})>=32){close $handle; return;}
    my $c=DXSSH::Spider::Conn->new(\&main::new_channel);
    $c->{sort}='Incoming'; $c->{csort}='ssh'; $c->{state}='SX_RX';
    $c->{transport_peerhost}='unix'; $c->{proxy_seen}=1; # never a direct local console
    $c->{ssh_wire}=''; $c->{ssh_buffer}='';
    my $id=++$l->{serial}; $l->{pending}{$id}=$c;
    my $w=$l; weaken($w);
    $c->{ssh_release_pending}=sub { delete $w->{pending}{$id} if $w; };
    my $stream=Mojo::IOLoop::Stream->new($handle);
    $c->_attach($stream);
    $c->_dotimeout(10);
}
sub close_server {
    my ($l)=@_;
    if(my $srv=delete $l->{server}){ $srv->stop; }
    $_->disconnect for values %{$l->{pending}};
    my @s=lstat($l->{path}); my $i=$l->{identity};
    unlink $l->{path} if @s && $i && -S _ && $s[0]==$i->[0] && $s[1]==$i->[1];
    $DXSSH::Spider::runtime=undef; $DXSSH::Spider::listener=undef;
}

package DXSSH::Spider::Conn;
use strict;
use warnings;
no warnings 'once';
our @ISA=('ExtMsg');
use DXSSH::Wire qw(frame take_frame password_from_wire valid_ip valid_port QUEUE_LIMIT shell_output);
use Scalar::Util qw(weaken);
# Native cluster admission installs its own callbacks after it has a DXChannel.
sub _attach {
    my ($c,$stream)=@_;
    $c->{sock}=$stream;
    my $w=$c; weaken($w);
    $stream->timeout(0);
    $stream->on(read=>sub{
        my ($st,$b)=@_; return unless $w && !$w->{disconnecting};
        my $ok=eval { local $SIG{__DIE__}='DEFAULT'; $w->_rcv($b); 1 };
        unless ($ok) { $w->_setup_failure('ipc_invalid'); $w->disconnect; }
    });
    $stream->on(close=>sub { if ($w && !$w->{ssh_admitted} && !$w->{disconnecting}) { $w->_setup_failure('ipc_closed'); $w->disconnect; } });
    $stream->on(error=>sub { if ($w && !$w->{ssh_admitted} && !$w->{disconnecting}) { $w->_setup_failure('ipc_error'); $w->disconnect; } });
    $stream->start;
}
sub _release_pending {
    my ($c)=@_;
    if(my $r=delete $c->{ssh_release_pending}){ $r->(); }
}
# Optional notification from native user teardown, not typed text.
sub mark_voluntary_close {
    my ($c)=@_;
    $c->{ssh_bye}=1 if $c->{ssh_exit_control} && $c->{ssh_admitted} && !$c->{disconnecting};
}
sub disconnect {
    my ($c)=@_;
    if($c->{ssh_admitting}){
        $c->{ssh_rejected}=1; $c->{disconnecting}=1;
        return;
    }
    $c->_setup_failure('setup_failed') unless $c->{disconnecting};
    if(defined(my $id=delete $c->{ssh_client_id})){ Mojo::IOLoop->remove($id); }
    # All native output (including logout) precedes this last control marker.
    if (!$c->{disconnecting} && delete($c->{ssh_bye}) && $c->{ssh_exit_control}) {
        if (my $st=$c->{sock}) {
            $st->write("\0\1") if $st->bytes_waiting+2<=QUEUE_LIMIT;
        }
    }
    $c->_release_pending;
    delete @{$c}{qw(ssh_wire ssh_buffer ssh_input ssh_line ssh_cr ssh_escape)};
    return $c->SUPER::disconnect(@_[1..$#_]);
}
# Log only fixed diagnostic identifiers, not exceptions or IPC payloads.
sub _setup_failure {
    my ($c,$reason)=@_;
    return unless $c->{outgoing} && !$c->{ssh_admitted} && !$c->{ssh_failure_logged}++;
    $reason='setup_failed' unless defined($reason) && !ref($reason) &&
        $reason =~ /\A(?:setup_timeout|tcp_failed|client_setup_failed|ssh_failed|host_key_changed|host_key_other|host_key_store_error|host_key_not_trusted|password_denied|key_denied|key_unusable|backend_unavailable|admission_denied|ipc_invalid|ipc_unavailable|ipc_closed|ipc_error)\z/;
    DXDebug::dbg("DXSSH outgoing $c->{call} failed: $reason");
}
sub _rcv {
    my ($c,$b)=@_;
    return if $c->{disconnecting};
    if($c->{ssh_admitted}) {
        if($c->{ssh_terminal_pending}) {
            $c->{ssh_wire}.=$b;
            die if length($c->{ssh_wire})>QUEUE_LIMIT;
            my $r=take_frame(\$c->{ssh_wire}); return unless $r;
            die unless ($r->{v}//0)==1 && ($r->{op}//'') eq 'terminal' &&
                defined($r->{pty}) && !ref($r->{pty}) && $r->{pty}=~/\A[01]\z/;
            $c->{ssh_pty}=$r->{pty} && $c->{ssh_interactive} ? 1 : 0;
            delete $c->{ssh_terminal_pending};
            $b=delete($c->{ssh_wire})//'';
        }
        $c->_receive_data($b) if length($b);
        return;
    }
    my $state=$c->{state};
    die unless $state eq 'SX_RX' || $state eq 'SX_TX';
    $c->{ssh_wire}.=$b;
    die if length($c->{ssh_wire})>QUEUE_LIMIT;
    my $req=take_frame(\$c->{ssh_wire}); return unless $req;
    my $extra=delete $c->{ssh_wire};
    if($state eq 'SX_RX') {
        die if length($extra);
        if(($req->{op}//'') eq 'probe_key') { $c->_probe($req); return; }
        $c->_authenticate($req);
    } else {
        unless(($req->{v}//0)==1 && ($req->{op}//'') eq 'connected' && valid_ip($req->{peer}) && valid_ip($req->{local}) &&
                valid_port($req->{peerport}) && valid_port($req->{localport})){
            $c->_setup_failure(($req->{op}//'') eq 'denied' ? $req->{reason} : 'ipc_invalid');
            $c->disconnect; return;
        }
        $c->{peerhost}=$req->{peer}; $c->{sockhost}=$req->{local};
        $c->{peerport}=$req->{peerport}; $c->{sockport}=$req->{localport};
        my $u=DXUser::get_current($c->{call});
        unless($u && ($u->{call}//'') eq $c->{call} && $u->is_node && !$u->lockout) {
            $c->_setup_failure('admission_denied'); $c->disconnect; return;
        }
        if($c->_admit($c->{call},'O')) {
            DXDebug::dbg("DXSSH outgoing $c->{call} connected [$c->{peerhost}]:$c->{peerport}");
            $c->_receive_data($extra) if length($extra);
        } else { $c->_setup_failure('admission_denied'); }
    }
}
sub _authenticate {
    my ($c,$req)=@_;
    my $call=$req->{call};
    unless(($req->{v}//0)==1 && ($req->{op}//'') eq 'authenticate' &&
      defined($req->{terminal_control}) && !ref($req->{terminal_control}) && $req->{terminal_control} eq '1' && defined($call) && !ref($call) &&
      valid_ip($req->{peer}) && valid_ip($req->{local}) && valid_port($req->{peerport}) && valid_port($req->{localport}) && length($call)<=25){ $c->_deny; return; }
    $call=uc $call;
    unless(DXUtil::is_callsign($call) && ($main::allowslashcall || $call!~m!/!)){ $c->_deny; return; }
    $call=DXUtil::normalise_call($call);
    my $method=defined($req->{method}) ? $req->{method} : 'password';
    unless(!ref($method) && ($method eq 'password' || $method eq 'publickey')){ $c->_deny; return; }
    my $user;
    if($method eq 'publickey') {
        # The gateway only forwards the key of a signature libssh verified. Same exact persistent identity as for a
        # password, and the key must be the one registered for THIS callsign (no inheritance between callsigns or SSIDs).
        $user=_key_user($call,$req->{key});
        unless($user){ $c->_deny; return; }
    } else {
        my $pw=eval { password_from_wire(delete $req->{password}) };
        $user=defined($pw)?DXUser::get_current($call):undef;
        # Exact persistent identity and nonempty existing password. No anonymous SSH,
        # no local exception, no automatic record creation, no Web role conversion.
        unless($user && ($user->{call}//'') eq $call && ($user->is_user || $user->is_node) &&
          defined($user->passwd) && length($user->passwd) && $pw eq $user->passwd){ $c->_deny; return; }
        undef $pw;
    }
    $c->{peerhost}=$req->{peer}; $c->{sockhost}=$req->{local};
    $c->{peerport}=$req->{peerport}; $c->{sockport}=$req->{localport};
    # usedpasswd means "credential verified by the transport" (password or public key): privilege, session replacement
    # and operational-session checks in the core read it. authmethod says which one, for reports.
    $c->{usedpasswd}=1; $c->{authmethod}=$method;
    $c->{ssh_exit_requested}=1 if defined($req->{exit_control}) &&
        !ref($req->{exit_control}) && $req->{exit_control} eq '1';
    $c->{echo}=$user->is_user ? 1 : 0;  # native start() may disable it
    $c->_admit($call,'A');
}
# The record of exactly this callsign if it is a user or node whose registered public key is $key; otherwise undef.
sub _key_user {
    my ($call,$key)=@_;
    $key=DXSSH::Wire::pubkey_normalize($key);
    return undef unless defined($key);
    my $user=DXUser::get_current($call);
    return undef unless $user && ($user->{call}//'') eq $call && ($user->is_user || $user->is_node);
    my $reg=DXSSH::Wire::pubkey_normalize($user->ssh_pubkey);
    return (defined($reg) && $reg eq $key) ? $user : undef;
}
# Authorization probe from the gateway (part of the SSH public-key exchange): answers only whether this key is registered
# for this callsign. It is not an admission: no channel, no lockout/TML evaluation and no session state are touched.
sub _probe {
    my ($c,$req)=@_;
    my $call=$req->{call}; my $ok=0;
    if(($req->{v}//0)==1 && defined($call) && !ref($call) && length($call)<=25) {
        $call=uc $call;
        if(DXUtil::is_callsign($call) && ($main::allowslashcall || $call!~m!/!)) {
            $ok=1 if _key_user(DXUtil::normalise_call($call),$req->{key});
        }
    }
    if(my $stream=$c->{sock}){ $stream->write(frame({v=>1,op=>$ok?'key_ok':'denied'})); }
    $c->disconnect;
}
sub _deny {
    my ($c)=@_;
    if(my $stream=$c->{sock}){ $stream->write(frame({v=>1,op=>'denied'})); }
    $c->disconnect;
}
sub _admit {
    my ($c,$call,$dir)=@_;
    my $previous=$Msg::conns{$call};
    $c->{ssh_admitting}=1;
    my $ok=eval {
        if($dir eq 'A'){ $c->_session_admission($call,'ssh'); }
        else { $c->to_connected($call,'O','ssh'); }
        1;
    };
    delete $c->{ssh_admitting};
    # State C is not proof of admission. Check the actual channel identity.
    my $effective=$c->{call}//$call;
    my $channel=DXChannel::get($effective);
    my $owned=$channel && $channel->{conn} && $channel->{conn}==$c;
    # An interactive SSH session must run under exactly the authenticated call.
    unless($ok && $owned && $channel->{state} && !$channel->{disconnecting} &&
           ($dir ne 'A' || $effective eq $call) && !$c->{ssh_rejected} && !$c->{disconnecting} && !$c->{disable_read}) {
        delete $c->{disconnecting};
        if($previous && $previous!=$c && !$previous->{disconnecting}){
            my $old=DXChannel::get($call);
            $Msg::conns{$call}=$previous if $old && $old->{conn} && $old->{conn}==$previous;
        }
        if($owned){ eval { $channel->disconnect; 1 }; }
        unless($c->{disconnecting}){
            if($dir eq 'A'){ $c->_deny; } else { $c->_setup_failure('admission_denied'); $c->disconnect; }
        }
        return 0;
    }
    if ($effective ne $call && $previous && $previous!=$c && !$previous->{disconnecting}) {
        my $old=DXChannel::get($call);
        $Msg::conns{$call}=$previous if $old && $old->{conn} && $old->{conn}==$previous;
    }
    $c->{ssh_admitted}=1;
    $c->{ssh_interactive}=($dir eq 'A' && $channel->is_user) ? 1 : 0;
    if ($dir eq 'A') {
        $c->{ssh_terminal_pending}=1;
        $c->{ssh_wire}='';
    }
    $c->_release_pending;
    # The control acknowledgement must precede all data emitted by DXChannel::start.
    if($dir eq 'A') {
        my $reply={v=>1,op=>'accepted',terminal_control=>1};
        if (delete($c->{ssh_exit_requested}) && $c->{ssh_interactive}) {
            $c->{ssh_exit_control}=1; $reply->{exit_control}=1;
        }
        $c->{sock}->write(frame($reply));
    }
    my $data=delete($c->{ssh_buffer})//'';
    $c->_write_data($data) if length($data);
    return 1;
}
# Do not route E/B/Z/A internal controls as application bytes. SSH is not Telnet.
sub send_now {
    my ($c,$msg)=@_;
    return if $c->{disconnecting} || !defined($msg);
    if ($msg=~/\AE[-\w\/]+\|([01])\z/) {
        $c->{echo}=$1; return;
    }
    return if $msg=~/\A[ABEZ]/;
    $msg=~s{\A[-\w/]+\|}{};
    $c->_write_data($msg.$c->{lineend});
}
sub send_later { goto &send_now; }
sub send_raw { my ($c,$b)=@_; $c->_write_data($b) unless $c->{disconnecting}; }
sub _write_data {
    my ($c,$b)=@_; return if $c->{disconnecting};
    if(!$c->{ssh_admitted}){
        die if length($c->{ssh_buffer}//'')+length($b)>QUEUE_LIMIT;
        $c->{ssh_buffer}.=$b; return;
    }
    my $stream=$c->{sock} or return;
    my $wire=$c->{ssh_exit_control} ? shell_output($b) : $b;
    if(length($wire)+$stream->bytes_waiting>QUEUE_LIMIT){
        # Fixed numeric fields only, never payload: the slow-consumer/burst drop must be diagnosable.
        DXDebug::dbg("DXSSH ".($c->{call}//'?')." output queue limit exceeded (waiting=".$stream->bytes_waiting." chunk=".length($wire)." limit=".QUEUE_LIMIT."), disconnecting");
        $c->disconnect; return;
    }
    $stream->write($wire);
    $Msg::total_out+=length($b); $c->{dataout}+=length($b);
    ++$Msg::total_lines_out; ++$c->{linesout};
}
# Input counters count IPC application bytes, never control frames or passwords
# in the authentication request. Native command processing is synchronous.
sub _receive_data {
    my ($c,$b)=@_; return if $c->{disconnecting} || $c->{disable_read};
    $Msg::total_in+=length($b); $c->{datain}+=length($b);
    $c->{ssh_input}.=$b;
    die if length($c->{ssh_input})+length($c->{ssh_line}//'')>QUEUE_LIMIT;
    return if $c->{ssh_lines_scheduled};
    $c->_drain_input;
}
sub _line {
    my ($c,$line)=@_;
    return if $c->{disconnecting} || $c->{disable_read};
    ++$c->{linesin}; ++$Msg::total_lines_in;
    &{$c->{rproc}}($c,"I$c->{call}|$line");
}
sub _echo_allowed {
    my ($c)=@_;
    return 0 unless $c->{echo};
    my $ch=DXChannel::get($c->{call});
    return 0 unless $ch && $ch->{conn} && $ch->{conn}==$c && $ch->is_user;
    # The native passwd/sysop state machine controls secret input; do not
    # echo a following line even when several lines share a TCP/IPC read.
    return 0 if ($ch->{state}//'')=~/\A(?:passwd[12]?|sysop)\z/;
    return 1;
}
sub _drain_input {
    my ($c)=@_;
    return if $c->{disconnecting} || $c->{disable_read};
    my $lines=0;
    if ($c->{ssh_pty}) {
        # Only a negotiated PTY on a native USER channel gets terminal editing.
        # Node sessions, even if a peer requests PTY, remain raw LF/CRLF.
        my $input=$c->{ssh_input}//'';
        my ($i,$echo)=(0,'');
        my $show=$c->_echo_allowed;
        my $limit=length($input)<16384 ? length($input) : 16384;
        while ($i<$limit && $lines<128) {
            my $ch=substr($input,$i++,1);
            if (delete $c->{ssh_cr}) { next if $ch eq "\n"; }
            # Discard unsupported escape sequences (cursor keys, etc.), not
            # their printable suffix. Bounded even on a malformed sequence.
            if (my $esc=$c->{ssh_escape}) {
                if ($esc eq 'ESC') {
                    $c->{ssh_escape}=($ch eq '[' || $ch eq 'O')?'SEQ':'';
                    $c->{ssh_escape_len}=0;
                } else {
                    delete $c->{ssh_escape} if $ch=~/[\x40-\x7e]/ || ++$c->{ssh_escape_len}>=32;
                }
                next;
            }
            if ($ch eq "\e") { $c->{ssh_escape}='ESC'; next; }
            if ($ch eq "\r" || $ch eq "\n") {
                $c->{ssh_cr}=1 if $ch eq "\r";
                $echo.="\r\n" if $show;
                $c->_write_data($echo) if length($echo); $echo='';
                return if $c->{disconnecting};
                my $line=delete($c->{ssh_line})//'';
                ++$lines; $c->_line($line);
                return if $c->{disconnecting} || $c->{disable_read};
                $show=$c->_echo_allowed;
            } elsif ($ch eq "\x08" || $ch eq "\x7f") {
                if (length($c->{ssh_line}//'')) {
                    chop $c->{ssh_line}; $echo.="\x08 \x08" if $show;
                }
            } elsif ($ch eq "\x03") {
                # Discard the unfinished line, not execute it or change privilege.
                delete $c->{ssh_line}; $echo.="^C\r\n" if $show;
            } elsif ($ch eq "\x04") {
                if (!length($c->{ssh_line}//'')) { $c->disconnect; return; }
            } elsif ($ch eq "\t" || $ch ge ' ' && $ch ne "\x7f") {
                $c->{ssh_line}.=$ch; $echo.=$ch if $show;
                die if length($c->{ssh_line})>8192;
            }
        }
        substr($c->{ssh_input},0,$i,'');
        $c->_write_data($echo) if length($echo);
        return if $c->{disconnecting};
    } else {
        # Retain exact node/automation bytes except the LF/CRLF delimiter.
        # Reject embedded CR rather than leave an unprocessable input queue.
        while ($lines<128 && $c->{ssh_input}=~s/\A([^\n]*)\n//) {
            my $line=$1; $line=~s/\r\z//;
            die if $line=~/\r/;
            ++$lines; $c->_line($line);
            return if $c->{disconnecting} || $c->{disable_read};
        }
    }
    if (length($c->{ssh_input}//'') && ($c->{ssh_pty} || $c->{ssh_input}=~/\n/)) {
        $c->{ssh_lines_scheduled}=1; my $w=$c; weaken($w);
        Mojo::IOLoop->next_tick(sub {
            return unless $w; delete $w->{ssh_lines_scheduled};
            return if $w->{disconnecting};
            my $ok=eval { $w->_drain_input; 1 }; $w->disconnect unless $ok;
        });
    }
    delete $c->{ssh_input} unless length($c->{ssh_input}//'');
}
1;
