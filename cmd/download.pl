#
# download a file from t'internet
#
# A build in, non-spawning, wget -Qn
#
# Copyright 2023 Dirk Koopman G1TLH
# Download validation and IPv4 retry revision 0.01
#

use strict;
use warnings;
use File::Temp qw(tempfile);
use Socket qw(AF_INET AF_INET6 inet_pton);

# Repo Kin - secondary public DXSpider download mirror.
my $kin_repo = "https://raw.githubusercontent.com/dxspider-official/download/main/";

# Explicit download candidates, not a remote directory listing.
# The IP lists are documented; the native hash names come from initial_data.
# badw_regex and badip.vpn are supported local families, not confirmed URLs.
# A missing remote file is reported and leaves the local file untouched.
# Keep repository-specific additions here. Fallback is limited to these names.
my @common_badlists = qw(
    baddx badip.global badip.torexit badip.torrelay badip.vpn
    badnode badspotter badw_regex badword
);
my %catalogue = (
    'www.dxspider.net/download/' => [@common_badlists],
    'dxspider.net/download/' => [@common_badlists],
    'dxspider.dxcluster.net/download/' => [sort @common_badlists, 'badip.curated'],
);

sub download_expand {
    my ($url) = @_;
    die "expected an HTTP or HTTPS URL\n" unless $url =~ m{\Ahttps?://[^/\s]+/[^\s]+\z}i;
    # A query string is not a glob. Only '*' in the final path component
    # is supported, to avoid confusing '?' with an HTTP query delimiter.
    my ($path) = split /[?#]/, $url, 2;
    return ([$url, undef]) unless $path =~ /\*/;
    my ($base, $pattern) = $url =~ m{\A(https?://[^/\s]+/(?:[^?#]*/)?)([A-Za-z0-9_.+*-]+)\z}i;
    die "wildcards are only supported in the filename, without query or fragment\n"
        unless defined $base && $base !~ /\*/;
    my $key = $base;
    $key =~ s{\Ahttps?://}{}i;
    $key = lc $key;
    my $names = $catalogue{$key} or die "no download catalogue for $base\n";
    my $re = quotemeta($pattern);
    $re =~ s/\\\*/.*/g;
    my @jobs = map { [$base . $_, $_] } grep { /\A$re\z/ } @$names;
    die "no catalogue entries match $pattern\n" unless @jobs;
    return @jobs;
}

# Only exact known repository paths are eligible for fallback. Arbitrary URLs
# retain the original download semantics (including empty files).
sub download_mirror_name {
    my ($url) = @_;
    my ($base, $name) = $url =~ m{\Ahttps?://([^/]+/download/)([A-Za-z0-9_.-]+)\z}i;
    return unless defined $base;
    my $names = $catalogue{lc $base} or return;
    return scalar(grep { $_ eq $name } @$names) ? $name : undef;
}

sub download_valid {
 my ($n,$s)=@_; return 0 unless length($s) && $s !~ /[\x00-\x08\x0b\x0c\x0e-\x1f]/ && $s !~ /<(?:!DOCTYPE|html|head|body)\b/i;
 if ($n =~ /^badip\./) {
  my $count=0;
  for (split /\r?\n/,$s) {
   s/^\s+|\s+$//g; next if /^(?:#|$)/;
   my ($ip,$bits)= /\A([0-9a-fA-F:.]+)(?:\/([0-9]{1,3}))?\z/;
   return 0 unless defined $ip;
   my $family = index($ip, ':') >= 0 ? AF_INET6 : AF_INET;
   return 0 unless inet_pton($family,$ip) && (!defined($bits) || $bits <= ($family == AF_INET6 ? 128 : 32));
   ++$count;
  }
  return $count>0;
 }
 if ($n eq 'badw_regex') {
  # Legacy BadWords loader treats whitespace-separated tokens literally.
  # Reject control characters and markup; require at least one token.
  return 0 if $s =~ /[<>]/;
  return scalar grep { /\S/ && !/^\s*#/ } split /\r?\n/, $s;
 }
 my $body;
 if ($s =~ /\A\s*bless\s*\(\s*\{(.*)\}\s*,\s*'DXHash'\s*\)\s*;?\s*\z/s) { $body=$1; }
 elsif ($s =~ /\A\s*\{(.*)\}\s*;?\s*\z/s) { $body=$1; }
 else { return 0; }
 my ($named,$count)=(0,0);
 while ($body =~ /\S/) {
  if ($body =~ s/\A\s*(?:name|'name')\s*=>\s*'\Q$n\E'\s*(?:,|\z)//) { return 0 if $named++; }
  elsif ($body =~ s/\A\s*(?:[A-Za-z_][A-Za-z_0-9]*|'(?:[^'\\\r\n]|\\['\\])*')\s*=>\s*(?:[0-9]+|'[0-9]+')\s*(?:,|\z)//) { ++$count; }
  else { return 0; }
 }
 return $named==1 && $count>0;
}

# CTY is a complete country table, not a generic text download. Each
# country header has eight fields and its prefix list must end with ';'.
sub download_cty_valid {
    my ($bytes) = @_;
    return 0 unless length($bytes) && $bytes !~ /[\x00-\x08\x0b\x0c\x0e-\x1f]/;
    return 0 if $bytes =~ /<(?:!DOCTYPE|html|head|body)\b/i;
    my ($countries, $in_list) = (0, 0);
    my $number = qr/[+-]?\d+(?:\.\d+)?/;
    for my $line (split /\r?\n/, $bytes) {
        $line =~ s/\s+\z//;
        next if $line =~ /^\s*(?:#|$)/;
        if (!$in_list) {
            return 0 unless $line =~ /\A[^:\s][^:]*:\s*\d+:\s*\d+:\s*[A-Z]{2}:\s*$number:\s*$number:\s*$number:\s*\*?[A-Z0-9\/]+:\z/i;
            $in_list = 1;
        } else {
            return 0 unless $line =~ /\A\s+[^\s,;]+(?:\s*,\s*[^\s,;]+)*\s*([,;])\z/;
            if ($1 eq ';') { ++$countries; $in_list = 0 }
        }
    }
    # Full CTY tables contain over 300 country/entity records (not a delta).
    return !$in_list && $countries >= 300;
}

sub download_family {
    my ($ip) = @_;
    return '' unless defined $ip && length $ip;
    $ip =~ s/%[^%]+\z//;
    return 'IPv4' if inet_pton(AF_INET, $ip);
    my $packed = inet_pton(AF_INET6, $ip);
    return '' unless defined $packed;
    return substr($packed, 0, 12) eq ("\0" x 10 . "\xff\xff") ? 'IPv4' : 'IPv6';
}

# Validate only known data formats, and reject the observed challenge even
# for generic URLs. Preserve legitimate HTML, binary and empty generic files.
sub download_content_error {
    my ($fn, $list, $type, $sample, $bytes) = @_;
    my $cty = lc($fn) eq 'cty.dat';
    my $html = $type =~ m{\A\s*(?:text/html|application/xhtml\+xml)\b}i
        || $sample =~ /\A(?:\xEF\xBB\xBF)?\s*<(?:!DOCTYPE\s+html|html|head|body)\b/i;
    my $challenge = $sample =~ /<title>\s*One moment, please\.{3}\s*<\/title>/i
        && $sample =~ /window\.location\.reload\s*\(/i;
    return 'unexpected HTML response'
        if ($html && ($list || $cty || $fn =~ /\.dat\z/i)) || $challenge;
    return "invalid CTY content: $fn" if $cty && !download_cty_valid($bytes);
    return "invalid list content: $fn" if $list && !download_valid($fn, $bytes);
    return undef;
}

# For content-length delimited or chunked transfers, do not accept a
# premature EOF just because the HTTP status is successful. Mojo may
# finish the message object on close while the content parser is unfinished.
sub download_transfer_error {
    my ($res) = @_;
    return 'unexpected partial HTTP response (206)' if $res->code == 206;
    return 'unexpected multipart response' if $res->content->is_multipart;
    my $content = $res->content;
    my $length = $res->headers->content_length;
    return 'incomplete HTTP response' if !$res->is_empty && !$content->is_finished
        && ($content->is_chunked || defined($length) || !$content->relaxed);
    return 'incomplete gzip response' if $content->auto_decompress && $content->is_compressed;
    return 'HTTP body length mismatch' if !$res->is_empty && !$content->is_chunked
        && !defined($res->headers->content_encoding) && defined($length)
        && ($length !~ /\A[0-9]+\z/ || $content->asset->size != $length);
    return undef;
}

sub download_store {
    my ($res, $fn, $validate) = @_;
    return (undef, 'invalid destination filename') unless defined($fn) && $fn =~ /\A[A-Za-z0-9][A-Za-z0-9_.+%-]*\z/;
    my $dir = $main::local_data;
    return (undef, 'local_data not initialized') unless defined($dir) && -d $dir;
    my $target = "$dir/$fn";
    return (undef, "destination is not a regular file: $fn") if -l $target || (-e $target && !-f $target);
    my ($fh, $tmp, $failure, $remote_failure);
    my $ok;
    {
        # DXDebug's global __DIE__ hook logs even caught exceptions.
        # Scope suppression to this synchronous I/O operation only.
        local $SIG{__DIE__} = 'DEFAULT';
        $ok = eval {
            ($fh, $tmp) = tempfile('.download-XXXXXXXX', DIR => $dir, UNLINK => 0);
            close $fh or die "close temporary file: $!\n";
            my $size = $res->content->asset->size;
            $res->save_to($tmp);
            die "incomplete temporary file\n" unless -f $tmp && -s $tmp == $size;
            open my $in, '<:raw', $tmp or die "read temporary file: $!\n";
            my ($sample, $bytes) = ('', '');
            if ($validate || lc($fn) eq 'cty.dat') {
                $bytes = do { local $/; <$in> // '' };
                die "incomplete validation read\n" unless length($bytes) == $size;
                $sample = substr($bytes, 0, 16384);
            } else {
                my $n = read($in, $sample, 16384);
                die "read temporary input: $!\n" unless defined($n) && $n == ($size < 16384 ? $size : 16384);
            }
            close $in or die "close temporary input: $!\n";
            $failure = download_content_error($fn, $validate,
                $res->headers->content_type // '', $sample, $bytes);
            if (defined $failure) {
                $failure .= ' (HTTP ' . $res->code . ')';
                $remote_failure = 1;
            }
            unless (defined $failure) {
                if (-e $target) {
                    my $mode = (stat($target))[2];
                    chmod($mode & 0777, $tmp) or die "chmod temporary file: $!\n";
                } else {
                    chmod(0666 & ~umask(), $tmp) or die "chmod temporary file: $!\n";
                }
                rename($tmp, $target) or die "rename temporary file: $!\n";
            }
            1;
        };
        $failure = $@ || 'download write failed' unless $ok;
    }
    unlink $tmp if defined($tmp) && -e $tmp;
    return (undef, $failure, $remote_failure) if defined $failure;
    return ($target, undef);
}

sub download_report {
    my ($state, $msg) = @_;
    LogDbg('dxcommand', $msg);
    # Cron uses the internal channel; keep its output in the native log.
    eval { $state->{self}->send($msg) } if $state->{self} != $main::me;
}

# When the URL asked for names a data file, keep that name even if the server
# redirects elsewhere. Script, page and extensionless URLs keep using the name
# at the end of the redirection.
sub download_requested_name {
    my ($url) = @_;
    my ($path) = split /[?#]/, $url, 2;
    my ($name) = $path =~ m{\Ahttps?://[^/]+/(?:.*/)?([A-Za-z0-9][A-Za-z0-9_+%-]*(?:\.[A-Za-z0-9_+%-]+)+)\z}i;
    return undef unless defined $name;
    return undef if $name =~ /\.(?:php|cgi|aspx?|jsp|s?html?)\z/i;
    return $name;
}

sub download_next {
    my ($state) = @_;
    my $job = shift @{$state->{jobs}};
    unless ($job) {
        download_report($state, "download: finished OK=$state->{ok} FAILED=$state->{failed}");
        return;
    }
    my ($url, $name, $fallback, $ipv4) = @$job;
    my $mirror_name = $fallback ? $name : download_mirror_name($url);
    $name = $mirror_name if defined $mirror_name;
    # Keep CTY validation even if a redirect changes the final URL filename.
    $name = 'cty.dat' if !defined($name) && $url =~ m{/cty\.dat(?:[?#].*)?\z}i;
    my $retry = sub {
        my ($err, $family, $remote_failure) = @_;
        $err ||= 'unknown error'; $err =~ s/[\r\n]+/ /g;
        my $via = $family ? " via $family" : '';
        if ($remote_failure && !$ipv4 && $family ne 'IPv4' && $state->{ipv4_supported}) {
            download_report($state, "download: $url failed$via ($err); retrying via IPv4");
            unshift @{$state->{jobs}}, [$url, $name, $fallback, 1];
        } elsif (!$fallback && defined $mirror_name && $remote_failure) {
            download_report($state, "download: $url failed$via ($err); trying mirror");
            unshift @{$state->{jobs}}, [$kin_repo . $mirror_name, $mirror_name, 1, 0];
        } else {
            ++$state->{failed};
            download_report($state, "download: ERROR $url$via: $err; destination not replaced");
        }
    };
    my $self = $state->{self};
    my $ua = $fallback ? ($ipv4 ? $state->{mirror_ipv4_ua} : $state->{mirror_ua})
                       : ($ipv4 ? $state->{ipv4_ua} : $state->{ua});
    my $request;
    my $started = eval {
        local $SIG{__DIE__} = 'DEFAULT';
        # Track the initial transaction, not the return value of start/get
        # or the final redirected transaction.
        $request = $ua->build_tx(GET => $url);
        $self->{$request} = {ua => $ua, tx => $request};
        $ua->start($request => sub {
            my ($agent, $tx) = @_;
            my ($target, $failure, $remote_failure);
            my $family = '';
            my $ok;
            {
                local $SIG{__DIE__} = 'DEFAULT';
                $ok = eval {
                    $family = download_family($tx->remote_address);
                    my $res = $tx->res;
                    my $err = $tx->error;
                    if ($err) {
                        $failure = $err->{message} // 'HTTP/connection error';
                        $remote_failure = 1;
                    } elsif (!$res->is_success) {
                        $failure = 'HTTP response not successful';
                        $remote_failure = 1;
                    } elsif ($ipv4 && $family ne 'IPv4') {
                        $failure = 'IPv4 connection could not be verified';
                        $remote_failure = 1;
                    } elsif (defined($failure = download_transfer_error($res))) {
                        $remote_failure = 1;
                    } else {
                        my $fn = $name // download_requested_name($url);
                        unless (defined $fn) {
                            my $path = $tx->req->url->to_abs->path;
                            ($fn) = "$path" =~ m{([^/]+)\z};
                        }
                        ($target, $failure, $remote_failure) = download_store($res, $fn, defined $mirror_name);
                    }
                    1;
                };
                $failure = $@ || 'download callback failed' unless $ok;
            }
            delete $self->{$request};
            if (defined $target && !defined $failure) {
                ++$state->{ok};
                download_report($state, "download: $target successfully downloaded"
                    . ($fallback ? " (mirror)" : "") . ($family ? " via $family" : ""));
            } else {
                $retry->($failure, $family, $remote_failure);
            }
            download_next($state);
        });
        1;
    };
    unless ($started) {
        my $err = $@ || 'request failed';
        delete $self->{$request} if defined $request;
        $retry->($err, '', 1);
        download_next($state);
    }
}

sub handle
{
    my ($self, $line) = @_;
    return (1, $self->msg('e5')) if $self->priv < 9 || $self->remotecmd;
    my $url = unpad($line // '');
    my @jobs = eval { download_expand($url) };
    if ($@) { my $err = $@; chomp $err; return (1, "download: ERROR $err") }
    my $batch = $url =~ /\*/ && defined($jobs[0][1]);
    # A total limit, generous enough for large files on slow links.
    my $ua = Mojo::UserAgent->new->insecure(1)->max_redirects(5)->request_timeout(600);
    my $mirror_ua = Mojo::UserAgent->new->insecure(0)->max_redirects(0)->request_timeout(30);
    my $state = {self => $self, ua => $ua, mirror_ua => $mirror_ua, jobs => \@jobs, batch => $batch, ok => 0, failed => 0};
    # Separate connection pools: never reuse an IPv6 connection for IPv4.
    # LocalAddr also filters pre-resolved IPv6 candidates in IO::Socket::IP.
    # The original URL (Host and TLS SNI) is preserved.
    if ($ua->can('socket_options')) {
        $state->{ipv4_ua} = Mojo::UserAgent->new->insecure(1)->max_redirects(5)
            ->request_timeout(600)->socket_options({Family => AF_INET, LocalAddr => '0.0.0.0'});
        $state->{mirror_ipv4_ua} = Mojo::UserAgent->new->insecure(0)->max_redirects(0)
            ->request_timeout(30)->socket_options({Family => AF_INET, LocalAddr => '0.0.0.0'});
        $state->{ipv4_supported} = 1;
    } else {
        download_report($state, 'download: IPv4 retry unavailable in this Mojolicious version');
    }
    my $count = scalar @jobs;
    download_next($state);
    return $batch ? (1, "download: started ($count files, result follows)") : (1);
}
