#!/usr/bin/env perl

#
# DXSpider Web
#
# Non-blocking web client gateway for DXSpider user access.
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#

use strict;
use warnings;
use utf8;
use Mojolicious::Lite -signatures;
use Mojo::IOLoop;
use Mojo::URL;
use Socket       qw(AF_INET AF_INET6 inet_pton);
use Mojo::JSON   qw(encode_json decode_json);
use Time::HiRes  qw(time);
use Scalar::Util qw(weaken);
use FindBin;
use lib "$FindBin::Bin/lib";
use DXWeb::Turnstile;
use DXWeb::TurnstileGate;
use DXWeb::TurnstileConfig;
use lib "$FindBin::Bin/../perl";
use DXWeb::Admission;
use JSON::PP ();
use Encode ();


# Session policy shared with DXWeb Admin (read-only in this process).
my $SESSION_POLICY_PATH = ($ENV{DXSPIDER_ROOT} // "$FindBin::Bin/..")
    . '/local_data/dxweb-session-policy.json';
sub session_policy_read {
    return {map { $_ => {enabled => 0, minutes => 15} } qw(dxweb dxweb_admin)}
        unless -e $SESSION_POLICY_PATH;
    open my $fh, '<', $SESSION_POLICY_PATH or die "Cannot read session policy: $!";
    local $/;
    my $raw = <$fh>;
    close $fh or die "Cannot close session policy: $!";
    my $p = decode_json($raw);
    die 'Invalid session policy' unless DXWeb::Admission::session_policy_valid($p, \&encode_json);
    return $p;
}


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

$SIG{HUP} = 'IGNORE';

my $DXS_HOST          = $ENV{DXS_HOST}          // '127.0.0.1';
my $DXS_PORT          = $ENV{DXS_PORT}          // 27754;
my $RECONNECT         = $ENV{RECONNECT_SEC}     // 3;
unless ($RECONNECT =~ /\A\s*(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/ && $RECONNECT > 0) {
    warn "Invalid RECONNECT_SEC, using 3 seconds\n";
    $RECONNECT = 3;
}
my $DXS_OUTBOUND_MAX = 512 * 1024;
my $DXS_FRAME_MAX = 256 * 1024;
# Preserve local nginx deployments; direct installations may disable header trust.
my $TRUST_LOCAL_PROXY = $ENV{DXWEB_TRUST_LOOPBACK_PROXY} // 1;
die 'DXWEB_TRUST_LOOPBACK_PROXY must be 0 or 1' unless $TRUST_LOCAL_PROXY =~ /\A[01]\z/;
my $TRUSTED_PROXIES = DXWeb::Admission::parse_trusted_proxies($ENV{DXWEB_TRUSTED_PROXIES});
my $CSP_ENFORCE = $ENV{DXWEB_CSP_ENFORCE} // 0;
die 'DXWEB_CSP_ENFORCE must be 0 or 1' unless $CSP_ENFORCE =~ /\A[01]\z/;
my $MAX_INPUT_BYTES   = $ENV{MAX_INPUT_BYTES}   // (512 * 1024);
my $MAX_HISTORY       = $ENV{MAX_HISTORY}       // 250;
my $MAX_HISTORY_BYTES = $ENV{MAX_HISTORY_BYTES} // 524288;
my $MAX_FANOUT_ITEMS  = $ENV{MAX_FANOUT_ITEMS}  // 256;
my $MAX_FANOUT_BYTES  = $ENV{MAX_FANOUT_BYTES}  // 524288;
my $WS_HIGH_WATER     = $ENV{WS_HIGH_WATER}     // 65536;
my $REPLAY_BATCH      = $ENV{REPLAY_BATCH}      // 8;

# Replay is paced independently of the live WebSocket slow-consumer guard.
my $REPLAY_POLL_SEC     = 0.05;
my $REPLAY_STALL_SEC    = 10;
my $REPLAY_BUFFER_LIMIT = int( $WS_HIGH_WATER / 4 );
my $FANOUT_BATCH        = $ENV{FANOUT_BATCH} // 32;

# Admission limits are independent for each web service.
my $WS_PER_IP_LIMIT   = $ENV{DXWEB_WS_PER_IP_LIMIT}   // 12;
my $WS_UNVERIFIED_SEC = $ENV{DXWEB_WS_UNVERIFIED_SEC} // 90;
my $WS_AUTH_PER_MIN   = $ENV{DXWEB_WS_AUTH_PER_MIN}   // 12;
my $admission         = DXWeb::Admission->new(
    per_ip   => $WS_PER_IP_LIMIT,
    window   => 60,
    max_auth => $WS_AUTH_PER_MIN
);
my $MAX_WS_CLIENTS          = $ENV{MAX_WS_CLIENTS}          // 2000;
my $MAX_WS_MSG_BYTES        = $ENV{MAX_WS_MSG_BYTES}        // 65536;
my $MAX_PENDING_GLOBAL      = $ENV{MAX_PENDING_GLOBAL}      // 8192;
my $MAX_PENDING_CLIENT      = $ENV{MAX_PENDING_CLIENT}      // 32;
my $REQUEST_TIMEOUT_SEC     = $ENV{REQUEST_TIMEOUT_SEC}     // 30;
my $ORPHAN_AUTH_TIMEOUT_SEC = $ENV{ORPHAN_AUTH_TIMEOUT_SEC} // 120;

# Protocol ping/pong keeps quiet browsers alive and reaps dead peers.
my $WS_PING_INTERVAL_SEC = $ENV{WS_PING_INTERVAL_SEC} // 30;
my $WS_PONG_GRACE_SEC    = $ENV{WS_PONG_GRACE_SEC}    // 90;

# Security headers also apply to static files and handshake responses.
app->max_request_size(262144);
hook before_dispatch => sub($c) {
    my $headers=DXWeb::Admission::security_headers(0,$CSP_ENFORCE);
    $c->res->headers->header($_ => $headers->{$_}) for keys %$headers;
};
app->static->paths->[0] = app->home->rel_file('public');
app->secrets( [ $ENV{DXWEB_SECRET} // 'dxspider-dxweb-v2' ] );

# Public registration CAPTCHA: configuration is read on demand so key rotation
# and enable/disable do not require restarting the DXSpider node.
my $TURNSTILE_CONFIG = $ENV{DXWEB_TURNSTILE_CONFIG}
  // '/etc/dxweb/turnstile.json';
my $turnstile_gate = DXWeb::TurnstileGate->new( max_inflight => 16 );
my %outage_last_ip;

sub turnstile_settings() {
    my $d = DXWeb::TurnstileConfig::read_config($TURNSTILE_CONFIG);
    return $d if $d && $d->{broken};
    return $d && $d->{enabled} ? $d : undef;
}

sub registration_rejected( $id, $reason ) {
    ws_send_guarded(
        $id,
        encode_json(
            {
                type   => 'reg_request_result',
                status => 'error',
                error  => $reason
            }
        )
    );
}
# Answer instead of staying silent; nothing is forwarded to the node.
sub node_not_ready( $id, $action ) {
    return registration_rejected( $id, 'DXSpider not ready' )
      if $action eq 'reg_request';
    ws_send_guarded(
        $id,
        encode_json(
            {
                type   => $action,
                status => 'error',
                error  => 'DXSpider not ready'
            }
        )
    );
}

my %state = (
    state           => 'disconnected',
    web_call        => undef,
    error           => undef,
    connected_since => undef
);
my ( $stream, $buffer, $reconnect_timer ) = ( undef, '', undef );
my $request_id     = 1;
my $next_client_id = 1;
my ( %clients,       %pending );
my ( @history,       @fanout );
my ( $history_bytes, $fanout_bytes, $fanout_scheduled ) = ( 0, 0, 0 );
my %counters = map { $_ => 0 }
  qw(human rbn ann wwv wcy wx total reconnects input_overflow transport_output_overflow transport_write_errors fanout_dropped ws_sent ws_dropped ws_slow_disconnects replay_pauses replay_stalls replay_completed auth_ok auth_failed commands);
my $last_feed_at;

sub ws_stream($tx) {
    return unless $tx && $tx->can('connection');
    my $id = $tx->connection;
    return defined($id) ? Mojo::IOLoop->stream($id) : undef;
}

sub public_status($private = 0) {
    # The address of the node and the text of its errors are only for
    # authenticated clients. The keys stay, so that service checks that read
    # this structure keep working.
    my $status = {
        type => 'status',
        %state,
        dxs_host          => $DXS_HOST,
        dxs_port          => 0 + $DXS_PORT,
        counters          => {%counters},
        last_feed_at      => $last_feed_at,
        websocket_clients => scalar( keys %clients ),
        history_items     => scalar(@history),
        history_bytes     => $history_bytes,
        fanout_items      => scalar(@fanout),
        fanout_bytes      => $fanout_bytes
    };
    @{$status}{qw(error dxs_host dxs_port)} = (undef) x 3 unless $private;
    return $status;
}

sub client_status($id) {
    my $cl = $clients{$id};
    my $o  = public_status( $cl && $cl->{authenticated} );
    $o->{authenticated} = ( $cl && $cl->{authenticated} ) ? \1 : \0;
    if ( $cl && $cl->{authenticated} ) {
        $o->{call}          = $cl->{call};
        $o->{registered}    = $cl->{registered}    ? \1 : \0;
        $o->{password_used} = $cl->{password_used} ? \1 : \0;
    }
    return $o;
}

sub drop_slow_client($id) {
    my $cl = $clients{$id} or return;
    return if $cl->{closing};

    $cl->{closing}      = 1;
    $cl->{close_reason} = "slow_consumer";
    $counters{ws_slow_disconnects}++;

    eval { $cl->{tx}->finish( 1013 => 'slow consumer' ) };
}

sub ws_send_guarded( $id, $json ) {
    my $cl = $clients{$id} or return 0;
    return 0 if $cl->{closing};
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
    if ( $n > $WS_HIGH_WATER ) {
        $counters{ws_dropped}++;
        drop_slow_client($id);
        return 0;
    }
    if ( !$s->can_write || $w + $n > $WS_HIGH_WATER ) {
        $counters{ws_dropped}++;
        drop_slow_client($id);
        return 0;
    }

    # Mojo WebSocket text frames expect characters. Mojo::JSON::encode_json
    # returns UTF-8 octets; decode at this transport boundary exactly once.
    require Encode;
    my $ws_text = Encode::decode( 'UTF-8', $json,
        Encode::FB_CROAK() | Encode::LEAVE_SRC() );
    my $ok = eval { $tx->send($ws_text); 1 };
    if ( !$ok ) {
        $cl->{close_reason} = 'send_failure';
        eval { $tx->finish( 1011 => 'send failure' ) };
        return 0;
    }
    $counters{ws_sent}++;
    1;
}

sub client_can_receive_feed( $id, $kind, $targets = undef ) {
    my $cl = $clients{$id} or return 0;

    # No guest feed, including unaddressed broadcasts and history replay.
    return 0 unless $cl->{authenticated};
    return 1 unless ref($targets) eq 'ARRAY';
    return 0 unless @$targets;
    my $call = uc( $cl->{call} // '' );
    return scalar grep { uc( $_ // '' ) eq $call } @$targets;
}

sub pump_fanout {
    $fanout_scheduled = 0;
    my $b = $FANOUT_BATCH;
    while ( $b-- > 0 && @fanout ) {
        my $e = shift @fanout;
        my ( $kind, $j, $n, $targets ) = @$e;
        $fanout_bytes -= $n;
        for my $id ( keys %clients ) {
            next unless client_can_receive_feed( $id, $kind, $targets );
            ws_send_guarded( $id, $j );
        }
    }
    if ( @fanout && !$fanout_scheduled ) {
        $fanout_scheduled = 1;
        Mojo::IOLoop->next_tick( \&pump_fanout );
    }
}

sub queue_fanout( $kind, $j, $targets = undef ) {
    return 1 unless keys %clients;
    my $n = length $j;
    if (   @fanout >= $MAX_FANOUT_ITEMS
        || $fanout_bytes + $n > $MAX_FANOUT_BYTES )
    {
        $counters{fanout_dropped}++;
        return 0;
    }
    push @fanout, [ $kind, $j, $n, $targets ];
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
    $state{node_call} = undef if $n eq 'disconnected' || $n eq 'connecting';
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
        queue_fanout( 'user_notice', encode_json($o), $targets );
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
    queue_fanout( $kind, $j, $targets );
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
    send_line( 'I' . $state{web_call} . '|' . JSON::PP->new->ascii(1)->encode($o) );
}

sub has_pending_action( $cid, $action ) {
    for my $p ( values %pending ) {
        return 1
          if defined( $p->{client} )
          && $p->{client} == $cid
          && ( $p->{action} // '' ) eq $action;
    }
    return 0;
}

# Count only browser-originated work. Internal feed configuration and
# presence-release messages must never compete for this budget.
sub browser_pending_count($cid) {
    my $count = 0;
    for my $p ( values %pending ) {
        $count++ if defined( $p->{client} ) && $p->{client} == $cid;
    }
    return $count;
}

sub browser_request_allowed($cid) {

    # Internal feed setup uses client 0 and must not consume the browser
    # request budget. Count only live browser-originated requests.
    my $browser_total = 0;
    for my $p ( values %pending ) {
        $browser_total++ if defined( $p->{client} ) && $p->{client} > 0;
    }
    return 0 if $browser_total >= $MAX_PENDING_GLOBAL;
    return browser_pending_count($cid) < $MAX_PENDING_CLIENT;
}

sub dxs_request( $cid, $action, $o ) {
    my $id = $request_id++;
    $o->{id} = $id;
    $pending{$id} = {
        client     => $cid,
        action     => $action,
        created_at => time,
        call       => ( $action eq 'auth' ? $o->{call} : undef ),
        generation => ($clients{$cid} && $clients{$cid}{authenticated}
                        ? $clients{$cid}{generation} : undef)
    };
    unless (send_dxs($o)) {
        delete $pending{$id};
        return;
    }
    return $id;
}

# Auth and logout use ownership-aware reconciliation.  Ordinary request
# timeouts do not change presence; feed setup is handled separately.
sub cancel_pending_auth($rid) {
    my $p = delete $pending{$rid} or return;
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

# Release local ownership immediately, even when WebSocket finish is delayed.
# The generation on USER_DEL prevents a late release from deleting a newer
# session.  The normal finish event can safely call this again.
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
    return "DXWEB_SESSION_CLOSE app=dxweb client=$id reason=$reason "
        . "observed_code=$code transport_age_s=$age authenticated=$auth "
        . "session_age_s=$session_age\n";
}

sub release_client($id, $reason = 'browser_finish', $code = undef) {
    my $cl = delete $clients{$id} or return;
    warn ws_close_summary($id, $cl, $reason, $code, time);
    Mojo::IOLoop->remove($cl->{idle_timer}) if defined $cl->{idle_timer};
    Mojo::IOLoop->remove($cl->{heartbeat}) if defined $cl->{heartbeat};
    $admission->disconnect($cl->{ip});
    if ($cl->{authenticated} && $state{state} eq 'ready') {
        send_dxs({type => 'user_del', id => $request_id++,
            call => $cl->{call}, generation => $cl->{generation}});
    }
    for my $rid (keys %pending) {
        my $entry = $pending{$rid} or next;
        next unless defined($entry->{client}) && $entry->{client} == $id;
        if (($entry->{action} // '') eq 'auth') {
            cancel_pending_auth($rid);
        } else {
            delete $pending{$rid};
        }
    }
    return $cl;
}

sub expire_safe_requests() {
    my $now = time;

    # Cancellation is ordered after the original auth on the same DXS stream.
    # Never close the shared technical link to recover one browser session.
    for my $rid ( keys %pending ) {
        my $p = $pending{$rid};
        next unless $p && ( $p->{action} // '' ) eq 'auth';

        # An unanswered login must not hold a browser slot indefinitely.
        if (   $clients{ $p->{client} }
            && $now - ( $p->{created_at} // $now ) >= $REQUEST_TIMEOUT_SEC )
        {
            my $cl = $clients{ $p->{client} };
            if ($cl) {
                $cl->{close_reason} = 'auth_timeout';
                eval { $cl->{tx}->finish( 1011 => 'auth timeout' ) };
            }
            cancel_pending_auth($rid);
            next;
        }
        next if $clients{ $p->{client} };
        next if $now - ( $p->{created_at} // $now ) < $ORPHAN_AUTH_TIMEOUT_SEC;
        cancel_pending_auth($rid);
    }
    for my $rid ( keys %pending ) {
        my $p = $pending{$rid};
        next unless $p && defined $p->{created_at};
        next if $p->{action} eq 'auth';
        next if $now - $p->{created_at} < $REQUEST_TIMEOUT_SEC;
        delete $pending{$rid};
        if ($p->{action} eq 'feed') {
            if ($state{state} eq 'configuring_feeds') {
                set_state('feed_error', 'request_timeout');
                $stream->close if $stream;
            }
            next;
        }
        my $cid = $p->{client};
        if ($p->{action} eq 'logout') {
            my $cl = defined($cid) ? $clients{$cid} : undef;
            if ($cl && $cl->{authenticated} && request_session_current($cl, $p)) {
                my $gone = release_client($cid, 'logout_timeout');
                eval { $gone->{tx}->finish(1011 => 'logout timeout') } if $gone;
            }
            next;
        }
        next unless defined $cid && $clients{$cid};
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type => (
                        $p->{action} eq 'profile' ? 'profile_result' : 'error'
                    ),
                    status     => 'error',
                    action     => $p->{action},
                    error      => 'request_timeout',
                    request_id => 0 + $rid
                }
            )
        );
    }
}
Mojo::IOLoop->recurring( 1 => sub { expire_safe_requests() } );

# Snapshot each replay: the live history ring can shift while a client drains.
# The generation invalidates callbacks from an earlier replay (auth/logout).
sub replay_history( $id, $pos = 0 ) {
    my $cl = $clients{$id} or return;
    return if $cl->{closing} || !$cl->{authenticated};
    my $generation    = ++$cl->{replay_generation};
    my $session_generation = $cl->{generation};
    my @snapshot      = @history;
    my $last_progress = time;
    my $pump;
    $pump = sub {
        my $current = $clients{$id} or return;
        return if $current != $cl || $current->{closing} || !$current->{authenticated};
        return if defined($session_generation) != defined($current->{generation})
            || (defined($session_generation) && "$session_generation" ne "$current->{generation}");
        return if ( $current->{replay_generation} // 0 ) != $generation;
        my $tx = $current->{tx};
        my $s  = ws_stream($tx);
        return unless $tx && $tx->is_websocket && $s;
        my $sent = 0;
        while ( $pos < @snapshot && $sent < $REPLAY_BATCH ) {
            my $entry   = $snapshot[$pos];
            my $kind    = $entry->[0]{feed} // '';
            my $targets = $entry->[0]{_targets};
            unless ( client_can_receive_feed( $id, $kind, $targets ) ) {
                $pos++;
                next;
            }
            my $n = length( $entry->[1] );

            # Oversized messages are a genuine violation of the WS budget.
            if ( $n > $WS_HIGH_WATER ) {
                $counters{ws_dropped}++;
                drop_slow_client($id);
                return;
            }
            my $waiting = $s->bytes_waiting;
            # The replay threshold is a pacing limit, not a frame-size limit.
            # A larger valid frame can proceed once the buffer is empty.
            my $limit = $n > $REPLAY_BUFFER_LIMIT ? $n : $REPLAY_BUFFER_LIMIT;
            if ( !$s->can_write || $waiting + $n > $limit ) {
                if ( time - $last_progress >= $REPLAY_STALL_SEC ) {
                    $counters{replay_stalls}++;
                    $counters{ws_dropped}++;
                    drop_slow_client($id);
                    return;
                }
                $counters{replay_pauses}++;
                Mojo::IOLoop->timer( $REPLAY_POLL_SEC => $pump );
                return;
            }
            return unless ws_send_guarded( $id, $entry->[1] );
            $pos++;
            $sent++;
            $last_progress = time;
        }
        if ( $pos < @snapshot ) {
            Mojo::IOLoop->next_tick($pump);
        }
        else {
            $counters{replay_completed}++;
        }
    };
    Mojo::IOLoop->next_tick($pump);
    weaken($pump);    # scheduled callbacks own the pump; no self-reference leak
}

sub request_session_current($cl, $p) {
    return 1 unless defined $p->{generation};
    return 0 unless $cl && $cl->{authenticated} && defined $cl->{generation};
    return "$cl->{generation}" eq "$p->{generation}";
}

sub handle_response($msg) {
    my $id  = $msg->{id};
    my $p   = delete $pending{$id} or return;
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
    return unless $cl && request_session_current($cl, $p);
    if ( $p->{action} eq 'auth' ) {
        if ( ( $msg->{status} // '' ) eq 'ok' ) {
            $cl->{authenticated} = 1;
            $cl->{authenticated_at} = time;
            $cl->{operator_last_activity} = time;
            $cl->{call}          = $msg->{call};
            $cl->{generation}    = $msg->{generation};
            $cl->{registered}    = $msg->{registered}    ? 1 : 0;
            $cl->{password_used} = $msg->{password_used} ? 1 : 0;
            $counters{auth_ok}++;
            ws_send_guarded(
                $cid,
                encode_json(
                    {
                        type          => 'auth',
                        status        => 'ok',
                        call          => $msg->{call},
                        priv          => 0 + ( $msg->{priv} // 0 ),
                        registered    => $msg->{registered}    ? \1 : \0,
                        password_used => $msg->{password_used} ? \1 : \0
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
    if ( $p->{action} eq 'profile' ) {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type         => 'profile_result',
                    status       => $msg->{status} // 'error',
                    error        => $msg->{error},
                    action       => $msg->{action},
                    fields       => $msg->{fields},
                    password_set => $msg->{password_set},
                    call         => $msg->{call}
                }
            )
        );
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
            return unless $clients{$cid} && request_session_current($clients{$cid}, $p);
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
        my $ok = ( ( $msg->{status} // '' ) eq 'ok'
              || ( $msg->{error} // '' ) eq 'not_owned' );
        if ($ok) {
            $cl->{authenticated} = 0;
            delete $cl->{call};
            delete $cl->{generation};
            delete $cl->{registered};
            delete $cl->{password_used};
        } else {
            my $gone = release_client($cid, 'logout_failed');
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
        Mojo::IOLoop->next_tick( sub { replay_history( $cid, 0 ) } ) if $ok;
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
    if ( $p->{action} eq 'reg_request' ) {
        ws_send_guarded(
            $cid,
            encode_json(
                {
                    type     => 'reg_request_result',
                    status   => $msg->{status} // 'error',
                    messages => $msg->{messages} || [],
                    error    => $msg->{error},
                    result   => $msg->{result}
                }
            )
        );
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
                        role    => 'dxweb',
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
                && ( $m->{role} // '' ) eq 'dxweb'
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
                $cl->{authenticated} = 0;
                delete @{$cl}
                  {qw(call generation registered password_used priv)};
                ws_send_guarded(
                    $cid,
                    encode_json(
                        {
                            type   => 'session_evicted',
                            reason => (($m->{reason} // '') eq 'replaced' ? 'replaced'
                                : ($m->{reason} // '') eq 'credential_changed' ? 'credential_changed'
                                : 'authorization_revoked')
                        }
                    )
                );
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
                if (($m->{status} // '') eq 'ok') {
                    $stream->timeout(0) if $stream;
                    set_state('ready');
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
                    $stream  = undef;
                    $buffer  = '';
                    %pending = ();
                    for my $id (keys %clients) {
                        my $cl=$clients{$id} or next;
                        $cl->{authenticated}=0;
                        my $gone=release_client($id, 'authority_lost') or next;
                        eval { $gone->{tx}->finish(1012 => 'DXSpider connection lost') };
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
hook before_server_start => sub( $server, $app ) {
    Mojo::IOLoop->next_tick( sub { connect_dxs() } );
};

# Capture the running release once, rather than rereading it after deployment.
my $DXWEB_RUNNING_VERSION = do {
    my $file = app->home->rel_file('VERSION');
    open my $fh, '<', $file or die "Cannot read $file: $!";
    my $v = <$fh> // die "Empty $file";
    close $fh;
    $v =~ s/\s+\z//;
    $v =~ /\A\d+(?:\.\d+)+\z/ or die "Invalid version in $file";
    $v;
};
get '/software-version.json' => sub($c) {
    $c->res->headers->cache_control('no-store');
    $c->render( json => { running => $DXWEB_RUNNING_VERSION } );
};
get '/' => sub($c) {
    my $path = app->home->rel_file('public/index.html');
    open my $fh, '<:raw', $path or return $c->reply->not_found;
    local $/;
    my $html = <$fh>;
    close $fh;

   # Render the release of the running process, never a hard-coded HTML version.
    $html =~ s{(DXSpider Web v)\d+(?:\.\d+)+}{$1 . $DXWEB_RUNNING_VERSION}ge;
    $html =~
s{(\b(?:src|href)=["'](?:\./|/)?(?:app\.js|style\.css)\?v=)[^"']+}{$1 . $DXWEB_RUNNING_VERSION}ge;
    $c->res->headers->cache_control('no-cache, must-revalidate');
    $c->res->headers->header( 'Pragma' => 'no-cache' );
    $c->render( data => $html, format => 'html' );
};
get '/turnstile-config.json' => sub($c) {
    $c->res->headers->cache_control('no-store');
    my $d = turnstile_settings();
    if ($d && $d->{broken}) {
        return $c->render(status => 503, json => {error => 'Turnstile configuration unavailable'});
    }
    $c->render(
        json => {
            enabled  => ( $d                  ? \1             : \0 ),
            site_key => ( $d && !$d->{broken} ? $d->{site_key} : '' )
        }
    );
};
get '/healthz' => sub($c) {
    $c->render(
        status => $state{state} eq 'ready' ? 200 : 503,
        json   => public_status()
    );
};
any [qw(POST PUT PATCH DELETE)] => '/*whatever' => sub($c) {
    $c->render( status => 405, json => { error => 'websocket_api_only' } );
};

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

    if ( scalar( keys %clients ) >= $MAX_WS_CLIENTS ) {
        $c->finish( 1013 => 'client limit' );
        return;
    }
    my $id = $next_client_id++;
    my $tx = $c->tx;
    $tx->max_websocket_size($MAX_WS_MSG_BYTES);
    my $s  = ws_stream($tx);
    unless ( $s
        && $s->can('high_water_mark')
        && $s->can('can_write')
        && $s->can('bytes_waiting') )
    {
        $c->finish( 1011 => 'backpressure unavailable' );
        return;
    }
    $s->high_water_mark($WS_HIGH_WATER);
    unless ( $admission->connect($ip) ) {
        $c->finish( 1013 => 'per-IP connection limit' );
        return;
    }
    $clients{$id} = { tx => $tx, ip => $ip, authenticated => 0 };
    $clients{$id}{opened_at} = time;
    $c->inactivity_timeout(0);
    my $idle_timer = Mojo::IOLoop->recurring(5 => sub {
        return unless $clients{$id};
        if (operator_idle_expired($clients{$id}, 'dxweb')) {
            warn "DXWEB_OPERATOR_IDLE_EXPIRED app=dxweb client=$id\n";
            $clients{$id}{close_reason} //= 'operator_idle_timeout';
            $c->finish(1008 => 'operator idle timeout');
        }
    });
    $clients{$id}{idle_timer} = $idle_timer;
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
            if (   !$clients{$id}{authenticated}
                && time - $clients{$id}{opened_at} > $WS_UNVERIFIED_SEC )
            {
                $clients{$id}{close_reason} //= 'authentication_deadline';
                $c->finish( 1008 => 'authentication deadline' );
                return;
            }
            if ( time - $last_pong > $WS_PONG_GRACE_SEC ) {
                warn
                  "DXWEB_WS_CLOSE client=$id reason=heartbeat_timeout pong_age="
                  . ( time - $last_pong ) . "\n";
                $clients{$id}{close_reason} //= 'heartbeat_timeout';
                $c->finish( 1001 => 'heartbeat timeout' );
                return;
            }

       # Ping frames are protocol-level: browsers answer without application JS.
            my $ok = eval { $tx->send( [ 1, 0, 0, 0, 9, 'dxweb' ] ); 1 };
            if ( !$ok ) {
                warn "DXWEB_WS_PING_ERROR client=$id error="
                  . ( $@ || 'unknown' ) . "\n";
                $clients{$id}{close_reason} //= 'ping_failure';
                $c->finish( 1011 => 'ping failure' );
                return;
            }
        }
    );
    $clients{$id}{heartbeat} = $heartbeat;
    ws_send_guarded( $id, encode_json( client_status($id) ) );

    # History is replayed only after an accepted login.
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
            if ( length($octets) > $MAX_WS_MSG_BYTES ) {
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
            if (operator_idle_expired($clients{$id}, 'dxweb')) {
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
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                unless ( $state{state} eq 'ready' ) {
                    node_not_ready( $id, 'auth' );
                    return;
                }
                return if $clients{$id}{authenticated};

                # Only one in-flight authentication per browser connection.
                # Reuse the authoritative pending-request registry; a separate
                # flag could become stale after disconnect or DXS reconnect.
                return if has_pending_action( $id, 'auth' );
                unless ( $admission->auth_allowed( $clients{$id}{ip} ) ) {
                    $clients{$id}{close_reason} //= 'authentication_rate_limit';
                    $c->finish( 1008 => 'authentication rate limit' );
                    return;
                }
                my $call      = $m->{call} // '';
                my $pass      = exists $m->{password} ? $m->{password} : undef;
                my $send_auth = sub {
                    return unless $clients{$id};
                    unless ( $state{state} eq 'ready' ) {
                        node_not_ready( $id, 'auth' );
                        return;
                    }
                    return if has_pending_action( $id, 'auth' );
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
                my $settings = turnstile_settings();
                unless ($settings) { $send_auth->(); return; }
                if     ( $settings->{broken} ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'auth',
                                status => 'error',
                                error  => 'Turnstile configuration error'
                            }
                        )
                    );
                    return;
                }
                if ( $clients{$id}{turnstile_ok} ) {
                    $send_auth->();
                    return;
                }
                unless ( $turnstile_gate->reserve($id) eq 'reserved' ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'auth',
                                status => 'error',
                                error  => 'Verification busy'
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
                            $clients{$id}{turnstile_at} = time;
                            $send_auth->();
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
            if ( $t eq 'reg_request' ) {
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                unless ( $state{state} eq 'ready' ) {
                    node_not_ready( $id, 'reg_request' );
                    return;
                }
                return if has_pending_action( $id, 'reg_request' );
                my $d       = turnstile_settings();
                my $forward = sub {
                    return unless $clients{$id};
                    unless ( $state{state} eq 'ready' ) {
                        node_not_ready( $id, 'reg_request' );
                        return;
                    }
                    return if has_pending_action( $id, 'reg_request' );
                    my $call    = $m->{call}    // '';
                    my $email   = $m->{email}   // '';
                    my $name    = $m->{name}    // '';
                    my $comment = $m->{comment} // '';
                    my $locator = $m->{locator} // '';
                    my $ssids =
                      ref( $m->{ssids} ) eq 'ARRAY' ? $m->{ssids} : [];
                    dxs_request(
                        $id,
                        'reg_request',
                        {
                            type     => 'reg_request',
                            call     => $call,
                            email    => $email,
                            name     => $name,
                            comment  => $comment,
                            locator  => $locator,
                            ssids    => $ssids,
                            language => $m->{language} // 'EN',
                            ip       => $clients{$id}{ip}
                        }
                    );
                };
                unless ($d) { $forward->(); return; }
                if ( $d->{broken} ) {
                    registration_rejected( $id,
                        'Turnstile configuration error' );
                    return;
                }
                if ( $clients{$id}{turnstile_ok} ) {
                    $forward->();
                    return;
                }
                my $reservation = $turnstile_gate->reserve($id);
                if ( $reservation ne 'reserved' ) {
                    registration_rejected( $id,
                        'Verification busy; try again shortly' );
                    return;
                }
                my $token = $m->{turnstile_token} // '';
                my $verifier =
                  DXWeb::Turnstile->new( secret => $d->{secret_key} );
                $verifier->verify_async(
                    token    => $token,
                    remoteip => $clients{$id}{ip},
                    callback => sub {
                        $turnstile_gate->release($id);
                        return unless $clients{$id};
                        my ($result) = @_;
                        my $decision = DXWeb::TurnstileGate->decide($result);
                        if ( $decision eq 'allow' ) { $forward->(); return; }
                        if ( $decision eq 'needs_outage_policy' ) {

                          # Fail-open only on a classified transport/5xx outage;
                          # cap this path to one attempt per IP per 60 seconds.
                            my $ip  = $clients{$id}{ip} // '';
                            my $now = time;
                            if ( length($ip)
                                && $now - ( $outage_last_ip{$ip} // 0 ) >= 60 )
                            {
                                $outage_last_ip{$ip} = $now;
                                warn "DXWEB_TURNSTILE_DEGRADED ip=$ip\n";
                                $forward->();
                                return;
                            }
                            registration_rejected( $id,
                                'Verification service temporarily unavailable'
                            );
                            return;
                        }
                        registration_rejected( $id,
                            'Human verification failed' );
                    }
                );
                return;
            }
            if ( $t eq 'logout' ) {
                return unless $clients{$id}{authenticated};
                return if has_pending_action( $id, 'logout' );
                dxs_request(
                    $id, 'logout',
                    {
                        type       => 'user_del',
                        call       => $clients{$id}{call},
                        generation => $clients{$id}{generation}
                    }
                );
                return;
            }
            return unless $clients{$id}{authenticated};

           # Do not issue new user operations while ownership is being released.
            return if has_pending_action( $id, 'logout' );
            if ( $t eq 'command' ) {
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                my $cmd = $m->{command} // '';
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
            if ( $t eq 'profile' ) {
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                if ( has_pending_action( $id, 'profile' ) ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'profile_result',
                                status => 'error',
                                action => ( $m->{action} // 'get' ),
                                error  => 'profile_request_pending'
                            }
                        )
                    );
                    return;
                }
                my $action = $m->{action} // 'get';
                unless ( $action =~ /\A(?:get|save|password)\z/ ) {
                    ws_send_guarded(
                        $id,
                        encode_json(
                            {
                                type   => 'profile_result',
                                status => 'error',
                                action => $action,
                                error  => 'invalid_action'
                            }
                        )
                    );
                    return;
                }
                dxs_request(
                    $id,
                    'profile',
                    {
                        type             => 'profile',
                        call             => $clients{$id}{call},
                        action           => $action,
                        fields           => $m->{fields},
                        current_password => $m->{current_password},
                        new_password     => $m->{new_password}
                    }
                );
                return;
            }
            if ( $t eq 'spot' ) {
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                my $freq    = $m->{freq}    // '';
                my $dxcall  = $m->{dxcall}  // '';
                my $comment = $m->{comment} // '';
                dxs_request(
                    $id, 'spot',
                    {
                        type    => 'spot',
                        call    => $clients{$id}{call},
                        freq    => $freq,
                        dxcall  => $dxcall,
                        comment => $comment
                    }
                );
                return;
            }
            if ( $t eq 'ann' ) {
                unless ( browser_request_allowed($id) ) {
                    $clients{$id}{close_reason} //= 'too_many_pending_requests';
                    $c->finish( 1013 => 'too many pending requests' );
                    return;
                }
                my $text  = $m->{text}  // '';
                my $scope = $m->{scope} // 'local';
                dxs_request(
                    $id, 'ann',
                    {
                        type  => 'ann',
                        call  => $clients{$id}{call},
                        text  => $text,
                        scope => $scope
                    }
                );
                return;
            }
        }
    );
    $c->on(
        finish => sub {
            my ($controller, $code) = @_;
            # Reservation is released by the actual Siteverify completion.
            release_client($id, 'browser_finish', $code);
        }
    );
};

# Default standalone listener; explicit Mojolicious arguments take precedence.
if ( !@ARGV ) {
    my $host = $ENV{DXWEB_HOST} // '127.0.0.1';
    my $port = $ENV{DXWEB_PORT} // 7380;
    app->start( 'daemon', '-l', "http://$host:$port" );
}
else {
    app->start;
}
