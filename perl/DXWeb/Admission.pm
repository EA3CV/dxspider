# Per-process, bounded admission and authentication rate controls.
package DXWeb::Admission;
use strict;
use warnings;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Socket qw(AF_INET AF_INET6 inet_pton inet_ntop);
sub new {
    my ($class,%args)=@_;
    my %cfg=(max_ips=>65536,%args);
    for my $key (qw(per_ip window max_auth max_ips)) {
        die "invalid admission limit $key\n" unless defined($cfg{$key}) && !ref($cfg{$key})
            && $cfg{$key} =~ /\A[1-9][0-9]{0,8}\z/;
    }
    return bless {connections=>{},attempts=>{},%cfg},$class;
}
sub _prune {
    my ($self,$now)=@_;
    # Periodic bounded retention; no unbounded per-IP history.
    return if $now - ($self->{last_prune}//0) < 30;
    $self->{last_prune}=$now;
    for my $ip (keys %{$self->{attempts}}) {
        my $a=$self->{attempts}{$ip};
        delete $self->{attempts}{$ip} if $now-$a->{start}>$self->{window}*2;
    }
}
sub connect {
    my ($self,$ip)=@_;
    $ip=canonical_ip($ip); return 0 unless defined $ip;
    my $now=clock_gettime(CLOCK_MONOTONIC); $self->_prune($now);
    return 0 if ($self->{connections}{$ip}//0) >= $self->{per_ip};
    $self->{connections}{$ip}++;
    return 1;
}
sub disconnect {
    my ($self,$ip)=@_;
    $ip=canonical_ip($ip); return unless defined $ip;
    return unless exists $self->{connections}{$ip};
    --$self->{connections}{$ip};
    delete $self->{connections}{$ip} if $self->{connections}{$ip}<=0;
}
sub auth_allowed {
    my ($self,$ip)=@_;
    $ip=canonical_ip($ip); return 0 unless defined $ip;
    my $now=clock_gettime(CLOCK_MONOTONIC); $self->_prune($now);
    my $a=$self->{attempts}{$ip};
    # Fail closed for new keys at capacity; never evict a live throttle.
    return 0 if !$a && keys(%{$self->{attempts}}) >= $self->{max_ips};
    if (!$a || $now-$a->{start}>=$self->{window}) {
        $a=$self->{attempts}{$ip}={start=>$now,count=>0};
    }
    return 0 if $a->{count}>=$self->{max_auth};
    ++$a->{count}; return 1;
}

# Canonicalize textual aliases of the same peer, including mapped IPv4.
sub canonical_ip {
    my ($ip)=@_;
    return unless defined $ip && !ref($ip) && length($ip)<=64 && $ip =~ /\A[0-9A-Fa-f:.]+\z/;
    my $v4=inet_pton(AF_INET,$ip);
    return inet_ntop(AF_INET,$v4) if defined $v4;
    my $v6=inet_pton(AF_INET6,$ip);
    return unless defined $v6;
    return inet_ntop(AF_INET,substr($v6,12,4)) if substr($v6,0,12) eq ("\0"x10)."\xff\xff";
    return lc inet_ntop(AF_INET6,$v6);
}
sub local_proxy {
    my ($ip)=@_;
    $ip=canonical_ip($ip)//'';
    return $ip eq '127.0.0.1' || $ip eq '::1';
}
# Additional proxies must be literal addresses of the immediate TCP peer.
# Parse once at startup. Never resolve hostnames or accept ranges/wildcards.
sub parse_trusted_proxies {
    my ($raw)=@_;
    $raw //= '';
    die "Invalid DXWEB_TRUSTED_PROXIES: expected comma-separated literal IP addresses\n"
        if ref($raw) || length($raw)>8192;
    my %proxies;
    return \%proxies if $raw eq '';
    for my $item (split /,/, $raw, -1) {
        $item =~ s/\A[ \t]+|[ \t]+\z//g;
        my $ip=canonical_ip($item);
        die "Invalid DXWEB_TRUSTED_PROXIES: expected comma-separated literal IP addresses\n"
            unless defined($ip) && $ip ne '0.0.0.0' && $ip ne '::';
        die "DXWEB_TRUSTED_PROXIES: use DXWEB_TRUST_LOOPBACK_PROXY for loopback\n"
            if local_proxy($ip);
        $proxies{$ip}=1;
    }
    return \%proxies;
}
sub trusted_proxy {
    my ($remote,$trust,$proxies)=@_;
    my $ip=canonical_ip($remote);
    return 0 unless defined $ip;
    return $trust ? 1 : 0 if local_proxy($ip);
    return ref($proxies) eq 'HASH' && exists($proxies->{$ip}) ? 1 : 0;
}
sub client_ip {
    my ($remote,$real,$trust,$proxies)=@_;
    my $peer=canonical_ip($remote) // '';
    return $peer unless trusted_proxy($peer,$trust,$proxies);
    my $client=canonical_ip($real);
    # Preserve the historical local-proxy fallback. An explicitly configured
    # remote proxy must supply a usable single client IP, not a shared bucket.
    return $client // (local_proxy($peer) ? $peer : '');
}
# Parse an HTTP authority, not a general URL. Reject userinfo, path, query,
# fragment, escaped delimiters, ambiguous ports and multiple header values.
sub _authority {
    my ($authority,$scheme)=@_;
    return unless defined $authority && !ref($authority) && length($authority)<=300;
    my ($host,$port);
    if ($authority =~ /\A\[([0-9A-Fa-f:.]+)\](?::([0-9]{1,5}))?\z/) {
        ($host,$port)=($1,$2);
        my $packed=inet_pton(AF_INET6,$host);
        return unless defined $packed;
        $host='['.lc(inet_ntop(AF_INET6,$packed)).']';
    } elsif ($authority =~ /\A([A-Za-z0-9.-]+)(?::([0-9]{1,5}))?\z/) {
        ($host,$port)=(lc($1),$2);
        return if $host =~ /\.\.|\A\.|(?:\A|\.)-|-(?:\.|\z)/;
    } else { return }
    $port=($scheme eq 'https'?443:80) unless defined $port;
    return if $port<1 || $port>65535;
    return "$host:".(0+$port);
}
sub origin_allowed {
    my ($origin,$host,$secure,$remote,$forwarded,$trust,$proxies)=@_;
    return 0 unless defined $origin && !ref($origin) && length($origin)<=320;
    return 0 unless $origin =~ /\A(https?):\/\/(.+)\z/i;
    my ($scheme,$authority)=(lc($1),$2);
    my $expected=$secure?'https':'http';
    if (trusted_proxy($remote,$trust,$proxies)) {
        # Remote proxies must forward a single, explicit public scheme.
        return 0 if !local_proxy($remote) && (!defined($forwarded) || $forwarded eq '');
        if (defined $forwarded && $forwarded ne '') {
            return 0 unless !ref($forwarded) && $forwarded =~ /\Ahttps?\z/i;
            $expected=lc($forwarded);
        }
    }
    return 0 unless $scheme eq $expected;
    my $a=_authority($authority,$scheme);
    my $b=_authority($host,$scheme);
    return defined($a) && defined($b) && $a eq $b ? 1 : 0;
}
sub security_headers {
    my ($admin,$enforce)=@_;
    my $cdn=$admin?' https://cdn.jsdelivr.net':'';
    my $headers={
        'X-Content-Type-Options'=>'nosniff',
        'X-Frame-Options'=>'DENY',
        'Referrer-Policy'=>'no-referrer',
        'Content-Security-Policy'=>"frame-ancestors 'none'; object-src 'none'; base-uri 'self'; form-action 'self'",
        # Stage the remaining directives without disabling existing UI, CDN or
        # Turnstile features before browser verification. No reporting endpoint.
        'Content-Security-Policy-Report-Only'=>"default-src 'self'; script-src 'self' https://challenges.cloudflare.com$cdn; style-src 'self' 'unsafe-inline'$cdn; img-src 'self' data:; font-src 'self' data:$cdn; connect-src 'self' https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'self'",
    };
    if ($enforce) { $headers->{'Content-Security-Policy'}=delete $headers->{'Content-Security-Policy-Report-Only'}; }
    return $headers;
}
# Outgoing transport queue: reject the entire frame; never partially write a
# control message. Caller disconnects to reconcile pending ownership.
sub transport_can_write {
    my ($stream,$n,$limit,$frame_limit)=@_;
    return 0 unless $stream && $stream->can('can_write') && $stream->can('bytes_waiting');
    return 0 if $n>$frame_limit || $n>$limit || !$stream->can_write;
    return $stream->bytes_waiting+$n <= $limit ? 1 : 0;
}
# Shared session-policy schema; both services use their JSON encoder.
sub session_policy_valid {
    my ($v,$encode) = @_;
    return 0 unless ref($v) eq 'HASH' && keys(%$v) == 2;
    for my $app (qw(dxweb dxweb_admin)) {
        my $entry = $v->{$app};
        return 0 unless ref($entry) eq 'HASH' && keys(%$entry) == 2;
        return 0 unless exists($entry->{enabled});
        # JSON decoders may use different boolean classes (including
        # Types::Serialiser::Boolean). Validate the JSON value itself rather
        # than requiring a particular Perl implementation class.
        my $encoded_bool = eval { $encode->($entry->{enabled}) };
        return 0 unless defined($encoded_bool) &&
            ($encoded_bool eq 'true' || $encoded_bool eq 'false');
        return 0 unless defined($entry->{minutes}) && !ref($entry->{minutes}) &&
            "$entry->{minutes}" =~ /\A[0-9]+\z/ && $entry->{minutes} >= 1 && $entry->{minutes} <= 2147483647;
    }
    return 1;
}
# Bind async admin responses to the exact authenticated session generation.
sub session_current {
    my ($current,$original,$generation)=@_;
    return 0 unless $current && $original && $current==$original;
    return 0 unless $current->{authenticated} && ($current->{priv}//0)>=9 && !$current->{logout_pending};
    return defined($generation) && defined($current->{generation}) && "$generation" eq "$current->{generation}" ? 1 : 0;
}
# Optional external transport authentication. Only the server loads this key.
# A challenge proves possession, not confidentiality or frame integrity.
sub load_external_key {
    my ($path)=@_;
    require Fcntl;
    die "external key file must be absolute\n" unless defined($path) && $path =~ m{\A/};
    sysopen(my $fh,$path,Fcntl::O_RDONLY()|Fcntl::O_NOFOLLOW()|Fcntl::O_NONBLOCK())
        or die "cannot open external key file\n";
    my @st=stat($fh);
    die "unsafe external key file\n" unless @st && -f $fh && $st[3]==1
        && ($st[4]==0 || $st[4]==$>) && ($st[2]&0777)==0600 && $st[7]>=64 && $st[7]<=65;
    my $raw='';
    while (length($raw)<66) {
        my $n=sysread($fh,my $chunk,66-length($raw));
        next if !defined($n) && $!{EINTR};
        die "cannot read external key file\n" unless defined $n;
        last unless $n;
        $raw.=$chunk;
    }
    close $fh or die "cannot close external key file\n";
    die "invalid external key format\n" unless $raw =~ /\A([0-9a-fA-F]{64})\n?\z/;
    return pack('H*',$1);
}
sub external_challenge {
    open my $fh,'<:raw','/dev/urandom' or die "external random source unavailable\n";
    my $nonce='';
    while (length($nonce)<32) {
        my $n=sysread($fh,my $buf,32-length($nonce));
        next if !defined($n) && $!{EINTR};
        die "external random source failed\n" unless $n;
        $nonce.=$buf;
    }
    close $fh;
    return {nonce=>unpack('H*',$nonce),expires=>Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC())+30};
}
sub external_proof_ok {
    my ($challenge,$key,$proof)=@_;
    return 0 unless ref($challenge) eq 'HASH' && defined($key) && length($key)==32
        && defined($proof) && !ref($proof) && $proof =~ /\A[0-9a-f]{64}\z/
        && Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) < $challenge->{expires};
    require Digest::SHA;
    my $expected=Digest::SHA::hmac_sha256_hex("DXSpider/#WEB/webcluster/v2\0".$challenge->{nonce},$key);
    my $diff=0;
    for my $i (0..63) { $diff |= ord(substr($expected,$i,1)) ^ ord(substr($proof,$i,1)); }
    return $diff==0 ? 1 : 0;
}
1;
