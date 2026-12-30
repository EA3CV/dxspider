#!/usr/bin/env perl

#
# DXSpider Web Supervision
#
# Web interface for monitoring and administering a DXSpider node,
# including supervision, historical metrics, diagnostics and controlled
# maintenance functions.
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#

use strict;
use warnings;
use utf8;
use Mojolicious::Lite -signatures;
use POSIX        ();
use Fcntl        qw(F_GETFL F_SETFL O_NONBLOCK);
use Errno        qw(EAGAIN EWOULDBLOCK EINTR);
use MIME::Base64 qw(encode_base64 decode_base64);
use IO::Pty      ();
use File::Spec   ();
use Mojo::IOLoop;
use Mojo::URL;
use Mojo::UserAgent;
use Socket qw(AF_INET AF_INET6 inet_pton);
use Mojo::IOLoop::Subprocess;
use Mojo::JSON  qw(encode_json decode_json);
use Encode      ();
use Scalar::Util qw(weaken);
use JSON::PP    ();         # ASCII-safe JSON on the DXSpider line transport
use Time::HiRes qw(time);
use FindBin;
use File::Temp qw(tempfile);
use File::Basename qw(dirname);

# Optional local configuration. Default: Linux terminal enabled.
our $enable_linux_terminal = 1;
# Unix accounts the terminal may log in to. Empty: no restriction by Admin, the
# SSH server decides (root included). Otherwise only the accounts listed here.
our @terminal_allowed_users = ();
# Local SSH ports which may be selected for the terminal.
our @terminal_allowed_ports = (22);
my $admin_config = "$FindBin::Bin/config.pl";
if ( -e $admin_config ) {
    my $loaded = do $admin_config;
    die "Cannot load $admin_config: "
      . ( $@ || $! || "invalid return value" ) . "\n"
      unless $loaded;
}
die "Invalid enable_linux_terminal in $admin_config (expected 0 or 1)\n"
  unless defined($enable_linux_terminal)
  && "$enable_linux_terminal" =~ /\A[01]\z/;
die "Invalid terminal_allowed_ports in $admin_config (expected 1 to 65535)\n"
  if grep { !defined($_) || !/\A[1-9][0-9]{0,4}\z/ || $_ > 65535 }
  @terminal_allowed_ports;

# Single source of truth for the Admin release version.
my $ADMIN_VERSION = do {
    my $file = "$FindBin::Bin/VERSION";
    open my $fh, "<", $file or die "Cannot read $file: $!";
    my $version = <$fh> // die "Empty $file";
    close $fh or die "Cannot close $file: $!";
    $version =~ s/\s+\z//;
    $version =~ /\A\d+\.\d+(?:\.\d+)?\z/ or die "Invalid version in $file";
    $version;
};
use lib "$FindBin::Bin/lib";
use DXWebHistory;
use DXWebBurstSnapshot;
use lib "$FindBin::Bin/../perl";
use DXWeb::Admission;
use lib "$FindBin::Bin/../dxweb/lib";
use DXWeb::Turnstile;
use DXWeb::TurnstileGate;
use DXWeb::TurnstileConfig;

# Resolve the actual DXSpider root independently of the working directory.
# Allow an explicit override for custom installations.
use File::Spec;
my $DXSPIDER_ROOT = $ENV{DXSPIDER_ROOT}
  // File::Spec->rel2abs( File::Spec->catdir( $FindBin::Bin, '..' ) );
-d File::Spec->catdir( $DXSPIDER_ROOT, 'perl' )
  or die "Invalid DXSPIDER_ROOT: $DXSPIDER_ROOT\n";

# Session policy configuration only; enforcement is implemented separately.
# The file is shared read-only with DXWeb. Never accept a path from a client.
my $SESSION_POLICY_PATH = "$DXSPIDER_ROOT/local_data/dxweb-session-policy.json";
sub session_policy_default {
    return { map { $_ => { enabled => JSON::PP::false, minutes => 15 } } qw(dxweb dxweb_admin) };
}
sub session_policy_valid($v) {
    return DXWeb::Admission::session_policy_valid($v, \&encode_json);
}
sub session_policy_read {
    return session_policy_default() unless -e $SESSION_POLICY_PATH;
    open my $fh, '<', $SESSION_POLICY_PATH or die "Cannot open session policy: $!";
    local $/; my $raw = <$fh>; close $fh or die "Cannot close session policy: $!";
    my $policy = eval { decode_json($raw) };
    die 'Invalid session policy file' unless session_policy_valid($policy);
    return $policy;
}
sub session_policy_write($policy) {
    die 'Invalid session policy' unless session_policy_valid($policy);
    my $dir = dirname($SESSION_POLICY_PATH);
    my ($fh, $tmp) = tempfile('.dxweb-session-policy-XXXXXXXX', DIR => $dir, UNLINK => 0);
    eval {
        chmod 0640, $tmp or die "chmod failed: $!";
        print {$fh} encode_json($policy), "\n" or die "write failed: $!";
        close $fh or die "close failed: $!";
        rename $tmp, $SESSION_POLICY_PATH or die "rename failed: $!";
        1;
    } or do { my $err = $@ || 'write failed'; close $fh if fileno($fh); unlink $tmp; die $err };
    return 1;
}

# Persistent metrics collection switch, independent of session policy.
# Missing configuration means disabled; malformed configuration fails closed.
my $METRICS_POLICY_PATH = "$DXSPIDER_ROOT/local_data/dxweb-metrics-policy.json";
sub metrics_policy_read {
    return 0 unless -e $METRICS_POLICY_PATH;
    open my $fh, '<', $METRICS_POLICY_PATH or die "Cannot open metrics policy: $!";
    local $/; my $raw = <$fh>; close $fh or die "Cannot close metrics policy: $!";
    my $v = decode_json($raw);
    die 'Invalid metrics policy' unless ref($v) eq 'HASH' && keys(%$v) == 1
        && exists($v->{enabled}) && (ref($v->{enabled}) eq 'JSON::PP::Boolean'
        || ref($v->{enabled}) eq 'Mojo::JSON::_Bool');
    return $v->{enabled} ? 1 : 0;
}
sub metrics_policy_write($enabled) {
    die 'Invalid metrics policy value' unless defined($enabled)
        && (ref($enabled) eq 'JSON::PP::Boolean' || ref($enabled) eq 'Mojo::JSON::_Bool');
    my ($fh, $tmp) = tempfile('.dxweb-metrics-policy-XXXXXXXX',
        DIR => dirname($METRICS_POLICY_PATH), UNLINK => 0);
    eval {
        chmod 0640, $tmp or die "chmod failed: $!";
        print {$fh} encode_json({enabled => $enabled}), "\n" or die "write failed: $!";
        close $fh or die "close failed: $!";
        rename $tmp, $METRICS_POLICY_PATH or die "rename failed: $!";
        1;
    } or do { my $err = $@ || 'write failed'; close $fh if fileno($fh); unlink $tmp; die $err };
    return 1;
}
my $metrics_enabled = eval { metrics_policy_read() } || 0;
warn "DXWEB_METRICS_POLICY_ERROR $@" if $@;

# Shared operator-idle policy. Read at most once per process every five seconds.
# A malformed/unreadable policy is not silently interpreted as disabled.
my $idle_policy_checked = 0;
my $idle_policy_cache;
sub operator_idle_policy($name) {
    my $now = time;
    if (!$idle_policy_checked || $now - $idle_policy_checked >= 5) {
        $idle_policy_checked = $now;
        my $value = eval { session_policy_read() };
        if ($@) {
            warn "DXWEB_SESSION_POLICY_ERROR $@";
            $idle_policy_cache = undef;
        } else {
            $idle_policy_cache = $value;
        }
    }
    return undef unless $idle_policy_cache;
    return $idle_policy_cache->{$name};
}
sub operator_idle_expired($cl, $name) {
    return 0 unless $cl && $cl->{authenticated};
    my $p = operator_idle_policy($name);
    # An unreadable policy must not accidentally grant indefinite access.
    return 1 unless $p;
    return 0 unless $p->{enabled};
    return time - ($cl->{operator_last_activity} // $cl->{authenticated_at} // time)
        >= $p->{minutes} * 60;
}




my $DXS_HOST   = '127.0.0.1'; # security boundary: admin transport is local-only
my $DXS_PORT   = $ENV{DXS_PORT}      // 27754;
my $DXWEB_HOST = $ENV{DXWEB_HOST}    // '0.0.0.0';
my $DXWEB_PORT = $ENV{DXWEB_PORT}    // 7381;        # default Admin UI port
my $RECONNECT  = $ENV{RECONNECT_SEC} // 3;
unless ($RECONNECT =~ /\A\s*(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/ && $RECONNECT > 0) {
    warn "Invalid RECONNECT_SEC, using 3 seconds\n";
    $RECONNECT = 3;
}

# WebSocket protocol ping/pong: no inactivity expiry, but reap dead peers.
my $WS_PING_INTERVAL_SEC      = $ENV{WS_PING_INTERVAL_SEC}      // 30;
my $WS_PONG_GRACE_SEC         = $ENV{WS_PONG_GRACE_SEC}         // 90;
my $DXS_OUTBOUND_MAX = 512 * 1024;
my $DXS_FRAME_MAX = 256 * 1024;
# Preserve local nginx deployments; direct installations may disable header trust.
my $TRUST_LOCAL_PROXY = $ENV{DXWEB_TRUST_LOOPBACK_PROXY} // 1;
die 'DXWEB_TRUST_LOOPBACK_PROXY must be 0 or 1' unless $TRUST_LOCAL_PROXY =~ /\A[01]\z/;
my $TRUSTED_PROXIES = DXWeb::Admission::parse_trusted_proxies($ENV{DXWEB_TRUSTED_PROXIES});
my $CSP_ENFORCE = $ENV{DXWEB_CSP_ENFORCE} // 0;
die 'DXWEB_CSP_ENFORCE must be 0 or 1' unless $CSP_ENFORCE =~ /\A[01]\z/;
my $MAX_INPUT_BYTES           = $ENV{MAX_INPUT_BYTES}           // (512 * 1024);
my $MAX_HISTORY               = $ENV{MAX_HISTORY}               // 250;
my $MAX_HISTORY_BYTES         = $ENV{MAX_HISTORY_BYTES}         // 524288;
my $MAX_FANOUT_ITEMS          = $ENV{MAX_FANOUT_ITEMS}          // 256;
my $MAX_FANOUT_BYTES          = $ENV{MAX_FANOUT_BYTES}          // 524288;
my $WS_HIGH_WATER             = $ENV{WS_HIGH_WATER}             // 65536;
my $MAX_WS_MESSAGE_BYTES      = $ENV{MAX_WS_MESSAGE_BYTES}      // 524288;
my $REPLAY_BATCH              = $ENV{REPLAY_BATCH}              // 8;
my $REPLAY_STALL_SEC          = 10;
my $FANOUT_BATCH              = $ENV{FANOUT_BATCH}              // 32;
my $REQUEST_TIMEOUT           = $ENV{REQUEST_TIMEOUT_SEC}       // 10;
my $ORPHAN_AUTH_TIMEOUT       = $ENV{ORPHAN_AUTH_TIMEOUT_SEC}   // 120;
my $MAX_BROWSER_MESSAGE_BYTES = $ENV{MAX_BROWSER_MESSAGE_BYTES} // 65536;
my $MAX_PENDING_TOTAL         = $ENV{MAX_PENDING_TOTAL}         // 256;
my $MAX_PENDING_PER_CLIENT    = $ENV{MAX_PENDING_PER_CLIENT}    // 16;

# Admission limits are independent for each web service.
my $WS_PER_IP_LIMIT   = $ENV{DXWEB_WS_PER_IP_LIMIT}   // 12;
my $WS_UNVERIFIED_SEC = $ENV{DXWEB_WS_UNVERIFIED_SEC} // 90;
my $WS_AUTH_PER_MIN   = $ENV{DXWEB_WS_AUTH_PER_MIN}   // 12;
my $admission         = DXWeb::Admission->new(
    per_ip   => $WS_PER_IP_LIMIT,
    window   => 60,
    max_auth => $WS_AUTH_PER_MIN
);

# Share the existing DXWeb Turnstile credentials, but never its WS authorization.
my $TURNSTILE_CONFIG = $ENV{DXWEB_TURNSTILE_CONFIG}
  // '/etc/dxweb/turnstile.json';
my $turnstile_gate = DXWeb::TurnstileGate->new( max_inflight => 16 );

sub admin_turnstile_settings() {
    my $d = DXWeb::TurnstileConfig::read_config($TURNSTILE_CONFIG);
    return $d if $d && $d->{broken};
    return $d || { enabled => 0 };
}
my $MAX_CLIENTS       = $ENV{MAX_CLIENTS}       // 64;
my $MAX_COMMAND_BYTES = $ENV{MAX_COMMAND_BYTES} // 4096;
my $HISTORY_DB        = $ENV{DXWEB_HISTORY_DB}
  // ( $DXSPIDER_ROOT . '/local_data/dxhistory.db' );
my $HISTORY_INTERVAL = $ENV{DXWEB_HISTORY_INTERVAL_SEC} // 30;
my @HISTORY_KINDS = qw(status connections traffic spot_ranks rbn self_health);
my ( $history_timer, $history_inflight ) = ( undef, 0 );
my $maintenance_action_inflight = 0;
my $maintenance_update_inflight = 0;
my $maintenance_limit_inflight = 0;
sub maintenance_busy { return $maintenance_action_inflight || $maintenance_update_inflight || $maintenance_limit_inflight }
my ( %clients, %pending );
# Cancellation is cooperative. Never interrupt an in-progress gzip/unlink or
# release the shared maintenance slot before the worker actually finishes.
sub cancel_history_job {
    my ($cl)=@_;
    my $cancel=$cl && delete $cl->{history_job_cancel};
    $cancel->() if $cancel;
    return $cancel ? 1 : 0;
}

my %MAINT_UPDATE_ACTION = (
    download_usdb => [
        'wget', '-N', '-P',
        ( $DXSPIDER_ROOT . '/local_data' ),
        'ftp://ftp.w1nr.net/usdbraw.gz'
    ],
    prepare_usdb => [
        ( $DXSPIDER_ROOT . '/perl/create_usdb.pl' ),
        ( $DXSPIDER_ROOT . '/local_data/usdbraw.gz' )
    ],
    prepare_keps => [
        ( $DXSPIDER_ROOT . '/perl/convkeps.pl' ),
        '-p',
        ( $DXSPIDER_ROOT . '/local_data/nasabare.txt' )
    ],
    prepare_prefix => [ ( $DXSPIDER_ROOT . '/perl/create_prefix.pl' ) ],
);

# Run only the existing fixed argv allowlist, in a separate process group.
# Drain stdout (16 KiB retained), handle EOF without blocking on wait, and
# terminate the entire group on deadline. No shell, no user-provided argv.
sub maintenance_capture {
    my ($seconds,@cmd)=@_;
    require IO::Select;
    require Time::HiRes;
    local $SIG{CHLD}='DEFAULT';
    pipe(my $reader,my $writer) or die 'maintenance_pipe_failed';
    my $pid=fork();
    die 'maintenance_fork_failed' unless defined $pid;
    if (!$pid) {
        close $reader;
        POSIX::setpgid(0,0)==0 or POSIX::_exit(126);
        open STDIN,'<','/dev/null' or POSIX::_exit(126);
        open STDOUT,'>&',$writer or POSIX::_exit(126);
        open STDERR,'>&',$writer or POSIX::_exit(126);
        close $writer;
        exec {$cmd[0]} @cmd or POSIX::_exit(127);
    }
    close $writer;
    # Also set the group in the parent to close the fork/exec race. The child
    # establishes its own group before exec even if this call races with exec.
    POSIX::setpgid($pid,$pid);
    my $select=IO::Select->new($reader);
    my $deadline=Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC())+$seconds;
    my ($output,$truncated,$status,$timeout)=('',0,undef,0);
    my $now=sub { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) };
    my $ok=eval {
        while (1) {
            my $left=$deadline-$now->();
            if ($left<=0) { $timeout=1; last; }
            if ($select->count) {
                if ($select->can_read($left<0.1?$left:0.1)) {
                    my $n=sysread($reader,my $chunk,4096);
                    if (!defined $n) { next if $!{EINTR}; die 'maintenance_read_failed'; }
                    if (!$n) { $select->remove($reader); }
                    else {
                        my $room=16384-length($output);
                        $output.=substr($chunk,0,$room) if $room>0;
                        $truncated=1 if $n>$room;
                    }
                }
            } else {
                my $r=waitpid($pid,POSIX::WNOHANG());
                if ($r==$pid) { $status=$?; last; }
                die 'maintenance_wait_failed' if $r<0 && !$!{EINTR};
                Time::HiRes::sleep($left<0.05?$left:0.05);
            }
        }
        1;
    };
    my $error=$@;
    # The leader has not been reaped while the pipe was open; PID cannot be
    # reused before signaling. Kill on timeout/error before releasing the slot.
    if (!defined $status) {
        kill 'TERM',-$pid; kill 'TERM',$pid;
        Time::HiRes::sleep(0.2);
        kill 'KILL',-$pid; kill 'KILL',$pid;
        while (1) { my $r=waitpid($pid,0); last if $r==$pid || ($r<0 && !$!{EINTR}); }
        $status=$?;
    }
    close $reader;
    die $error unless $ok;
    my $rc=$timeout?124:($status==-1?255:($status&127?128+($status&127):$status>>8));
    my @out=split /\n/,$output;
    push @out,'[output truncated]' if $truncated;
    push @out,'[maintenance timeout]' if $timeout;
    return {rc=>$rc,output=>\@out,timed_out=>$timeout?1:0};
}

sub maintenance_update_action( $cid, $action ) {
    my $cmd = $MAINT_UPDATE_ACTION{$action};
    unless ($cmd) {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type   => 'maintenance_update_action_result',
                    status => 'error',
                    action => $action,
                    error  => 'invalid_action'
                }
            )
        );
        return;
    }
    if (maintenance_busy()) {
        ws_send_guarded($cid, encode_json({
            type => 'maintenance_update_action_result', status => 'error',
            action => $action, error => 'maintenance_action_busy'
        }));
        return;
    }
    my $owner=$clients{$cid} or return;
    my $generation=$owner->{generation};
    $maintenance_update_inflight = 1;
    my @cmd = @$cmd;
    my $completed = 0;
    my $started=eval {
        my $sp = Mojo::IOLoop::Subprocess->new;
        $sp->run(
        sub {
            my $sub = shift;
            return maintenance_capture(300,@cmd);
        },
        sub {
            my ( $sub, $err, $res ) = @_;
            return if $completed++;

            $maintenance_update_inflight = 0;
            v040_invalidate_maintenance();

            # Maintenance is a privileged operation: recheck privileges
            # before returning asynchronous results to the browser.
            return unless DXWeb::Admission::session_current($clients{$cid},$owner,$generation);
            my $ok  = !$err && ref($res) eq 'HASH' && ( $res->{rc} // 1 ) == 0;
            my @out = ref($res) eq 'HASH' ? @{ $res->{output} || [] } : ();
            push @out, join( ' ', @cmd ) unless @out;
            ws_send_guarded(
                $cid,
                encode_json(
                    {
                        type   => 'maintenance_update_action_result',
                        status => $ok ? 'ok' : 'error',
                        action => $action,
                        output => \@out,
                        error  => $ok
                        ? undef
                        : (ref($res) eq 'HASH' && $res->{timed_out} ? 'maintenance_timeout' : ($err ? 'maintenance_failed' : 'exit ' . (ref($res) eq 'HASH' ? ($res->{rc}//'?') : '?')))
                    }
                )
            );
        }
    ); 1; };
    unless ($started || $completed++) {
        $maintenance_update_inflight=0;
        ws_send_guarded($cid,encode_json({type=>'maintenance_update_action_result',status=>'error',action=>$action,error=>'maintenance_start_failed'}))
            if DXWeb::Admission::session_current($clients{$cid},$owner,$generation);
    }
}
# Security headers also apply to static files and handshake responses.
app->max_request_size(262144);
hook before_dispatch => sub($c) {
    my $headers=DXWeb::Admission::security_headers(1,$CSP_ENFORCE);
    $c->res->headers->header($_ => $headers->{$_}) for keys %$headers;
};
app->static->paths->[0] = app->home->rel_file('admin');
app->secrets(
    [
        $ENV{DXWEB_ADMIN_SECRET} // $ENV{DXWEB_SECRET}
          // 'dxspider-dxweb-admin-v1'
    ]
);

my %state = (
    state           => 'disconnected',
    web_call        => undef,
    error           => undef,
    connected_since => undef
);
my ( $stream, $buffer, $reconnect_timer ) = ( undef, '', undef );
my $request_id     = 1;
my $next_client_id = 1;
my ( @history, @fanout );
my ( $history_bytes, $fanout_bytes, $fanout_scheduled ) = ( 0, 0, 0 );
my %counters = map { $_ => 0 }
  qw(human rbn ann wwv wcy wx total reconnects input_overflow transport_output_overflow transport_write_errors fanout_dropped ws_sent ws_dropped ws_slow_disconnects auth_ok auth_failed commands);
my $last_feed_at;

# BEGIN counters_reset: global "Reset live counters" (sysop only, two steps, one-use token). It zeroes the 18 live %counters of
# this process and, for the supervisor pages, records a display baseline of the cumulative counters the node reports, so every
# page counts from the reset. Nothing is deleted or changed in the node, DXHealth, web_feed_*, queues, DXWebHistory or the
# burst snapshots; history receives the raw snapshots as always.
our $COUNTERS_CLOCK = sub { time };
use constant { COUNTERS_TOKEN_TTL => 30, COUNTERS_RESET_MIN_INTERVAL => 10, COUNTERS_CAPTURE_TIMEOUT => 15 };
my @COUNTER_NAMES = sort keys %counters;
my $COUNTERS_BOOT_ID = join( '-', time(), $$, int( rand(0x7fffffff) ) );
my ( $COUNTERS_GENERATION, $COUNTERS_RESET_AT, $COUNTERS_RESET_BY, $COUNTERS_RESET_LAST ) = ( 0, undef, undef, 0 );
my ( $COUNTERS_RESET_BUSY, $COUNTERS_RESET_SEQ ) = ( 0, 0 );
my %COUNTERS_RESET_TOKENS;
my %LIVE_KINDS = map { $_ => 1 } qw(traffic connections web self_health);
my %LIVE_BASELINE;
my @LIVE_SCOPE = (
    'Traffic: transport, spot, PC protocol, PC92, protocol-input and operator counters',
    'Nodes and Peers: per-neighbour PC traffic and connection counters',
    'Connections and Users: connect, disconnect, too-many, error, byte and line counters, and the connection totals',
    'Diagnostics: supervisor request and error counters, protocol rejects and operator events',
    'Web: feed accepted and dropped per channel (display only)',
    'RBN: its per-minute, 10-minute and hourly values are rolling windows recalculated by the node; they have no cumulative counter to reset',
    'DXWeb Admin: its 18 internal live counters (listed above) are set to zero',
);

sub counters_token() {
    open my $fh, '<:raw', '/dev/urandom' or return undef;
    my $n = read $fh, my $buf, 16;
    close $fh;
    return undef unless defined $n && $n == 16;
    return unpack( 'H*', $buf );
}

# Constant-time comparison of two strings of the same length.
sub counters_eq( $x, $y ) {
    return 0 unless defined $x && defined $y && !ref($x) && !ref($y) && length($x) == length($y);
    my $d = 0;
    $d |= ord( substr( $x, $_, 1 ) ) ^ ord( substr( $y, $_, 1 ) ) for 0 .. length($x) - 1;
    return $d == 0 ? 1 : 0;
}

# ---- display baseline of the cumulative counters reported by the node -------------------------------------------------
sub live_is_num($v) { return defined $v && !ref($v) && $v =~ /\A-?[0-9]+(?:\.[0-9]+)?\z/ ? 1 : 0 }

sub live_skip_key($k) {
    return 1 if $k =~ /\A(?:schema_version|supervisor_version|boot_id|collected_at|generation_ms|capabilities|telemetry_caps|origin_scope|id)\z/;
    return 1 if $k =~ /(?:_percent|_at|_ms|_seconds)\z/;
    return 0;
}

# Numeric leaves of a tree of hashes; each entry is [ path, reference to the scalar ].
sub live_walk( $node, $path, $out ) {
    return unless ref $node eq 'HASH';
    for my $k ( sort keys %$node ) {
        next if live_skip_key($k);
        my $v = $node->{$k};
        if ( ref $v eq 'HASH' )          { live_walk( $v, "$path/$k", $out ) }
        elsif ( live_is_num($v) )        { push @$out, [ "$path/$k", \$node->{$k} ] }
    }
}

sub live_rows( $rows, $fields, $tag, $out ) {
    return unless ref $rows eq 'ARRAY';
    for my $r (@$rows) {
        next unless ref $r eq 'HASH' && defined $r->{call} && !ref $r->{call};
        for my $f (@$fields) { push @$out, [ "$tag/$r->{call}/$f", \$r->{$f} ] if live_is_num( $r->{$f} ) }
    }
}

sub live_paths( $kind, $res ) {
    my @o;
    return \@o unless ref $res eq 'HASH';
    if ( $kind eq 'traffic' ) { live_walk( $res, '', \@o ) }
    elsif ( $kind eq 'self_health' ) {
        my $h = $res->{health};
        if ( ref $h eq 'HASH' ) { for my $f (qw(requests errors)) { push @o, [ "/health/$f", \$h->{$f} ] if live_is_num( $h->{$f} ) } }
    }
    elsif ( $kind eq 'connections' ) {
        live_rows( $res->{connections}, [qw(connect_count disconnect_count too_many_count errors bytes_in bytes_out lines_in lines_out)], 'row', \@o );
        for my $g (qw(connection_totals incoming_login)) {
            my $h = $res->{$g};
            next unless ref $h eq 'HASH';
            for my $f ( sort keys %$h ) { push @o, [ "/$g/$f", \$h->{$f} ] if live_is_num( $h->{$f} ) && !live_skip_key($f) }
        }
    }
    elsif ( $kind eq 'web' ) { live_rows( $res->{channels}, [qw(feed_accepted feed_dropped)], 'chan', \@o ) }
    return \@o;
}

sub live_capture( $kind, $res ) {
    my %v;
    $v{ $_->[0] } = 0 + ${ $_->[1] } for @{ live_paths( $kind, $res ) };
    return { boot_id => ref $res eq 'HASH' ? $res->{boot_id} : undef, vals => \%v };
}

# Applied only to what is sent to the browsers; history keeps receiving the raw snapshots.
sub live_counters_apply( $kind, $res ) {
    my $b = $LIVE_BASELINE{$kind} or return $res;
    return $res unless ref $res eq 'HASH';
    if ( defined $b->{boot_id} && defined $res->{boot_id} && $b->{boot_id} ne $res->{boot_id} ) {
        delete $LIVE_BASELINE{$kind};    # the node restarted: its counters already start from zero
        return $res;
    }
    for my $e ( @{ live_paths( $kind, $res ) } ) {
        my ( $p, $ref ) = @$e;
        my $base = $b->{vals}{$p};
        next unless defined $base;
        if ( $$ref >= $base ) { $$ref = $$ref - $base }
        else                  { delete $b->{vals}{$p} }    # that counter restarted (for example a new connection)
    }
    $res->{live_reset} = { generation => 0 + $COUNTERS_GENERATION, reset_at => $COUNTERS_RESET_AT, reset_by => $COUNTERS_RESET_BY };
    return $res;
}

# Fresh snapshots of the kinds in scope, requested from the node like any page request.
sub live_baseline_capture( $id, $done ) {
    my $cl    = $clients{$id};
    my @kinds = sort keys %LIVE_KINDS;
    my ( %cap, @missing );
    my $left = scalar @kinds;
    my $one  = sub ( $k, $res ) {
        if ($res) { $cap{$k} = live_capture( $k, $res ) } else { push @missing, $k }
        $done->( \%cap, \@missing ) unless --$left;
    };
    for my $k (@kinds) {
        my $rid = dxs_request( $id, 'live_baseline', { type => 'supervisor', call => $cl->{call}, what => $k },
            sub ($msg) { $one->( $k, ( ( $msg->{status} // '' ) eq 'ok' && ref $msg->{result} eq 'HASH' ) ? $msg->{result} : undef ) } );
        $one->( $k, undef ) unless defined $rid;
    }
}

# One journal line per attempt; it never contains the token.
sub counters_audit( $event, $result, $id, %x ) {
    my $cl = $clients{$id} || {};
    my %r = (
        event => $event, result => $result,
        user  => $cl->{call} // '', priv => 0 + ( $cl->{priv} // 0 ),
        client => $id, ip => $cl->{ip} // '',
        boot_id => $COUNTERS_BOOT_ID, generation => 0 + $COUNTERS_GENERATION,
        %x
    );
    delete $r{token};
    my $level = $result =~ /\A(?:ok|prepared)\z/ ? 'info' : 'warn';
    app->log->$level( 'counters_reset ' . encode_json( \%r ) );
}

sub counters_reset_request( $id, $t, $m ) {
    my $cl = $clients{$id} or return;
    $m = {} unless ref $m eq 'HASH';
    my $now   = $COUNTERS_CLOCK->();
    my $reply = sub (%f) { ws_send_guarded( $id, encode_json( { type => $t . '_result', %f } ) ) };
    my $fail  = sub ( $result, $error ) {
        counters_audit( $t, $result, $id, error => $error );
        $reply->( status => 'error', error => $error );
    };
    for my $k ( keys %COUNTERS_RESET_TOKENS ) {
        next if $k eq $id;
        delete $COUNTERS_RESET_TOKENS{$k}
          if !$clients{$k} || $COUNTERS_RESET_TOKENS{$k}{expires} <= $now;
    }
    if ( $t eq 'counters_reset_prepare' ) {
        my $token = counters_token();
        return $fail->( 'token_unavailable', 'token_unavailable' ) unless defined $token;
        $COUNTERS_RESET_TOKENS{$id} = {
            token => $token, generation => $COUNTERS_GENERATION,
            client_generation => $cl->{generation} // '',
            expires => $now + COUNTERS_TOKEN_TTL
        };
        counters_audit( $t, 'prepared', $id, ttl => COUNTERS_TOKEN_TTL );
        return $reply->(
            status => 'ok', token => $token, ttl => COUNTERS_TOKEN_TTL, confirm_word => 'RESET',
            boot_id => $COUNTERS_BOOT_ID, generation => 0 + $COUNTERS_GENERATION,
            names => [@COUNTER_NAMES], counters => {%counters}, scope => [@LIVE_SCOPE]
        );
    }
    return $fail->( 'busy', 'reset_in_progress' ) if $COUNTERS_RESET_BUSY;
    my $tk = delete $COUNTERS_RESET_TOKENS{$id};    # one use: consumed by any attempt
    return $fail->( 'bad_token', 'token_invalid' )
      unless $tk && defined $m->{token} && !ref $m->{token};
    return $fail->( 'expired', 'token_expired' ) if $tk->{expires} <= $now;
    return $fail->( 'bad_token', 'token_invalid' )
      unless counters_eq( $tk->{token}, $m->{token} )
      && $tk->{client_generation} eq ( $cl->{generation} // '' );
    return $fail->( 'generation_changed', 'generation_changed' )
      unless $tk->{generation} == $COUNTERS_GENERATION
      && defined $m->{generation} && !ref $m->{generation}
      && $m->{generation} =~ /\A[0-9]+\z/ && $m->{generation} == $COUNTERS_GENERATION;
    return $fail->( 'no_confirm', 'confirm_required' )
      unless defined $m->{confirm} && !ref $m->{confirm} && $m->{confirm} eq 'RESET';
    return $fail->( 'rate_limited', 'rate_limited' )
      if $COUNTERS_RESET_LAST && $now - $COUNTERS_RESET_LAST < COUNTERS_RESET_MIN_INTERVAL;

    my $seq = $COUNTERS_RESET_BUSY = ++$COUNTERS_RESET_SEQ;
    my $commit = sub ( $cap, $missing ) {
        return unless $COUNTERS_RESET_BUSY == $seq;    # already finished or timed out
        $COUNTERS_RESET_BUSY = 0;
        my $cur = $clients{$id};
        unless ( $cur && $cur == $cl && ( $cur->{generation} // '' ) eq $tk->{client_generation} ) {
            counters_audit( $t, 'client_gone', $id, error => 'client_gone' );
            return;
        }
        # Single synchronous step on the event loop: no other handler can see a half-reset state.
        my %prev   = %counters;
        my $before = $COUNTERS_GENERATION;
        @counters{@COUNTER_NAMES} = (0) x @COUNTER_NAMES;
        %LIVE_BASELINE = %$cap;
        my $when = $COUNTERS_CLOCK->();
        $COUNTERS_GENERATION++;
        ( $COUNTERS_RESET_AT, $COUNTERS_RESET_BY, $COUNTERS_RESET_LAST ) = ( $when, $cl->{call} // '', $when );
        my %paths = map { $_ => scalar keys %{ $cap->{$_}{vals} } } keys %$cap;
        counters_audit( $t, 'ok', $id, generation_before => $before, generation_after => 0 + $COUNTERS_GENERATION,
            previous => \%prev, reset => [@COUNTER_NAMES], baseline_paths => \%paths, baseline_missing => [ sort @$missing ] );
        $reply->(
            status => 'ok', boot_id => $COUNTERS_BOOT_ID, generation => 0 + $COUNTERS_GENERATION,
            reset_at => $COUNTERS_RESET_AT, reset_by => $COUNTERS_RESET_BY,
            previous => \%prev, reset => [@COUNTER_NAMES], baseline_kinds => [ sort keys %$cap ], baseline_missing => [ sort @$missing ]
        );
        for my $cid ( keys %clients ) {
            ws_send_guarded( $cid, encode_json( client_status($cid) ) ) if $clients{$cid}{authenticated};
        }
    };
    eval {
        Mojo::IOLoop->timer(
            COUNTERS_CAPTURE_TIMEOUT() => sub {
                return unless $COUNTERS_RESET_BUSY == $seq;
                $COUNTERS_RESET_BUSY = 0;
                $fail->( 'capture_timeout', 'capture_timeout' );
            }
        );
    };
    live_baseline_capture( $id, $commit );
    return;
}
# END counters_reset
my $persistence_logger = sub {
    my ( $level, $message ) = @_;
    $level = 'debug' unless $level =~ /\A(?:debug|info|warn|error)\z/;
    app->log->$level($message);
};
app->log->debug(
    "persistence root=$DXSPIDER_ROOT uid=$< gid=$( history=$HISTORY_DB");
my $history_store = DXWebHistory->new(
    path            => $HISTORY_DB,
    logger          => $persistence_logger,
    local_data_root => ( $DXSPIDER_ROOT . '/local_data' ),
    suspended       => !$metrics_enabled,
);
my $burst_snapshot = DXWebBurstSnapshot->new(
    history  => $history_store,
    logger   => $persistence_logger,
    path     => ( $DXSPIDER_ROOT . '/local_data/dxweb-bursts.json' ),
    interval => $HISTORY_INTERVAL,
    window   => '1h'
);

sub ws_stream($tx) {
    return unless $tx && $tx->can('connection');
    my $id = $tx->connection;
    return defined($id) ? Mojo::IOLoop->stream($id) : undef;
}

sub public_status() {
    return {
        type => 'status',
        %state,
        dxs_host              => $DXS_HOST,
        dxs_port              => 0 + $DXS_PORT,
        counters              => {%counters},
        boot_id               => $COUNTERS_BOOT_ID,
        counters_generation   => 0 + $COUNTERS_GENERATION,
        counters_reset_at     => $COUNTERS_RESET_AT,
        counters_reset_by     => $COUNTERS_RESET_BY,
        last_feed_at          => $last_feed_at,
        websocket_clients     => scalar( keys %clients ),
        history_items         => scalar(@history),
        history_bytes         => $history_bytes,
        fanout_items          => scalar(@fanout),
        fanout_bytes          => $fanout_bytes,
        pending_requests      => scalar( keys %pending ),
        enable_linux_terminal => $enable_linux_terminal ? \1 : \0,
        supervision_history   => $history_store->status()
    };
}

sub browser_client_snapshot() {
    my $total = scalar( keys %clients );
    my $auth  = grep { $clients{$_}{authenticated} } keys %clients;
    return {
        clients       => $total,
        authenticated => 0 + $auth,
        anonymous     => $total - $auth,
        users         => [
            map {
                my $cl = $clients{$_};
                +{
                    call       => $cl->{call},
                    ip         => $cl->{ip} || '',
                    startt     => 0 + ( $cl->{authenticated_at} || 0 ),
                    registered => $cl->{registered} ? \1 : \0
                }
            } grep {
                     $clients{$_}{authenticated}
                  && defined( $clients{$_}{call} )
                  && length( $clients{$_}{call} )
            } keys %clients
        ]
    };
}

sub client_status($id) {
    my $cl = $clients{$id};

    # before login only what the page needs to show
    unless ( $cl && $cl->{authenticated} ) {
        return {
            type          => 'status',
            state         => $state{state},
            node_call     => $state{node_call},
            authenticated => \0
        };
    }

    my $o = public_status();
    $o->{authenticated} = \1;
    if ( $cl && $cl->{authenticated} ) {
        $o->{call}          = $cl->{call};
        $o->{priv}          = 0 + ( $cl->{priv} // 0 );
        $o->{registered}    = $cl->{registered}    ? \1 : \0;
        $o->{password_used} = $cl->{password_used} ? \1 : \0;
    }
    return $o;
}

sub cancel_pending_auth($rid) {
    my $p = delete $pending{$rid} or return;
    Mojo::IOLoop->remove( $p->{timer} ) if $p->{timer};
    return unless ( $p->{action} // '' ) eq 'auth';
    send_dxs(
        {
            type    => 'auth_cancel',
            id      => $request_id++,
            auth_id => 0 + $rid,
            call    => $p->{call}
        }
    ) if $p->{call} && $stream;
}

sub history_preview_take {
    my ($cl,$m,$now) = @_;
    my $p = delete $cl->{history_preview} or return 0;
    return 0 unless $cl->{authenticated} && ($cl->{priv}//0)>=9;
    return 0 unless defined $cl->{generation} && $cl->{generation} eq $p->{generation};
    return 0 if $now >= $p->{expires};
    for my $k (qw(token limit expected_count)) {
        return 0 unless defined $m->{$k} && !ref($m->{$k}) && "$m->{$k}" eq "$p->{$k}";
    }
    return 1;
}

# Log only server-defined categories and numeric metadata. Never log the
# peer-supplied close text, credentials, callsign, IP or command arguments.
sub ws_close_summary($id, $cl, $reason, $code, $now) {
    my %known = map { $_ => 1 } qw(browser_finish browser_disconnect
        slow_consumer send_failure send_failed auth_timeout logout_timeout
        logout_failed logout_unavailable authority_lost server_shutdown
        replaced credential_changed authorization_revoked operator_idle_timeout
        authentication_deadline heartbeat_timeout ping_failure
        invalid_message_encoding message_too_large invalid_json_message
        invalid_message_type too_many_pending_requests authentication_rate_limit);
    $reason = $cl->{close_reason} // $reason;
    $reason = 'other' unless defined($reason) && $known{$reason};
    $code = 'unknown' unless defined($code) && !ref($code)
        && $code =~ /\A[0-9]{4}\z/ && $code >= 1000 && $code <= 4999;
    my $age = defined($cl->{opened_at}) ? int($now - $cl->{opened_at}) : 0;
    $age = 0 if $age < 0;
    my $auth = $cl->{authenticated} ? 1 : 0;
    my $session_age = $auth && defined($cl->{authenticated_at})
        ? int($now - $cl->{authenticated_at}) : 'unknown';
    $session_age = 0 if $session_age ne 'unknown' && $session_age < 0;
    return "DXWEB_SESSION_CLOSE app=dxweb_admin client=$id reason=$reason "
        . "observed_code=$code transport_age_s=$age authenticated=$auth "
        . "session_age_s=$session_age\n";
}

sub release_client( $id, $reason = 'browser_disconnect', $code = undef ) {
    my $cl = delete $clients{$id} or return;
    warn ws_close_summary($id, $cl, $reason, $code, time);
    cancel_history_job($cl);
    if ( $cl->{authenticated} && $cl->{call} && $state{state} eq 'ready' ) {
        send_dxs(
            {
                type       => 'user_del',
                id         => $request_id++,
                call       => $cl->{call},
                generation => $cl->{generation}
            }
        );
    }
    clear_response_retries($cl);
    live_debug_stop($id);
    log_window_stop_all($id);
    terminal_stop($id, 1);
    $admission->disconnect( $cl->{ip} );
    delete $COUNTERS_RESET_TOKENS{$id};
    for my $rid ( keys %pending ) {
        my $entry=$pending{$rid} or next;
        if ( defined($entry->{client}) && $entry->{client} == $id ) {
            if ( ( $entry->{action} // '' ) eq 'auth' ) {
                cancel_pending_auth($rid);
                next;
            }
            my $p = delete $pending{$rid};
            Mojo::IOLoop->remove( $p->{timer} ) if $p && $p->{timer};
        }
    }
    return $cl;
}

sub drop_slow_client($id) {
    my $cl = release_client( $id, 'slow_consumer' ) or return;
    $counters{ws_slow_disconnects}++;
    eval { $cl->{tx}->finish( 1013 => 'slow consumer' ) }
}

sub ws_send_guarded( $id, $json ) {
    my $cl = $clients{$id} or return 0;
    my $tx = $cl->{tx};
    return 0 unless $tx && $tx->is_websocket;
    my $s = ws_stream($tx);
    unless ( $s && $s->can('can_write') && $s->can('bytes_waiting') ) {
        $counters{ws_dropped}++;
        drop_slow_client($id);
        return 0;
    }
    my $w = $s->bytes_waiting;
    my $n = length($json);
    if ( $n > $MAX_WS_MESSAGE_BYTES ) {
        $counters{ws_dropped}++;
        app->log->error(
"refusing oversized websocket message bytes=$n max=$MAX_WS_MESSAGE_BYTES"
        );
        return 0;
    }
    if (  !$s->can_write
        || $w >= $WS_HIGH_WATER
        || ( $w > 0 && $w + $n > $WS_HIGH_WATER ) )
    {
        $counters{ws_dropped}++;
        drop_slow_client($id);
        return 0;
    }

    # Mojo::JSON::encode_json returns UTF-8 octets, while Mojo's
    # WebSocket text send expects decoded Perl characters.
    # Keep $json as octets for byte-based limits and retry queues.
    my $ws_text = Encode::decode( 'UTF-8', $json,
        Encode::FB_CROAK() | Encode::LEAVE_SRC() );
    my $ok = eval { $tx->send($ws_text); 1 };
    if ( !$ok ) { release_client( $id, 'send_failed' ); return 0 }
    $counters{ws_sent}++;
    1;
}

# Control/request replies are not a live feed.  A temporarily busy browser socket
# must not be treated as a slow consumer and logged out merely because the user
# changes panels.  Queue the reply after the socket drains; DXSpider remains
# completely asynchronous and is never blocked.
my $response_retry_bytes=0;
my $response_retry_seq=0;
sub clear_response_retries($cl) {
    for my $item (values %{$cl->{response_retries}||{}}) {
        Mojo::IOLoop->remove($item->{timer}) if $item->{timer};
        $response_retry_bytes-=length($item->{json});
    }
    delete $cl->{response_retries};
}
sub response_retry_tick($id,$token) {
    my $cl=$clients{$id} or return;
    my $item=delete $cl->{response_retries}{$token} or return;
    $response_retry_bytes-=length($item->{json});
    return unless DXWeb::Admission::session_current($cl,$cl,$item->{generation});
    ws_send_response($id,$item->{json},$item->{tries},$item->{generation});
}
sub ws_send_response( $id, $json, $tries = 0, $generation = undef ) {
    my $cl = $clients{$id} or return 0;
    $generation=$cl->{generation} unless $tries;
    return 0 unless DXWeb::Admission::session_current($cl,$cl,$generation);
    my $tx=$cl->{tx};
    return 0 unless $tx && $tx->is_websocket;
    my $s=ws_stream($tx);
    return 0 unless $s && $s->can('can_write') && $s->can('bytes_waiting');
    my $n=length($json);
    if ($n>$MAX_WS_MESSAGE_BYTES) { ++$counters{ws_dropped}; return 0; }
    my $w=$s->bytes_waiting;
    if (!$s->can_write || $w >= $WS_HIGH_WATER || ($w>0 && $w+$n>$WS_HIGH_WATER)) {
        my $queue=$cl->{response_retries} ||= {};
        my $bytes=0;
        $bytes+=length($_->{json}) for values %$queue;
        if ($tries>=200 || keys(%$queue)>=4 || $bytes+$n>2*1024*1024 || $response_retry_bytes+$n>16*1024*1024) {
            ++$counters{ws_dropped};
            drop_slow_client($id); # control replies must not disappear silently
            return 0;
        }
        my $token=++$response_retry_seq;
        $response_retry_bytes+=$n;
        $queue->{$token}={json=>$json,generation=>$generation,tries=>$tries+1};
        $queue->{$token}{timer}=Mojo::IOLoop->timer(0.05,sub { response_retry_tick($id,$token) });
        return 1;
    }
    my $ws_text=Encode::decode('UTF-8',$json,Encode::FB_CROAK()|Encode::LEAVE_SRC());
    my $ok=eval { $tx->send($ws_text); 1 };
    unless ($ok) { release_client($id,'send_failed'); return 0 }
    ++$counters{ws_sent};
    return 1;
}

sub client_can_receive_feed( $id, $targets = undef ) {
    my $cl = $clients{$id} or return 0;
    return 0 unless $cl->{authenticated};
    if ( ref($targets) eq 'HASH' ) {
        return 0 unless ( $cl->{priv} // 0 ) >= ( $targets->{min_priv} // 9 );
        $targets = $targets->{calls};
        return 0 unless ref($targets) eq 'ARRAY';
    }
    return 1 unless ref($targets) eq 'ARRAY';
    my $call = uc( $cl->{call} // '' );
    return scalar grep { uc( $_ // '' ) eq $call } @$targets;
}

sub pump_fanout {
    $fanout_scheduled = 0;
    my $b = $FANOUT_BATCH;
    while ( $b-- > 0 && @fanout ) {
        my $e = shift @fanout;
        my ( $j, $targets ) = ref($e) eq 'ARRAY' ? @$e : ( $e, undef );
        $fanout_bytes -= length $j;
        for my $id ( keys %clients ) {
            next unless client_can_receive_feed( $id, $targets );
            ws_send_guarded( $id, $j );
        }
    }
    if ( @fanout && !$fanout_scheduled ) {
        $fanout_scheduled = 1;
        Mojo::IOLoop->next_tick( \&pump_fanout );
    }
}

sub queue_fanout( $j, $targets = undef ) {
    return 1 unless grep { $clients{$_}{authenticated} } keys %clients;
    my $n = length $j;
    if (   @fanout >= $MAX_FANOUT_ITEMS
        || $fanout_bytes + $n > $MAX_FANOUT_BYTES )
    {
        $counters{fanout_dropped}++;
        return 0;
    }
    push @fanout, [ $j, $targets ];
    $fanout_bytes += $n;
    unless ($fanout_scheduled) {
        $fanout_scheduled = 1;
        Mojo::IOLoop->next_tick( \&pump_fanout );
    }
    1;
}

sub set_state( $n, $e = undef ) {
    $state{state}    = $n;
    $state{error}    = $e;
    $state{web_call} = undef if $n eq 'disconnected' || $n eq 'connecting';
    $state{connected_since} = time if $n eq 'tcp_connected';
    for my $id ( keys %clients ) {
        ws_send_guarded( $id, encode_json( client_status($id) ) );
    }
}

sub history_add( $o, $j ) {
    my $n = length $j;
    push @history, [ $o, $j, $n ];
    $history_bytes += $n;
    while ( @history > $MAX_HISTORY || $history_bytes > $MAX_HISTORY_BYTES ) {
        my $x = shift @history;
        $history_bytes -= $x->[2];
    }
}

sub push_feed( $kind, $raw ) {
    my $payload = $raw;
    my ( $d, $targets );
    eval { $d = decode_json($raw) };
    if ( !$@ && ref $d eq 'HASH' ) {
        $payload = $d->{payload} if exists $d->{payload};
        $targets = $d->{targets} if ref( $d->{targets} ) eq 'ARRAY';
    }

    # PC93 channel messages are never broadcast to all authenticated browsers.
    # Require an explicit, bounded target list and SYSOP privilege at fanout
    # and history replay, including after logout/login of the same socket.
    if ( $kind eq 'network_chat' ) {
        return
          unless ref($d) eq 'HASH' && ( $d->{type} // '' ) eq 'network_chat';
        return unless ( $d->{channel} // '' ) =~ /\A(?:ERROR|SYSOP)\z/;
        return unless ref($targets) eq 'ARRAY' && @$targets && @$targets <= 256;
        return unless length( $d->{text} // '' ) <= 4096;
        $targets = { calls => $targets, min_priv => 9 };
        $payload = {
            channel => $d->{channel},
            from    => $d->{from},
            text    => $d->{text},
            onode   => $d->{onode}
        };
    }
    if ( $kind eq 'user_notice' ) {
        return
          unless ref($d) eq 'HASH' && ( $d->{type} // '' ) eq 'user_notice';
        return unless ref($targets) eq 'ARRAY' && @$targets && @$targets <= 256;
        return
             unless defined( $d->{text} )
          && !ref( $d->{text} )
          && length( $d->{text} ) <= 4096;
        my $category = $d->{category} // 'system';
        $category = 'system'
          unless $category =~ /\A(?:buddy|user|node|system)\z/;
        my $o = {
            type    => 'feed',
            feed    => 'user_notice',
            payload => { text => $d->{text}, category => $category }
        };
        queue_fanout( encode_json($o), $targets );
        return;
    }
    $counters{$kind}++ if exists $counters{$kind};
    $counters{total}++;
    $last_feed_at = scalar( gmtime() ) . 'Z';
    my $o = {
        type        => 'feed',
        feed        => $kind,
        received_at => $last_feed_at,
        payload     => $payload,
        counters    => {%counters}
    };
    my $j = encode_json $o;
    history_add( { %$o, _targets => $targets }, $j );
    queue_fanout( $j, $targets );
}
sub send_line($l) {
    my $s=$stream or return 0;
    # The node (IntMsg::dequeue) decodes %XX in every line it receives:
    # escape '%', controls and bytes >= 0x7f as IntMsg::enqueue does.
    $l =~ s/([%\x00-\x1f\x7f-\xff])/sprintf('%%%02X',ord($1))/ge;
    my $n=length($l)+1; # ASCII protocol, including the terminating newline
    unless (DXWeb::Admission::transport_can_write($s,$n,$DXS_OUTBOUND_MAX,$DXS_FRAME_MAX)) {
        ++$counters{transport_output_overflow};
        $s->close; # fail closed: existing close handler reconciles all requests
        return 0;
    }
    unless (eval { $s->write($l."\n"); 1 }) {
        ++$counters{transport_write_errors};
        $s->close; # use the same reconciliation path as output overflow
        return 0;
    }
    return 1;
}

sub send_dxs($o) {
    return unless $state{web_call};
    my $wire = JSON::PP->new->ascii(1)->encode($o);
    if ( ( $o->{type} // '' ) =~ /\Areg_(?:accept|reject)\z/ ) {

        # Log only the request ID and whether Unicode escaping was used.
        # Never log the SYSOP note, credentials or registration data.
        app->log->info(
            sprintf(
                'registration outbound action=%s id=%s escaped_unicode=%s',
                $o->{type},
                $o->{id} // '-',
                $wire =~ /\\u[0-9a-fA-F]{4}/ ? 'yes' : 'no'
            )
        );
    }
    send_line( 'I' . $state{web_call} . '|' . $wire );
}

sub pending_timeout($id) {
    my $p = $pending{$id} or return;
    if (($p->{action} // '') eq 'feed') {
        delete $pending{$id};
        if ($state{state} eq 'configuring_feeds') {
            set_state('feed_error', 'request_timeout');
            $stream->close if $stream;
        }
        return;
    }
    if ( ( $p->{action} // '' ) eq 'auth' ) {
        my $cid  = $p->{client};
        my $cl   = $clients{$cid};
        my $gone = $cl ? release_client( $cid, 'auth_timeout' ) : undef;
        eval { $gone->{tx}->finish( 1011 => 'auth timeout' ) } if $gone;
        cancel_pending_auth($id)                               if $pending{$id};
        return;
    }
    app->log->error(
        'registration timeout action=' . $p->{action} . ' id=' . $id )
      if ( $p->{action} // '' ) =~ /\Areg_(?:accept|reject)\z/;
    delete $pending{$id};
    if ($p->{client} && ($p->{action}//'') ne 'logout') {
        my $cl=$clients{$p->{client}};
        return unless DXWeb::Admission::session_current($cl,$cl,$p->{generation});
    }
    if ($p->{callback}) { $p->{callback}->({status => 'error', error => 'request_timeout'}); return; }
    my $cid = $p->{client};
    my $cl  = $clients{$cid} or return;
    my $a   = $p->{action} || '';
    if ( $a eq 'logout' ) {
        my $x = release_client( $cid, 'logout_timeout' );
        eval { $x->{tx}->finish( 1011 => 'logout timeout' ) } if $x;
        return;
    }
    ws_send_guarded(
        $cid,
        encode_json(
            {
                type   => $a . '_result',
                status => 'error',
                error  => 'request_timeout'
            }
        )
    );
}

sub dxs_request( $cid, $action, $o, $callback = undef ) {
    return unless $stream && $state{web_call};
    return if scalar( keys %pending ) >= $MAX_PENDING_TOTAL;
    if ($cid) {
        my $n = 0;
        for my $p ( values %pending ) {
            $n++ if defined( $p->{client} ) && $p->{client} == $cid;
        }
        return if $n >= $MAX_PENDING_PER_CLIENT;
    }
    my $id = $request_id++;
    $o->{id} = $id;
    my $t =
      Mojo::IOLoop->timer( $REQUEST_TIMEOUT => sub { pending_timeout($id) } );
    $pending{$id} = {
        client => $cid,
        callback => $callback,
        action => $action,
        timer  => $t,
        call   => ( $action eq 'auth' ? $o->{call} : undef ),
        generation => ($cid && $clients{$cid} ? $clients{$cid}{generation} : undef)
    };
    unless (send_dxs($o)) {
        my $p = delete $pending{$id};
        Mojo::IOLoop->remove($p->{timer}) if $p && $p->{timer};
        return;
    }
    return $id;
}

sub history_next( $idx = 0 ) {
    $history_inflight = 0;
    return unless $metrics_enabled;
    return history_schedule()
      unless $state{state} eq 'ready' && $stream && $state{web_call};
    if ( $idx > $#HISTORY_KINDS ) {
        $history_store->enqueue( 'system', local_system_snapshot() );
        return history_schedule();
    }
    my $what = $HISTORY_KINDS[$idx];
    my $id   = $request_id++;
    my $t    = Mojo::IOLoop->timer(
        $REQUEST_TIMEOUT => sub {
            my $p = delete $pending{$id} or return;
            $history_inflight = 0;
            history_next( $idx + 1 );
        }
    );
    $pending{$id} = {
        internal_history => 1,
        history_idx      => $idx,
        history_kind     => $what,
        action           => "supervisor_$what",
        timer            => $t
    };
    $history_inflight = 1;
    send_dxs( { type => 'supervisor', id => $id, what => $what } );
}

sub history_schedule( $delay = $HISTORY_INTERVAL ) {
    Mojo::IOLoop->remove($history_timer) if $history_timer;
    $history_timer = undef;
    return unless $metrics_enabled;
    $history_timer = Mojo::IOLoop->timer(
        $delay => sub { undef $history_timer; history_next(0) } );
}

sub replay_history( $id, $pos = 0 ) {
    my $cl = $clients{$id} or return;
    my $session_generation = $cl->{generation};
    return unless DXWeb::Admission::session_current($cl,$cl,$session_generation);
    return if $pos > $#history;

    # Replay is optional catch-up traffic. Freeze the bounded history ring
    # so live arrivals cannot shift the positions of a replay in progress.
    my @snapshot = @history;
    my $generation = ++$cl->{replay_generation};
    my $last_progress = time;
    my $pump;
    $pump = sub {
        my $current = $clients{$id} or return;
        return unless DXWeb::Admission::session_current($current,$cl,$session_generation);
        return unless ($current->{replay_generation} // 0) == $generation;
        my $tx = $current->{tx};
        my $s = ws_stream($tx);
        return unless $tx && $tx->is_websocket && $s;
        my $scanned = 0;
        while ($pos < @snapshot && $scanned++ < $REPLAY_BATCH) {
            my $entry = $snapshot[$pos];
            unless (client_can_receive_feed($id,$entry->[0]{_targets})) {
                ++$pos;
                next;
            }
            my $json = $entry->[1];
            my $n = length $json;
            if ($n > $MAX_WS_MESSAGE_BYTES) {
                ++$counters{ws_dropped};
                ++$pos;
                next;
            }
            my $cur = $s->bytes_waiting;
            # Preserve the live guard's message-size policy: a larger valid
            # message is allowed on an empty buffer. Never queue into a full one.
            if (!$s->can_write || $cur >= int($WS_HIGH_WATER / 2)
                || ($cur > 0 && $cur + $n > $WS_HIGH_WATER)) {
                # A stalled optional replay must not retain its snapshot and
                # retry forever, or disconnect an otherwise live SYSOP session.
                return if time - $last_progress >= $REPLAY_STALL_SEC;
                Mojo::IOLoop->timer(0.05,$pump);
                return;
            }
            return unless ws_send_guarded($id,$json);
            ++$pos;
            $last_progress = time;
        }
        Mojo::IOLoop->next_tick($pump) if $pos < @snapshot;
    };
    $pump->();
    weaken($pump); # queued callbacks own the pump; no self-reference leak
}

sub handle_response($msg) {
    my $id = $msg->{id};
    my $p  = delete $pending{$id} or return;
    if ( ( $p->{action} // '' ) =~ /\Areg_(?:accept|reject)\z/ ) {
        app->log->info( 'registration response action='
              . $p->{action} . ' id='
              . $id
              . ' status='
              . ( $msg->{status} // '-' )
              . ' error='
              . ( $msg->{error} // '-' ) );
    }
    Mojo::IOLoop->remove( $p->{timer} ) if $p->{timer};
    if ($p->{client} && ($p->{action}//'') !~ /\A(?:auth|logout)\z/) {
        my $cl=$clients{$p->{client}};
        return unless DXWeb::Admission::session_current($cl,$cl,$p->{generation});
    }
    if ($p->{callback}) { $p->{callback}->($msg); return; }
    if ( $p->{internal_history} ) {
        $history_inflight = 0;
        return unless $metrics_enabled;
        my $result = $msg->{result};
        if ( ( ( $msg->{status} // '' ) eq 'ok' ) && ref($result) eq 'HASH' ) {
            my $ok = $history_store->enqueue( $p->{history_kind}, $result );
            app->log->error("history enqueue rejected kind=$p->{history_kind}")
              unless $ok;
        }
        else {
            app->log->error(
                    "history sampler failed kind=$p->{history_kind} status="
                  . ( $msg->{status} // '' )
                  . " error="
                  . ( $msg->{error} // '' ) );
        }
        history_next( ( $p->{history_idx} // 0 ) + 1 );
        return;
    }
    my $cid = $p->{client};
    my $cl  = $clients{$cid};
    if (   !$cl
        && ( $p->{action}   // '' ) eq 'auth'
        && ( $msg->{status} // '' ) eq 'ok'
        && defined( $msg->{generation} )
        && defined( $msg->{call} ) )
    {
        send_dxs(
            {
                type       => 'user_del',
                id         => $request_id++,
                call       => $msg->{call},
                generation => $msg->{generation}
            }
        );
        return;
    }
    return unless $cl;
    if ( $p->{action} eq 'auth' ) {
        if ( ( $msg->{status} // '' ) eq 'ok' ) {
            my $priv = 0 + ( $msg->{priv} // 0 );
            my $pw   = $msg->{password_used} ? 1 : 0;
            if ( !$pw || $priv < 9 ) {
                $counters{auth_failed}++;
                send_dxs(
                    {
                        type       => 'user_del',
                        id         => $request_id++,
                        call       => $msg->{call},
                        generation => $msg->{generation}
                    }
                ) if $msg->{call};
                ws_send_guarded(
                    $cid,
                    encode_json(
                        {
                            type   => 'auth',
                            status => 'error',
                            error  => $pw
                            ? 'admin_privilege_required'
                            : 'password_required'
                        }
                    )
                );
                return;
            }
            delete @{$cl}{qw(history_preview history_preview_request)};
            $cl->{authenticated}    = 1;
            $cl->{authenticated_at} = time;
            $cl->{operator_last_activity} = time;
            $cl->{call}             = $msg->{call};
            $cl->{generation}       = $msg->{generation};
            $cl->{priv}             = $priv;
            $cl->{registered}       = $msg->{registered} ? 1 : 0;
            $cl->{password_used}    = 1;
            $counters{auth_ok}++;
            ws_send_guarded(
                $cid,
                encode_json(
                    {
                        type          => 'auth',
                        status        => 'ok',
                        call          => $msg->{call},
                        priv          => $priv,
                        registered    => $msg->{registered} ? \1 : \0,
                        password_used => \1
                    }
                )
            );
            ws_send_guarded( $cid, encode_json( client_status($cid) ) );
            Mojo::IOLoop->next_tick( sub { replay_history( $cid, 0 ) } );
        }
        else {
            $counters{auth_failed}++;
            ws_send_guarded(
                $cid,
                encode_json(
                    {
                        type   => 'auth',
                        status => 'error',
                        error  => $msg->{error} // 'authentication_failed',
                        takeover_token => $msg->{takeover_token}
                    }
                )
            );
        }
        return;
    }
    if ($p->{action} eq 'network_chat_send') {
        ws_send_guarded($cid,encode_json({
            type=>'network_chat_send_result',
            status=>$msg->{status}//'error',
            error=>$msg->{error},
            channel=>$msg->{channel}
        }));
        return;
    }
    if ( $p->{action} eq 'command' ) {
        $counters{commands}++;
        my @m = @{ $msg->{messages} || [] };
        my @chunks;
        my @cur;
        my $bytes = 0;
        for my $line (@m) {
            my $n = length( defined($line) ? $line : '' ) + 8;
            if ( @cur && $bytes + $n > 4096 ) {
                push @chunks, [@cur];
                @cur   = ();
                $bytes = 0;
            }
            push @cur, $line;
            $bytes += $n;
        }
        push @chunks, [@cur] if @cur;
        @chunks = ( [] ) unless @chunks;
        my $i = 0;
        my $send_chunk;
        my $weak_chunk;
        $send_chunk = sub {
            return unless DXWeb::Admission::session_current($clients{$cid},$cl,$p->{generation});
            my $json = encode_json(
                {
                    type     => 'command_result',
                    status   => $msg->{status} // 'error',
                    messages => $chunks[$i],
                    command_display => ($i == 0 ? $msg->{command_display} : undef),
                    command_recall => ($i == 0 && $msg->{command_recall} ? \1 : \0),
                    error    => $msg->{error},
                    final    => ( $i == $#chunks ? \1 : \0 )
                }
            );
            return unless ws_send_guarded( $cid, $json );
            $i++;
            Mojo::IOLoop->timer(0.02,$weak_chunk) if $i < @chunks && $weak_chunk;
        };
        $weak_chunk=$send_chunk; weaken($weak_chunk);
        $send_chunk->();
        return;
    }
    if ( $p->{action} eq 'logout' ) {
        delete $cl->{logout_pending};
        my $ok = ( ( $msg->{status} // '' ) eq 'ok'
              || ( $msg->{error} // '' ) eq 'not_owned' );
        if ($ok) {
            $cl->{authenticated} = 0;
            delete $cl->{call};
            delete $cl->{priv};
            delete $cl->{registered};
            delete $cl->{password_used};
            delete $cl->{generation};
        } else {
            my $gone=release_client($cid,'logout_failed');
            eval { $gone->{tx}->finish(1011 => 'logout failed') } if $gone;
            return;
        }
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type   => 'logout_result',
                    status => $ok ? 'ok'  : 'error',
                    error  => $ok ? undef : ( $msg->{error} // 'logout_failed' )
                }
            )
        );
        ws_send_guarded( $cid, encode_json( client_status($cid) ) );
        return;
    }
    if ( $p->{action} eq 'spot' ) {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type     => 'spot_result',
                    status   => $msg->{status} // 'error',
                    messages => $msg->{messages} || [],
                    error    => $msg->{error},
                    result   => $msg->{result}
                }
            )
        );
        return;
    }
    if ( $p->{action} eq 'ann' ) {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type     => 'ann_result',
                    status   => $msg->{status} // 'error',
                    messages => $msg->{messages} || [],
                    error    => $msg->{error},
                    result   => $msg->{result},
                    scope    => $msg->{scope}
                }
            )
        );
        return;
    }
    if ( $p->{action} =~
        /^reg_(?:pending|history|search|accept|reject|delete_user)$/ )
    {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type     => $p->{action} . '_result',
                    status   => $msg->{status} // 'error',
                    messages => $msg->{messages} || [],
                    error    => $msg->{error},
                    result   => $msg->{result}
                }
            )
        );
        return;
    }
    if ( $p->{action} =~
/^supervisor_(?:status|connections|traffic|web|rbn|self_health|topology)$/
      )
    {
        my $result = $msg->{result};
        if (   ref($result) eq 'HASH'
            && ( $msg->{status} // '' ) eq 'ok'
            && $p->{action} =~ /\Asupervisor_(traffic|connections|web|self_health)\z/ )
        {
            $result = live_counters_apply( $1, $result );
        }
        if ( $p->{action} eq 'supervisor_web' && ref($result) eq 'HASH' ) {
            $result =
              { %$result, browser_clients => browser_client_snapshot() };
        }
        my $json = encode_json(
            {
                type   => $p->{action} . '_result',
                status => $msg->{status} // 'error',
                error  => $msg->{error},
                result => $result
            }
        );
        if ( length($json) > $MAX_WS_MESSAGE_BYTES ) {
            app->log->error(
                "oversized supervisor response action=$p->{action} bytes="
                  . length($json) );
            $json = encode_json(
                {
                    type   => $p->{action} . '_result',
                    status => 'error',
                    error  => 'response_too_large'
                }
            );
        }
        ws_send_response( $cid, $json );
        return;
    }
    ws_send_guarded( $cid, encode_json($msg) );
}

sub handle_line($line) {
    $line =~ s/\r$//;
    return if $line eq '';
    # The node (IntMsg::enqueue) escapes '%', controls and bytes >= 0x7f as
    # %XX in every line it sends. Decode once, after framing, as IntMsg::dequeue.
    $line =~ s/%([0-9A-F]{2})/chr(hex($1))/ge;
    if ( !$state{web_call} && $line =~ /^C(#WEB-\d+)\s*$/ ) {
        $state{web_call} = $1;
        set_state('wait_prompt');
        return;
    }
    if ( $state{web_call} && $line =~ /^D\Q$state{web_call}\E\|(.*)$/s ) {
        my $body = $1;
        if ( $body =~ /^Hello\s+web,\s+this\s+is\s+([A-Z0-9-]+)/i ) {
            $state{node_call} = uc $1;
            for my $id ( keys %clients ) {
                ws_send_guarded( $id, encode_json( client_status($id) ) );
            }
        }
        if ( $state{state} eq 'wait_prompt' ) {
            if ( $body =~ /dxspider\s*>\s*$/i ) {
                set_state('wait_hello');
                send_dxs(
                    {
                        type    => 'hello',
                        role    => 'dxweb-admin',
                        auth    => 'dxspider',
                        version => 2
                    }
                );
            }
            return;
        }
        my $m;
        eval { $m = decode_json $body };
        return if $@ || ref($m) ne 'HASH';
        if ( ( $m->{type} // '' ) eq 'hello' ) {
            return unless $state{state} eq 'wait_hello';
            if (   ( $m->{status} // '' ) eq 'ok'
                && ( $m->{role} // '' ) eq 'dxweb-admin'
                && ( $m->{auth} // '' ) eq 'dxspider' )
            {
                set_state('configuring_feeds');
                dxs_request(
                    0, 'feed',
                    {
                        type  => 'feed',
                        human => \1,
                        rbn   => \1,
                        ann   => \1,
                        wwv   => \1,
                        wcy   => \1,
                        wx    => \1
                    }
                );
            }
            else {
                set_state( 'hello_error', $m->{error} // 'hello failed' );
                $stream->close if $stream;
            }
            return;
        }
        if ( ( $m->{type} // '' ) eq 'session_evicted' ) {
            for my $cid ( keys %clients ) {
                my $cl = $clients{$cid} or next;
                next unless $cl->{authenticated};
                next unless ( $cl->{call} // '' ) eq ( $m->{call} // '' );
                next
                  unless defined( $cl->{generation} )
                  && defined( $m->{generation} );
                next unless "$cl->{generation}" eq "$m->{generation}";
                # The core already removed this generation. Do not send USER_DEL.
                $cl->{authenticated} = 0;
                my $reason = ($m->{reason} // '') eq 'replaced'
                  ? 'replaced' : ($m->{reason} // '') eq 'credential_changed'
                  ? 'credential_changed' : 'authorization_revoked';
                my $released = release_client($cid, $reason) or next;
                eval { $released->{tx}->finish(1008 => $reason) };
            }
            return;
        }
        if ( ( $m->{type} // '' ) eq 'response' ) {
            if ( $state{state} eq 'configuring_feeds' ) {
                # Only the current internal feed request can complete setup.
                return unless ($m->{action} // '') eq 'feed'
                    && defined($m->{id}) && !ref($m->{id});
                my $p = $pending{$m->{id}} or return;
                return unless ($p->{action} // '') eq 'feed'
                    && defined($p->{client}) && $p->{client} == 0;
                delete $pending{$m->{id}};
                Mojo::IOLoop->remove($p->{timer}) if $p->{timer};
                if (($m->{status} // '') eq 'ok') {
                    $stream->timeout(0) if $stream;
                    set_state('ready');
                    history_schedule(2) if $state{state} eq 'ready';
                } else {
                    set_state('feed_error', $m->{error});
                    $stream->close if $stream;
                }
                return;
            }
            return if ($m->{action} // '') eq 'feed';
            handle_response($m);
            return;
        }
        return;
    }
    my %map = (
        X => 'human',
        R => 'rbn',
        N => 'ann',
        V => 'wwv',
        Y => 'wcy',
        W => 'wx',
        C => 'network_chat',
        B => 'user_notice'
    );
    for my $let ( keys %map ) {
        if ( $state{web_call} && $line =~ /^\Q$let$state{web_call}\E\|(.*)$/s )
        {
            push_feed( $map{$let}, $1 );
            return;
        }
    }
}
sub schedule_reconnect;

sub connect_dxs() {
    return if $stream;
    set_state('connecting');
    Mojo::IOLoop->client(
        { address => $DXS_HOST, port => $DXS_PORT } => sub( $loop, $err, $s ) {
            if ($err) {
                set_state( 'disconnected', $err );
                schedule_reconnect();
                return;
            }
            $stream = $s;
            # A silent peer must not strand the technical handshake.
            $s->timeout(30);
            $s->high_water_mark($DXS_OUTBOUND_MAX);
            $buffer = '';
            set_state('tcp_connected');
            $s->on(
                read => sub( $this, $bytes ) {
                    return unless $stream && $this == $stream;
                    $buffer .= $bytes;
                    while (1) {
                        my $n = index( $buffer, "\n" );
                        # TCP reads can contain several frames. Bound each
                        # wire frame (including LF), not the combined read.
                        if ( ($n < 0 ? length($buffer) : $n + 1) > $MAX_INPUT_BYTES ) {
                            $counters{input_overflow}++;
                            $buffer = '';
                            $this->close;
                            return;
                        }
                        last if $n < 0;
                        my $l = substr( $buffer, 0, $n, '' );
                        substr( $buffer, 0, 1, '' );
                        handle_line($l);
                        return unless $stream && $this == $stream;
                    }
                }
            );
            $s->on(
                close => sub($this) {
                    return unless $stream && $this == $stream;
                    $stream           = undef;
                    $buffer           = '';
                    $history_inflight = 0;
                    for my $p ( values %pending ) {
                        Mojo::IOLoop->remove( $p->{timer} ) if $p->{timer};
                    }
                    %pending = ();
                    # No authorization survives loss of its authority. Release
                    # all resources, including debug, log windows, SSH and previews.
                    for my $id (keys %clients) {
                        $clients{$id}{authenticated}=0;
                        my $cl=release_client($id,'authority_lost') or next;
                        eval { $cl->{tx}->finish(1012 => 'DXSpider connection lost') };
                    }
                    $counters{reconnects}++;
                    set_state( 'disconnected', 'DXSpider connection closed' );
                    schedule_reconnect();
                }
            );
            $s->on(
                error => sub( $this, $err ) {
                    return unless $stream && $this == $stream;
                    set_state( 'transport_error', $err );
                    $this->close;
                }
            );
            set_state('wait_assignment');
            send_line('A#WEB|dxweb enhanced');
        }
    );
}

sub schedule_reconnect {
    return if $reconnect_timer;
    $reconnect_timer = Mojo::IOLoop->timer(
        $RECONNECT => sub { undef $reconnect_timer; connect_dxs() } );
}

sub history_summary_compact($r) {
    my %out = (
        schema_version          => 1,
        window                  => $r->{window},
        window_seconds          => $r->{window_seconds},
        window_coverage_seconds => $r->{window_coverage_seconds},
        window_coverage_ratio   => $r->{window_coverage_ratio},
        kinds                   => {}
    );
    for my $kind ( sort keys %{ $r->{kinds} || {} } ) {
        my $k  = $r->{kinds}{$kind};
        my %ko = (
            boot_count                    => $k->{boot_count},
            boot_changed                  => $k->{boot_changed},
            latest_boot_id                => $k->{latest_boot_id},
            samples                       => $k->{samples},
            window_samples                => $k->{window_samples},
            current_boot_coverage_seconds =>
              $k->{current_boot_coverage_seconds},
            current_boot_coverage_ratio => $k->{current_boot_coverage_ratio},
            counters                    => {},
            gauges                      => {}
        );
        for my $path ( sort keys %{ $k->{counters} || {} } ) {
            my $c = $k->{counters}{$path};
            next unless ( $c->{delta} // 0 ) != 0 || ( $c->{resets} // 0 ) != 0;
            $ko{counters}{$path} = { map { $_ => $c->{$_} }
                  qw(delta rate_per_second samples span_seconds resets valid) };
        }
        for my $path ( sort keys %{ $k->{gauges} || {} } ) {
            my $g = $k->{gauges}{$path};
            next
              if defined( $g->{min} )
              && defined( $g->{max} )
              && $g->{min} == $g->{max};
            $ko{gauges}{$path} =
              { map { $_ => $g->{$_} } qw(first last min max samples) };
        }
        $out{kinds}{$kind} = \%ko;
    }
    return \%out;
}

# Overview is live supervision, not a consumer of the historical sampler.
sub send_overview_snapshot($id) {
    my $cl = $clients{$id} or return;
    my $generation=$cl->{generation};
    my $valid = sub { DXWeb::Admission::session_current($clients{$id},$cl,$generation) };
    my $reply = sub ($result, $error) {
        return unless $valid->();
        my $json = encode_json({type => 'supervisor_overview_result',
            status => $error ? 'error' : 'ok',
            ($error ? (error => $error) : (result => $result))});
        $json = encode_json({type => 'supervisor_overview_result',
            status => 'error', error => 'response_too_large'})
            if length($json) > $MAX_WS_MESSAGE_BYTES;
        ws_send_response($id, $json);
    };
    my %snap;
    my %at;
    my $finish = sub {
        my $result = {schema_version => 1, collected_at => time,
            source => 'live', snapshots => \%snap,
            snapshot_age_seconds => {map { $_ => time - $at{$_} } keys %at},
            system => local_system_snapshot(), history => {}};
        return $reply->($result, undef) unless $metrics_enabled;
        # History is optional: a reader failure must not hide live node data.
        $history_store->semantic_window_async(window => '15m', cb => sub ($err, $hist) {
            $result->{history} = history_summary_compact($hist)
                if !$err && ref($hist) eq 'HASH' && $metrics_enabled;
            $result->{snapshot_age_seconds} = {map { $_ => time - $at{$_} } keys %at};
            $reply->($result, undef);
        });
    };
    my $traffic = sub {
        return unless $valid->();
        my $rid = dxs_request($id, 'supervisor_overview',
            {type => 'supervisor', call => $cl->{call}, what => 'traffic'},
            sub ($msg) {
                return unless $valid->();
                return $reply->(undef, $msg->{error} || 'traffic_snapshot_failed')
                    unless ($msg->{status} // '') eq 'ok' && ref($msg->{result}) eq 'HASH';
                $snap{traffic} = live_counters_apply( 'traffic', $msg->{result} ); $at{traffic} = time;
                $finish->();
            });
        $reply->(undef, 'request_unavailable') unless defined $rid;
    };
    my $rid = dxs_request($id, 'supervisor_overview',
        {type => 'supervisor', call => $cl->{call}, what => 'status'},
        sub ($msg) {
            return unless $valid->();
            return $reply->(undef, $msg->{error} || 'status_snapshot_failed')
                unless ($msg->{status} // '') eq 'ok' && ref($msg->{result}) eq 'HASH';
            $snap{status} = $msg->{result}; $at{status} = time;
            $traffic->();
        });
    $reply->(undef, 'request_unavailable') unless defined $rid;
}

sub send_history_summary( $id, $window = '15m' ) {
    my $cl=$clients{$id} or return;
    my $generation=$cl->{generation};
    $window = '15m' unless $window =~ /^(?:5m|15m|1h|6h|24h)$/;
    $history_store->semantic_window_async(
        window => $window,
        cb     => sub( $err, $r ) {
            return unless DXWeb::Admission::session_current($clients{$id},$cl,$generation);
            my $o =
              $err
              ? {
                type   => 'supervisor_history_result',
                status => 'error',
                error  => "$err"
              }
              : {
                type   => 'supervisor_history_result',
                status => 'ok',
                result => history_summary_compact($r)
              };
            my $json = encode_json($o);
            if ( length($json) > $MAX_WS_MESSAGE_BYTES ) {
                $json = encode_json(
                    {
                        type   => 'supervisor_history_result',
                        status => 'error',
                        error  => 'response_too_large'
                    }
                );
            }
            ws_send_guarded( $id, $json );
        }
    );
}

# Process age from Linux /proc, without invoking systemctl or blocking DXSpider.
sub _proc_age_seconds {
    my ( $pid, $host_uptime, $ticks ) = @_;
    return undef unless defined $pid && $pid =~ /\A\d+\z/ && $ticks > 0;
    open my $fh, '<', "/proc/$pid/stat" or return undef;
    my $line = <$fh> // '';
    close $fh;
    $line =~ /^\d+\s+\(.*\)\s+(.+)$/ or return undef;
    my @f = split /\s+/, $1;
    return undef unless @f > 19 && $f[19] =~ /\A\d+\z/;
    my $age = $host_uptime - $f[19] / $ticks;
    return $age >= 0 ? $age : undef;
}

sub _dxweb_process_age {
    my ( $host_uptime, $ticks ) = @_;
    opendir my $dh, '/proc' or return undef;
    my @pids = grep { /\A\d+\z/ } readdir $dh;
    closedir $dh;
    my $best;
    for my $pid (@pids) {
        open my $fh, '<:raw', "/proc/$pid/cmdline" or next;
        local $/;
        my $cmd = <$fh> // '';
        close $fh;
        my @args = split /\0/, $cmd;
        next unless grep { m{(?:^|/)dxweb/app\.pl\z} } @args;
        my $age = _proc_age_seconds( $pid, $host_uptime, $ticks );
        $best = $age if defined $age && ( !defined($best) || $age > $best );
    }
    return $best;
}

# Disk usage comes from df, which can take long (a stalled network file
# system): it runs in a subprocess and the snapshot uses the last result.
my ( %disk_usage, $disk_usage_at, $disk_usage_busy );

sub _parse_df {
    my (@l) = @_;
    return unless @l > 1;
    my @f = split /\s+/, $l[-1];
    return unless @f >= 6;
    ( my $pct = $f[4] ) =~ s/%//;
    return (
        fs_total_bytes     => 1024 * ( 0 + $f[1] ),
        fs_used_bytes      => 1024 * ( 0 + $f[2] ),
        fs_available_bytes => 1024 * ( 0 + $f[3] ),
        fs_used_percent    => 0 + $pct,
    );
}

sub _refresh_disk_usage {
    return if $disk_usage_busy;
    return if defined $disk_usage_at && time - $disk_usage_at < 30;
    $disk_usage_busy = 1;
    Mojo::IOLoop::Subprocess->new->run(
        sub {
            open( my $df, '-|', 'df', '-Pk', $DXSPIDER_ROOT ) or return;
            my @l = <$df>;
            close $df;
            return @l;
        },
        sub {
            my ( $subprocess, $err, @l ) = @_;
            $disk_usage_busy = 0;
            $disk_usage_at   = time;
            %disk_usage      = $err ? () : _parse_df(@l);
        }
    );
    return;
}

sub local_system_snapshot {
    my %r = ( collected_at => time, admin_pid => 0 + $$, counters_generation => 0 + $COUNTERS_GENERATION );
    if ( open my $fh, '<', '/proc/uptime' ) {
        my $line = <$fh> // '';
        $r{host_uptime_seconds} = 0 + $1 if $line =~ /^([0-9.]+)/;
        close $fh;
    }
    if ( defined $r{host_uptime_seconds} ) {
        my $ticks = POSIX::sysconf(&POSIX::_SC_CLK_TCK);
        if ( defined $ticks && $ticks > 0 ) {
            $r{admin_uptime_seconds} =
              _proc_age_seconds( $$, $r{host_uptime_seconds}, $ticks );
            $r{dxweb_uptime_seconds} =
              _dxweb_process_age( $r{host_uptime_seconds}, $ticks );
        }
    }
    if ( open my $fh, '<', '/proc/loadavg' ) {
        my $line = <$fh> // '';
        @r{qw(load1 load5 load15)} = map { 0 + $_ } ( $1, $2, $3 )
          if $line =~ /^([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)/;
        close $fh;
    }
    my %m;
    if ( open my $fh, '<', '/proc/meminfo' ) {
        while (<$fh>) {
            $m{$1} = 1024 * ( 0 + $2 )
              if /^(MemTotal|MemAvailable|SwapTotal|SwapFree):\s+(\d+)/;
        }
        close $fh;
    }
    $r{mem_total_bytes}     = $m{MemTotal}     || 0;
    $r{mem_available_bytes} = $m{MemAvailable} || 0;
    $r{mem_used_bytes}      = ( $m{MemTotal} || 0 ) - ( $m{MemAvailable} || 0 );
    $r{swap_total_bytes}    = $m{SwapTotal} || 0;
    $r{swap_used_bytes}     = ( $m{SwapTotal} || 0 ) - ( $m{SwapFree} || 0 );
    _refresh_disk_usage();
    %r = ( %r, %disk_usage );

    if ( open my $fh, '<', '/proc/self/status' ) {
        while (<$fh>) {
            if (/^VmRSS:\s+(\d+)/) {
                $r{admin_rss_bytes} = 1024 * ( 0 + $1 );
                last;
            }
        }
        close $fh;
    }
    if ( opendir( my $dh, '/proc/self/fd' ) ) {
        my @fd = grep { /^\d+$/ } readdir($dh);
        closedir($dh);
        $r{admin_fds} = scalar @fd;
    }

    # Real dxweb-admin queue/backpressure gauges.  These are local to the web
    # transport and therefore sampled here, outside DXSpider's hot path.
    my $hs = $history_store->status();
    $r{history_queue_items}   = 0 + ( $hs->{queued}  // 0 );
    $r{history_dropped_total} = 0 + ( $hs->{dropped} // 0 );
    $r{fanout_queue_items}    = scalar @fanout;
    $r{fanout_queue_bytes}    = 0 + $fanout_bytes;
    $r{pending_requests}      = scalar keys %pending;
    my ( $browser_queue_bytes, $browser_queue_max, $browser_queued_clients ) =
      ( 0, 0, 0 );

    for my $cl ( values %clients ) {
        my $stream = eval { ws_stream( $cl->{tx} ) };
        next unless $stream && $stream->can('bytes_waiting');
        my $w = 0 + ( eval { $stream->bytes_waiting } || 0 );
        $browser_queue_bytes += $w;
        $browser_queue_max = $w   if $w > $browser_queue_max;
        $browser_queued_clients++ if $w > 0;
    }
    $r{browser_queue_bytes}       = $browser_queue_bytes;
    $r{browser_queue_max_bytes}   = $browser_queue_max;
    $r{browser_queued_clients}    = $browser_queued_clients;
    $r{ws_dropped_total}          = 0 + ( $counters{ws_dropped}          // 0 );
    $r{ws_slow_disconnects_total} = 0 + ( $counters{ws_slow_disconnects} // 0 );
    return \%r;
}

# DXSpider update reference check: official mojo first, EA3CV mirror only as fallback.
# Runs outside the event loop and keeps its Git cache isolated from /spider/.git.
my $UPDATE_PRIMARY  = 'git://scm.dxcluster.org/spider';
my $UPDATE_FALLBACK = 'https://github.com/EA3CV/dxspider.git';
my $UPDATE_BRANCH   = 'mojo';
my $UPDATE_CACHE_REPO =
  ( $DXSPIDER_ROOT . '/local_data/dxweb-update-check.git' );
my $UPDATE_CACHE_TTL     = 300;
my $UPDATE_FETCH_TIMEOUT = $ENV{DXWEB_UPDATE_FETCH_TIMEOUT} // 15;
my (
    $update_check_cache,   $update_check_at,
    $update_check_running, @update_check_waiters
);

sub _update_parse_desc($desc) {
    $desc //= '';
    chomp $desc;
    return unless $desc =~ /^([\d.]+)(?:\.(\d+))?-(\d+)-g([0-9a-f]+)/;
    return {
        version    => $1,
        subversion => 0 + ( $2 || 0 ),
        build      => 0 + $3,
        git        => $4
    };
}

sub _update_cmp( $local, $remote ) {
    my $comparable =
         defined($local)
      && defined($remote)
      && "$local" ne ''
      && "$remote" ne '' ? 1 : 0;
    return {
        comparable => $comparable                              ? \1 : \0,
        match      => ( $comparable && "$local" eq "$remote" ) ? \1 : \0,
        local      => $local,
        remote     => $remote
    };
}

# Decode a wait status without treating signal termination as exit(0).
sub _update_exit_code($status) {
    return 255 if $status < 0;
    return 128 + ($status & 127) if $status & 127;
    return $status >> 8;
}

sub _system_timeout( $seconds, @cmd ) {
    my $pid = fork();
    return 255 unless defined $pid;
    if ( !$pid ) { exec @cmd or POSIX::_exit(127) }
    my $now = sub { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) };
    my $deadline = $seconds > 0 ? $now->() + $seconds : undef;
    my $timed_out = 0;
    while (1) {
        my $waited = waitpid($pid, defined($deadline) ? POSIX::WNOHANG() : 0);
        my $status = $?;
        if ($waited == $pid) {
            return $timed_out ? 124 : _update_exit_code($status);
        }
        if ($waited < 0) {
            next if $!{EINTR};
            return $timed_out ? 124 : 255;
        }
        if (defined($deadline) && $now->() >= $deadline) {
            if (!$timed_out) {
                $timed_out = 1;
                kill 'TERM', $pid;
                $deadline = $now->() + 0.25;
            } else {
                kill 'KILL', $pid;
                $deadline = undef;
            }
        }
        Time::HiRes::sleep(0.05) if defined $deadline;
    }
}

sub _run_update_check($done) {
    my $sp = Mojo::IOLoop::Subprocess->new;
    $sp->run(
        sub {
            my $capture = sub {
                my (@cmd) = @_;
                open my $fh, '-|', @cmd or return ( undef, 255 );
                local $/;
                my $out = <$fh> // '';
                close $fh;
                my $rc = _update_exit_code($?);
                $out =~ s/\s+\z//;
                return ( $out, $rc );
            };
            my ( $local_commit, $lrc ) = $capture->(
                'git',      '-C', $DXSPIDER_ROOT, 'rev-parse',
                '--verify', 'HEAD^{commit}'
            );
            my ( $local_branch, $brc ) = $capture->(
                'git',     '-C',      $DXSPIDER_ROOT, 'symbolic-ref',
                '--quiet', '--short', 'HEAD'
            );
            my ( $local_desc, $drc ) =
              $capture->( 'git', '-C', $DXSPIDER_ROOT, 'describe', '--long' );
            die "local_git_state_failed\n" if $lrc || $brc || $drc;
            my $ld = _update_parse_desc($local_desc)
              or die "local_git_describe_invalid\n";
            unless ( -d $UPDATE_CACHE_REPO ) {
                system( 'git', 'init', '--bare', '--quiet', $UPDATE_CACHE_REPO )
                  == 0
                  or die "cache_init_failed\n";
            }
            my ( $source, $remote_commit, $remote_desc, $last_error, $rd );
            for my $url ( $UPDATE_PRIMARY, $UPDATE_FALLBACK ) {
                my $rc = _system_timeout(
                    $UPDATE_FETCH_TIMEOUT,
                    'git',
                    '--git-dir=' . $UPDATE_CACHE_REPO,
                    'fetch',
                    '--quiet',
                    '--force',
                    '--tags',
                    $url,
                    '+refs/heads/'
                      . $UPDATE_BRANCH
                      . ':refs/heads/'
                      . $UPDATE_BRANCH
                );
                if ( $rc != 0 ) { $last_error = "fetch_failed:$url"; next }
                ( $remote_commit, my $rrc ) = $capture->(
                    'git',       '--git-dir=' . $UPDATE_CACHE_REPO,
                    'rev-parse', '--verify',
                    'refs/heads/' . $UPDATE_BRANCH . '^{commit}'
                );
                ( $remote_desc, my $rdrc ) = $capture->(
                    'git', '--git-dir=' . $UPDATE_CACHE_REPO,
                    'describe', '--long', 'refs/heads/' . $UPDATE_BRANCH
                );
                if ( !$rrc && !$rdrc && $remote_commit =~ /^[0-9a-f]{40,64}$/ )
                {
                    $rd = _update_parse_desc($remote_desc);
                    if ($rd) {
                        $source = $url;
                        last;
                    }
                    $last_error = "remote_git_describe_invalid:$url";
                    next;
                }
                $last_error = "remote_git_state_failed:$url";
            }
            die( ( $last_error || 'both_repositories_failed' ) . "\n" )
              unless $source;
            my $branch_cmp  = _update_cmp( $local_branch,    $UPDATE_BRANCH );
            my $version_cmp = _update_cmp( $ld->{version},   $rd->{version} );
            my $build_cmp   = _update_cmp( 0 + $ld->{build}, 0 + $rd->{build} );
            my $commit_cmp =
              _update_cmp( lc($local_commit), lc($remote_commit) );
            my $updated =
              (      ${ $branch_cmp->{match} }
                  && ${ $version_cmp->{match} }
                  && ${ $build_cmp->{match} }
                  && ${ $commit_cmp->{match} } ) ? 1 : 0;
            return {
                status         => $updated ? 'UPDATED' : 'NOT_UPDATED',
                source         => $source,
                branch         => $UPDATE_BRANCH,
                local_branch   => $local_branch,
                local_version  => $ld->{version},
                local_build    => 0 + $ld->{build},
                local_commit   => $local_commit,
                remote_version => $rd->{version},
                remote_build   => 0 + $rd->{build},
                remote_commit  => $remote_commit,
                comparisons    => {
                    branch  => $branch_cmp,
                    version => $version_cmp,
                    build   => $build_cmp,
                    commit  => $commit_cmp
                },
                checked_at => scalar( gmtime() ) . 'Z'
            };
        },
        sub( $sp, $err, $result ) {
            my $r =
              $err
              ? {
                status     => 'CHECK_FAILED',
                error      => "$err",
                branch     => $UPDATE_BRANCH,
                checked_at => scalar( gmtime() ) . 'Z'
              }
              : $result;
            $done->($r);
        }
    );
}

sub _update_deliver($cb,$result) {
    my $ok = eval { $cb->($result); 1 };
    unless ($ok) {
        my $failure = $@;
        eval { app->log->error('update status callback failed: ' . $failure) };
    }
}

sub update_status_async($cb) {
    if ( $update_check_cache
        && time - ( $update_check_at || 0 ) < $UPDATE_CACHE_TTL )
    {
        _update_deliver($cb,$update_check_cache);
        return;
    }
    push @update_check_waiters, $cb;
    return if $update_check_running;
    $update_check_running = 1;
    my $completed = 0;
    my $done = sub($r, $cache = 1) {
        return if $completed++;
        if ($cache) {
            $update_check_cache = $r;
            $update_check_at = time;
            # A failure is only held briefly, so that it is retried soon
            $update_check_at -= $UPDATE_CACHE_TTL - 30
              if ( $r->{status} // '' ) eq 'CHECK_FAILED' && $UPDATE_CACHE_TTL > 30;
        }
        $update_check_running = 0;
        my @w = splice @update_check_waiters;
        _update_deliver($_,$r) for @w;
    };
    my $ok = eval { _run_update_check($done); 1 };
    unless ($ok) {
        my $failure = $@;
        $done->({status => 'CHECK_FAILED', error => "update_launch_failed: $failure",
            branch => $UPDATE_BRANCH, checked_at => scalar(gmtime()) . 'Z'}, 0);
    }
}

# A graceful IOLoop stop alone can wait indefinitely for persistent WebSockets.
# Request existing client cleanup, then enforce a finite server shutdown.
# The timer runs on the event loop; SIGALRM is a last-resort safety net if
# the loop stops dispatching callbacks. Both terminate only this Admin process.
my $admin_shutdown_requested = 0;

sub admin_shutdown_request() {
    return if $admin_shutdown_requested++;
    $SIG{ALRM} = sub { POSIX::_exit(0) };
    alarm 10;    # above the history flush limit (4s) plus the exit timer (3s)
    Mojo::IOLoop->next_tick(
        sub {
            for my $id ( keys %clients ) {
                eval { release_client( $id, 'server_shutdown' ) };
                app->log->warn("Shutdown client cleanup: $@") if $@;
            }

            # Write the queued history first. Then allow asynchronous child
            # cleanup to run briefly, but do not wait indefinitely for open
            # WebSockets or background recurring watchers.
            my $finish = sub {
                Mojo::IOLoop->timer( 3 => sub { exit 0 } );
                Mojo::IOLoop->stop_gracefully;
            };
            my $draining = eval {
                $history_store->drain( 4, sub {
                    my ( $queued, $busy ) = @_;
                    app->log->warn("Shutdown history flush incomplete: queued=$queued busy=$busy")
                        if $queued || $busy;
                    $finish->();
                } );
                1;
            };
            unless ($draining) {
                app->log->warn("Shutdown history flush: $@");
                $finish->();
            }
        }
    );
}

hook before_server_start => sub( $server, $app ) {
    $SIG{TERM} = sub { admin_shutdown_request() };
    $SIG{INT}  = sub { admin_shutdown_request() };
    v040_warm_caches() if $metrics_enabled;
    Mojo::IOLoop->next_tick( sub { connect_dxs(); $burst_snapshot->start if $metrics_enabled } );
};
get '/' => sub($c) {
    # as DXWeb: the page which names the versioned files is always revalidated
    $c->res->headers->cache_control('no-cache, must-revalidate');
    $c->res->headers->header( 'Pragma' => 'no-cache' );
    $c->reply->static('index.html');
};

# Versions are sampled independently: the process version is fixed at startup,
# whereas the installed version is read from disk on each request.
sub read_installed_release($path) {
    return undef unless open my $fh, '<', $path;
    my $v = <$fh> // '';
    close $fh;
    $v =~ s/\s+\z//;
    return $v =~ /\A\d+(?:\.\d+)+\z/ ? $v : undef;
}
$ENV{DXWEB_CLIENT_SCHEME} //= 'http';
$ENV{DXWEB_CLIENT_HOST}   //= '127.0.0.1';
$ENV{DXWEB_SCHEME}        //= 'http';
my $DXWEB_CLIENT_PORT   = $ENV{DXWEB_CLIENT_PORT} // 7380;
my $software_version_ua = Mojo::UserAgent->new;
$software_version_ua->max_redirects(0);
$software_version_ua->request_timeout(2);
# Versions and update status are given only over the authenticated WebSocket
# (CORR-390); they have no anonymous HTTP route.
sub software_versions_async($cb) {
    my $root     = "$FindBin::Bin/..";
    my $versions = {
        admin => {
            running   => $ADMIN_VERSION,
            installed => read_installed_release("$FindBin::Bin/VERSION"),
        },
        dxweb => {
            running   => undef,
            installed => read_installed_release("$root/dxweb/VERSION"),
        },
    };

    # Query the live DXWeb process without blocking the Admin event loop.
    $software_version_ua->get(
"$ENV{DXWEB_CLIENT_SCHEME}://$ENV{DXWEB_CLIENT_HOST}:$DXWEB_CLIENT_PORT/software-version.json"
          => sub( $ua, $tx ) {
            # result() dies on transport errors (including connection refused).
            # DXWeb is optional: always complete the deferred Admin response.
            my $res = eval { $tx->result };
            if ( $res && $res->is_success ) {
                my $v = eval { $res->json };
                $versions->{dxweb}{running} = $v->{running}
                  if ref($v) eq 'HASH'
                  && defined( $v->{running} )
                  && !ref( $v->{running} )
                  && $v->{running} =~ /\A\d+(?:\.\d+)+\z/;
            }
            $cb->($versions);
          }
    );
}
# Kept without a session: the installer and service checks use it.
get '/admin-version.json' => sub($c) {
    $c->render(
        json => { name => 'DXSpider Web Admin', version => $ADMIN_VERSION } );
};
get '/healthz' => sub($c) {
    $c->render(
        status => $state{state} eq 'ready' ? 200 : 503,
        json   => { state => $state{state} }
    );
};
any [qw(POST PUT PATCH DELETE)] => '/*whatever' => sub($c) {
    $c->render( status => 405, json => { error => 'websocket_api_only' } );
};

# v0.41 short-lived async cache/coalescing for expensive read-only history views.
# This lives entirely in dxweb-admin; DXSpider protocol paths are not involved.
my %v040_cache;
my %v040_cache_at;
my %v040_running;
my %v040_waiters;

# Keep old workers counted against the concurrency limit, but never publish
# a maintenance snapshot started before an administrative change completed.
sub v040_invalidate_maintenance() {
    for my $key (keys %v040_cache) {
        next unless $key =~ /\Amaintenance:/;
        delete $v040_cache{$key};
        delete $v040_cache_at{$key};
    }
    for my $key (keys %v040_running) {
        $v040_running{$key}=2 if $key =~ /\Amaintenance:/;
    }
}

sub v040_cached_async( $key, $ttl, $producer, $cb ) {
    return $cb->('history_key_invalid',undef) if length($key)>512;
    my $now=time;
    my $age=$now-($v040_cache_at{$key}||0);
    my $cached=exists $v040_cache{$key};
    if ($cached && $age<$ttl) { return $cb->(undef,$v040_cache{$key}); }
    # Recent metrics may be served while a bounded refresh runs.
    my $stale=$cached && $key =~ /\Ametrics:/ && $age<120;
    $cb->(undef,$v040_cache{$key}) if $stale;
    if ($v040_running{$key}) {
        return if $stale;
        my $wait=$v040_waiters{$key} ||= [];
        return $cb->('history_busy',undef) if @$wait>=32;
        push @$wait,$cb;
        return;
    }
    if (keys(%v040_running)>=4) {
        return if $stale;
        return $cb->('history_busy',undef);
    }
    push @{$v040_waiters{$key}},$cb unless $stale;
    $v040_running{$key}=1;
    my $completed=0;
    my $done=sub($err,$result) {
        return if $completed++;
        my $running=delete $v040_running{$key};
        return unless $running;
        if ($running == 2) {
            $err='history_refresh_required';
            $result=undef;
        }
        if (!$err && defined $result) {
            if (!exists $v040_cache{$key} && keys(%v040_cache)>=32) {
                my ($oldest)=sort { ($v040_cache_at{$a}||0)<=>($v040_cache_at{$b}||0) } keys %v040_cache;
                delete $v040_cache{$oldest}; delete $v040_cache_at{$oldest};
            }
            $v040_cache{$key}=$result; $v040_cache_at{$key}=time;
        }
        my @w=@{delete($v040_waiters{$key})||[]};
        for my $waiter (@w) {
            my $ok=eval { $waiter->($err,$result); 1 };
            unless ($ok) {
                my $failure=$@;
                eval { app->log->error('history response callback failed: ' . $failure) };
            }
        }
    };
    my $ok=eval { $producer->($done); 1 };
    $done->('history_launch_failed',undef) unless $ok;
}

sub v040_metrics_async( $window, $peer, $cb ) {
    $window ||= '24h';
    $peer //= '';
    my $key = "metrics:$window:$peer";
    v040_cached_async(
        $key, 60,
        sub($done) {
            $history_store->metrics_series_async(
                window  => $window,
                peer    => $peer,
                compact => 1,
                cb      => $done
            );
        },
        $cb
    );
}

sub v040_timeline_async( $window, $cb ) {
    $window ||= '15m';
    my $key = "timeline:$window";
    v040_cached_async(
        $key, 30,
        sub($done) {
            $history_store->timeline_async(
                window => $window,
                limit  => 300,
                cb     => $done
            );
        },
        $cb
    );
}

sub v040_maintenance_async( $path, $cb ) {
    my $p   = ref($path) eq 'ARRAY' ? $path : [];
    my $key = 'maintenance:' . join( '/', @$p );
    v040_cached_async(
        $key, 20,
        sub($done) {
            $history_store->maintenance_async(
                history_path => $p,
                include_db_stats => $metrics_enabled ? 1 : 0,
                cb           => $done
            );
        },
        $cb
    );
}

sub v040_warm_caches() {
    return unless $metrics_enabled;
    # Warm one historical window at a time. Starting all six within a few
    # seconds can cause competing cold SQLite reads on a multi-GB database.
    # This only affects startup prewarming; live requests still coalesce via
    # v040_cached_async and retain the original metrics calculation.
    my @windows = qw(1h 6h 24h 7d 30d 1y);
    my $next;
    $next = sub {
        my $window = $metrics_enabled ? shift @windows : undef;
        unless (defined $window) {
            undef $next; # release the self-reference at the end of warmup
            return;
        }
        v040_metrics_async( $window, '', sub {
            # Yield to the event loop between successive warmups, including
            # when an individual window fails.
            Mojo::IOLoop->next_tick($next);
        } );
    };
    Mojo::IOLoop->timer( 0.5 => $next );
    Mojo::IOLoop->timer( 5.5 => sub {
        v040_timeline_async( '15m', sub { } ) if $metrics_enabled;
    } );
    # Maintenance and SQLite quick_check remain explicit-request only.
}

# Browser WebSocket handshake: reject cross-origin requests before allocating
# a client slot. Nginx forwards the original Host header to Mojolicious.
# Compare scheme, hostname and port, not suffixes or substring matches.
sub websocket_peer($c) {
    my $tx=$c->tx;
    my $http=$tx->is_websocket ? $tx->handshake : $tx;
    return $http->original_remote_address;
}
sub websocket_origin_allowed($c) {
    my $h=$c->req->headers;
    my $s=ws_stream($c->tx) or return 0;
    my $handle=$s->handle or return 0;
    my $secure=$handle->isa('IO::Socket::SSL') ? 1 : 0;
    return DXWeb::Admission::origin_allowed($h->origin,$h->host,$secure,
        websocket_peer($c),$h->header('X-Forwarded-Proto'),$TRUST_LOCAL_PROXY,$TRUSTED_PROXIES);
}

# Only the immediate trusted proxy may supply the browser address. Never
# trust X-Forwarded-For from an arbitrary WebSocket client or its first hop.
sub websocket_client_ip($c) {
    return DXWeb::Admission::client_ip(websocket_peer($c),
        $c->req->headers->header('X-Real-IP'),$TRUST_LOCAL_PROXY,$TRUSTED_PROXIES);
}

# Live Debug: per-browser bounded incremental file reader, no subprocesses.
my %live_debug;

sub live_debug_stop($id) {
    my $watch = delete $live_debug{$id} or return;
    Mojo::IOLoop->remove( $watch->{timer} ) if $watch->{timer};
    close $watch->{fh}                      if $watch->{fh};
}

sub live_debug_path( $source, $date ) {
    return unless $source =~ /\A(?:debug|spots|log|wwv|wcy)\z/;
    return unless $date   =~ /\A(20\d\d)-(0[1-9]|1[0-2])-([0-2]\d|3[01])\z/;
    my ( $y, $m, $d ) = ( $1, $2, $3 );
    require Time::Local;
    my $epoch = eval { Time::Local::timegm( 0, 0, 12, $d, $m - 1, $y ) };
    return unless defined $epoch;
    my @t = gmtime($epoch);
    return
      unless $t[5] + 1900 == $y && $t[4] + 1 == int($m) && $t[3] == int($d);
    my $file =
      ( $source eq 'debug' || $source eq 'spots' )
      ? sprintf( '%03d.dat', $t[7] + 1 )
      : "$m.dat";
    return "$DXSPIDER_ROOT/local_data/$source/$y/$file";
}

sub live_debug_tick($id) {
    my $w  = $live_debug{$id} or return;
    my $cl = $clients{$id};
    unless ( $cl && $cl->{authenticated} && ( $cl->{priv} // 0 ) >= 9 ) {
        live_debug_stop($id);
        return;
    }
    return if $w->{paused};
    my $path = $w->{path};
    my @st   = lstat($path);
    if (!@st || !-f _ || -l _ || $st[3]!=1) { return }
    if ( !$w->{fh} || $w->{device} != $st[0]
        || $w->{inode} != $st[1] || $st[7] < $w->{offset} ) {
        my $first = !$w->{fh};
        sysopen(my $fh,$path,Fcntl::O_RDONLY()|Fcntl::O_NONBLOCK()|Fcntl::O_NOFOLLOW()) or return;
        my @opened=stat($fh);
        unless (@opened && -f $fh && $opened[3]==1 && $opened[0]==$st[0] && $opened[1]==$st[1]) { close $fh; return; }
        binmode($fh,':raw');
        # The initial tail offset belongs only to the file observed at start.
        # A replacement or truncation before open must not inherit it.
        $w->{offset} = 0 unless $first
            && defined($w->{initial_device}) && $w->{initial_device} == $opened[0]
            && $w->{initial_inode} == $opened[1] && $opened[7] >= $w->{initial_size};
        close $w->{fh} if $w->{fh};
        $w->{fh}     = $fh;
        $w->{device} = $opened[0];
        $w->{inode}  = $opened[1];
        ws_send_guarded(
            $id,
            encode_json(
                {
                    type    => 'live_debug_data',
                    rotated => \1,
                    text    => "\n--- File opened: $path ---\n"
                }
            )
        );
    }
    # Sending the open notice may synchronously release the client/watch.
    return unless $live_debug{$id} && $live_debug{$id} == $w && $w->{fh};
    my $fh = $w->{fh};
    seek( $fh, $w->{offset}, 0 ) or return;
    my $buf = '';
    my $n   = read( $fh, $buf, 8192 );
    if ( defined($n) && $n > 0 ) {
        $w->{offset} += $n;
        $buf =~ s/[^\x09\x0a\x0d\x20-\x7e\x80-\xff]/?/g;
        ws_send_guarded( $id,
            encode_json( { type => 'live_debug_data', text => $buf } ) );
    }
}

sub live_debug_start( $id, $m ) {
    live_debug_stop($id);
    my $source = $m->{source} // 'debug';
    my $date   = $m->{date}   // '';
    my $path   = live_debug_path( $source, $date );
    unless ($path) {
        ws_send_guarded(
            $id,
            encode_json(
                {
                    type   => 'live_debug_result',
                    status => 'error',
                    error  => 'Invalid source or date'
                }
            )
        );
        return;
    }
    my $w = $live_debug{$id} = { path => $path, offset => 0, inode => -1, paused => 0 };

   # Historical files start near the end, not at the beginning of multi-GB logs.
    my @st = lstat($path);
    if (@st && -f _ && !-l _ && $st[3] == 1) {
        $w->{initial_device} = $st[0];
        $w->{initial_inode} = $st[1];
        $w->{initial_size} = $st[7];
        $w->{offset} = $st[7] > 32768 ? $st[7] - 32768 : 0;
    }
    $w->{timer} = Mojo::IOLoop->recurring( 0.5 => sub {
        return unless $live_debug{$id} && $live_debug{$id} == $w;
        live_debug_tick($id);
    } );
    ws_send_guarded(
        $id,
        encode_json(
            {
                type   => 'live_debug_result',
                status => 'ok',
                path   => "$source / $date"
            }
        )
    );
    live_debug_tick($id) if $live_debug{$id} && $live_debug{$id} == $w;
}

# Independent log consoles. Child processes never execute in the DXSpider event loop.
# One process per WATCH/GREP window; bounded output, concurrency and lifetime.
my %log_windows;

sub log_window_event( $id, $wid, $status, $detail = '' ) {
    ws_send_guarded(
        $id,
        encode_json(
            {
                type      => 'log_window_status',
                window_id => $wid,
                status    => $status,
                detail    => $detail
            }
        )
    );
}

sub log_window_stop( $id, $wid, $silent = 0 ) {
    my $w = delete $log_windows{$id}{$wid} or return;
    Mojo::IOLoop->remove( $w->{timer} )                  if $w->{timer};
    Mojo::IOLoop->singleton->reactor->remove( $w->{fh} ) if $w->{fh};
    close $w->{fh}                                       if $w->{fh};
    if ( $w->{pid} ) {
        my $child = $w->{pid};
        my $reaped;
        do { $reaped = waitpid($child, POSIX::WNOHANG()); }
            while $reaped < 0 && $!{EINTR};
        if ($reaped == 0) {
            kill 'TERM', $child;
            my $reaper;
            my $tries = 0;
            $reaper = Mojo::IOLoop->recurring(
                0.25 => sub {
                    my $r = waitpid($child, POSIX::WNOHANG());
                    return if $r < 0 && $!{EINTR};
                    if ($r != 0) {
                        Mojo::IOLoop->remove($reaper);
                        return;
                    }
                    kill 'KILL', $child if ++$tries == 8;
                }
            );
        }
    }
    log_window_event( $id, $wid, 'stopped' ) unless $silent;
}

# EOF only means the output pipe closed. Wait for the actual child status
# without blocking the reactor or killing a child that is finishing normally.
sub log_window_reap($id, $wid, $w) {
    return 1 unless $log_windows{$id}{$wid} && $log_windows{$id}{$wid} == $w;
    my $r = waitpid($w->{pid}, POSIX::WNOHANG());
    return 0 if $r == 0 || ($r < 0 && $!{EINTR});
    my $status = $?;
    delete $w->{pid}; # already reaped or no longer a waitable child
    log_window_stop($id, $wid, 1);
    if ($r < 0) {
        log_window_event($id, $wid, 'error', 'Child exit status unavailable');
    } elsif ($status & 127) {
        log_window_event($id, $wid, 'error', 'Child terminated by signal ' . ($status & 127));
    } elsif ($status >> 8) {
        log_window_event($id, $wid, 'error', 'Child exit ' . ($status >> 8));
    } else {
        log_window_event($id, $wid, 'finished');
    }
    return 1;
}

sub log_window_stop_all($id) {
    log_window_stop( $id, $_, 1 ) for keys %{ $log_windows{$id} || {} };
    delete $log_windows{$id};
}

sub log_window_start( $id, $m ) {
    my $wid = $m->{window_id} // '';
    return unless $wid =~ /\A[a-zA-Z0-9_-]{1,40}\z/;
    my $mode = lc( $m->{mode} // '' );
    return log_window_event( $id, $wid, 'error', 'Invalid mode' )
      unless $mode eq 'watch' || $mode eq 'grep';
    # The window being replaced does not count against the limits. It is only
    # stopped once the new request has been found valid.
    my @others = map { $log_windows{$id}{$_} }
      grep { $_ ne $wid } keys %{ $log_windows{$id} || {} };
    return log_window_event( $id, $wid, 'error', 'Too many log windows' )
      if @others >= 6;
    my $same = scalar grep { ( $_->{mode} // '' ) eq $mode } @others;
    return log_window_event( $id, $wid, 'error',
        'Too many concurrent searches' )
      if $same >= ( $mode eq 'grep' ? 2 : 4 );
    my $filter = $m->{filter} // '';
    return log_window_event( $id, $wid, 'error', 'Filter too long' )
      if length($filter) > 512;
    require Text::ParseWords;

    # Keep regex backslashes intact: shellwords() would turn \d into d.
    my @terms = eval { Text::ParseWords::parse_line( q{\s+}, 1, $filter ) };
    # parse_line returns an empty list on malformed quoting, without dying.
    return log_window_event( $id, $wid, 'error', 'Invalid quoting' )
      if $@ || ( !@terms && $filter =~ /\S/ );
    @terms = grep { defined $_ && length $_ } @terms;
    @terms = map { my $v = $_; $v =~ s/\A(["'])(.*)\1\z/$2/s; $v } @terms;
    return log_window_event( $id, $wid, 'error', 'Too many expressions' )
      if @terms > 12;
    for my $term (@terms) {
        return log_window_event( $id, $wid, 'error', 'Invalid expression' )
          if !length($term) || length($term) > 128
          || $term =~ /\A-/
          || $term =~ /\.pm\z/i
          || $term =~ /\(\?\??\{/
          || $term eq '!';
        my $regex = $term =~ /^!/ ? substr( $term, 1 ) : $term;
        eval { qr/$regex/i };
        return log_window_event( $id, $wid, 'error',
            'Invalid regular expression' )
          if $@;
    }
    my $context = $m->{context} // 0;
    return log_window_event( $id, $wid, 'error', 'Invalid context' )
      unless "$context" =~ /\A\d{1,2}\z/ && $context <= 20;
    my @args = (
        $^X,
        "$DXSPIDER_ROOT/perl/" . ( $mode eq 'watch' ? 'watchdbg' : 'grepdbg' )
    );
    if ( $mode eq 'grep' ) {
        my $date = $m->{date} // '';
        return log_window_event( $id, $wid, 'error', 'Invalid date' )
          unless live_debug_path( 'debug', $date );
        require Time::Local;
        my ( $y, $mo, $d ) = split /-/, $date;
        my $target = Time::Local::timegm( 0, 0, 12, $d, $mo - 1, $y );
        my @now    = gmtime(time);
        my $today =
          Time::Local::timegm( 0, 0, 12, $now[3], $now[4], $now[5] + 1900 );
        my $days = int( ( $today - $target ) / 86400 );
        return log_window_event( $id, $wid, 'error',
            'Date must be within the last 365 days' )
          if $days < 0 || $days > 365;
        push @args, $days;
    }
    push @args, "-$context" if $context;
    # Keep numeric terms and regex escapes out of the legacy option parser.
    push @args, '--', @terms;
    log_window_stop( $id, $wid, 1 );
    pipe( my $reader, my $writer )
      or return log_window_event( $id, $wid, 'error', 'Cannot create pipe' );
    my $pid = fork();
    unless ( defined $pid ) {
        close $reader;
        close $writer;
        return log_window_event( $id, $wid, 'error', 'Cannot fork' );
    }
    if ( !$pid ) {
        close $reader;
        open STDOUT, '>&', $writer or POSIX::_exit(126);
        open STDERR, '>&', $writer or POSIX::_exit(126);
        close $writer;
        select STDOUT;
        $| = 1;    # grepdbg uses buffered print() by default.
        chdir $DXSPIDER_ROOT or POSIX::_exit(126);
        $ENV{DXSPIDER_ROOT} = $DXSPIDER_ROOT;
        eval { POSIX::nice(10) };
        exec { $args[0] } @args or POSIX::_exit(127);
    }
    close $writer;
    my $flags = fcntl( $reader, F_GETFL, 0 );
    fcntl( $reader, F_SETFL, $flags | O_NONBLOCK );
    my $w = {
        pid            => $pid,
        fh             => $reader,
        mode           => $mode,
        bytes          => 0,
        started        => time,
        window_started => time,
        window_bytes   => 0
    };
    $log_windows{$id}{$wid} = $w;
    my $reactor = Mojo::IOLoop->singleton->reactor;
    $reactor->io(
        $reader => sub {
            return
              unless $log_windows{$id}{$wid} && $log_windows{$id}{$wid} == $w;
            my $buf = '';
            my $n   = sysread( $reader, $buf, 4096 );
            if ( defined $n && $n > 0 ) {
                $w->{bytes} += $n;
                if ( time - $w->{window_started} >= 60 ) {
                    $w->{window_started} = time;
                    $w->{window_bytes}   = 0;
                }
                $w->{window_bytes} += $n;
                if ( $mode eq 'watch' && $w->{window_bytes} > 4194304 ) {
                    log_window_event( $id, $wid, 'truncated',
'WATCH exceeded 4 MiB/min; stopped to protect the admin server'
                    );
                    log_window_stop( $id, $wid, 1 );
                    return;
                }
                if ( $w->{bytes} > 1048576 && $mode eq 'grep' ) {
                    log_window_event( $id, $wid, 'truncated',
                        'Search exceeded 1 MiB' );
                    log_window_stop( $id, $wid, 1 );
                    return;
                }
                $buf =~ s/[^\x09\x0a\x0d\x20-\x7e\x80-\xff]/?/g;
                ws_send_guarded(
                    $id,
                    encode_json(
                        {
                            type      => 'log_window_data',
                            window_id => $wid,
                            text      => $buf
                        }
                    )
                );
            }
            elsif ( defined($n) && $n == 0 ) {
                $reactor->remove($reader);
                close $reader;
                delete $w->{fh};
                $w->{eof_at} = time;
                log_window_reap($id, $wid, $w);
            }
            elsif ( $! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR ) {
                log_window_stop( $id, $wid, 1 );
                log_window_event( $id, $wid, 'error', 'Read failed' );
            }
        }
    )->watch( $reader, 1, 0 );
    $w->{timer} = Mojo::IOLoop->recurring(
        1 => sub {
            return
              unless $log_windows{$id}{$wid} && $log_windows{$id}{$wid} == $w;
            if (defined $w->{eof_at}) {
                return if log_window_reap($id, $wid, $w);
                if (time - $w->{eof_at} >= 2) {
                    log_window_stop($id, $wid, 1);
                    log_window_event($id, $wid, 'timeout', 'Child did not exit after EOF');
                    return;
                }
            }
            if ( $mode eq 'grep' && time - $w->{started} > 30 ) {
                log_window_stop( $id, $wid, 1 );
                log_window_event( $id, $wid, 'timeout', 'Search timed out' );
            }
        }
    );
    log_window_event( $id, $wid, 'running' );
}

# Terminal Linux: one local OpenSSH session per authenticated SYSOP WebSocket.
# Never log terminal input or output (passwords and passphrases can traverse PTY).
my %terminal_sessions;

sub terminal_event( $id, $status, $message = '' ) {
    ws_send_guarded(
        $id,
        encode_json(
            {
                type    => 'terminal_status',
                status  => $status,
                message => $message
            }
        )
    );
}

# Tell the client why input was refused without changing the terminal state.
sub terminal_notice( $id, $message ) {
    ws_send_guarded( $id,
        encode_json( { type => 'terminal_notice', message => $message } ) );
}

sub terminal_default_user() {
    my $root = File::Spec->canonpath($DXSPIDER_ROOT);
    my %uids;
    for my $entry ( glob '/proc/[0-9]*/cmdline' ) {
        my ($pid) = $entry =~ m{/proc/(\d+)/cmdline\z};
        next unless $pid;
        open my $fh, '<', $entry or next;
        local $/;
        my $cmd = <$fh> // '';
        close $fh;
        next unless $cmd =~ m{(?:^|\0)(?:[^\0]*/)?(?:perl|cluster\.pl)(?:\0|$)};
        next unless $cmd =~ /cluster\.pl/;
        my $cwd = readlink("/proc/$pid/cwd") // '';
        next
          unless File::Spec->canonpath($cwd) eq $root
          || File::Spec->canonpath($cwd) eq "$root/perl";
        open my $sf, '<', "/proc/$pid/status" or next;
        my $st = do { local $/; <$sf> };
        close $sf;
        my ($uid)  = $st =~ /^Uid:\s+(\d+)\s+(\d+)/m;
        my ($euid) = $st =~ /^Uid:\s+\d+\s+(\d+)/m;
        $uids{$euid} = 1 if defined $euid;
    }
    return unless keys(%uids) == 1;
    my ($uid) = keys %uids;
    return scalar( getpwuid($uid) );
}

# Poll until the child is actually reaped, even after SIGKILL. A single
# WNOHANG immediately after kill can leave a zombie. Never signal a reaped PID.
sub terminal_terminate_child {
    my ($pid)=@_;
    return unless defined($pid) && $pid > 1;
    my $r=waitpid($pid,POSIX::WNOHANG());
    return if $r==$pid || ($r<0 && !$!{EINTR});
    kill 'TERM',-$pid; kill 'TERM',$pid;
    my $deadline=Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC())+1.5;
    my ($timer,$killed);
    $timer=Mojo::IOLoop->recurring(0.1 => sub {
        my $r=waitpid($pid,POSIX::WNOHANG());
        if ($r==$pid || ($r<0 && !$!{EINTR})) {
            Mojo::IOLoop->remove($timer);
            return;
        }
        if (!$killed && Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) >= $deadline) {
            $killed=1;
            kill 'KILL',-$pid; kill 'KILL',$pid;
        }
    });
}

sub terminal_stop( $id, $silent = 0 ) {
    my $session = delete $terminal_sessions{$id} or return;
    Mojo::IOLoop->remove( $session->{reaper} ) if $session->{reaper};
    Mojo::IOLoop->remove( $session->{writer} ) if $session->{writer};
    eval { Mojo::IOLoop->singleton->reactor->remove( $session->{pty} ) };
    close $session->{pty};
    terminal_terminate_child($session->{pid});
    terminal_event( $id, 'disconnected' ) unless $silent;
}

sub terminal_start( $id, $m ) {
    terminal_stop( $id, 1 );
    my $user = $m->{user} // '';
    my $default = terminal_default_user();
    $user = $default if $user eq '';
    unless ( defined($user)
        && $user =~ /\A[a-z_][a-z0-9_.-]{0,31}\z/i
        && defined( getpwnam($user) ) )
    {
        terminal_event( $id, 'error',
            'Invalid Unix account or DXSpider identity unavailable' );
        return;
    }
    # the server configuration limits the ports and the accounts
    my $port = $m->{port} // 22;
    unless ( grep { $_ eq $port } @terminal_allowed_ports ) {
        terminal_event( $id, 'error', 'SSH port not allowed' );
        return;
    }
    my @pw = getpwnam($user);
    my ( $uid, $gid, $home ) = @pw[ 2, 3, 7 ];
    unless ( !@terminal_allowed_users
        || grep { $_ eq $user } @terminal_allowed_users )
    {
        terminal_event( $id, 'error', 'Unix account not allowed' );
        return;
    }
    unless ( @pw >= 8
        && defined($uid)
        && $uid =~ /\A\d+\z/
        && defined($gid)
        && $gid =~ /\A\d+\z/
        && defined($home)
        && length($home)
        && -d $home )
    {
        terminal_event( $id, 'error',
            'Unix account has incomplete uid/gid/home information' );
        return;
    }
    my $pty = eval { IO::Pty->new };
    unless ($pty) {
        terminal_event( $id, 'error', 'IO::Pty unavailable' );
        return;
    }
    my $pid = fork();
    unless ( defined $pid ) {
        close $pty;
        terminal_event( $id, 'error', 'Cannot fork SSH' );
        return;
    }
    if ( $pid == 0 ) {
        eval {
            POSIX::setsid();

           # make_slave_controlling_terminal returns a status, not a filehandle.
            $pty->make_slave_controlling_terminal()
              or die "controlling PTY: $!";
            my $slave = $pty->slave() or die "PTY slave: $!";
            open( STDIN,  '<&', $slave ) or die "PTY stdin: $!";
            open( STDOUT, '>&', $slave ) or die "PTY stdout: $!";
            open( STDERR, '>&', $slave ) or die "PTY stderr: $!";
            close $slave;
            close $pty;

            # The SSH target account (-l) is independent of the local SSH
            # client identity. An unprivileged service must not attempt to
            # switch to the target UID/GID or borrow its HOME/known_hosts.
            # Preserve the established root-service behavior when possible.
            if ( $> == 0 ) {
                # Drop inherited supplementary groups before losing root.
                $) = "$gid $gid";
                my @groups = split /\s+/, $);
                die "Cannot normalize SSH client groups"
                  unless @groups && !grep { $_ != $gid } @groups;
                POSIX::setgid($gid) == 0
                  or die "Cannot switch to Unix group $gid: $!";
                POSIX::setuid($uid) == 0
                  or die "Cannot switch to Unix user $user (UID $uid): $!";
            }
            my @client_pw   = getpwuid($>);
            my $client_home = $client_pw[7];
            die "SSH client identity has no valid home directory"
              unless defined($client_home)
              && length($client_home)
              && -d $client_home;
            $ENV{HOME}    = $client_home;
            $ENV{USER}    = $client_pw[0];
            $ENV{LOGNAME} = $client_pw[0];
            chdir($client_home) or die "chdir SSH client home: $!";
            $ENV{TERM} = 'xterm-256color';
            delete @ENV{qw(SSH_ASKPASS SSH_ASKPASS_REQUIRE DISPLAY SSH_AUTH_SOCK SSH_AGENT_PID)};
            exec(
                '/usr/bin/ssh', '-tt', '-F', '/dev/null',
                '-o',           'PubkeyAuthentication=no',
                '-o',           'HostbasedAuthentication=no',
                '-o',           'GSSAPIAuthentication=no',
                '-o',           'IdentityAgent=none',
                '-o',           'ControlMaster=no',
                '-o',           'ControlPath=none',
                # always a password: keyboard-interactive may be something else
                '-o',           'PreferredAuthentications=password',
                '-o',           'PasswordAuthentication=yes',
                '-o',           'KbdInteractiveAuthentication=no',
                '-o',           'BatchMode=no',
                '-o',           'StrictHostKeyChecking=ask',
                '-o',           'ConnectTimeout=10',
                '-o',           'ForwardAgent=no',
                '-o',           'ClearAllForwardings=yes',
                '-o',           'PermitLocalCommand=no',
                '-o',           'RequestTTY=force',
                '-p',           $port,
                '-l',           $user,
                'localhost'
            );
        };

        # Errors on the child side must be visible in the browser terminal.
        if ($@) {
            my $err = $@;
            syswrite( STDERR, "Terminal startup failed: $err" );
        }
        POSIX::_exit(127);
    }
    $pty->close_slave();
    my $flags = fcntl( $pty, F_GETFL, 0 );
    fcntl( $pty, F_SETFL, $flags | O_NONBLOCK ) if defined $flags;
    my $session = { pty => $pty, pid => $pid, queue => '' };
    $terminal_sessions{$id} = $session;
    Mojo::IOLoop->singleton->reactor->io(
        $pty => sub {
            return
              unless $terminal_sessions{$id}
              && $terminal_sessions{$id} == $session;
            my $buf = '';
            my $n   = sysread( $pty, $buf, 8192 );
            if ( defined($n) && $n > 0 ) {
                # "connected" means that the SSH process produced its first output; it does not mean that the user has been authenticated.
                terminal_event( $id, 'connected', 'SSH output received' ) unless $session->{connected}++;
                ws_send_guarded(
                    $id,
                    encode_json(
                        {
                            type => 'terminal_data',
                            data => encode_base64( $buf, '' )
                        }
                    )
                );
            }
            elsif ( defined($n) && $n == 0
                || !defined($n)
                && !$!{EAGAIN}
                && !$!{EWOULDBLOCK}
                && !$!{EINTR} )
            {
                terminal_stop($id);
            }
        }
    );
    Mojo::IOLoop->singleton->reactor->watch( $pty, 1, 0 );
    $session->{writer} = Mojo::IOLoop->recurring(
        0.04 => sub {
            return
              unless $terminal_sessions{$id}
              && $terminal_sessions{$id} == $session;
            return unless length $session->{queue};
            my $n = syswrite( $pty, $session->{queue}, 8192 );
            if ( defined($n) && $n > 0 ) {
                substr( $session->{queue}, 0, $n, '' );
            }
            elsif (!defined($n)
                && !$!{EAGAIN}
                && !$!{EWOULDBLOCK}
                && !$!{EINTR} )
            {
                terminal_stop($id);
            }
        }
    );
    $session->{reaper} = Mojo::IOLoop->recurring(
        1 => sub {
            return
              unless $terminal_sessions{$id}
              && $terminal_sessions{$id} == $session;
            terminal_stop($id) if waitpid( $pid, POSIX::WNOHANG() ) == $pid;
        }
    );

    # This only confirms the SSH process started, not successful authentication.
    terminal_event( $id, 'starting', "SSH localhost:$port as $user" );
}

sub terminal_input( $id, $m ) {
    my $s = $terminal_sessions{$id} or return;
    my $b = $m->{data} // '';
    return unless $b =~ /\A[A-Za-z0-9+\/=]*\z/;
    if ( length($b) > 16384 ) {
        terminal_notice( $id, 'Input too large; nothing was sent' );
        return;
    }
    my $bytes = eval { decode_base64($b) };
    return unless defined $bytes;
    if ( length($bytes) > 8192 ) {
        terminal_notice( $id, 'Input too large; nothing was sent' );
        return;
    }
    if ( length( $s->{queue} ) + length($bytes) > 32768 ) {
        terminal_stop($id);
        terminal_notice( $id, 'Terminal closed: too much input pending' );
        return;
    }
    $s->{queue} .= $bytes;
}

sub terminal_resize( $id, $m ) {
    my $s = $terminal_sessions{$id} or return;
    my ( $cols, $rows ) = ( $m->{cols} // 0, $m->{rows} // 0 );
    return
         unless $cols =~ /\A\d+\z/
      && $rows =~ /\A\d+\z/
      && $cols >= 20
      && $cols <= 300
      && $rows >= 5
      && $rows <= 120;
    my $winsize = pack( 'SSSS', $rows, $cols, 0, 0 );
    eval {
        require 'sys/ioctl.ph';
        no warnings 'experimental';
        ioctl( $s->{pty}, &TIOCSWINSZ, $winsize );
    };
    kill 'WINCH', -$s->{pid};
}

get '/turnstile-config.json' => sub($c) {
    $c->res->headers->cache_control('no-store');
    my $settings = admin_turnstile_settings();
    if ( $settings->{broken} ) {
        $c->render( status => 503, json => { error => 'Turnstile configuration unavailable' } );
        return;
    }
    $c->render(
        json => {
            enabled  => $settings->{enabled} ? \1 : \0,
            site_key => $settings->{enabled} ? $settings->{site_key} : ''
        }
    );
};

websocket '/ws' => sub($c) {
    unless ( websocket_origin_allowed($c) ) {
        $c->render( status => 403, text => 'WebSocket origin forbidden' );
        return;
    }
    my $ip = websocket_client_ip($c);
    unless (length($ip)) {
        $c->render( status => 403, text => 'WebSocket client address unavailable' );
        return;
    }

    if ( scalar( keys %clients ) >= $MAX_CLIENTS ) {
        $c->finish( 1013 => 'server busy' );
        return;
    }
    my $id = $next_client_id++;
    my $tx = $c->tx;
    $tx->max_websocket_size($MAX_BROWSER_MESSAGE_BYTES);
    my $s  = ws_stream($tx);
    unless ( $s
        && $s->can('high_water_mark')
        && $s->can('can_write')
        && $s->can('bytes_waiting') )
    {
        $c->finish( 1011 => 'backpressure unavailable' );
        return;
    }
    $s->high_water_mark($MAX_WS_MESSAGE_BYTES);
    unless ( $admission->connect($ip) ) {
        $c->finish( 1013 => 'per-IP connection limit' );
        return;
    }
    $clients{$id} = { tx => $tx, ip => $ip, authenticated => 0 };
    $clients{$id}{opened_at} = time;
    $c->inactivity_timeout(0);
    my $idle_timer = Mojo::IOLoop->recurring(5 => sub {
        return unless $clients{$id};
        if (operator_idle_expired($clients{$id}, 'dxweb_admin')) {
            warn "DXWEB_OPERATOR_IDLE_EXPIRED app=dxweb_admin client=$id\n";
            $clients{$id}{close_reason} //= 'operator_idle_timeout';
            $c->finish(1008 => 'operator idle timeout');
        }
    });
    my $last_pong = time;

    # Mojolicious 9.49 emits 'frame' for control frames, not 'pong'.
    $tx->on(
        frame => sub {
            my ( $tx, $frame ) = @_;
            return unless $frame->[4] == 10;    # WS_PONG
            $last_pong = time;
        }
    );
    my $heartbeat = Mojo::IOLoop->recurring(
        $WS_PING_INTERVAL_SEC => sub {
            return unless exists $clients{$id};
            if ( !$clients{$id}{authenticated}
                && time - $clients{$id}{opened_at} > $WS_UNVERIFIED_SEC )
            {
                $clients{$id}{close_reason} //= 'authentication_deadline';
                $c->finish( 1008 => 'authentication deadline' );
                return;
            }
            if ( time - $last_pong > $WS_PONG_GRACE_SEC ) {
                warn
"DXWEB_ADMIN_WS_CLOSE client=$id reason=heartbeat_timeout pong_age="
                  . ( time - $last_pong ) . "\n";
                $clients{$id}{close_reason} //= 'heartbeat_timeout';
                $c->finish( 1001 => 'heartbeat timeout' );
                return;
            }
            my $ok = eval { $tx->send( [ 1, 0, 0, 0, 9, 'dxweb-admin' ] ); 1 };
            if ( !$ok ) {
                warn "DXWEB_ADMIN_WS_PING_ERROR client=$id error="
                  . ( $@ || 'unknown' ) . "\n";
                $clients{$id}{close_reason} //= 'ping_failure';
                $c->finish( 1011 => 'ping failure' );
                return;
            }
        }
    );
    ws_send_guarded( $id, encode_json( client_status($id) ) );
    $c->on(
        message => sub( $c, $raw ) {
            return unless $clients{$id} && !$clients{$id}{closing};
            my $octets = eval { Encode::encode('UTF-8', $raw,
                Encode::FB_CROAK() | Encode::LEAVE_SRC()) };
            if ($@ || !defined $octets) {
                $clients{$id}{close_reason} //= 'invalid_message_encoding';
                $c->finish(1007 => 'invalid message encoding');
                return;
            }
            if ( length($octets) > $MAX_BROWSER_MESSAGE_BYTES ) {
                $counters{ws_dropped}++;
                $clients{$id}{close_reason} //= 'message_too_large';
                $c->finish( 1009 => 'message too large' );
                return;
            }
            my $m;
            eval { $m = decode_json $octets };
            if ($@ || ref $m ne 'HASH') {
                $clients{$id}{close_reason} //= 'invalid_json_message';
                $c->finish(1007 => 'invalid JSON message');
                return;
            }
            if (!defined($m->{type}) || ref($m->{type}) || $m->{type} !~ /\A[a-zA-Z_]{1,64}\z/) {
                $clients{$id}{close_reason} //= 'invalid_message_type';
                $c->finish(1007 => 'invalid message type');
                return;
            }
            my $t = lc($m->{type});
            if (operator_idle_expired($clients{$id}, 'dxweb_admin')) {
                $clients{$id}{close_reason} //= 'operator_idle_timeout';
                $c->finish(1008 => 'operator idle timeout');
                return;
            }
            if ($t eq 'operator_activity') {
                $clients{$id}{operator_last_activity} = time
                    if $clients{$id} && $clients{$id}{authenticated};
                return;
            }
            if ( $t eq 'auth' ) {
                return unless $state{state} eq 'ready';
                return if $clients{$id}{authenticated};

                # Only one in-flight authentication per browser connection.
                # Reuse the authoritative pending-request registry; a separate
                # flag could become stale after disconnect or DXS reconnect.
                return if grep {
                         defined( $_->{client} )
                      && $_->{client} == $id
                      && ( $_->{action} // '' ) eq 'auth'
                } values %pending;
                unless ( $admission->auth_allowed( $clients{$id}{ip} ) ) {
                    $clients{$id}{close_reason} //= 'authentication_rate_limit';
                    $c->finish( 1008 => 'authentication rate limit' );
                    return;
                }
                my $call = $m->{call} // '';
                my $pass = exists $m->{password} ? $m->{password} : undef;
                my $forward_auth = sub {
                    return unless $clients{$id} && $state{state} eq 'ready';
                    return if grep {
                             defined( $_->{client} )
                          && $_->{client} == $id
                          && ( $_->{action} // '' ) eq 'auth'
                    } values %pending;
                    dxs_request(
                        $id, 'auth',
                        {
                            type           => 'auth',
                            call           => $call,
                            password       => $pass,
                            takeover_token => $m->{takeover_token},
                            ip             => $clients{$id}{ip}
                        }
                    );
                };
                my $settings = admin_turnstile_settings();
                if ( $settings->{broken} ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'auth',
                                status => 'error',
                                error  => 'Turnstile configuration unavailable'
                            }
                        )
                    );
                    return;
                }
                if ( !$settings->{enabled} ) {
                    $forward_auth->();
                    return;
                }
                if ( $clients{$id}{turnstile_ok} ) {
                    $forward_auth->();
                    return;
                }
                unless ( $turnstile_gate->reserve($id) eq 'reserved' ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'auth',
                                status => 'error',
                                error  => 'Human verification busy'
                            }
                        )
                    );
                    return;
                }
                my $verifier =
                  DXWeb::Turnstile->new( secret => $settings->{secret_key} );
                $verifier->verify_async(
                    token    => ( $m->{turnstile_token} // '' ),
                    remoteip => $clients{$id}{ip},
                    callback => sub {
                        $turnstile_gate->release($id);
                        return unless $clients{$id};
                        my ($result) = @_;
                        if ( DXWeb::TurnstileGate->decide($result) eq 'allow' )
                        {
                            $clients{$id}{turnstile_ok} = 1;
                            $forward_auth->();
                        }
                        else {
                            ws_send_guarded(
                                $id,
                                encode_json(
                                    {
                                        type   => 'auth',
                                        status => 'error',
                                        error  => 'Human verification failed'
                                    }
                                )
                            );
                        }
                    }
                );
                return;
            }
            if ( $t eq 'logout' ) {
                return unless $clients{$id}{authenticated};

                # No privileged local resource survives logout initiation.
                cancel_history_job($clients{$id});
                terminal_stop( $id, 1 );
                live_debug_stop($id);
                log_window_stop_all($id);
                clear_response_retries($clients{$id});
                delete @{$clients{$id}}{qw(history_preview history_preview_request)};

                # Do not queue duplicate logout operations for this connection.
                return if grep {
                         defined( $_->{client} )
                      && $_->{client} == $id
                      && ( $_->{action} // '' ) eq 'logout'
                } values %pending;
                $clients{$id}{logout_pending}=1;
                my $rid=dxs_request(
                    $id, 'logout',
                    {
                        type       => 'user_del',
                        call       => $clients{$id}{call},
                        generation => $clients{$id}{generation}
                    }
                );
                unless (defined $rid) {
                    my $cl=release_client($id,'logout_unavailable');
                    eval { $cl->{tx}->finish(1011 => 'logout unavailable') } if $cl;
                }
                return;
            }
            return unless $clients{$id}{authenticated};

            # Do not authorize more operations while logout is in flight.
            return if grep {
                     defined( $_->{client} )
                  && $_->{client} == $id
                  && ( $_->{action} // '' ) eq 'logout'
            } values %pending;
            my $read_only = $t =~
/^(?:reg_pending|reg_history|reg_search|supervisor_overview|supervisor_history|history_metrics|history_timeline|supervisor_system|supervisor_(?:status|connections|traffic|web|rbn|self_health|topology))$/;
            my $owner=$clients{$id};
            my $owner_generation=$owner->{generation};
            my $required_priv = 9;
            if ( ( $clients{$id}{priv} // 0 ) < $required_priv ) {
                counters_audit( $t, 'denied_priv', $id ) if $t =~ /\Acounters_reset(?:_prepare)?\z/;
                ws_send_guarded(
                    $id,
                    encode_json(
                        {
                            type   => $t . '_result',
                            status => 'error',
                            error  => 'admin_privilege_required'
                        }
                    )
                );
                return;
            }
            if ( $t eq 'counters_reset_prepare' || $t eq 'counters_reset' ) {
                counters_reset_request( $id, $t, $m );
                return;
            }
            if ( $t eq 'software_versions' || $t eq 'update_status' ) {
                my $deliver = sub($result) {
                    my $cl = $clients{$id};
                    return
                      unless $cl
                      && $cl == $owner
                      && $cl->{authenticated}
                      && ( $cl->{generation} // '' ) eq ( $owner_generation // '' );
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => $t . '_result',
                                status => 'ok',
                                data   => $result
                            }
                        )
                    );
                };
                if ( $t eq 'software_versions' ) {
                    software_versions_async($deliver);
                }
                else { update_status_async($deliver) }
                return;
            }
            if ( $t =~ /\Aterminal_(?:connect|disconnect|input|resize)\z/
                && !$enable_linux_terminal )
            {
                terminal_event( $id, 'error',
                    'Linux terminal is disabled by server configuration' );
                return;
            }
            if ( $t eq 'terminal_connect' ) {
                terminal_start( $id, $m );
                return;
            }
            if ( $t eq 'terminal_disconnect' ) { terminal_stop($id); return }
            if ( $t eq 'terminal_input' ) { terminal_input( $id, $m ); return }
            if ( $t eq 'terminal_resize' ) {
                terminal_resize( $id, $m );
                return;
            }
            if ( $t eq 'log_window_start' ) {
                my $wid = $m->{window_id} // '';
                my $ok  = eval { log_window_start( $id, $m ); 1 };
                unless ($ok) {
                    my $err = $@ || 'unknown error';
                    app->log->error( 'log_window_start failed: ' . $err );
                    log_window_event( $id, $wid, 'error',
                        'Server error; see DXWeb Admin journal' )
                      if $wid =~ /\A[a-zA-Z0-9_-]{1,40}\z/;
                }
                return;
            }
            if ( $t eq 'log_window_stop' ) {
                my $wid = $m->{window_id} // '';
                log_window_stop( $id, $wid )
                  if $wid =~ /\A[a-zA-Z0-9_-]{1,40}\z/;
                return;
            }
            if ( $t eq 'live_debug_start' ) {
                live_debug_start( $id, $m );
                return;
            }
            if ( $t eq 'live_debug_stop' ) { live_debug_stop($id); return }
            if ( $t eq 'live_debug_pause' ) {
                my $w = $live_debug{$id};
                if ($w) {
                    $w->{paused} = $m->{paused} ? 1 : 0;
                    live_debug_tick($id) unless $w->{paused};
                }
                return;
            }
            if ( $t =~ /^reg_(?:pending|history)$/ ) {
                dxs_request( $id, $t,
                    { type => $t, call => $clients{$id}{call} } );
                return;
            }
            if ( $t eq 'reg_search' ) {
                dxs_request(
                    $id, $t,
                    {
                        type  => $t,
                        call  => $clients{$id}{call},
                        query => $m->{query} // ''
                    }
                );
                return;
            }
            if ( $t =~ /^reg_(?:accept|reject)$/ ) {
                my $pending_id = dxs_request(
                    $id, $t,
                    {
                        type       => $t,
                        call       => $clients{$id}{call},
                        request_id => $m->{request_id},
                        note       => $m->{note} // ''
                    }
                );
                unless ( defined $pending_id ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => $t . '_result',
                                status => 'error',
                                error  => 'request_not_accepted'
                            }
                        )
                    );
                }
                return;
            }
            if ( $t eq 'reg_delete_user' ) {
                dxs_request(
                    $id, $t,
                    {
                        type   => $t,
                        call   => $clients{$id}{call},
                        target => $m->{target} // '',
                        note   => $m->{note}   // '',
                        ip     => $clients{$id}{ip}
                    }
                );
                return;
            }
            if ( $t eq 'supervisor_overview' ) {
                send_overview_snapshot($id);
                return;
            }
            if ( $t eq 'supervisor_history' ) {
                send_history_summary( $id, $m->{window} // '15m' );
                return;
            }
            if ( $t eq 'history_metrics' ) {
                my $window = $m->{window} // '15m';
                v040_metrics_async(
                    $window,
                    ( $m->{peer} // '' ),
                    sub {
                        my ( $err, $result ) = @_;
                        return unless DXWeb::Admission::session_current($clients{$id},$owner,$owner_generation);
                        my $o =
                          $err
                          ? {
                            type   => 'history_metrics_result',
                            status => 'error',
                            error  => $err
                          }
                          : {
                            type   => 'history_metrics_result',
                            status => 'ok',
                            result => $result
                          };
                        my $j = encode_json($o);
                        $j = encode_json(
                            {
                                type   => 'history_metrics_result',
                                status => 'error',
                                error  => 'response_too_large'
                            }
                        ) if length($j) > $MAX_WS_MESSAGE_BYTES;
                        ws_send_response( $id, $j );
                    }
                );
                return;
            }
            if ( $t eq 'history_timeline' ) {
                my $window = $m->{window} // '15m';
                v040_timeline_async(
                    $window,
                    sub {
                        my ( $err, $result ) = @_;
                        return unless DXWeb::Admission::session_current($clients{$id},$owner,$owner_generation);
                        my $o =
                          $err
                          ? {
                            type   => 'history_timeline_result',
                            status => 'error',
                            error  => $err
                          }
                          : {
                            type   => 'history_timeline_result',
                            status => 'ok',
                            result => $result
                          };
                        my $j = encode_json($o);
                        $j = encode_json(
                            {
                                type   => 'history_timeline_result',
                                status => 'error',
                                error  => 'response_too_large'
                            }
                        ) if length($j) > $MAX_WS_MESSAGE_BYTES;
                        ws_send_response( $id, $j );
                    }
                );
                return;
            }
            if ( $t eq 'maintenance_update_action' ) {
                maintenance_update_action( $id, lc( $m->{action} // '' ) );
                return;
            }
            if ( $t eq 'maintenance_history_cancel' ) {
                # The job is stored on the exact owning browser object, not
                # on the callsign. A different SYSOP cannot cancel this job.
                my $ok=cancel_history_job($clients{$id});
                ws_send_guarded($id,encode_json({type=>'maintenance_history_cancel_result',status=>$ok?'ok':'error',error=>$ok?undef:'no_owned_job'}));
                return;
            }
            if ( $t eq 'maintenance_history_action' ) {
                my $action = lc( $m->{action} // '' );
                my $ids    = $m->{ids};
                if (maintenance_busy()) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'maintenance_history_action_result',
                                status => 'error',
                                error  => 'maintenance_action_busy'
                            }
                        )
                    );
                    return;
                }
                unless ( ( $action eq 'compress' || $action eq 'delete' )
                    && ref($ids) eq 'ARRAY'
                    && @$ids
                    && @$ids <= 100 )
                {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'maintenance_history_action_result',
                                status => 'error',
                                error  => 'invalid_request'
                            }
                        )
                    );
                    return;
                }
                $maintenance_action_inflight = 1;
                my $started=eval {
                my $cancel=$history_store->history_maintenance_action_async(
                    action => $action,
                    ids    => $ids,
                    cb     => sub {
                        my ( $err, $result ) = @_;
                        $maintenance_action_inflight = 0;
                        v040_invalidate_maintenance();
                        delete $owner->{history_job_cancel};
                        return unless DXWeb::Admission::session_current($clients{$id},$owner,$owner_generation);
                        my $o =
                          $err
                          ? {
                            type   => 'maintenance_history_action_result',
                            status => 'error',
                            error  => $err
                          }
                          : {
                            type   => 'maintenance_history_action_result',
                            status => 'ok',
                            result => $result
                          };
                        my $j = encode_json($o);
                        $j = encode_json(
                            {
                                type   => 'maintenance_history_action_result',
                                status => 'error',
                                error  => 'response_too_large'
                            }
                        ) if length($j) > $MAX_WS_MESSAGE_BYTES;
                        ws_send_guarded( $id, $j );
                    }
                );
                $owner->{history_job_cancel}=$cancel if ref($cancel) eq 'CODE';
                1;
                };
                unless ($started) {
                    $maintenance_action_inflight=0;
                    delete $owner->{history_job_cancel};
                    ws_send_guarded($id,encode_json({type=>'maintenance_history_action_result',status=>'error',error=>'history_launch_failed'}));
                }
                return;
            }
            if ($t eq 'history_limit_preview' || $t eq 'history_limit_apply') {
                my $cl = $clients{$id};
                return unless $cl && $cl->{authenticated} && ($cl->{priv}//0)>=9 && defined $cl->{generation};
                my $action=$t;
                my $gen=$cl->{generation};
                my $cb=sub {
                    my ($err,$r)=@_;
                    return unless $clients{$id} && $clients{$id} == $cl && $cl->{authenticated}
                        && !$cl->{logout_pending} && ($cl->{priv}//0)>=9 && defined $cl->{generation} && $cl->{generation} eq $gen;
                    ws_send_response($id,encode_json({type=>$action.'_result',status=>$err?'error':'ok',error=>$err,result=>$r}));
                };
                if ($t eq 'history_limit_preview') {
                    delete $cl->{history_preview};
                    my $token = $request_id++;
                    $cl->{history_preview_request}=$token;
                    $history_store->limit_preview_async($m->{limit},sub {
                        my ($err,$r)=@_;
                        return unless $clients{$id} && $clients{$id} == $cl && $cl->{authenticated}
                            && !$cl->{logout_pending} && ($cl->{priv}//0)>=9 && defined $cl->{generation} && $cl->{generation} eq $gen
                            && ($cl->{history_preview_request}//0)==$token;
                        if (!$err && ref($r) eq 'HASH') {
                            $cl->{history_preview}={token=>$token,limit=>$r->{limit},expected_count=>$r->{current},generation=>$gen,expires=>time+120};
                            $r->{token}=$token;
                        }
                        $cb->($err,$r);
                    });
                } else {
                    delete $cl->{history_preview_request};
                    unless (history_preview_take($cl,$m,time)) {
                        $cb->('history_preview_required',undef);
                        return;
                    }
                    if (maintenance_busy()) { $cb->('maintenance_action_busy',undef); return; }
                    $maintenance_limit_inflight=1;
                    my $ok=eval {
                        $history_store->limit_apply_async($m->{limit},$m->{expected_count},sub {
                            $maintenance_limit_inflight=0;
                            v040_invalidate_maintenance();
                            $cb->(@_);
                        });
                        1;
                    };
                    unless ($ok) { $maintenance_limit_inflight=0; $cb->('history_apply_failed',undef); }
                }
                return;
            }
            if ( $t eq 'maintenance_snapshot' ) {
                v040_maintenance_async(
                    $m->{history_path},
                    sub {
                        my ( $err, $result ) = @_;
                        return unless DXWeb::Admission::session_current($clients{$id},$owner,$owner_generation);
                        if ( !$err && ref($result) eq 'HASH' ) {
                            $result->{system} = local_system_snapshot();
                        }
                        my $o =
                          $err
                          ? {
                            type   => 'maintenance_snapshot_result',
                            status => 'error',
                            error  => $err
                          }
                          : {
                            type   => 'maintenance_snapshot_result',
                            status => 'ok',
                            result => $result
                          };
                        my $j = encode_json($o);
                        $j = encode_json(
                            {
                                type   => 'maintenance_snapshot_result',
                                status => 'error',
                                error  => 'response_too_large'
                            }
                        ) if length($j) > $MAX_WS_MESSAGE_BYTES;
                        ws_send_response( $id, $j );
                    }
                );
                return;
            }
            if ( $t eq 'metrics_policy_get' || $t eq 'metrics_policy_set' ) {
                my $reply = { type => $t . '_result', status => 'ok' };
                eval {
                    if ($t eq 'metrics_policy_set') {
                        metrics_policy_write($m->{enabled});
                        my $new = metrics_policy_read();
                        if ($new != $metrics_enabled) {
                            $metrics_enabled = $new;
                            v040_invalidate_maintenance();
                            if ($metrics_enabled) {
                                my $activated=eval { $history_store->activate };
                                unless ($activated) {
                                    my $failure=$@ || 'history_activation_failed';
                                    $metrics_enabled = 0;
                                    $history_store->suspend;
                                    metrics_policy_write(JSON::PP::false);
                                    die $failure;
                                }
                                $burst_snapshot->start;
                                history_schedule(1) if $state{state} eq 'ready';
                            } else {
                                Mojo::IOLoop->remove($history_timer) if $history_timer;
                                $history_timer = undef;
                                # Retire the sampler's pending IDs as well as its timer.
                                # Late responses and timeout callbacks must not restart
                                # an earlier cycle after Metrics is enabled again.
                                for my $rid (keys %pending) {
                                    next unless $pending{$rid}{internal_history};
                                    my $p = delete $pending{$rid};
                                    Mojo::IOLoop->remove($p->{timer}) if $p->{timer};
                                }
                                $history_inflight = 0;
                                $burst_snapshot->stop;
                                $history_store->suspend;
                                %v040_cache = ();
                                %v040_cache_at = ();
                            }
                        }
                    }
                    1;
                } or do {
                    $reply->{status} = 'error';
                    $reply->{error} = 'metrics_policy_unavailable';
                    app->log->error("metrics policy error: $@");
                };
                $reply->{enabled} = $metrics_enabled ? JSON::PP::true : JSON::PP::false;
                ws_send_response($id, encode_json($reply));
                return;
            }
            if ( $t eq 'session_policy_get' || $t eq 'session_policy_set' ) {
                my $reply = { type => $t . '_result', status => 'ok' };
                eval {
                    if ($t eq 'session_policy_set') {
                        die 'invalid_policy' unless session_policy_valid($m->{policy});
                        session_policy_write($m->{policy});
                    }
                    $reply->{policy} = session_policy_read();
                    1;
                } or do {
                    $reply->{status} = 'error';
                    $reply->{error} = ( $@ // '' ) =~ /\Ainvalid_policy\b/
                      ? 'invalid_policy'
                      : 'session_policy_unavailable';
                    app->log->error('session policy ' . $t . ' failed: ' . ($@ || 'unknown error'));
                };
                ws_send_response($id, encode_json($reply));
                return;
            }
            if ( $t eq 'supervisor_system' ) {
                ws_send_response(
                    $id,
                    encode_json(
                        {
                            type   => 'supervisor_system_result',
                            status => 'ok',
                            result => local_system_snapshot()
                        }
                    )
                );
                return;
            }
            if ( $t =~
/^supervisor_(status|connections|traffic|web|rbn|self_health|topology)$/
              )
            {
                my $what = $1;
                my $rid = dxs_request(
                    $id, $t,
                    {
                        type => 'supervisor',
                        call => $clients{$id}{call},
                        what => $what
                    }
                );
                unless (defined $rid) {
                    ws_send_guarded($id, encode_json({
                        type => $t . '_result', status => 'error',
                        error => 'snapshot_unavailable'
                    }));
                }
                return;
            }
            if ( $t eq 'spot' ) {
                dxs_request(
                    $id, 'spot',
                    {
                        type    => 'spot',
                        call    => $clients{$id}{call},
                        freq    => $m->{freq}    // '',
                        dxcall  => $m->{dxcall}  // '',
                        comment => $m->{comment} // ''
                    }
                );
                return;
            }
            if ($t eq 'network_chat_send') {
                my $channel=$m->{channel}//'';
                my $text=$m->{text}//'';
                unless (($clients{$id}{priv}//0)>=9 && !ref($channel) && !ref($text) &&
                        ($channel eq 'ERROR'||$channel eq 'SYSOP') &&
                        length($text)>0 && length($text)<=500 && $text !~ /[\r\n\0]/) {
                    ws_send_guarded($id,encode_json({type=>'network_chat_send_result',status=>'error',error=>'invalid_chat_request'}));
                    return;
                }
                dxs_request($id,'network_chat_send',{
                    type=>'network_chat_send',call=>$clients{$id}{call},channel=>$channel,text=>$text
                });
                return;
            }
            if ( $t eq 'command' ) {
                my $cmd = $m->{command} // '';
                if ( length($cmd) > $MAX_COMMAND_BYTES ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type     => 'command_result',
                                status   => 'error',
                                error    => 'command_too_large',
                                messages => [],
                                final    => \1
                            }
                        )
                    );
                    return;
                }
                dxs_request(
                    $id,
                    'command',
                    {
                        type    => 'command',
                        call    => $clients{$id}{call},
                        command => $cmd
                    }
                );
                return;
            }
        }
    );
    $c->on(
        finish => sub {
            my ($controller, $code) = @_;
            Mojo::IOLoop->remove($idle_timer);
            Mojo::IOLoop->remove($heartbeat);
            release_client( $id, 'browser_finish', $code );
        }
    );
};

# DXWeb Admin uses 7381 by default when started directly without an
# explicit Mojolicious command.  An explicit command line still wins, e.g.
#   perl admin.pl daemon -l http://127.0.0.1:7310
if ( !@ARGV ) {
    my $listen = "$ENV{DXWEB_SCHEME}://$DXWEB_HOST:$DXWEB_PORT";
    if ( ( $ENV{DXWEB_SCHEME} // 'http' ) eq 'https' ) {
        die "DXWEB_TLS_CERT and DXWEB_TLS_KEY required for HTTPS\n"
          unless $ENV{DXWEB_TLS_CERT} && $ENV{DXWEB_TLS_KEY};
        $listen .=
          '?cert=' . $ENV{DXWEB_TLS_CERT} . '&key=' . $ENV{DXWEB_TLS_KEY};
    }
    app->start( 'daemon', '-l', $listen );
}
else {
    app->start;
}
