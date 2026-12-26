package DXSSH::Gateway;
use strict;
use warnings;
use Mojo::IOLoop;
use Mojo::IOLoop::Server;
use Mojo::IOLoop::Client;
use Socket ();
use Mojo::IOLoop::Stream;
use Scalar::Util qw(weaken);
use DXSSH::LibSSH;
use DXSSH::Wire qw(frame take_frame password_to_wire password_from_wire valid_ip valid_host valid_port private_dir private_file socket_path LIMIT QUEUE_LIMIT);
use POSIX ();
# FFI entry points live in one module, without private libssh ABI.
sub L { no strict 'refs'; my $f=shift; return &{"DXSSH::LibSSH::$f"}(@_); }
use constant { AGAIN=>-2, EOF=>-127, AUTH_AGAIN=>4, MAX_WORK=>8, CHUNK=>16384 };
sub new {
    my ($class,%o)=@_;
    my $self=bless { %o, sessions=>{}, serial=>0, pending=>{}, pending_rx=>{}, timeout=>($o{timeout}//30) },$class;
    private_dir($self->{runtime}); private_file($self->{host_key}); private_file($self->{known_hosts});
    die "DXSSH: invalid setup timeout\n" unless $self->{timeout}=~/\A\d+\z/ && $self->{timeout}>=5 && $self->{timeout}<=120;
    $self->{version}=DXSSH::LibSSH::init();
    $self->{bind}=DXSSH::LibSSH::new_bind($self->{host_key});
    return $self;
}
sub start {
    my ($g)=@_;
    my $path=socket_path($g->{runtime},'out.sock',0);
    my $unix=Mojo::IOLoop::Server->new;
    $g->{tcp}=[]; $g->{unix}=$unix;
    my $weak=$g; weaken($weak);
    $unix->on(accept=>sub { my ($srv,$h)=@_; $weak ? $weak->_outgoing($h) : close($h); });
    # Explicitly private socket; no automatic deletion of a pre-existing endpoint.
    my $old=umask(0077);
    my $ok=eval { $unix->listen(path=>$path,backlog=>32); 1 };
    umask($old);
    die "DXSSH: cannot create outgoing socket\n" unless $ok;
    my @s=lstat($path); $g->{socket_identity}=[$s[0],$s[1]];
    chmod 0600,$path or die "DXSSH: cannot protect outgoing socket\n";
    my $listeners=$g->{listeners} // [[$g->{address}//'127.0.0.1',$g->{port}//2222]];
    for my $entry (@$listeners) {
        my ($addr,$port)=@$entry;
        die "DXSSH: invalid SSH listener\n" unless valid_ip($addr) && valid_port($port);
        my $tcp=Mojo::IOLoop::Server->new;
        push @{$g->{tcp}},$tcp;
        $tcp->on(accept=>sub { my ($srv,$h)=@_; $weak ? $weak->_incoming($h) : close($h); });
        $tcp->listen(address=>$addr,port=>$port,backlog=>32);
    }
    $unix->start; $_->start for @{$g->{tcp}};
    return $g->{tcp}[0]->port;
}
sub stop {
    my ($g)=@_;
    $_->stop for @{delete($g->{tcp}) // []};
    if (my $s=delete $g->{unix}) { $s->stop; }
    $_->close('shutdown') for values %{$g->{sessions}};
    if (my $b=delete $g->{bind}) { L('ssh_bind_free',$b); }
    my $p="$g->{runtime}/out.sock"; my @s=lstat($p);
    my $i=delete $g->{socket_identity};
    unlink $p if $i && @s && -S _ && $s[0]==$i->[0] && $s[1]==$i->[1];
}
sub _session {
    my ($g,$dir,$peer)=@_;
    # Bound only incomplete handshakes, never the number of admitted sessions.
    return if keys(%{$g->{pending}})>=32;
    return if $dir eq 'rx' && ($g->{pending_rx}{$peer}//0)>=4;
    my $id=++$g->{serial};
    my $s=bless { owner=>$g,id=>$id,dir=>$dir,peer=>$peer,state=>'new',wire=>'',to_ssh=>'',attempts=>0 },'DXSSH::Gateway::Session';
    weaken($s->{owner}); $g->{sessions}{$id}=$s;
    $g->{pending}{$id}=1; ++$g->{pending_rx}{$peer} if $dir eq 'rx';
    my $w=$s; weaken($w);
    $s->{timer}=Mojo::IOLoop->timer($g->{timeout}=>sub { $w->close('setup_timeout') if $w });
    return $s;
}
sub _incoming {
    my ($g,$h)=@_;
    my $peer=eval{$h->peerhost}; my $local=eval{$h->sockhost};
    my $peerport=eval{$h->peerport}; my $localport=eval{$h->sockport};
    for my $r (\$peer,\$local) { $$r=~s/%[A-Za-z0-9_.-]{1,64}\z// if defined $$r && !ref $$r; }
    unless (valid_ip($peer) && valid_ip($local) && valid_port($peerport) && valid_port($localport)) {
        my $p=defined($peer) && $peer=~/\A[0-9A-Fa-f:.%A-Za-z_-]{1,80}\z/ ? $peer : '?';
        warn "DXSSH rx: connection from $p rejected: unsupported peer or local address\n";
        close $h; return;
    }
    my $s=$g->_session('rx',$peer); unless($s) { close $h; return; }
    $s->{local_ip}=$local; $s->{peerport}=$peerport; $s->{localport}=$localport; $s->{remote_handle}=$h;
    $s->_guard(sub {
        my $ssh=$s->{ssh}=L('ssh_new') or die;
        # libssh owns the accepted fd. The reactor uses an independent duplicate.
        my $fd=POSIX::dup(fileno($h)); die unless defined($fd) && $fd>=0;
        my $rc=L('ssh_bind_accept_fd',$g->{bind},$ssh,$fd);
        if($rc!=0) { POSIX::close($fd) if L('ssh_get_fd',$ssh)!=$fd; die; }
        $s->_init_packet_counter;
        L('ssh_set_blocking',$ssh,0);
        $s->{state}='rx_kex'; $s->_watch_remote; $s->drive;
    },'accept_failed');
}
sub _outgoing {
    my ($g,$h)=@_;
    my $s=$g->_session('tx',''); unless($s) { close $h; return; }
    $s->{state}='tx_request';
    $s->_attach_local(Mojo::IOLoop::Stream->new($h));
}
sub _release_pending {
    my ($g,$s)=@_;
    return unless delete $g->{pending}{$s->{id}};
    if ($s->{dir} eq 'rx') {
        my $p=$s->{peer};
        delete $g->{pending_rx}{$p} unless --$g->{pending_rx}{$p};
    }
}
sub count { scalar keys %{$_[0]->{sessions}} }

package DXSSH::Gateway::Session;
use strict;
use warnings;
use Scalar::Util qw(weaken);
use DXSSH::Wire qw(frame take_frame password_to_wire password_from_wire privkey_from_wire valid_ip valid_host valid_port private_file socket_path LIMIT QUEUE_LIMIT shell_decode);
use constant { AGAIN=>-2, EOF=>-127, AUTH_AGAIN=>4, MAX_WORK=>8, CHUNK=>16384 };
sub L { goto &DXSSH::Gateway::L; }
sub _guard {
    my ($s,$cb,$reason)=@_; return if $s->{closed};
    my $ok=eval { $cb->(); 1 };
    $s->close($reason) unless $ok || $s->{closed};
}
sub _attach_local {
    my ($s,$stream)=@_;
    $s->{local}=$stream; my $w=$s; weaken($w);
    $stream->timeout(0);
    $stream->on(read=>sub { my ($st,$b)=@_; $w->_guard(sub{$w->_local_read($b)},'ipc_invalid') if $w; });
    $stream->on(error=>sub { $w->close('ipc_error') if $w });
    $stream->on(close=>sub { $w->_local_closed if $w });
    $stream->start;
}
sub _local_closed {
    my ($s)=@_; return if $s->{closed};
    delete $s->{local};
    if ($s->{exit_pending}) { $s->close('ipc_invalid'); return; }
    if($s->{state} eq 'active') {
        $s->{state}='drain'; my $w=$s; weaken($w);
        $s->{timer}=Mojo::IOLoop->timer(3=>sub{$w->close('drain_timeout') if $w});
        $s->drive;
    } else { $s->close('ipc_closed'); }
}
sub _local_write {
    my ($s,$b)=@_; my $st=$s->{local} or die;
    return unless length($b);
    die if length($b)+$st->bytes_waiting>QUEUE_LIMIT;
    # Mojo::IOLoop::Stream::is_writing also checks drain subscribers.
    # A permanent subscriber keeps a write watcher active even with no
    # bytes queued. Register only one one-shot callback per pending batch.
    if (!$s->{local_drain_pending}) {
        $s->{local_drain_pending}=1;
        my $w=$s; weaken($w);
        $st->write($b=>sub {
            return unless $w;
            delete $w->{local_drain_pending};
            $w->drive unless $w->{closed};
        });
    } else {
        $st->write($b);
    }
}
sub _local_read {
    my ($s,$b)=@_;
    if ($s->{state} eq 'active' || ($s->{dir} eq 'rx' && $s->{auth_ok})) {
        $s->_append_backend($b); $s->drive; return;
    }
    die unless $s->{state} eq 'tx_request' || $s->{state} eq 'rx_wait_backend';
    $s->{wire}.=$b;
    die if length($s->{wire})>QUEUE_LIMIT;
    my $r=take_frame(\$s->{wire}); return unless $r;
    if ($s->{state} eq 'tx_request') {
        die if length($s->{wire}) || ($r->{op}//'') ne 'connect' || ($r->{v}//0)!=1;
        die unless valid_host($r->{host}) && valid_port($r->{port}) && defined($r->{login}) && !ref($r->{login}) && $r->{login}=~/\A[A-Za-z0-9\/-]{3,25}\z/;
        # auth=>'key' selects the node's own key pair; the password field must then be absent (never a fallback).
        my $auth=defined($r->{auth}) ? $r->{auth} : 'password';
        die unless !ref($auth) && ($auth eq 'password' || $auth eq 'key');
        if($auth eq 'key') { die if exists $r->{password}; $s->{authkey_pem}=privkey_from_wire(delete $r->{key}); }
        else { die if exists $r->{key}; $s->{password}=password_from_wire(delete $r->{password}); }
        $s->{auth}=$auth; delete $r->{auth};
        @$s{qw(host port login)}=@$r{qw(host port login)};
        $s->{state}='tx_tcp'; $s->_tcp_connect;
    } else {
        my $m=delete $s->{auth_message} or die;
        if (delete $s->{probe}) {
            my $ok=(($r->{op}//'') eq 'key_ok' && ($r->{v}//0)==1) ? 1 : 0;
            die if length($s->{wire});
            # The probe connection to the node ends here; it is not the session's backend stream.
            if (my $st=delete $s->{local}) { $st->unsubscribe($_) for qw(read error close); $st->close; }
            my $rc=1;
            if ($ok) { $rc=L('ssh_message_auth_reply_pk_ok_simple',$m); }
            else { L('ssh_message_auth_set_methods',$m,6); $rc=L('ssh_message_reply_default',$m); }
            L('ssh_message_free',$m);
            die if $rc!=0;
            $s->{wire}=''; $s->{state}='rx_auth'; $s->_update_watch; $s->_later;
            return;
        }
        if (($r->{op}//'') ne 'accepted' || ($r->{v}//0)!=1) {
            L('ssh_message_reply_default',$m); L('ssh_message_free',$m);
            $s->close('admission_denied'); return;
        }
        my $rc=L('ssh_message_auth_reply_success',$m,0); L('ssh_message_free',$m);
        die if $rc!=0;
        # Only a paired adapter that advertises this extension receives a
        # terminal frame. Existing synthetic/raw backends remain byte-transparent.
        $s->{terminal_control}=1 if defined($r->{terminal_control}) &&
            !ref($r->{terminal_control}) && $r->{terminal_control} eq '1';
        $s->{exit_control}=1 if defined($r->{exit_control}) &&
            !ref($r->{exit_control}) && $r->{exit_control} eq '1';
        $s->{auth_ok}=1; $s->{state}='rx_open';
        $s->_append_backend(delete($s->{wire})//'');
        $s->drive;
    }
}
sub _append_backend {
    my ($s,$b)=@_;
    if ($s->{dir} eq 'rx' && $s->{exit_control}) {
        $b=shell_decode($b,\$s->{exit_pending},\$s->{exit_seen});
    }
    $s->_append_ssh($b);
}
sub _append_ssh {
    my ($s,$b)=@_; die if length($s->{to_ssh})+length($b)>QUEUE_LIMIT;
    $s->{to_ssh}.=$b;
}
sub _tcp_connect {
    my ($s)=@_; my $c=Mojo::IOLoop::Client->new; $s->{client}=$c;
    my $w=$s; weaken($w);
    $c->on(error=>sub{$w->close('tcp_failed') if $w});
    $c->on(connect=>sub{
        my ($cl,$h)=@_; unless($w && !$w->{closed}){close $h; return;}
        delete $w->{client};
        $w->_guard(sub{
            $w->{remote_handle}=$h;
            $w->{peer}=eval{$h->peerhost}; $w->{local_ip}=eval{$h->sockhost};
            for my $k (qw(peer local_ip)) { $w->{$k}=~s/%[A-Za-z0-9_.-]{1,64}\z// if defined $w->{$k}; }
            $w->{peerport}=eval{$h->peerport}; $w->{localport}=eval{$h->sockport};
            die unless valid_ip($w->{peer}) && valid_ip($w->{local_ip}) &&
                valid_port($w->{peerport}) && valid_port($w->{localport});
            my $ssh=$w->{ssh}=L('ssh_new') or die;
            # Since libssh 0.10, caller retains ownership of SSH_OPTIONS_FD.
            my $g=$w->{owner} or die;
            die unless DXSSH::LibSSH::set_client_options($ssh,$w->{host},$w->{port},$w->{login},$g->{known_hosts},fileno($h));
            $w->_init_packet_counter;
            L('ssh_set_blocking',$ssh,0); $w->{state}='tx_kex';
            $w->_watch_remote; $w->drive;
        },'client_setup_failed');
    });
    my ($host,$port)=($s->{host},$s->{port});
    (my $bare=$host)=~s/%[A-Za-z0-9_.-]{1,64}\z//;
    return $c->connect(address=>$host,port=>$port,timeout=>10) if valid_ip($bare);
    # Mojo::IOLoop::Client resolves without blocking only with Net::DNS::Native; otherwise getaddrinfo() would run
    # inside the reactor and stall every SSH session. Resolve in a subprocess, and reject if that is not possible.
    return $c->connect(address=>$host,port=>$port,timeout=>10) if eval { Mojo::IOLoop::Client->can_nnr };
    my $sp=eval { Mojo::IOLoop->subprocess };
    return $s->close('tcp_failed') unless $sp;
    $s->{resolver}=$sp;
    $s->{dns_timer}=Mojo::IOLoop->timer(10=>sub { $w->close('tcp_failed') if $w && $w->{resolver} });
    my $ok=eval {
        $sp->run(
            sub {
                return {err=>'cancelled'} unless $w && !$w->{closed};
                my ($err,@r)=Socket::getaddrinfo($host,"$port",{socktype=>Socket::SOCK_STREAM(),protocol=>Socket::IPPROTO_TCP()});
                return $err ? {err=>"$err"} : {res=>\@r};
            },
            sub {
                my ($p,$e,$r)=@_;
                return unless $w && !$w->{closed} && $w->{resolver};
                delete $w->{resolver}; Mojo::IOLoop->remove(delete $w->{dns_timer}) if defined $w->{dns_timer};
                return $w->close('tcp_failed') if $e || ref($r) ne 'HASH' || $r->{err} || ref($r->{res}) ne 'ARRAY' || !@{$r->{res}};
                # The sockaddr bytes cross the subprocess pipe as JSON and come back flagged as UTF-8 text, which
                # Mojo::IOLoop::Client cannot connect() with. Validate each entry and restore the bytes.
                my @ai;
                for my $e (@{$r->{res}}) {
                    my $good=ref($e) eq 'HASH' && defined $e->{addr} && !ref($e->{addr}) && length($e->{addr}) &&
                        !grep { !defined($e->{$_}) || $e->{$_}!~/\A[0-9]+\z/ } qw(family socktype protocol);
                    my %c; if ($good) { %c=%$e; $good=utf8::downgrade($c{addr},1); }
                    return $w->close('tcp_failed') unless $good;
                    push @ai,\%c;
                }
                $c->connect(address=>$host,port=>$port,addr_info=>\@ai,timeout=>10);
            });
        1; };
    $s->close('tcp_failed') unless $ok;
}
sub _backend_connect {
    my ($s,$user,$password)=@_; my $g=$s->{owner} or die;
    my $path=socket_path($g->{runtime},'in.sock',1);
    my $payload=frame({v=>1,op=>'authenticate',terminal_control=>1,exit_control=>1,call=>$user,password=>password_to_wire($password),peer=>$s->{peer},local=>$s->{local_ip},peerport=>$s->{peerport},localport=>$s->{localport}});
    my $w=$s; weaken($w);
    $s->{local_client_id}=Mojo::IOLoop->client({path=>$path,timeout=>5}=>sub{
        my ($loop,$err,$stream)=@_;
        unless($w && !$w->{closed}){ $stream->close if $stream; return; }
        delete $w->{local_client_id};
        if($err || !$stream) { $w->close('backend_unavailable'); return; }
        $w->_guard(sub{ $w->_attach_local($stream); $w->_local_write($payload); $payload=''; },'backend_unavailable');
    });
}
# Public key: a short authorization probe ('probe_key') or the admission request ('authenticate', method publickey).
# The key is the PUBLIC line taken from the same message libssh verified; no private material is involved.
sub _backend_connect_key {
    my ($s,$user,$key,$probe)=@_; my $g=$s->{owner} or die;
    my $path=socket_path($g->{runtime},'in.sock',1);
    my $payload=frame($probe ? {v=>1,op=>'probe_key',call=>$user,key=>$key}
        : {v=>1,op=>'authenticate',method=>'publickey',terminal_control=>1,exit_control=>1,call=>$user,key=>$key,peer=>$s->{peer},local=>$s->{local_ip},peerport=>$s->{peerport},localport=>$s->{localport}});
    my $w=$s; weaken($w);
    $s->{local_client_id}=Mojo::IOLoop->client({path=>$path,timeout=>5}=>sub{
        my ($loop,$err,$stream)=@_;
        unless($w && !$w->{closed}){ $stream->close if $stream; return; }
        delete $w->{local_client_id};
        if($err || !$stream) { $w->close('backend_unavailable'); return; }
        $w->_guard(sub{ $w->_attach_local($stream); $w->_local_write($payload); $payload=''; },'backend_unavailable');
    });
}
sub _watch_remote {
    my ($s)=@_; my $h=$s->{remote_handle} or return;
    my $r=Mojo::IOLoop->singleton->reactor;
    my $w=$s; weaken($w);
    $r->io($h=>sub{ $w->drive if $w });
    $s->{watching}=1; $s->_update_watch;
}
sub _update_watch {
    my ($s)=@_; return unless $s->{watching} && !$s->{closed};
    my $flags=L('ssh_get_poll_flags',$s->{ssh});
    my $read=($s->{state} eq 'rx_wait_backend')?0:1;
    my $write=($flags & 8)?1:0;
    Mojo::IOLoop->singleton->reactor->watch($s->{remote_handle},$read,$write);
}
sub _later {
    my ($s)=@_; return if $s->{scheduled} || $s->{closed};
    $s->{scheduled}=1; my $w=$s; weaken($w);
    Mojo::IOLoop->next_tick(sub { if($w){ delete $w->{scheduled}; $w->drive; } });
}
sub _init_packet_counter {
    my ($s)=@_;
    die if $s->{packet_counter};
    $s->{packet_counter}=DXSSH::LibSSH::packet_counter_new();
    # Use the raw SSH protocol counter, not the socket-byte counter.
    L('ssh_set_counters',$s->{ssh},undef,$s->{packet_counter});
}
sub drive {
    my ($s)=@_; return if $s->{closed} || $s->{driving} || !$s->{ssh};
    local $s->{driving}=1;
    $s->_guard(sub {
        my $before=DXSSH::LibSSH::packet_counter_stamp($s->{packet_counter});
        $s->_drive;
        return if $s->{closed}; # counter may already be freed
        $s->_update_watch;
        # Any libssh operation can consume a packet for another logical
        # stream. In particular a stderr read can buffer stdout when the
        # TCP socket is no longer readable. Revisit only on real packet
        # progress, using the existing coalesced next_tick and work budget.
        # While awaiting admission, allow only the existing backend decision.
        $s->_later if $s->{state} ne 'rx_wait_backend' &&
            $before ne DXSSH::LibSSH::packet_counter_stamp($s->{packet_counter});
    },'ssh_failed');
}
sub _drive {
    my ($s)=@_; my $ssh=$s->{ssh}; my $st=$s->{state};
    if($st eq 'rx_kex') {
        my $rc=L('ssh_handle_key_exchange',$ssh); return if $rc==AGAIN; die if $rc!=0;
        L('ssh_set_auth_methods',$ssh,6); $s->{state}='rx_auth';  # 2 password | 4 public key
    }
    if($s->{state} eq 'rx_wait_backend') {
        # No processing of further network input while the password decision is pending.
        L('ssh_blocking_flush',$ssh,0) if L('ssh_get_poll_flags',$ssh)&8;
        return;
    }
    if($s->{state}=~/\Atx_(?:kex|auth|open|shell)\z/) { $s->_tx_step; }
    return if $s->{closed};
    return if $s->{state}=~/\Atx_(?:kex|auth|open|shell)\z/;
    die if L('ssh_get_status',$ssh)&5;
    # Bounded batches. ssh_message_get is used only after nonblocking mode is set.
    my $count=0;
    for (1..MAX_WORK) {
        my $m=L('ssh_message_get',$ssh); last unless $m;
        ++$count; $s->_message($m);
        return if $s->{closed} || $s->{state} eq 'rx_wait_backend';
    }
    $s->_later if $count==MAX_WORK;
    return unless $s->{state} eq 'active' || $s->{state} eq 'drain';
    $s->_transfer;
}
sub _message {
    my ($s,$m)=@_;
    my ($t,$sub)=(L('ssh_message_type',$m),L('ssh_message_subtype',$m));
    my $st=$s->{state};
    # Transfer ownership of the message only for a pending backend decision.
    if($st eq 'rx_auth' && $t==1 && $sub==2) {
        my $u=L('ssh_message_auth_user',$m); my $p=L('ssh_message_auth_password',$m);
        ++$s->{attempts};
        if (defined($u) && $u=~/\A[A-Za-z0-9\/-]{3,25}\z/ && defined($p) && length($p) && length($p)<=1024 && $p!~/[\0\r\n]/) {
            $s->{auth_message}=$m; $s->{state}='rx_wait_backend';
            $s->_backend_connect($u,$p); return;
        }
    }
    # Public key. A probe (no signature yet) is part of the SSH protocol, not a new connection or an attempt: the node says
    # whether this key is authorized for the call and only then is "pk_ok" answered. A signed request that libssh verified
    # (VALID) goes to the node for admission; a failed or invalid one adds to the same existing attempt counter as a wrong
    # password. No new limit, counter or close reason.
    if($st eq 'rx_auth' && $t==1 && $sub==4) {
        my $state=L('ssh_message_auth_publickey_state',$m);
        if($state!=DXSSH::LibSSH::SSH_PUBLICKEY_STATE_NONE) { ++$s->{attempts}; }
        my $u=L('ssh_message_auth_user',$m); my $key=DXSSH::LibSSH::message_pubkey($m);
        if(defined($u) && $u=~/\A[A-Za-z0-9\/-]{3,25}\z/ && defined($key) &&
           ($state==DXSSH::LibSSH::SSH_PUBLICKEY_STATE_NONE || $state==DXSSH::LibSSH::SSH_PUBLICKEY_STATE_VALID)) {
            $s->{auth_message}=$m; $s->{state}='rx_wait_backend';
            $s->{probe}=1 if $state==DXSSH::LibSSH::SSH_PUBLICKEY_STATE_NONE;
            $s->_backend_connect_key($u,$key,$s->{probe}); return;
        }
    }
    my ($rc,$activate);
    if($st eq 'rx_auth' && $t==4 && (L('ssh_message_service_service',$m)//'') eq 'ssh-userauth') {
        $rc=L('ssh_message_service_reply_success',$m);
    } elsif($st eq 'rx_open' && $s->{auth_ok} && $t==2 && $sub==1 && !$s->{channel}) {
        $s->{channel}=L('ssh_message_channel_request_open_reply_accept',$m);
        $rc=$s->{channel}?0:-1; $s->{state}='rx_shell' if $s->{channel};
    } elsif($s->{dir} eq 'rx' && $s->{auth_ok} && $s->{channel} && $t==3 &&
            (($st eq 'rx_shell' && ($sub==3 || ($sub==1 && !$s->{logical_pty}))) ||
             (($st eq 'rx_shell' || $st eq 'active') && $sub==6 && $s->{logical_pty})) &&
            L('ssh_message_channel_request_channel',$m)==$s->{channel}) {
        # One logical pty-req before shell; window-change is a no-op on that
        # same channel. Never allocate an OS PTY, run a process, interpret
        # TERM/modes/dimensions, or change the data path. libssh handles want_reply.
        $rc=L('ssh_message_channel_request_reply_success',$m);
        if($rc==0) {
            $s->{logical_pty}=1 if $sub==1;
            $activate=1 if $sub==3;
        }
    } else {
        # Duplicate/late PTY, exec, subsystem, forwarding, agent, second session,
        # public key, none: default reject.
        L('ssh_message_auth_set_methods',$m,6) if $t==1;
        $rc=L('ssh_message_reply_default',$m);
    }
    L('ssh_message_free',$m);
    die if $rc!=0;
    $s->_active if $activate;
    $s->close('authentication_attempts') if $s->{attempts}>=3;
}
# Trust on first use: accept only a previously unknown host, persist the
# key before sending any password, and never replace a known key.
# The single gateway event loop serializes these checks/updates.
sub _verify_host_key {
    my ($s)=@_; my $g=$s->{owner};
    my $known=$g && $g->{known_hosts};
    return 'host_key_store_error' unless $known && eval { private_file($known); -r $known };
    my $state=L('ssh_session_is_known_server',$s->{ssh});
    return undef if $state==1;  # SSH_KNOWN_HOSTS_OK
    return 'host_key_changed' if $state==2;
    return 'host_key_other' if $state==3;
    # A missing store after startup, or a libssh error, is not first use.
    return 'host_key_store_error' unless $state==0;  # UNKNOWN
    return 'host_key_store_error' unless -w $known;
    return 'host_key_store_error' unless L('ssh_session_update_known_hosts',$s->{ssh})==0;
    return 'host_key_store_error' unless eval { private_file($known); -r $known } &&
        L('ssh_session_is_known_server',$s->{ssh})==1;
    warn "DXSSH learned first host key [$s->{host}]:$s->{port} (TOFU)\n";
    return undef;
}
sub _tx_step {
    my ($s)=@_; my $ssh=$s->{ssh};
    if($s->{state} eq 'tx_kex') {
        my $rc=L('ssh_connect',$ssh); return if $rc==AGAIN; die if $rc!=0;
        if (my $reason=$s->_verify_host_key) { $s->close($reason); return; }
        $s->{state}='tx_auth';
    }
    if($s->{state} eq 'tx_auth') {
        if(($s->{auth}//'password') eq 'key') {
            # Key authentication only: no password exists in this session and none is ever tried.
            unless($s->{authkey}) {
                $s->{authkey}=DXSSH::LibSSH::import_privkey(delete $s->{authkey_pem});
                unless($s->{authkey}) { $s->close('key_unusable'); return; }
            }
            my $rc=L('ssh_userauth_publickey',$ssh,undef,$s->{authkey}); return if $rc==AUTH_AGAIN;
            L('ssh_key_free',delete $s->{authkey});
            if($rc!=0){ $s->close('key_denied'); return; }
        } else {
            my $p=$s->{password}; die unless defined($p) && length($p);
            my $rc=L('ssh_userauth_password',$ssh,undef,$p); return if $rc==AUTH_AGAIN;
            delete $s->{password};
            if($rc!=0){ $s->close('password_denied'); return; }
        }
        $s->{channel}=L('ssh_channel_new',$ssh) or die;
        $s->{state}='tx_open';
    }
    if($s->{state} eq 'tx_open') {
        my $rc=L('ssh_channel_open_session',$s->{channel}); return if $rc==AGAIN; die if $rc!=0;
        $s->{state}='tx_shell';
    }
    if($s->{state} eq 'tx_shell') {
        my $rc=L('ssh_channel_request_shell',$s->{channel}); return if $rc==AGAIN; die if $rc!=0;
        $s->_local_write(frame({v=>1,op=>'connected',peer=>$s->{peer},local=>$s->{local_ip},peerport=>$s->{peerport},localport=>$s->{localport}}));
        $s->_active;
    }
}
sub _active {
    my ($s)=@_;
    if ($s->{dir} eq 'rx' && $s->{terminal_control}) {
        # Control frame precedes ALL SSH application input on this IPC stream.
        $s->_local_write(frame({v=>1,op=>'terminal',pty=>($s->{logical_pty}?1:0)}));
    }
    $s->{state}='active';
    $s->{owner}->_release_pending($s) if $s->{owner};
    Mojo::IOLoop->remove(delete $s->{timer}) if defined $s->{timer};
    $s->_later;
}
sub _transfer {
    my ($s)=@_; my $ch=$s->{channel} or die;
    my $nwrite=0;
    for(1..MAX_WORK) {
        last unless length($s->{to_ssh}) && L('ssh_channel_window_size',$ch)>0;
        my $chunk=substr($s->{to_ssh},0,CHUNK);
        my $n=DXSSH::LibSSH::write_channel($ch,$chunk);
        last if $n==AGAIN || $n==0;
        die if $n<0 || $n>length($chunk);
        substr($s->{to_ssh},0,$n,''); ++$nwrite;
    }
    $s->_later if $nwrite==MAX_WORK && length($s->{to_ssh});
    if($s->{state} eq 'drain') {
        unless(length($s->{to_ssh})) {
            if ($s->{dir} eq 'rx' && $s->{exit_seen} && !$s->{exit_status_sent}) {
                my $rc=L('ssh_channel_request_send_exit_status',$ch,0);
                return if $rc==AGAIN; die if $rc!=0;
                $s->{exit_status_sent}=1;
            }
            unless ($s->{eof_sent}) {
                my $rc=L('ssh_channel_send_eof',$ch); return if $rc==AGAIN; die if $rc!=0;
                $s->{eof_sent}=1;
            }
            if ($s->{exit_status_sent} && !$s->{channel_close_sent}) {
                my $rc=L('ssh_channel_close',$ch); return if $rc==AGAIN; die if $rc!=0;
                $s->{channel_close_sent}=1;
            }
            L('ssh_blocking_flush',$s->{ssh},0) if L('ssh_get_poll_flags',$s->{ssh})&8;
            $s->close('local_eof') unless L('ssh_get_poll_flags',$s->{ssh})&8;
        }
        return;
    }
    my $nread=0;
    for(1..MAX_WORK) {
        my ($n,$b)=DXSSH::LibSSH::read_channel($ch,0);
        last if $n==AGAIN || $n==0 || $n==EOF;
        die if $n<0;
        $s->_local_write($b); ++$nread;
    }
    $s->_later if $nread==MAX_WORK;
    # Do not feed remote stderr into the DXSpider protocol.
    my ($errn)=DXSSH::LibSSH::read_channel($ch,1);
    die if $errn>0 || ($errn<0 && $errn!=AGAIN && $errn!=EOF);
    $s->close('ssh_eof') if L('ssh_channel_is_eof',$ch) || !L('ssh_channel_is_open',$ch);
}
# Keep the original session slot (and a strong Stream reference) until
# the queued IPC bytes have drained or the bounded close deadline expires.
# Mojo's reactor holds only a weak Stream reference. Releasing it immediately
# loses the denial frame. No separate unbounded closing-session pool.
sub _finish_close {
    my ($s)=@_;
    Mojo::IOLoop->remove(delete $s->{flush_timer}) if defined $s->{flush_timer};
    delete $s->{closing_local};
    delete $s->{local_drain_pending};
    if (my $g=$s->{owner}) { $g->_release_pending($s); delete $g->{sessions}{$s->{id}}; }
}
sub _flush_close {
    my ($s,$st)=@_;
    die unless $st->handle && $st->bytes_waiting;
    $s->{closing_local}=$st;
    my $w=$s; weaken($w);
    $st->once(close=>sub { $w->_finish_close if $w; });
    $st->once(drain=>sub { $_[0]->close; });
    # Absolute deadline, not an idle timeout renewed by incoming bytes.
    $s->{flush_timer}=Mojo::IOLoop->timer(3=>sub {
        return unless $w;
        my $pending=$w->{closing_local};
        $pending->close if $pending;
        $w->_finish_close;
    });
}
sub close {
    my ($s,$reason)=@_;
    if ($s->{closed}) {
        if ($reason eq 'shutdown') {
            my $st=$s->{closing_local};
            $st->close if $st;
            $s->_finish_close;
        }
        return;
    }
    $s->{closed}=1;
    my $g=$s->{owner};
    Mojo::IOLoop->remove(delete $s->{timer}) if defined $s->{timer};
    Mojo::IOLoop->remove(delete $s->{local_client_id}) if defined $s->{local_client_id};
    Mojo::IOLoop->remove(delete $s->{dns_timer}) if defined $s->{dns_timer};
    if (my $sp=delete $s->{resolver}) { my $pid=eval { $sp->pid }; kill 'KILL',$pid if $pid && $pid>1; }
    delete $s->{client}; delete $s->{password}; delete $s->{wire}; delete $s->{to_ssh}; delete $s->{authkey_pem};
    if(my $k=delete $s->{authkey}){ L('ssh_key_free',$k); }
    if(my $h=$s->{remote_handle}) { Mojo::IOLoop->singleton->reactor->remove($h) if $s->{watching}; }
    if(my $m=delete $s->{auth_message}){ L('ssh_message_free',$m); }
    if(my $ssh=delete $s->{ssh}) {
        # Nonblocking teardown. libssh owns accepted sockets, not client-supplied fds.
        delete $s->{channel};
        L('ssh_free',$ssh);
    }
    # libssh retains the public counter pointer for the session lifetime.
    if(my $counter=delete $s->{packet_counter}) { DXSSH::LibSSH::packet_counter_free($counter); }
    if(my $h=delete $s->{remote_handle}) { close $h; }
    # Fixed reason identifiers only. No raw payload, call, host, or password.
    warn "DXSSH $s->{dir} session $s->{id} stage=$s->{state}: $reason\n" if $g && $g->{verbose};
    if(my $st=delete $s->{local}) {
        if ($g && $st->handle && $reason ne 'shutdown') {
            my $deferred=eval {
                if($s->{dir} eq 'tx' && $s->{state} ne 'active' && $s->{state} ne 'drain') {
                    my $denied=frame({v=>1,op=>'denied',reason=>$reason});
                    die if length($denied)+$st->bytes_waiting>QUEUE_LIMIT;
                    $st->write($denied);
                }
                if ($st->bytes_waiting) { $s->_flush_close($st); 1; }
                else { 0; }
            };
            return if $deferred;
        }
        $st->close;
    }
    $s->_finish_close;
}
1;
