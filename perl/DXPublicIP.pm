package DXPublicIP;
use strict;
use warnings;
use Socket qw(AF_INET AF_INET6 inet_pton inet_ntop);
use DXUtil ();

# Linux procfs route tables are kernel interfaces, not distribution command output.
# Directly connected, non-default routes supplement private intranet ranges.
# Explicit local aliases remain supported by DXUtil::alias_localhost.
my @networks;
my $published;
my $previous;
my $refreshing = 0;
my $next_refresh = 0;
my $retry_interval = 60;
my $refresh_interval = 3600;

sub _unmap_ipv4 {
    my ($ip) = @_;
    return $ip unless defined $ip;
    return $1 if $ip =~ /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/i
        && inet_pton(AF_INET, $1);
    # Also accept the hexadecimal spelling of an IPv4-mapped IPv6 address.
    if ($ip =~ /:/) {
        my $packed = inet_pton(AF_INET6, $ip);
        return inet_ntop(AF_INET, substr($packed, 12, 4))
            if defined($packed) && substr($packed, 0, 12) eq ("\0" x 10 . "\xff\xff");
    }
    return $ip;
}

sub _prefix_match {
    my ($ip, $net, $bits) = @_;
    $ip = _unmap_ipv4($ip);
    return 0 if !defined($ip) || !defined($net) || !defined($bits);
    my $family = $ip =~ /:/ ? AF_INET6 : AF_INET;
    my $a = inet_pton($family, $ip) or return 0;
    my $b = inet_pton($family, $net) or return 0;
    return 0 if length($a) != length($b) || $bits < 0 || $bits > 8 * length($a);
    my $full = int($bits / 8);
    return 0 if substr($a, 0, $full) ne substr($b, 0, $full);
    my $rem = $bits % 8;
    return 1 unless $rem;
    my $mask = (0xff << (8 - $rem)) & 0xff;
    return (ord(substr($a, $full, 1)) & $mask) == (ord(substr($b, $full, 1)) & $mask);
}

sub discover_networks {
    my @found;
    if (open my $fh, '<', '/proc/net/route') {
        <$fh>;
        while (my $line = <$fh>) {
            my @f = split /\s+/, $line;
            next unless @f >= 8 && $f[1] =~ /^[0-9a-fA-F]{8}$/ && $f[2] =~ /^[0-9a-fA-F]{8}$/
                && $f[7] =~ /^[0-9a-fA-F]{8}$/;
            next unless (hex($f[3]) & 1) && !(hex($f[3]) & 2) && hex($f[2]) == 0;
            my $mask = pack('V', hex($f[7]));
            my $bitmask = unpack('B32', $mask);
            next unless $bitmask =~ /^1*0*$/;
            my $bits = ($bitmask =~ tr/1/1/);
            next if $bits == 0;
            my $network = inet_ntop(AF_INET, pack('V', hex($f[1])));
            push @found, [$network, $bits];
        }
        close $fh;
    }
    if (open my $fh, '<', '/proc/net/ipv6_route') {
        while (my $line = <$fh>) {
            my @f = split /\s+/, $line;
            next unless @f >= 10 && $f[0] =~ /^[0-9a-fA-F]{32}$/ && $f[1] =~ /^[0-9a-fA-F]{2}$/;
            my $bits = hex($f[1]);
            next if !$bits || $bits > 128 || $f[4] !~ /^0{32}$/;
            my $net = inet_ntop(AF_INET6, pack('H*', $f[0]));
            push @found, [$net, $bits];
        }
        close $fh;
    }
    @networks = @found;
    return scalar @networks;
}

sub _set_networks_for_test { @networks = @_; }
sub networks { return map { $_->[0] . '/' . $_->[1] } @networks }
sub published { return $published }
# Only this value is the public identity of our node. The internal listener
# address and the actual addresses of connected clients have other meanings.
sub public_address { return $published // '' }

sub _canonical_public {
    my ($ip) = @_;
    return undef unless defined $ip && !ref($ip) && length($ip);
    $ip = _unmap_ipv4($ip);
    return undef unless DXUtil::is_public_ip($ip);
    my $family = $ip =~ /:/ ? AF_INET6 : AF_INET;
    my $packed = inet_pton($family, $ip);
    return defined($packed) ? inet_ntop($family, $packed) : undef;
}
sub valid_public_ip { return defined _canonical_public($_[0]) }
sub _now { return $main::systime || time }
sub _log {
    my ($message) = @_;
    eval { require DXLog; DXLog::LogDbg('publicip', $message); };
}


sub _alias_configured {
    my ($ip) = @_;
    for my $alias (@main::localhost_names) {
        return 1 if defined $alias && $ip eq $alias;
    }
    return 0;
}

sub _is_local_network_address {
    my ($lookup) = @_;
    $lookup = _unmap_ipv4($lookup);
    return 0 unless defined($lookup) && length($lookup);
    return 0 if DXUtil::is_public_ip($lookup);
    # Locally originated protocol addresses may come from routed VLANs or
    # private overlays. Do not depend on a directly connected kernel route.
    # Do not generalise this to all non-public/special-purpose addresses.
    for my $n (['10.0.0.0', 8], ['172.16.0.0', 12], ['192.168.0.0', 16],
               ['100.64.0.0', 10], ['169.254.0.0', 16],
               ['fc00::', 7], ['fe80::', 10]) {
        return 1 if _prefix_match($lookup, @$n);
    }
    # Preserve the previous behaviour for directly connected networks.
    for my $n (@networks) { return 1 if _prefix_match($lookup, @$n) }
    return 0;
}

sub _is_local_alias {
    my ($ip) = @_;
    return 0 unless defined $ip && length $ip;
    my $lookup = _unmap_ipv4($ip);
    return $lookup eq 'localhost' || $lookup eq 'ip6-localhost'
        || _prefix_match($lookup, '127.0.0.0', 8) || _prefix_match($lookup, '::1', 128)
        || _alias_configured($ip) || _alias_configured($lookup)
        || _is_local_network_address($lookup);
}

sub normalize {
    my ($ip) = @_;
    return $ip unless defined $ip && length $ip;
    my $local = _is_local_alias($ip);
    # Old advertised IP is updated only for locally-owned route objects,
    # by the caller; never globally rewrite a remote user's public address.
    return $ip unless $local;
    return $published // $ip;
}

sub normalize_owned {
    my ($ip) = @_;
    return $published if $published && defined $previous && defined $ip
        && $ip eq $previous;
    return normalize($ip);
}

sub set_explicit { return _apply($_[0]) }

# Synchronisation is independent of changes to the discovered public IP.
# Do not change the listener address or the real hostname of any client.
sub sync_consumers {
    my $ip = public_address();
    my $repaired = 0;
    if ($main::me && (!defined($main::me->{hostname}) || $main::me->{hostname} ne $ip)) {
        $main::me->{hostname} = $ip;
        ++$repaired;
    }
    if (length $ip) {
        if ($ip =~ /:/) { $main::localhost_alias_ipv6 = $ip }
        else { $main::localhost_alias_ipv4 = $ip }
    }
    if ($main::routeroot) {
        my $route_changed = 0;
        if (!defined($main::routeroot->ip) || $main::routeroot->ip ne $ip) {
            $main::routeroot->ip($ip);
            ++$route_changed;
        }
        if (length $ip) {
            my $ok = eval {
                require DXChannel;
                require Route::User;
                for my $route (Route::User::get_all()) {
                    my $chan = DXChannel::get($route->call) or next;
                    next unless $chan->is_user && _is_local_alias($chan->hostname);
                    next if ($route->ip // '') eq $ip;
                    $route->ip($ip);
                    ++$route_changed;
                }
                1;
            };
            _log('Public IP local routing synchronisation failed') unless $ok;
        }
        # Do not replay a cached own C containing the previous address.
        $main::routeroot->last_PC92C(undef) if $route_changed;
        $repaired += $route_changed;
    }
    return $repaired;
}

sub _apply {
    my ($ip) = @_;
    $ip = _canonical_public($ip);
    return 0 unless defined $ip;
    my $changed = !defined($published) || $published ne $ip;
    if ($changed) {
        $previous = $published;
        $published = $ip;
    }
    my $repaired = sync_consumers();
    if ($changed && $main::routeroot && $main::me) {
        $main::routeroot->last_PC92C(undef);
        $main::me->{next_pc92_update} = _now();
        $main::me->{next_pc92_keepalive} = _now();
    } elsif (!$changed && $repaired) {
        _log('Public IP consumers resynchronised: ' . $ip);
    }
    return $changed ? 1 : 0;
}

# Asynchronous sequential fallbacks: no curl, no disabled TLS verification.
# A failed refresh leaves the last known valid public address unchanged.
sub _refresh_done {
    my ($state, $ip, $changed) = @_;
    return if $state->{finished}++;
    $refreshing = 0;
    $next_refresh = _now() + (defined($ip) ? $refresh_interval : $retry_interval);
    sync_consumers() unless defined $ip;
    _log(defined($ip) ? 'Public IP discovery: ' . $ip . ($changed ? ' (changed)' : ' (unchanged)')
        : 'Public IP discovery failed; ' . ($published ? 'retaining ' . $published : 'public address unknown') . '; retry scheduled');
    my $done = delete $state->{done};
    delete $state->{ua};
    $done->($ip, $changed) if $done;
}

sub _refresh_next {
    my ($state) = @_;
    return if $state->{finished};
    my $url = shift @{$state->{urls}};
    return _refresh_done($state, undef, 0) unless $url;
    my $handled = 0;
    my $ok = eval {
        $state->{ua}->get($url => sub {
            my ($ua, $tx) = @_;
            return if $handled++ || $state->{finished};
            my $ip = _provider_ip($tx, $url);
            if (defined $ip) {
                # an exception here must not leave $refreshing set for ever
                my $changed = eval { _apply($ip) };
                if ($@) {
                    _log("Public IP provider $url: applying the address failed");
                    _refresh_done($state, undef, 0);
                } else {
                    _refresh_done($state, $ip, $changed);
                }
            } else { _refresh_next($state) }
        });
        1;
    };
    # A launch exception before completion is equivalent to an unavailable provider.
    unless ($ok || $handled || $state->{finished}) {
        $handled = 1;
        _log("Public IP provider $url: request launch failed");
        _refresh_next($state);
    }
}

sub refresh {
    my ($done) = @_;
    return 0 if $refreshing;
    $refreshing = 1;
    my $state = { done => $done, urls => [
        'https://api.ipify.org',
        'https://ipv4.icanhazip.com',
        'https://api64.ipify.org',
        'https://icanhazip.com',
    ] };
    my $ok = eval {
        discover_networks();
        require Mojo::UserAgent;
        $state->{ua} = Mojo::UserAgent->new;
        $state->{ua}->request_timeout(3)->connect_timeout(2)->max_redirects(0);
        1;
    };
    if ($ok) { _refresh_next($state) }
    else { _log('Public IP discovery setup failed'); _refresh_done($state, undef, 0) }
    return 1;
}

# A single periodic check uses the existing per-second loop; retries also
# work when an installation has no set/external_ip entry in its crontab.
sub poll {
    return 0 if $DXProt::disable_set_external_ip || $refreshing || _now() < $next_refresh;
    return refresh();
}

sub _provider_ip {
    my ($tx, $url) = @_;
    my $body = eval {
        my $res = $tx->result;
        $res && $res->is_success ? $res->body : undef;
    };
    unless (defined $body) {
        _log("Public IP provider $url: request or HTTP response failed");
        return undef;
    }
    $body =~ s/^\s+|\s+$//g;
    my $ip = length($body) <= 45 ? _canonical_public($body) : undef;
    _log("Public IP provider $url: response is not a public IP") unless defined $ip;
    return $ip;
}

# Startup discovery is synchronous and bounded by the individual HTTPS
# timeouts, before listeners/routing and the live IOLoop are started.
sub init_startup {
    my $ua;
    my $ok = eval {
        discover_networks();
        require Mojo::UserAgent;
        $ua = Mojo::UserAgent->new;
        $ua->request_timeout(3)->connect_timeout(2)->max_redirects(0);
        1;
    };
    if ($ok) {
        for my $url (
            'https://api.ipify.org',
            'https://ipv4.icanhazip.com',
            'https://api64.ipify.org',
            'https://icanhazip.com',
        ) {
            my $tx = eval { $ua->get($url) };
            my $ip = _provider_ip($tx, $url);
            next unless defined $ip;
            my $changed = _apply($ip);
            $next_refresh = _now() + $refresh_interval;
            _log('Public IP startup discovery: ' . $ip . ($changed ? ' (changed)' : ' (unchanged)'));
            return $ip;
        }
    } else { _log('Public IP startup discovery setup failed') }
    sync_consumers();
    $next_refresh = _now() + $retry_interval;
    _log('Public IP startup discovery failed; ' . ($published ? 'retaining ' . $published : 'public address unknown') . '; retry scheduled');
    return $published;
}

sub init {
    sync_consumers();
    require Mojo::IOLoop;
    Mojo::IOLoop->next_tick(sub { poll() });
}

# --- PC92 generation helpers (specification v0.18, section 9.3.1) ---------------------------------

# The canonical public form of an address (lower case IPv6, IPv4-mapped unwrapped), or undef when it is
# not a public unicast address. Nothing is ever invented: an unusable value gives undef.
sub canonical_public { return _canonical_public($_[0]) }

# The address an announcement of a locally connected client must carry, or undef when none can be
# determined: a client reaching us from a loopback, a LAN or a configured alias shares the public egress
# of the node (the discovered public address); a client with its own public address keeps it.
sub client_address {
    my ($real) = @_;
    return undef unless defined $real && !ref($real) && length($real);
    return length($published // '') ? $published : undef if _is_local_alias($real);
    return _canonical_public($real);
}

# RADIO is the exceptional literal of a node without direct Internet connectivity and with positive evidence
# of radio activity: no public address is known (discovered or explicit), at least one connected channel
# is AX.25 (AGW or BPQ) and no connected channel has a peer with a public address (which proves an Internet
# path). The mere availability of a radio service, or a failed discovery, is not evidence by itself.
sub radio_only {
    return 0 if length(public_address());
    my ($radio, $net) = (0, 0);
    my @chans = eval { require DXChannel; DXChannel::get_all() };
    for my $c (@chans) {
        next unless ref($c) && ref($c) ne 'HASH';
        next if defined($main::mycall) && defined($c->{call}) && $c->{call} eq $main::mycall;
        my $conn = $c->{conn};
        if (ref($conn) && defined($conn->{csort}) && $conn->{csort} eq 'ax25') { $radio = 1; next }
        my $h = $c->{hostname};
        $net = 1 if defined $h && length $h && !_is_local_alias($h) && defined _canonical_public($h);
    }
    return ($radio && !$net) ? 1 : 0;
}

# Rate limited diagnostic (once an hour per item): a new-generation node that has never obtained a public
# address and does not qualify for RADIO does not generate the PC92 packets that require it (A, C, K; spec
# v0.18 9.3.1) and says so. Discovery retries continue every 60 s through poll(), and the first valid address
# schedules those packets at once. A public address already known is kept when a later query fails.
my %diag_last;
sub diagnose_missing {
    my ($what) = @_;
    my $now = _now();
    return if defined $diag_last{$what} && $now - $diag_last{$what} < 3600;
    $diag_last{$what} = $now;
    _log("PC92 generation: no public IP for $what and no RADIO evidence; the packet is not generated; discovery retries continue");
}

# True when the origin can state its own address in a generated PC92 A, C or K: a public address (discovered
# or explicit, kept across failed queries) or the exceptional RADIO evidence. Never invents an address.
sub origin_address_known {
    my ($what) = @_;
    return 1 if length(public_address()) || radio_only();
    diagnose_missing($what);
    return 0;
}

1;
