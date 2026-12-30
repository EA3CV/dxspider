#!/usr/bin/env perl

#
# DXSpider Web - Perl script
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#

use strict;
use warnings;
use FindBin;
use Cwd          qw(abs_path);
use Getopt::Long qw(GetOptions);
use File::Find;
use File::Path     qw(make_path remove_tree);
use File::Basename qw(dirname);
use File::Copy     qw(copy);
use File::Temp     qw(tempfile);
use Digest::SHA    qw(sha256_hex);
use JSON::PP;
use Fcntl qw(:flock);
use HTTP::Tiny;
use POSIX qw(strftime);
use Time::HiRes ();

# Service operations shared by install and both recovery paths.
# A missing unit is a valid stopped state, not a successful failed query.
sub command_output {
    my (@cmd) = @_;
    open my $fh, '-|', @cmd or return (undef, 0);
    local $/;
    my $out = <$fh> // '';
    my $ok = close $fh;
    return ($out, $ok ? 1 : 0);
}

# Shared configuration must remain readable after unit identity changes.
sub check_turnstile_access {
    return unless -e '/etc/dxweb/turnstile.json' || -l '/etc/dxweb/turnstile.json' || -d '/etc/dxweb';
    system($^X, "$FindBin::Bin/tools/turnstile-config.pl", '--check-access',
        '--path', '/etc/dxweb/turnstile.json') == 0
        or die "Turnstile access check failed; inspect identities and repair access from the menu\n";
}

sub service_property {
    my ($svc, $prop) = @_;
    my ($value, $ok) = command_output('systemctl', 'show',
        "--property=$prop", '--value', $svc);
    return undef unless $ok;
    chomp $value;
    return $value;
}

# Processes of a service are those in its systemd control group (the main process and any child, such as the helpers Admin starts, which
# also hold the listening socket they inherit). Anything outside that group is an external process.
my $PROC_ROOT = '/proc';
sub service_cgroup {
    my ($svc) = @_;
    my $cg = service_property($svc, 'ControlGroup') // '';
    return undef unless $cg =~ m{\A/[A-Za-z0-9_.:@\\/-]+\z} && $cg !~ m{(?:\A|/)\.\.(?:/|\z)};
    return undef unless $cg =~ m{/\Q$svc\E\z};
    return $cg;
}
sub pid_cgroup_path {
    my ($pid) = @_;
    return undef unless $pid =~ /\A[1-9]\d*\z/;
    open my $fh, '<', "$PROC_ROOT/$pid/cgroup" or return undef;
    my $path;
    while (my $l = <$fh>) { chomp $l; if ($l =~ m{\A(?:0::|\d+:name=systemd:)(/.*)\z}) { $path = $1; last } }
    close $fh;
    return $path;
}
sub pid_in_cgroup {
    my ($pid, $cg) = @_;
    my $p = pid_cgroup_path($pid);
    return 0 unless defined $p;
    return $p eq $cg || index($p, "$cg/") == 0 ? 1 : 0;
}
# True only if the service is active and every process holding this listening socket belongs to its control group.
sub service_owns_listener {
    my ($svc, $line) = @_;
    return 0 unless (service_property($svc, 'ActiveState') // '') eq 'active';
    my $main = service_property($svc, 'MainPID') // '';
    return 0 unless $main =~ /\A[1-9]\d*\z/;
    my $cg = service_cgroup($svc);
    return 0 unless defined $cg;
    my @pids = $line =~ /\bpid=(\d+)(?:,|\))/g;
    return 0 unless @pids && pid_in_cgroup($main, $cg);
    return 0 if grep { !pid_in_cgroup($_, $cg) } @pids;
    return 1;
}

sub service_stopped_or_absent {
    my ($svc) = @_;
    my $load = service_property($svc, 'LoadState') // '';
    my $state = service_property($svc, 'ActiveState') // '';
    return 0 unless ($load eq 'loaded' || $load eq 'not-found')
        && $state eq 'inactive';
    return service_has_no_jobs($svc);
}

sub service_has_no_jobs {
    my ($svc) = @_;
    my ($jobs, $ok) = command_output('systemctl', 'list-jobs', '--no-legend', '--no-pager');
    return $ok && $jobs !~ /(?:^|\s)\Q$svc\E(?:\s|$)/m;
}

sub stop_service_bounded {
    my ($svc, $seconds) = @_;
    $seconds //= 30; # New Admin units allow 20s for their own stop.
    return 1 if service_stopped_or_absent($svc);
    print STDERR "STOP REQUEST: $svc (limit ${seconds}s)\n";
    system('systemctl', '--no-block', 'stop', $svc) == 0
        or return service_stopped_or_absent($svc);
    my $deadline = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) + $seconds;
    while (Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) < $deadline) {
        return 1 if service_stopped_or_absent($svc);
        my $state = service_property($svc, 'ActiveState') // '';
        if ($state eq 'failed' && service_has_no_jobs($svc)
            && (service_property($svc, 'MainPID') // '') eq '0'
            && (service_property($svc, 'ControlPID') // '') eq '0') {
            # A failed process can remain in failed state after stop. Clear
            # that state only after verifying no job or main/control process.
            system('systemctl', 'reset-failed', $svc) == 0
                or return 0;
            return service_stopped_or_absent($svc);
        }
        select(undef, undef, undef, 0.2);
    }
    warn "STOP TIMEOUT: $svc did not reach inactive within ${seconds}s\n";
    return 0;
}

sub restore_enabled_state {
    my ($svc, $enabled) = @_;
    my $load = service_property($svc, 'LoadState') // '';
    return !$enabled && service_stopped_or_absent($svc) if $load eq 'not-found';
    return 0 unless $load eq 'loaded';
    my $current = service_property($svc, 'UnitFileState') // '';
    return 1 if ($enabled && $current eq 'enabled')
        || (!$enabled && $current eq 'disabled');
    return 0 unless system('systemctl', $enabled ? 'enable' : 'disable', $svc) == 0;
    $current = service_property($svc, 'UnitFileState') // '';
    return $enabled ? $current eq 'enabled' : $current eq 'disabled';
}

sub restore_service_state {
    my ($svc, $active, $enabled) = @_;
    return 0 unless restore_enabled_state($svc, $enabled);
    return service_stopped_or_absent($svc) unless $active;
    return system('systemctl', 'start', $svc) == 0
        && (service_property($svc, 'ActiveState') // '') eq 'active';
}

# A recovery checkpoint must not treat a failed query as an inactive unit.
sub rollback_service_state {
    my ($svc) = @_;
    my $load = service_property($svc, 'LoadState') // die "Cannot query $svc LoadState\n";
    my $state = service_property($svc, 'ActiveState') // die "Cannot query $svc ActiveState\n";
    die "Pending systemd job for $svc; retry after it completes\n" unless service_has_no_jobs($svc);
    if ($load eq 'not-found') {
        die "Unexpected state for missing unit: $svc ($state)\n" unless $state eq 'inactive';
        return (0, 0);
    }
    my $enabled = service_property($svc, 'UnitFileState') // die "Cannot query $svc UnitFileState\n";
    die "Unsupported rollback unit state: $svc ($load/$state/$enabled)\n"
        unless $load eq 'loaded' && $state =~ /\A(?:active|inactive|failed)\z/
            && $enabled =~ /\A(?:enabled|disabled)\z/;
    return ($state eq 'active' ? 1 : 0, $enabled eq 'enabled' ? 1 : 0);
}

# If a later stop fails, restore earlier active services whose stops completed.
# Do not attempt to restart the unit whose stop state is uncertain.
sub rollback_stop_services {
    my ($components, $active, $enabled, $safety) = @_;
    my @stopped;
    for my $c (@$components) {
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        my $ok = eval { stop_service_bounded($svc, 30) };
        if ($ok) { push @stopped, $c; next; }
        my $reason = $@ || 'stop did not complete';
        my @errors;
        for my $old (reverse @stopped) {
            next unless $active->{$old};
            my $previous = $old eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            my $restored = eval { restore_service_state($previous, 1, $enabled->{$old}) };
            push @errors, $previous unless $restored;
        }
        my $recovery = @errors ? ' Earlier service recovery FAILED: ' . join(', ', @errors) . '.'
            : ' Earlier completed stops restored where originally active.';
        die "ROLLBACK ABORTED: $svc ($reason); no files restored.$recovery Checkpoint: $safety\n";
    }
    return 1;
}

# A checkpoint name must never be reused, even if a stale directory remains.
sub new_checkpoint_dir {
    my ($path) = @_;
    make_path(dirname($path), { mode => 0700 });
    mkdir($path, 0700) or die "Cannot create new checkpoint $path: $!\n";
    chmod 0700, $path or die "Cannot protect checkpoint directory $path: $!\n";
}

# Drop proxies only for our own listener checks, not for other applications.
sub direct_http_get {
    my ($url) = @_;
    local %ENV = %ENV;
    delete @ENV{qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY)};
    return HTTP::Tiny->new(timeout => 5, verify_SSL => 1, max_redirect => 0,
        max_size => 65536, proxy => undef, http_proxy => undef, https_proxy => undef)->get($url);
}

sub release_version {
    my ($path) = @_;
    my $v = read_file($path);
    $v =~ s/\s+\z//;
    die "Invalid version file: $path\n" unless $v =~ /\A\d+(?:\.\d+)+\z/;
    return $v;
}

# A service can be active before it listens (Admin loads its modules and history first), so a refused connection is retried inside a
# bounded window before the installation is declared failed. The recovery path uses the same probe. A unit that stays in the failed
# state is not waited for.
my $PROBE_WAIT = 60;
my $PROBE_FAILED_MAX = 5;
sub probe_service {
    my ($svc, $url, $kind, $expected, $peer_expected) = @_;
    my $reason = 'not attempted';
    my $deadline = time + $PROBE_WAIT;
    my $failed = 0;
    for my $try (1 .. $PROBE_WAIT + 10) {
        last if $try > 1 && time > $deadline;
        sleep 1;
        if ($try > 1 && $try % 10 == 1) {
            (my $w = $reason) =~ s/[\r\n\x00-\x1f]/ /g;
            print "HEALTH WAIT: $svc not ready yet ($w); retrying\n";
        }
        my $state = service_property($svc, 'ActiveState') // 'unknown';
        $failed = $state eq 'failed' ? $failed + 1 : 0;
        last if $failed >= $PROBE_FAILED_MAX;
        if ($state ne 'active') { $reason = "service state=$state"; next; }
        my $pid = service_property($svc, 'MainPID') // '';
        unless ($pid =~ /\A[1-9]\d*\z/) { $reason = 'no MainPID'; next; }
        my $r = eval { direct_http_get($url) };
        unless ($r && $r->{success}) {
            $reason = $r ? "HTTP " . ($r->{status} // '?') . ' ' . ($r->{reason} // '') : 'HTTP client exception';
            # HTTP::Tiny 599 carries its local exception in content, not a remote body.
            $reason .= ': ' . substr($r->{content} // '', 0, 240) if $r && ($r->{status} // 0) == 599;
            next;
        }
        my $j = eval { decode_json($r->{content}) };
        unless (ref($j) eq 'HASH') { $reason = 'invalid JSON object'; next; }
        my ($running, $peer);
        if ($kind eq 'admin') { $running = $j->{version}; }
        elsif ($kind eq 'combined') {
            $running = $j->{admin}{running} if ref($j->{admin}) eq 'HASH';
            $peer = $j->{dxweb}{running} if ref($j->{dxweb}) eq 'HASH';
        } else { $running = $j->{running}; }
        unless (defined($running) && !ref($running) && $running =~ /\A\d+(?:\.\d+)+\z/
            && (!defined($expected) || $running eq $expected)) {
            $reason = 'missing or unexpected running version'; next;
        }
        if ($kind eq 'combined' && (!defined($peer) || ref($peer) || $peer !~ /\A\d+(?:\.\d+)+\z/
            || (defined($peer_expected) && $peer ne $peer_expected))) {
            $reason = 'DXWeb running version unavailable or unexpected'; next;
        }
        unless ((service_property($svc, 'MainPID') // '') eq $pid
            && (service_property($svc, 'ActiveState') // '') eq 'active') {
            $reason = 'service restarted during probe'; next;
        }
        print "HEALTH OK: $svc $url running=$running\n";
        return 0 + $r->{status};
    }
    # Do not log response bodies or arbitrary configuration values.
    $reason =~ s/[\r\n\x00-\x1f]/ /g;
    die "Health check failed: $url ($reason)\n";
}

# These helpers operate only on the simple Environment=KEY=value format
# written by the installer. A local override is never silently removed.
sub unit_env {
    my ($unit, $key) = @_;
    return undef unless defined $unit;
    my @v = $unit =~ /^Environment=\Q$key\E=([^\r\n]*)$/mg;
    die "Duplicate Environment=$key in installed unit\n" if @v > 1;
    return $v[0];
}

my @unit_dirs = (
    '/etc/systemd/system.control', '/run/systemd/system.control',
    '/run/systemd/transient',      '/etc/systemd/system',
    '/run/systemd/system',         '/usr/local/lib/systemd/system',
    '/usr/lib/systemd/system',     '/lib/systemd/system',
);

# Effective drop-ins, in the order systemd applies them. For equal file names the
# first directory wins (per search path: the unit, then its name prefixes; the
# type-wide service.d last) and the survivors apply in file name order. Disk is
# read directly, so changes not yet daemon-reloaded are included.
sub drop_in_paths {
    my ($svc) = @_;
    my @part = split /-/, $svc =~ s/\.service\z//r;
    my @names = ($svc, map { join('-', @part[0 .. $_]) . '-.service' } reverse 0 .. $#part - 1);
    my @dirs = ((map { my $p = $_; map { "$p/$_.d" } @names } @unit_dirs),
        map { "$_/service.d" } @unit_dirs);
    my %byname;
    for my $path ((map { glob("$_/*.conf") } @dirs),
        grep { m{^/} && -e } split ' ', service_property($svc, 'DropInPaths') // '')
    {
        $byname{ $path =~ s{.*/}{}r } //= $path;
    }
    # A link to /dev/null masks that file name: it shadows and contributes nothing.
    return grep { !-c $_ } map { $byname{$_} } sort keys %byname;
}

# Lines of [Service] as systemd reads them: comments skipped, backslash
# continuations joined. Each entry is [original text, logical line].
sub service_lines {
    my ($text, $source, $wanted) = @_;
    $wanted //= 'Service';
    my (@out, $raw, $logical);
    my $section = '';
    for my $line (split /\n/, $text) {
        my $comment = $line =~ /^\s*[#;]/;
        if (defined $logical) {
            $raw .= "$line\n";
            next if $comment;
        } else {
            next if $comment || $line !~ /\S/;
            if ($line =~ /^\s*\[([^]]*)\]\s*$/) { $section = $1; next; }
            ($raw, $logical) = ("$line\n", '');
        }
        if ($line =~ /\\$/) { $logical .= substr($line, 0, -1) . ' '; next; }
        push @out, [ $raw, $logical . $line ] if $section eq $wanted;
        undef $logical;
    }
    die "Unterminated line continuation in $source\n" if defined $logical;
    return @out;
}

# Standalone comment lines of one section ('' = before the first section), kept
# verbatim so that local annotations survive regeneration.
sub section_comments {
    my ($text, $wanted) = @_;
    my ($section, $continued, $out) = ('', 0, '');
    for my $line (split /\n/, $text) {
        if ($line =~ /^\s*[#;]/) { $out .= "$line\n" if $section eq $wanted && !$continued; next; }
        if (!$continued && $line =~ /^\s*\[([^]]*)\]\s*$/) { $section = $1; next; }
        $continued = $line =~ /\\$/ ? 1 : 0;
    }
    die "Unsafe comment in installed unit\n" if $out =~ /[\r\x00]/;
    return $out;
}

# Split an Environment= value as systemd does (quotes may appear inside a word).
# Returns undef for anything that cannot be read with certainty.
sub env_assignments {
    my ($value) = @_;
    my @out;
    pos($value) = 0;
    while (1) {
        $value =~ /\G\s*/gc;
        last if pos($value) >= length($value);
        $value =~ /\G((?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\\.|[^\s"'\\])+)(?=\s|\z)/gc
            or return undef;
        my $word = $1;
        $word =~ s{"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'}{$1 // $2}ge;
        if ($word =~ /\A([A-Za-z_]\w*)=(.*)\z/s) { push @out, [ $1, $2 ]; }
        elsif ($word =~ /[\\%]/) { return undef; }    # could hide a variable name
    }
    return \@out;
}

sub environment_lines {
    my ($text, $source) = @_;
    my @out;
    for (service_lines($text, $source)) {
        my ($raw, $line) = @$_;
        next unless $line =~ /^\s*Environment\s*=\s*(.*?)\s*$/;
        my $value = $1;
        # An empty assignment discards every earlier Environment= value.
        my $vars = length($value) ? env_assignments($value) : undef;
        die "Unrecognized or resetting Environment= line in $source; reconcile it first (no configuration changed)\n"
            unless $vars;
        push @out, { raw => $raw, vars => $vars,
            simple => $raw =~ /\AEnvironment=[A-Za-z_]\w*=[^\s"'\\]*\n\z/ ? 1 : 0 };
    }
    return @out;
}

sub is_trust_name { return $_[0] =~ /\ADXWEB_(?:TRUST_LOOPBACK_PROXY|TRUSTED_PROXIES)\z/ }

# Environment= lines of an installed unit that must be carried over, verbatim.
# Variables the installer rewrites are only accepted in its own simple format.
sub preserved_environment {
    my ($unit, $svc, $managed) = @_;
    my @keep;
    for my $e (environment_lines($unit, $svc)) {
        my @own = grep { $managed->{$_} || is_trust_name($_) } map { $_->[0] } @{ $e->{vars} };
        die "Unrecognized format for @own in installed $svc; use one Environment=KEY=value line per variable\n"
            if @own && !$e->{simple};
        die "Unsafe Environment line in existing $svc\n" if $e->{raw} =~ /[\r\x00]/;
        push @keep, $e->{raw} unless grep { $managed->{$_} } @own;
    }
    return @keep;
}

# Header-trust values that override the unit's own Environment= lines: drop-ins,
# then EnvironmentFile=. "unknown" names a source that cannot be verified.
sub trust_overrides {
    my ($svc, $prior) = @_;
    my (%value, @unknown);
    for my $drop (drop_in_paths($svc)) {
        die "Cannot inspect systemd drop-in $drop\n" unless -f $drop && -r $drop;
        my $text = read_file($drop);
        push @unknown, $drop
            if grep { $_->[1] =~ /^\s*(?:Pass|Unset)Environment\s*=.*DXWEB_TRUST/ } service_lines($text, $drop);
        for my $e (environment_lines($text, $drop)) {
            for (@{ $e->{vars} }) {
                my ($name, $v) = @$_;
                next unless is_trust_name($name);
                die "Unrecognized $name value in $drop; reconcile it first\n" if $v =~ /[\\%]/;
                $value{$name} = { value => $v, file => $drop };
            }
        }
    }
    for (service_lines($prior // '', $svc)) {
        my $line = $_->[1];
        push @unknown, $svc if $line =~ /^\s*(?:Pass|Unset)Environment\s*=.*DXWEB_TRUST/;
        next unless $line =~ /^\s*EnvironmentFile\s*=\s*-?(.*?)\s*$/;
        my $file = $1;
        next unless length $file;
        if ($file =~ /[*?\[%"'\\]/ || (-e $file && !(-f $file && -r $file))) { push @unknown, $file; next; }
        next unless -e $file;
        for my $entry (grep { !/^\s*[#;]/ && /DXWEB_TRUST/ } split /\n/, read_file($file)) {
            if ($entry =~ /^\s*(DXWEB_TRUST_LOOPBACK_PROXY|DXWEB_TRUSTED_PROXIES)=(["']?)([^\s"'\\]*)\2\s*$/) {
                $value{$1} = { value => $3, file => $file };
            } else { push @unknown, $file; }
        }
    }
    return (\%value, \@unknown);
}

# Decide how header trust follows the access mode. Returns the loopback value to
# write (undef: keep the unit as it is). Never edits or removes a drop-in.
sub plan_trust {
    my ($svc, $prior, $old_mode, $new_mode) = @_;
    my $want = $new_mode eq 'nginx' ? 1 : 0;
    my $changed = defined($prior) && $old_mode ne $new_mode;
    # A new unit has no earlier mode to keep: it is checked like a mode change.
    my $strict = !defined($prior) || $changed || $new_mode eq 'nginx';
    my ($drop, $unknown) = trust_overrides($svc, $prior);
    for my $source (@$unknown) {
        die "Cannot verify header trust set by $source; reconcile it first (no configuration changed)\n"
            if $strict;
        print "WARNING: cannot verify header trust set by $source for $svc\n";
    }
    if (my $d = $drop->{DXWEB_TRUST_LOOPBACK_PROXY}) {
        if ($d->{value} ne "$want") {
            die "Trust conflict in $d->{file}: DXWEB_TRUST_LOOPBACK_PROXY=$d->{value} is incompatible with $new_mode mode; reconcile it first (no configuration changed)\n"
                if $strict;
            print "WARNING: $d->{file} sets DXWEB_TRUST_LOOPBACK_PROXY=$d->{value} for $svc; recommended for $new_mode mode: $want\n";
        }
    }
    my $loopback = unit_env($prior, 'DXWEB_TRUST_LOOPBACK_PROXY');
    my $proxies = $drop->{DXWEB_TRUSTED_PROXIES}
        ? $drop->{DXWEB_TRUSTED_PROXIES}{value}
        : defined($prior) ? unit_env($prior, 'DXWEB_TRUSTED_PROXIES') : undef;
    print "WARNING: $svc keeps DXWEB_TRUSTED_PROXIES=$proxies in $new_mode mode; review that list\n"
        if $changed && defined($proxies) && $proxies =~ /\S/;
    if (!defined($prior) || $changed) {
        print "NOTICE: $svc DXWEB_TRUST_LOOPBACK_PROXY="
            . (defined($prior) ? ($loopback // 'unset') . " -> " : '') . "$want ($new_mode mode)\n";
        return $want;
    }
    my $effective = $loopback // 1;    # application default
    print "WARNING: $svc keeps DXWEB_TRUST_LOOPBACK_PROXY=", ($loopback // 'unset (1)'),
        "; recommended for $new_mode mode: $want\n"
        if !$drop->{DXWEB_TRUST_LOOPBACK_PROXY} && $effective ne "$want";
    return undef;
}

# Module names used at compile time by a Perl source. Text scan only: nothing
# from the application is loaded or executed.
sub used_modules {
    my ($path) = @_;
    my $code = read_file($path);
    $code =~ s/^__(?:END|DATA)__\b.*\z//ms;
    $code =~ s/^=[a-zA-Z].*?(?:^=cut\b[^\n]*|\z)//msg;
    return $code =~ /^[ \t]*use[ \t]+([A-Za-z_]\w*(?:::\w+)*)(?=[\s;(])/mg;
}

# Follow the modules shipped in the tree; return them and the external names.
sub application_modules {
    my ($libs, @queue) = @_;
    my (%local, %external, %done);
    while (defined(my $file = shift @queue)) {
        next if $done{$file}++;
        for my $module (used_modules($file)) {
            (my $rel = "$module.pm") =~ s{::}{/}g;
            my ($found) = grep { -f } map { "$_/$rel" } @$libs;
            if ($found) { $local{$found} = 1; push @queue, $found; }
            else        { $external{$module} = 1; }
        }
    }
    return ([sort keys %local], [sort keys %external]);
}

sub check_listener_overrides {
    my ($svc) = @_;
    for my $drop (drop_in_paths($svc)) {
        die "Cannot inspect systemd drop-in $drop\n" unless -f $drop && -r $drop;
        die "Listener override in $drop (including service identity); reconcile before using the installer\n"
            if read_file($drop) =~ /(?:HTTP_PORT|DXWEB_PORT|DXWEB_CLIENT_(?:PORT|SCHEME|HOST)|HTTP_HOST|DXWEB_HOST|DXWEB_SCHEME|DXWEB_PUBLIC_HOST|DXWEB_TLS_(?:CERT|KEY)|MOJO_REVERSE_PROXY|ExecStart|EnvironmentFile|UnsetEnvironment|^\s*(?:User|Group)\s*=)/m;
    }
}

sub set_unit_env {
    my ($unit, $key, $value) = @_;
    die "Unsafe managed environment value: $key\n"
        unless defined($value) && $value =~ /\A[A-Za-z0-9_.:\/-]+\z/;
    my $previous = unit_env($unit, $key);
    if (defined $previous) {
        $unit =~ s/^Environment=\Q$key\E=[^\r\n]*$/Environment=$key=$value/m;
    } else {
        die "Cannot locate [Service] in installed unit\n"
            unless $unit =~ s/^\[Service\]$/[Service]\nEnvironment=$key=$value/m;
    }
    return $unit;
}

# [Unit] directives added by the administrator (After=, Requires=, ...), to be
# carried over when the unit is regenerated. Description= and the installer's
# own After= line are written by the installer itself.
sub extra_unit_lines
{
    my ($unit) = @_;
    my ($out, $in_unit, $continued) = ('', 0, 0);
    for my $line ( split /\n/, $unit ) {
        if ($continued) {
            $out .= "$line\n";
        }
        elsif ( $line =~ /^\[([^]]+)\]$/ ) {
            $in_unit = ( $1 eq 'Unit' );
            next;
        }
        elsif ($in_unit
            && $line =~ /^\s*[A-Za-z][A-Za-z0-9]*\s*=/
            && $line !~ /^\s*Description\s*=/
            && $line ne 'After=network.target' )
        {
            die "Unsafe unit directive\n" if $line =~ /[\r\x00]/;
            $out .= "$line\n";
        }
        else { next }
        $continued = $line =~ /\\$/ ? 1 : 0;
    }
    return $out;
}

sub service_diagnostics {
    my ($svc) = @_;
    warn "SERVICE DIAGNOSTICS (before recovery): $svc\n";
    system('systemctl', 'show', '-p', 'LoadState', '-p', 'ActiveState', '-p', 'SubState',
        '-p', 'Result', '-p', 'MainPID', '-p', 'ExecMainStatus', $svc);
    system('journalctl', '-u', $svc, '-n', '30', '--no-pager');
}

# The menu and the engine must resolve the same accounts. Never guess a
# username from a directory name. Existing selected web units take priority.
sub identity_from_unit {
    my ($text, $source) = @_;
    my ($u) = $text =~ /^User=([^\s#]+)\s*$/m;
    my ($g) = $text =~ /^Group=([^\s#]+)\s*$/m;
    return {user => $u, group => $g, source => $source};
}

sub resolve_identity {
    my ($units, $components) = @_;
    my %records;
    for my $c (qw(dxweb admin)) {
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        $records{$c} = exists($units->{$c})
            ? identity_from_unit($units->{$c}, $svc)
            : {source => 'not installed'};
    }
    my $spider = {source => 'not detected'};
    # Prefer the effective DXSpider service identity, including drop-ins.
    if ((service_property('dxspider.service', 'LoadState') // '') eq 'loaded') {
        my $u = service_property('dxspider.service', 'User');
        my $g = service_property('dxspider.service', 'Group');
        if (defined($u) && length($u)) {
            # systemd defaults to the account's primary group when Group is empty.
            if (!defined($g) || !length($g)) {
                my @pw = getpwnam($u);
                $g = @pw ? getgrgid($pw[3]) : undef;
            }
            $spider = {user => $u, group => $g, source => 'dxspider.service (effective systemd settings)'};
        }
    }
    if (!defined($spider->{user}) || !defined($spider->{group})) {
        for my $path ('/etc/systemd/system/dxspider.service',
                      '/lib/systemd/system/dxspider.service',
                      '/usr/lib/systemd/system/dxspider.service') {
            next unless -f $path;
            $spider = identity_from_unit(read_file($path), 'dxspider.service (unit file)');
            last; # do not mix settings from a shadowed vendor unit
        }
    }
    $records{spider} = $spider;
    my %result = (records => \%records, conflict => 0);
    for my $field (qw(user group)) {
        my %found;
        for my $c (@$components) {
            my $v = $records{$c}{$field};
            push @{$found{$v}}, $records{$c}{source} if defined($v) && length($v);
        }
        if (keys(%found) > 1) { $result{conflict} = 1; next; }
        if (keys(%found) == 1) {
            my ($value) = keys %found;
            $result{$field} = $value;
            $result{"${field}_source"} = join(', ', @{$found{$value}});
        } else {
            $result{$field} = $spider->{$field};
            $result{"${field}_source"} = $spider->{source};
        }
    }
    $result{usable} = !$result{conflict}
        && defined($result{user}) && defined($result{group})
        && $result{user} =~ /\A[a-z_][a-z0-9_-]*\z/
        && $result{group} =~ /\A[a-z_][a-z0-9_-]*\z/
        && defined(getpwnam($result{user})) && defined(getgrnam($result{group})) ? 1 : 0;
    return \%result;
}

# Choose IPv4 addresses on the preferred default-route interface, not every
# address reported by hostname -I (which includes container-only networks).
# If no usable default route exists, show eligible LAN interfaces, labeled.
sub access_addresses {
    my ($route_json, $route_ok) = command_output('ip', '-j', '-4', 'route', 'show', 'default');
    my ($addr_json, $addr_ok) = command_output('ip', '-j', '-d', '-4', 'addr', 'show', 'scope', 'global');
    return () unless $addr_ok;
    my $routes = $route_ok ? eval { decode_json($route_json) } : [];
    my $links = eval { decode_json($addr_json) };
    return () unless ref($links) eq 'ARRAY';
    $routes = [] unless ref($routes) eq 'ARRAY';
    my %eligible;
    for my $link (@$links) {
        next unless ref($link) eq 'HASH';
        my $name = $link->{ifname} // '';
        my $kind = ref($link->{linkinfo}) eq 'HASH' ? ($link->{linkinfo}{info_kind} // '') : '';
        next unless $name =~ /\A[A-Za-z0-9_.:-]+\z/;
        next if $name =~ /\A(?:lo\z|docker|br-[0-9a-f]{12}\z|veth|virbr|cni|flannel|cali|podman|lxcbr)/i;
        next if $kind =~ /\A(?:veth|dummy|ifb|vxlan|geneve|tun|tap)\z/;
        next unless ref($link->{flags}) eq 'ARRAY' && grep { $_ eq 'UP' } @{$link->{flags}};
        for my $a (@{$link->{addr_info} // []}) {
            next unless ref($a) eq 'HASH' && ($a->{family} // '') eq 'inet' && ($a->{scope} // '') eq 'global';
            my $ip = $a->{local} // '';
            next unless $ip =~ /\A(?:[0-9]{1,3}\.){3}[0-9]{1,3}\z/ && !($ip =~ /^(?:127\.|169\.254\.|0\.)/);
            next if grep { $_ > 255 } split /\./, $ip;
            push @{$eligible{$name}}, $ip;
        }
    }
    my @default = sort { ($a->{metric} // 0) <=> ($b->{metric} // 0) }
        grep { ref($_) eq 'HASH' && defined($_->{dev}) && exists $eligible{$_->{dev}} } @$routes;
    if (@default) {
        my $r = $default[0];
        my @ips = @{$eligible{$r->{dev}}};
        my $ip = $r->{prefsrc};
        $ip = $ips[0] unless defined($ip) && grep { $_ eq $ip } @ips;
        return ({ip => $ip, interface => $r->{dev}});
    }
    return map { my $dev = $_; map {{ip => $_, interface => $dev}} @{$eligible{$dev}} } sort keys %eligible;
}

my %o = (
    root       => '/spider',
    perl       => '/usr/bin/perl',
    components => 'both',
    mode       => 'direct',
    scheme     => 'http',
    action     => 'plan',
    backup_dir => '/var/backups/dxweb-installer'
);
GetOptions(
    'web-port=s'   => \$o{web_port},
    'admin-port=s' => \$o{admin_port},
    'root=s'       => \$o{root},
    'perl=s'       => \$o{perl},
    'components=s' => \$o{components},
    'mode=s'       => \$o{mode},
    'scheme=s'     => \$o{scheme},
    'action=s'     => \$o{action},
    'hostname=s'   => \$o{hostname},
    'cert=s'       => \$o{cert},
    'key=s'        => \$o{key},
    'backup-dir=s' => \$o{backup_dir},
    'apply'        => \$o{apply},
    'user=s'       => \$o{user},
    'group=s'      => \$o{group},
    'backup=s'     => \$o{backup},
    'help'         => \$o{help}
) or die "Invalid options\n";
if ( $o{help} ) {
    print <<'HELP';
DXWeb Installer v0.60
  --action plan|install|rollback|status|defaults    Default: plan
  --root /spider                    Installation root
  --perl /usr/bin/perl              Perl interpreter for the services (absolute path)
  --components dxweb|admin|both     Default: both
  --mode direct|nginx               Default: direct
  --scheme http|https               Default: http
  --web-port PORT --admin-port PORT  Public ports; preserve existing or 7380/7381
  --hostname NAME --cert FILE --key FILE   TLS parameters
  --user USER --group GROUP         Optional service identity
  --backup-dir DIR                  Backup base directory
  --backup DIR                      Required for --action rollback
  --apply                           Required for installation or rollback
  --help                            This help
  --action status                   Read-only systemd status (no root needed)
  --action defaults                 Read-only JSON of proposed ports and identities
Examples:
  perl dxweb/dxweb-manager.pl --action plan --root /spider --components both --mode direct --scheme http
  perl dxweb/dxweb-manager.pl --action install --root /spider --components both --mode direct --scheme http --apply
  perl dxweb/dxweb-manager.pl --action rollback --backup /var/backups/dxweb-installer/TRANSACTION --apply
HELP
    exit 0;
}

# Read-only operational status. Never creates a transaction, changes a unit,
# probes through Nginx, or requires elevated privileges.
if ( $o{action} eq 'status' ) {
    die "--components must be dxweb, admin or both\n"
      unless $o{components} =~ /\A(?:dxweb|admin|both)\z/;
    my @check =
      $o{components} eq 'both' ? ( 'dxweb', 'admin' ) : ( $o{components} );
    my $failed = 0;
    for my $c (@check) {
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        my $active =
          system( 'systemctl', 'is-active', '--quiet', $svc ) == 0
          ? 'active'
          : 'inactive';
        my $enabled =
          system( 'systemctl', 'is-enabled', '--quiet', $svc ) == 0
          ? 'enabled'
          : 'not-enabled';
        print "SERVICE $svc active=$active enabled=$enabled\n";
        $failed++ if $active ne 'active';
    }
    print "STATUS ", ( $failed ? 'DEGRADED' : 'OK' ), "\n";
    exit( $failed ? 1 : 0 );
}
if ( $o{action} eq 'rollback' ) {
    die "--backup requires an absolute directory\n"
      unless defined( $o{backup} )
      && $o{backup} =~ m{^/[A-Za-z0-9_./-]+$}
      && $o{backup} !~ m{(?:^|/)\.\.(?:/|$)};
    die "Root required\n" unless $> == 0;
    my $lock;
    if ($o{apply}) {
        open $lock, '>>', '/run/lock/dxweb-installer.lock'
          or die "Cannot lock: $!";
        flock($lock, LOCK_EX | LOCK_NB) or die "Installer already running\n";
    }
    my $manifest_path = "$o{backup}/manifest.json";
    die "Invalid backup directory\n"
      if -l $o{backup}
      || !-d $o{backup}
      || -l $manifest_path
      || !-f $manifest_path;
    my $m = decode_json( read_file($manifest_path) );
    die "Unsupported manifest\n"
      unless ref($m) eq 'HASH'
      && ( $m->{format} // '' ) eq 'dxweb-transaction-v1'
      && ref( $m->{journal} ) eq 'ARRAY'
      && ref( $m->{initial_active} ) eq 'HASH'
      && ref( $m->{initial_enabled} ) eq 'HASH';
    die "Empty rollback journal\n" unless @{ $m->{journal} } || $m->{nginx_link_created};

    # Older transactions did not record root; they were valid only for /spider.
    # New transactions bind every application destination to their actual root.
    my $transaction_root = defined( $m->{root} ) ? $m->{root} : '/spider';

    # Resolve legacy /spider aliases to their real installation tree.
    # Never follow a symlink for a journal file or its intermediate children.
    my $resolved_transaction_root = abs_path($transaction_root);
    die "Missing transaction root\n"
      unless defined($resolved_transaction_root)
      && -d $resolved_transaction_root;
    die "Unsafe transaction root\n"
      unless !ref($transaction_root)
      && $transaction_root =~ m{\A/[A-Za-z0-9_./-]+\z}
      && $transaction_root !~ m{(?:^|/)\.{1,2}(?:/|$)}
      && $transaction_root ne '/'
      && $transaction_root !~ m{/$};

    my ( %affected, %seen );
    my $nginx_config = 0;
    for my $e ( @{ $m->{journal} } ) {
        die "Invalid journal entry\n" unless ref($e) eq 'HASH';
        my $dest = $e->{dest} // '';
        die "Unsafe rollback destination: $dest\n"
          unless $dest =~
          m{^\Q$transaction_root\E/(?:dxweb|dxweb-admin)/[A-Za-z0-9_./-]+$}
          || $dest =~ m{^/etc/systemd/system/(?:dxweb|dxweb-admin)\.service$}
          || $dest eq '/etc/nginx/sites-available/dxweb-installer.conf';
        die "Traversal in destination\n" if $dest =~ m{(?:^|/)\.{1,2}(?:/|$)};
        die "Duplicate rollback destination\n" if $seen{$dest}++;
        if ( $dest =~ m{^\Q$transaction_root\E/(dxweb|dxweb-admin)/(.+)$} ) {
            my ( $component, $relative ) = ( $1, $2 );
            die "Unsafe symlink component\n"
              if -l "$resolved_transaction_root/$component";
            $dest = "$resolved_transaction_root/$component/$relative";
            $e->{dest} = $dest;
        }
        my $dir = dirname($dest);
        while ( $dir ne '/' ) {
            die "Symlink parent: $dir\n" if -l $dir;
            $dir = dirname($dir);
        }
        die "Symlink destination\n"    if -l $dest;
        die "Nonregular destination\n" if -e $dest && !-f $dest;
        die "Invalid existed flag\n" unless JSON::PP::is_bool( $e->{existed} );
        for my $k (qw(uid gid mode)) {
            die "Invalid $k\n"
              unless defined( $e->{$k} )
              && !ref( $e->{$k} )
              && $e->{$k} =~ /\A\d+\z/;
        }
        die "Invalid mode\n" if $e->{mode} > 07777;
        if ( $e->{existed} ) {
            my $b = $e->{backup} // '';
            die "Unsafe backup reference\n"
              unless $b =~ m{^\Q$o{backup}\E/[0-9]+\.bak$} && -f $b && !-l $b;
            die "Unreadable backup\n" unless -r $b;
        }
        else { die "Unexpected backup reference\n" if defined $e->{backup}; }
        $affected{dxweb} = 1
          if $dest =~ m{^\Q$resolved_transaction_root\E/dxweb/|/dxweb\.service$};
        $affected{admin} = 1
          if $dest =~
          m{^\Q$resolved_transaction_root\E/dxweb-admin/|/dxweb-admin\.service$};
        $nginx_config = 1
          if $dest eq '/etc/nginx/sites-available/dxweb-installer.conf';
    }
    # New manifests record selected services even when only the proxy changed.
    if (exists $m->{components}) {
        die "Invalid manifest components\n" unless ref($m->{components}) eq 'ARRAY'
            && @{ $m->{components} } && @{ $m->{components} } <= 2;
        for my $c (@{ $m->{components} }) {
            die "Invalid manifest component\n" unless defined($c) && !ref($c) && $c =~ /\A(?:dxweb|admin)\z/;
            $affected{$c} = 1;
        }
    } elsif ($nginx_config || $m->{nginx_link_created}) {
        # Legacy manifests have initial state for all selected components.
        for my $c (qw(dxweb admin)) { $affected{$c} = 1 if exists $m->{initial_active}{$c}; }
    }
    $nginx_config = 1 if $m->{nginx_link_created};
    for my $c ( keys %affected ) {
        for my $key (qw(initial_active initial_enabled)) {
            die "Missing or invalid $key for $c\n"
              unless defined( $m->{$key}{$c} )
              && ( $m->{$key}{$c} eq '0' || $m->{$key}{$c} eq '1' );
        }
    }
    my $link              = '/etc/nginx/sites-enabled/dxweb-installer.conf';
    my $remove_nginx_link = $nginx_config && $m->{nginx_link_created};
    if ($remove_nginx_link) {
        if (!-e $link && !-l $link) { $remove_nginx_link = 0; }
        else {
            die "Unexpected Nginx link; refusing removal\n"
                unless -l $link && readlink($link) eq '/etc/nginx/sites-available/dxweb-installer.conf';
        }
    }
    print "ROLLBACK PLAN: $o{backup}\n";
    print "RESTORE $_->{dest}\n" for reverse @{ $m->{journal} };
    print "REMOVE NGINX LINK $link\n" if $remove_nginx_link;
    print "SERVICE STATE: $_ "
      . ( $m->{initial_active}{$_}  ? 'active'  : 'stopped' ) . ", "
      . ( $m->{initial_enabled}{$_} ? 'enabled' : 'disabled' ) . "\n"
      for sort keys %affected;
    if ( !$o{apply} ) { print "DRY RUN: add --apply to restore.\n"; exit 0; }

    # A durable checkpoint protects the state found NOW, not the state saved by
    # the original installation. Never overwrite the original transaction.
    my $stamp  = strftime( '%Y%m%d-%H%M%S', localtime ) . "-$$";
    my $safety = "$o{backup_dir}/rollback-safety-$stamp";
    new_checkpoint_dir($safety);
    my ( @checkpoint, %now_active, %now_enabled );
    for my $c ( keys %affected ) {
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        ($now_active{$c}, $now_enabled{$c}) = rollback_service_state($svc);
    }
    for my $e ( @{ $m->{journal} } ) {
        my $d      = $e->{dest};
        my $exists = -e $d;
        my @st     = $exists ? stat($d) : ();
        my $cp     = {
            dest    => $d,
            existed => $exists ? JSON::PP::true     : JSON::PP::false,
            mode    => $exists ? ( $st[2] & 07777 ) : 0644,
            uid     => $exists ? $st[4]             : 0,
            gid     => $exists ? $st[5]             : 0
        };
        if ($exists) {
            my $f = "$safety/" . scalar(@checkpoint) . '.bak';
            write_atomic( $f, read_file($d), 0600, 0, 0 );
            $cp->{backup} = $f;
        }
        push @checkpoint, $cp;
    }
    my $link_was_present = -l $link ? readlink($link) : undef;
    write_atomic(
        "$safety/manifest.json",
        JSON::PP->new->canonical->pretty->encode(
            {
                format            => 'dxweb-rollback-safety-v1',
                journal           => \@checkpoint,
                initial_active    => \%now_active,
                initial_enabled   => \%now_enabled,
                nginx_link_target => $link_was_present
            }
        ),
        0600, 0, 0
    );

    # No journal mutation yet. Restore earlier active services if a later stop fails.
    rollback_stop_services([sort keys %affected], \%now_active, \%now_enabled, $safety);
    my $ok = eval {
        for my $e (@{ $m->{journal} }) {
            next if $e->{existed};
            next unless $e->{dest} =~ m{^/etc/systemd/system/(dxweb(?:-admin)?\.service)$};
            restore_enabled_state($1, 0) or die "Cannot disable $1 before removing unit\n";
        }
        for my $e ( reverse @{ $m->{journal} } ) {
            if ( $e->{existed} ) {
                write_atomic( $e->{dest}, read_file( $e->{backup} ),
                    $e->{mode}, $e->{uid}, $e->{gid} );
            }
            elsif ( -e $e->{dest} ) {
                unlink $e->{dest} or die "Cannot unlink $e->{dest}: $!\n";
            }
        }
        if ($remove_nginx_link) {
            unlink $link or die "Cannot remove Nginx link: $!\n";
        }
        system( 'systemctl', 'daemon-reload' ) == 0
          or die "daemon-reload failed\n";
        check_turnstile_access();
        if ($nginx_config) {
            system( 'nginx', '-t' ) == 0
              or die "Nginx configuration invalid after restore\n";
            system( 'systemctl', 'reload', 'nginx' ) == 0
              or die "Nginx reload failed\n";
        }
        for my $c ( keys %affected ) {
            my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            restore_service_state($svc, $m->{initial_active}{$c}, $m->{initial_enabled}{$c})
              or die "Cannot restore service state for $svc\n";
        }
        1;
    };
    if ( !$ok ) {
        my $err = $@ || 'Unknown rollback failure';
        warn "ROLLBACK FAILED: $err";
        for my $c ( keys %affected ) {
            my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            stop_service_bounded( $svc, 30 ) or die
                "SAFETY RESTORE ABORTED: $svc not stopped; checkpoint: $safety\n";
        }
        for my $e (@checkpoint) {
            next if $e->{existed};
            next unless $e->{dest} =~ m{^/etc/systemd/system/(dxweb(?:-admin)?\.service)$};
            restore_enabled_state($1, 0) or die "SAFETY RESTORE ABORTED: cannot disable $1; checkpoint: $safety\n";
        }
        for my $e ( reverse @checkpoint ) {
            eval {
                if ( $e->{existed} ) {
                    write_atomic( $e->{dest}, read_file( $e->{backup} ),
                        $e->{mode}, $e->{uid}, $e->{gid} );
                }
                elsif ( -e $e->{dest} ) {
                    unlink $e->{dest} or die "unlink: $!";
                }
            };
            warn "SAFETY RESTORE FILE ERROR: $@" if $@;
        }
        if (   $remove_nginx_link
            && defined($link_was_present)
            && !-e $link
            && !-l $link )
        {
            symlink( $link_was_present, $link )
              or warn "SAFETY NGINX LINK ERROR: $!\n";
        }
        system( 'systemctl', 'daemon-reload' );
        if ( $nginx_config && system( 'nginx', '-t' ) == 0 ) {
            system( 'systemctl', 'reload', 'nginx' );
        }
        for my $c ( keys %affected ) {
            my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            restore_service_state($svc, $now_active{$c}, $now_enabled{$c})
                or warn "SAFETY RESTORE STATE ERROR: $svc\n";
        }
        die
"Rollback failed; safety restoration attempted. Inspect services. Checkpoint: $safety\n";
    }
    print "ROLLBACK OK: $o{backup}\nSAFETY CHECKPOINT: $safety\n";
    exit 0;
}
$o{root} =~ m{^/[A-Za-z0-9_./-]+$} && $o{root} !~ m{(?:^|/)\.\.(?:/|$)}
  or die "Unsafe root\n";
$o{mode}            =~ /^(direct|nginx)$/
  && $o{scheme}     =~ /^(http|https)$/
  && $o{components} =~ /^(both|dxweb|admin)$/
  or die "Invalid mode/scheme/components\n";
$o{action} =~ /^(plan|install|defaults)$/ or die "Invalid action\n";
$o{perl} =~ m{^/[A-Za-z0-9_./+-]+$} && $o{perl} !~ m{(?:^|/)\.\.(?:/|$)}
  or die "Unsafe --perl\n";
-x $o{perl} && !-d $o{perl} or die "--perl is not an executable file: $o{perl}\n";
my @components =
  $o{components} eq 'both' ? qw(dxweb admin) : ( $o{components} );
my $nginx   = $o{mode} eq 'nginx';
my $backend = $nginx ? 'http' : $o{scheme};
# In proxy mode the private loopback listeners retain their established ports.
my %default_port = (dxweb => 7380, admin => 7381);
my %private_port = (dxweb => 7480, admin => 7481);
my %prior_unit;
my %prior_port;
my %prior_mode;
my %prior_nginx;
my %public_port;
my %port_source;
my %selected = map { $_ => 1 } @components;
# Serialize all applying installers before inspecting the current configuration.
# Planning remains strictly read-only.
my $lock;
if ($o{action} eq 'install' && $o{apply}) {
    die "Root required\n" unless $> == 0;
    open $lock, '>>', '/run/lock/dxweb-installer.lock' or die "Cannot lock: $!";
    flock($lock, LOCK_EX | LOCK_NB) or die "Installer already running\n";
}
for my $c (qw(dxweb admin)) {
    my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
    my $path = "/etc/systemd/system/$svc";
    next unless -f $path;
    $prior_unit{$c} = read_file($path);
    my $var = $c eq 'dxweb' ? 'HTTP_PORT' : 'DXWEB_PORT';
    $prior_port{$c} = unit_env($prior_unit{$c}, $var);
    if (defined $prior_port{$c}) {
        die "Unsupported installed listener port for $svc\n"
            unless $prior_port{$c} =~ /\A[0-9]{1,5}\z/ && $prior_port{$c} > 0 && $prior_port{$c} < 65536;
        $prior_port{$c} = 0 + $prior_port{$c};
    }
    $prior_mode{$c} = (unit_env($prior_unit{$c}, 'MOJO_REVERSE_PROXY') // '') eq '1' ? 'nginx' : 'direct';
    # Also inspect the peer, since its listener contributes to collision checks
    # and Admin's version endpoint. Unsupported overrides are left untouched.
    check_listener_overrides($svc);

}
my $proxy_path = '/etc/nginx/sites-available/dxweb-installer.conf';
%prior_nginx = validate_managed_nginx(read_file($proxy_path)) if $nginx && -f $proxy_path;
for my $c (qw(dxweb admin)) {
    my $arg = $c eq 'dxweb' ? 'web_port' : 'admin_port';
    die "--" . ($c eq 'dxweb' ? 'web-port' : 'admin-port') . " requires the selected component\n"
        if defined($o{$arg}) && !$selected{$c};
    my $old = $prior_port{$c};
    if (exists $prior_nginx{$c}) {
        ($old) = $prior_nginx{$c} =~ /^listen (\d+)/m;
    } elsif ($nginx && ($prior_mode{$c} // '') eq 'nginx') {
        $old = undef;
    }
    $port_source{$c} = defined($o{$arg}) ? 'explicit' : defined($old) ? 'existing configuration' : 'default for selected access mode';
    my $p = $o{$arg} // $old // $default_port{$c};
    die "Invalid port for $c: $p (expected 1..65535)\n"
        unless $p =~ /\A[0-9]{1,5}\z/ && $p >= 1 && $p <= 65535;
    $public_port{$c} = 0 + $p;
}
# Discovery deliberately stops before port collision, TLS and application
# preflight: the user can still choose different values. No files are changed.
if ($o{action} eq 'defaults') {
    my $identity = resolve_identity(\%prior_unit, \@components);
    print JSON::PP->new->canonical->encode({ports => {map { $_ => {
        value => $public_port{$_}, source => $port_source{$_} } } @components},
        identity => $identity}), "\n";
    exit 0;
}
my ($wp, $ap) = map { $selected{$_} ? ($nginx ? $private_port{$_} : $public_port{$_})
    : ($prior_port{$_} // $default_port{$_}) } qw(dxweb admin);
my %claimed;
for my $c (qw(dxweb admin)) {
    next unless $selected{$c} || exists $prior_unit{$c} || exists $prior_nginx{$c};
    my $port = $c eq 'dxweb' ? $wp : $ap;
    my @ports = ($port);
    push @ports, $public_port{$c} if ($selected{$c} && $nginx) || (!$selected{$c} && exists $prior_nginx{$c});
    for my $p (@ports) {
        die "Port conflict: $p ($claimed{$p} and $c)\n" if exists $claimed{$p};
        $claimed{$p} = $c;
    }
}
# /spider is commonly a symlink to /home/sysop/spider. Resolve it once
# and use the real path consistently in units, manifests and backups.
my $requested_root = $o{root};
my $resolved_root  = abs_path($requested_root);
die "Installation root does not exist\n"
  unless defined($resolved_root) && -d $resolved_root;
die "Unsafe resolved root\n"
  unless $resolved_root =~ m{\A/[A-Za-z0-9_./-]+\z}
  && $resolved_root !~ m{(?:^|/)\.{1,2}(?:/|$)}
  && $resolved_root ne '/';
$o{root} = $resolved_root;
my $src = $o{root};

# Applications are tracked by Git; never copy or rewrite them in place.
for my $c (@components) {
    my $folder = $c eq 'dxweb' ? 'dxweb' : 'dxweb-admin';
    -d "$src/$folder" or die "Missing component directory: $src/$folder\n";
}
my $ssl = $o{scheme} eq 'https';
die "Invalid hostname\n" if defined($o{hostname}) && $o{hostname} !~ /\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/;
if ($ssl) {
    for my $k (qw(cert key)) {
        die "--$k must be an existing regular file\n"
          unless defined( $o{$k} )
          && $o{$k} =~ m{^/}
          && -f $o{$k}
          && !-l $o{$k};
    }
    system( 'openssl', 'x509', '-in', $o{cert}, '-noout', '-checkend', '0' ) ==
      0
      or die "Certificate expired or invalid\n";
    my $cert_pub =
      openssl_output( 'x509', '-in', $o{cert}, '-pubkey', '-noout' );
    my $key_pub = openssl_output( 'pkey', '-in', $o{key}, '-pubout' );
    die "TLS key does not match certificate\n"
      unless $cert_pub && $cert_pub eq $key_pub;
    die "--hostname required for HTTPS\n"
      unless ( $o{hostname} // '' ) =~ /\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/;
    system( 'openssl', 'x509', '-in', $o{cert}, '-noout', '-checkhost',
        $o{hostname} ) == 0
      or die "Certificate does not cover hostname\n";
}

# Use the same read-only resolver as the menu's defaults query.
my $identity = resolve_identity(\%prior_unit, \@components);
die "Conflicting installed service identities; supply --user and --group explicitly\n"
    if $identity->{conflict} && !(defined($o{user}) && defined($o{group}));
my $username  = $o{user}  // $identity->{user};
my $groupname = $o{group} // $identity->{group};
die "Cannot determine DXSpider user/group; supply --user and --group explicitly\n"
    unless defined($username) && defined($groupname);

for my $name ( $username, $groupname ) {
    die "Unsafe account name\n" unless $name =~ /\A[a-z_][a-z0-9_-]*\z/;
}
my @uid = getpwnam($username);
my @gid = getgrnam($groupname);
die "Service user/group missing: $username/$groupname\n" unless @uid && @gid;
my $uid = $uid[2];
my $gid = $gid[2];
my $peer_scheme = $backend;
my $peer_host = $backend eq 'https' ? $o{hostname} : '127.0.0.1';
if (!$selected{dxweb} && exists $prior_unit{dxweb}) {
    ($peer_scheme) = $prior_unit{dxweb} =~ /^Environment=DXWEB_SCHEME=(https?)\s*$/m;
    $peer_scheme //= 'http';
    if ($peer_scheme eq 'https') {
        # Preserve the configured TLS peer identity; never invent it.
        $peer_host = unit_env($prior_unit{dxweb}, 'DXWEB_PUBLIC_HOST');
        $peer_host //= unit_env($prior_unit{admin}, 'DXWEB_CLIENT_HOST') if (unit_env($prior_unit{admin}, 'DXWEB_CLIENT_SCHEME') // '') eq 'https';
        $peer_host //= $o{hostname};
        die "DXWeb HTTPS peer hostname unknown; supply --hostname\n"
            unless defined($peer_host) && $peer_host =~ /\A[A-Za-z0-9][A-Za-z0-9.-]*\z/;
    } else { $peer_host = '127.0.0.1'; }
}
my %unit;
my %listener_scheme = map { $_ => $backend } @components;
my %listener_host = map { $_ => ($backend eq 'https' ? $o{hostname} : '127.0.0.1') } @components;
my %public_scheme = map { $_ => $o{scheme} } @components;
my %access_host = map { $_ => ($o{hostname} // 'SERVER_IP') } @components;
my %proxy_component = map { $_ => $nginx } @components;
for my $c (@components) {
    my $isweb   = $c eq 'dxweb';
    my $folder  = $isweb ? 'dxweb'         : 'dxweb-admin';
    my $port    = $isweb ? $wp             : $ap;
    my $host    = $nginx ? '127.0.0.1'     : '0.0.0.0';
    my $service = $isweb ? 'dxweb.service' : 'dxweb-admin.service';
    my $script  = $isweb ? 'start.pl'      : 'admin.pl';

 # The Git checkout already contains the deployable application scripts.
 # Only systemd and Nginx are managed here; application code is never rewritten.
    my $body = read_file("$src/$folder/$script");
    die "DXWeb application script missing\n" unless length($body);
    my $env =
      $isweb
      ? "Environment=HTTP_HOST=$host\nEnvironment=HTTP_PORT=$port\n"
      : "Environment=DXWEB_HOST=$host\nEnvironment=DXWEB_PORT=$port\nEnvironment=DXWEB_CLIENT_PORT=$wp\nEnvironment=DXWEB_CLIENT_SCHEME=$peer_scheme\nEnvironment=DXWEB_CLIENT_HOST=$peer_host\n";
    $env .= "Environment=DXWEB_SCHEME=$backend\nEnvironment=MOJO_REVERSE_PROXY="
      . ( $nginx ? 1 : 0 ) . "\n";
    if ( $backend eq 'https' ) {
        $env .=
"Environment=DXWEB_TLS_CERT=$o{cert}\nEnvironment=DXWEB_TLS_KEY=$o{key}\n";
    }
    $env .= "Environment=DXWEB_PUBLIC_HOST=$o{hostname}\n" if defined $o{hostname};
    $env .= "Environment=DXSPIDER_ROOT=$o{root}\n";

  # Keep locally configured environment values unrelated to listener management.
    my $installed_unit = '/etc/systemd/system/' . $service;
    my %managed = map { $_ => 1 }
      qw(HTTP_HOST HTTP_PORT DXWEB_HOST DXWEB_PORT DXWEB_CLIENT_PORT DXWEB_CLIENT_SCHEME DXWEB_CLIENT_HOST DXWEB_SCHEME DXWEB_TLS_CERT DXWEB_TLS_KEY DXWEB_PUBLIC_HOST MOJO_REVERSE_PROXY DXS_HOST DXS_PORT DXSPIDER_ROOT);
    my @kept = -f $installed_unit
      ? preserved_environment( read_file($installed_unit), $service, \%managed )
      : ();
    my $loopback_trust = plan_trust( $service, $prior_unit{$c}, $prior_mode{$c}, $o{mode} );
    my $trust_written;
    for my $line (@kept) {
        if ( defined($loopback_trust)
            && $line =~ /^Environment=DXWEB_TRUST_LOOPBACK_PROXY=/ )
        {
            $line = "Environment=DXWEB_TRUST_LOOPBACK_PROXY=$loopback_trust\n";
            $trust_written = 1;
        }
        $env .= $line;
    }
    $env .="Environment=DXWEB_TRUST_LOOPBACK_PROXY=$loopback_trust\n"
        if defined($loopback_trust) && !$trust_written;

    my ( $dxs_host, $dxs_port ) = ( '127.0.0.1', 27754 );
    if ( -f $installed_unit ) {
        my $prior = read_file($installed_unit);
        $dxs_host = $1 if $prior =~ /^Environment=DXS_HOST=([^\s#]+)\s*$/m;
        $dxs_port = $1 if $prior =~ /^Environment=DXS_PORT=(\d+)\s*$/m;
    }
    die "Unsafe existing DXS_HOST\n" unless $dxs_host =~ /\A[a-zA-Z0-9_.:-]+\z/;
    die "Unsafe existing DXS_PORT\n"
      unless $dxs_port =~ /\A\d{1,5}\z/ && $dxs_port > 0 && $dxs_port < 65536;
    my $extra_service = '';
    my ( $lead, $extra_install ) = ( '', '' );
    if ( -f $installed_unit ) {
        my $text = read_file($installed_unit);
        $lead          = section_comments( $text, '' );
        $extra_service = section_comments( $text, 'Service' );
        $extra_install = section_comments( $text, 'Install' );
        for ( service_lines( $text, $service, 'Install' ) ) {
            my ( $raw, $line ) = @$_;
            next unless $line =~ /^\s*[A-Za-z][A-Za-z0-9]*\s*=/;
            next if $raw eq "WantedBy=multi-user.target\n";
            die "Unsafe install directive\n" if $raw =~ /[\r\x00]/;
            $extra_install .= $raw;
        }
    }
    if ( -f $installed_unit ) {
        my %managed = map { $_ => 1 }
          qw(Type User Group WorkingDirectory Environment ExecStart Restart RestartSec);
        for ( service_lines( read_file($installed_unit), $service ) ) {
            my ( $raw, $line ) = @$_;
            next unless $line =~ /^\s*([A-Za-z][A-Za-z0-9]*)\s*=/;
            my $key = $1;
            die "Unrecognized $key= format in installed $service; reconcile it first\n"
              if ( $key eq 'User' || $key eq 'Group' ) && $raw !~ /\A$key=\S+[ \t]*\n\z/;
            next                             if $managed{$key};
            die "Unsafe service directive\n" if $raw =~ /[\r\x00]/;
            $extra_service .= $raw;
        }
    }

    # For a new DXWeb unit, retain the proven file descriptor limit.
    # Existing unit directives, including a custom LimitNOFILE, take precedence.
    if ( $isweb && $extra_service !~ /^LimitNOFILE=/m ) {
        $extra_service .= "LimitNOFILE=8192:8192\n";
    }

    # Bound systemd's own stop job; mixed mode signals the main server first,
    # allowing it to release its browser-owned children before escalation.
    if ( !$isweb ) {
        $extra_service .= "TimeoutStopSec=20s\n"
          unless $extra_service =~ /^TimeoutStopSec=/m;
        $extra_service .= "KillMode=mixed\n"
          unless $extra_service =~ /^KillMode=/m;
    }
    my $extra_unit =
      -f $installed_unit
      ? section_comments( read_file($installed_unit), 'Unit' )
      . extra_unit_lines( read_file($installed_unit) )
      : '';
    my $command = $isweb ? 'start.pl' : 'admin.pl';
    # Admin always connects to 127.0.0.1: do not add DXS_HOST to its units, but
    # keep a line that an installed unit already has.
    my $keeps_host = -f $installed_unit
        && read_file($installed_unit) =~ /^Environment=DXS_HOST=/m;
    print "NOTICE: $service keeps DXS_HOST=$dxs_host, which DXWeb Admin ignores\n"
        if !$isweb && $keeps_host && $dxs_host ne '127.0.0.1';
    my $host_line = $isweb || $keeps_host ? "Environment=DXS_HOST=$dxs_host\n" : '';
    $unit{$c} =
"${lead}[Unit]\nDescription=DXSpider $folder\nAfter=network.target\n$extra_unit\n[Service]\nType=simple\nUser=$username\nGroup=$groupname\nWorkingDirectory=$o{root}/$folder\n${host_line}Environment=DXS_PORT=$dxs_port\n$env"
      . "ExecStart=$o{perl} $o{root}/$folder/$command\nRestart=on-failure\nRestartSec=3\n$extra_service\n[Install]\nWantedBy=multi-user.target\n$extra_install";
}
my $nginx_conf = '';
if ($nginx) {
    die "--hostname required for Nginx\n"
      unless ( $o{hostname} // '' ) =~ /\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/;
    for my $c (@components) {
        my ( $public, $internal ) =
          ($public_port{$c}, $private_port{$c});
        my $listen = $ssl ? "listen $public ssl;" : "listen $public;";
        my $tls =
          $ssl
          ? "ssl_certificate $o{cert};\nssl_certificate_key $o{key};\n"
          : '';
        $nginx_conf .=
            "server {\n$listen\nserver_name $o{hostname};\n$tls"
          . 'location / {'
          . "\nproxy_http_version 1.1;\nproxy_set_header Host \$http_host;\nproxy_set_header X-Real-IP \$remote_addr;\nproxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;\nproxy_set_header X-Forwarded-Proto \$scheme;\nproxy_set_header Upgrade \$http_upgrade;\nproxy_set_header Connection \"upgrade\";\nproxy_read_timeout 3600s;\nproxy_pass http://127.0.0.1:$internal;\n}\n}\n";
    }
}
# If only DXWeb was selected, keep an already installed Admin's version
# endpoint synchronized without regenerating its listener or proxy block.
# This is journaled as part of the same transaction and its old state is
# preserved. No Admin is installed implicitly.
if ($selected{dxweb} && !$selected{admin} && exists $prior_unit{admin}) {
    my $old = $prior_unit{admin};
    my $old_peer_port = unit_env($old, 'DXWEB_CLIENT_PORT') // 7380;
    my $old_peer_scheme = unit_env($old, 'DXWEB_CLIENT_SCHEME') // 'http';
    my $old_peer_host = unit_env($old, 'DXWEB_CLIENT_HOST') // '127.0.0.1';
    if ($old_peer_port ne "$wp" || $old_peer_scheme ne $backend || $old_peer_host ne $peer_host) {
        my ($cwd) = $old =~ /^WorkingDirectory=([^\r\n]+)$/m;
        my ($exec) = $old =~ /^ExecStart=\/usr\/bin\/perl ([^\s]+)$/m;
        die "Admin is not a recognized unit for this checkout; select both or reconcile it first\n"
            unless defined($cwd) && defined($exec)
                && (abs_path($cwd) // '') eq "$src/dxweb-admin"
                && (abs_path($exec) // '') eq "$src/dxweb-admin/admin.pl"
                && defined($prior_port{admin});
        my $scheme = unit_env($old, 'DXWEB_SCHEME') // 'http';
        die "Unsupported Admin listener scheme\n" unless $scheme =~ /\A(?:http|https)\z/;
        my $host = $scheme eq 'https' ? unit_env($old, 'DXWEB_PUBLIC_HOST') : '127.0.0.1';
        die "Existing Admin TLS hostname is unknown; select both components to update the peer safely\n"
            unless defined($host) && $host =~ /\A[A-Za-z0-9][A-Za-z0-9.-]*\z/;
        $unit{admin} = set_unit_env(set_unit_env(set_unit_env($old,
            'DXWEB_CLIENT_PORT', "$wp"), 'DXWEB_CLIENT_SCHEME', $backend),
            'DXWEB_CLIENT_HOST', $peer_host);
        $listener_scheme{admin} = $scheme;
        $listener_host{admin} = $host;
        $proxy_component{admin} = ($prior_mode{admin} // '') eq 'nginx';
        $public_scheme{admin} = $scheme;
        $access_host{admin} = unit_env($old, 'DXWEB_PUBLIC_HOST') // 'SERVER_IP';
        if ($proxy_component{admin}) {
            die "Cannot determine existing Admin proxy endpoint\n" unless exists $prior_nginx{admin};
            my ($p, $tls) = $prior_nginx{admin} =~ /^listen (\d+)( ssl)?;/m;
            $public_port{admin} = 0 + $p;
            $public_scheme{admin} = $tls ? 'https' : 'http';
            ($access_host{admin}) = $prior_nginx{admin} =~ /^server_name ([A-Za-z0-9.-]+);/m;
        }
        push @components, 'admin';
        print "DEPENDENCY: update DXWeb Admin peer endpoint only; preserve its listener, identity and service state.\n";
    }
}
my @targets;
for my $c (@components) {
    my $service = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
    push @targets, [ undef, "/etc/systemd/system/$service", $unit{$c}, 1 ];
}
if (
    !$nginx
    && (   -e '/etc/nginx/sites-enabled/dxweb.conf'
        || -e '/etc/nginx/sites-enabled/dxweb-installer.conf' )
  )
{
    die "Conflicting Nginx DXWeb site enabled; refusing direct installation\n";
}
if (
    $nginx
    && (   -e '/etc/nginx/sites-enabled/dxweb.conf'
        || -l '/etc/nginx/sites-enabled/dxweb.conf' )
  )
{
    die
"Existing DXWeb Nginx site: manual migration required before installing managed site\n";
}
if (
    $nginx
    && (   -e '/etc/nginx/sites-enabled/dxweb-installer.conf'
        || -l '/etc/nginx/sites-enabled/dxweb-installer.conf' )
    && ( !-l '/etc/nginx/sites-enabled/dxweb-installer.conf'
        || readlink('/etc/nginx/sites-enabled/dxweb-installer.conf') ne
        '/etc/nginx/sites-available/dxweb-installer.conf' )
  )
{
    die "Managed Nginx site link points elsewhere\n";
}

# Preserve the other component's proxy during a partial deployment.
# Only accept the exact two-block layout produced by this installer.
if (   $nginx
    && $o{components} ne 'both'
    && -e '/etc/nginx/sites-available/dxweb-installer.conf' )
{
    my $existing = read_file('/etc/nginx/sites-available/dxweb-installer.conf');
    my %old      = validate_managed_nginx($existing);
    my $other    = $o{components} eq 'dxweb' ? 'admin' : 'dxweb';
    $nginx_conf .= $old{$other} if exists $old{$other};
}
if ($nginx) {
    push @targets,
      [
        undef,       '/etc/nginx/sites-available/dxweb-installer.conf',
        $nginx_conf, 1
      ];
}
print
  "SOURCE: Git working tree at $o{root}; application files are not copied.\n";
print
"MODE=$o{mode} PUBLIC=$o{scheme} BACKEND=$backend COMPONENTS=$o{components}\n";
print "SERVICE ACCOUNT: $username:$groupname\n";
for my $c (@components) {
    my $p = $c eq 'dxweb' ? $wp : $ap;
    print "PORT $c public=$public_port{$c} backend=$p mode=", ($proxy_component{$c} ? 'nginx' : 'direct'), "\n";
}
# Check actual listeners even during a root dry run, and again immediately
# before mutation. Non-root plans cannot reliably attribute socket ownership.
sub check_ports {
    my ($listeners, $ok) = command_output('ss', '-H', '-ltnp');
    die "Cannot inspect listening TCP ports (ss)\n" unless $ok;
    my %stop;
    for my $line (split /\n/, $listeners) {
        my @fields = split ' ', $line;
        my ($port) = ($fields[3] // '') =~ /:(\d+)$/;
        next unless defined $port && exists $claimed{$port};
        my $c = $claimed{$port};
        next unless $selected{$c};
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        # The port the installed service already uses (its unit, or the default when the unit sets none).
        my $established = defined($prior_port{$c}) ? $prior_port{$c} : (exists $prior_unit{$c} ? $default_port{$c} : undef);
        my $own = defined($established) && $established == $port && service_owns_listener($svc, $line);
        my ($old_public) = ($prior_nginx{$c} // '') =~ /^listen (\d+)/m;
        my @pids = $line =~ /\bpid=(\d+)(?:,|\))/g;
        my $managed_link = '/etc/nginx/sites-enabled/dxweb-installer.conf';
        my $proxy_own = $nginx && defined($old_public) && $old_public == $port
            && $port == $public_port{$c} && @pids
            && -l $managed_link && (readlink($managed_link) // '') eq $proxy_path
            && !grep { $line !~ /"nginx",pid=\Q$_\E(?:,|\))/ } @pids;
        unless ($own || $proxy_own) {
            for my $p (@pids) { warn "PORT HOLDER: port $port pid $p cgroup " . (pid_cgroup_path($p) // 'unknown') . "; $svc cgroup " . (service_cgroup($svc) // 'unknown') . "\n" }
            die "TCP port $port already occupied; no configuration changed\n";
        }
        # A direct-to-proxy migration may reuse the old public port. Release
        # that listener before nginx reload, after journaling its old state.
        $stop{$c} = 1 if $own && $nginx && $port == $public_port{$c};
    }
    return %stop;
}
if (($o{action} eq 'plan' || !$o{apply}) && $> == 0) {
    check_ports();
}
my %expected_version;

# Preflight the actual application as the service account, not just its launcher.
# setpriv --init-groups applies the service primary and supplementary groups.
# runuser -g alone would silently drop supplementary groups such as spider.
# A plan never loads application code (perl -c runs its compile-time blocks): it
# only looks up the modules named by the sources. An apply also runs perl -c.
sub preflight_application {
    my ($compile) = @_;
    my $setpriv = '/usr/bin/setpriv';
    die "Required tool missing or not executable: $setpriv (no configuration changed)\n"
        unless -x $setpriv;
    for my $c (@components) {
        my $folder = $c eq 'dxweb' ? 'dxweb' : 'dxweb-admin';
        my @scripts = $c eq 'dxweb' ? qw(start.pl app.pl) : qw(admin.pl);
        my ($account) = $unit{$c} =~ /^User=([a-z_][a-z0-9_-]*)$/m;
        my ($group) = $unit{$c} =~ /^Group=([a-z_][a-z0-9_-]*)$/m;
        my @account_info = defined($account) ? getpwnam($account) : ();
        my @group_info = defined($group) ? getgrnam($group) : ();
        die "Invalid service identity for $c\n" unless @account_info && @group_info;
        my @identity = ($setpriv, "--reuid=$account_info[2]", "--regid=$group_info[2]", '--init-groups', '--');
        system(@identity, '/usr/bin/true') == 0
            or die "Cannot switch to service identity $account:$group with setpriv\n";
        $expected_version{$c} = release_version("$src/$folder/VERSION");
        system(@identity, '/usr/bin/test', '-r', "$src/$folder/VERSION") == 0
            or die "Version file not readable by $account:$group: $folder/VERSION\n";
        push @scripts, 'config.pl' if $c eq 'admin' && -f "$src/$folder/config.pl";
        my @env = map { "$_->[0]=$_->[1]" }
            grep { $_->[1] !~ /[\\%]/ }
            map { @{ $_->{vars} } } environment_lines($unit{$c}, "$c unit");
        # A plan passes only the module search path: nothing that loads code
        # (PERL5OPT, PERL5DB, LD_PRELOAD, LD_LIBRARY_PATH, GCONV_PATH, ...).
        my @as_service = (@identity,
            '/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', "HOME=$account_info[7]", "USER=$account",
            "LOGNAME=$account", ($compile ? @env : grep { /^PERL5?LIB=/ } @env));
        if ($compile) {
            for my $script (@scripts) {
                system(@as_service, $o{perl}, '-e',
                    'chdir shift or die "WorkingDirectory: $!\n"; exec @ARGV or die "exec: $!\n";',
                    "$src/$folder", $o{perl}, '-c', "$src/$folder/$script") == 0
                  or die "Perl source syntax/dependencies failed as $account:$group: $script\n";
            }
        } else {
            my ($local, $external) = application_modules(
                ["$src/$folder/lib", "$src/dxweb/lib", "$src/perl"],
                map { "$src/$folder/$_" } @scripts);
            for my $file ((map { "$src/$folder/$_" } @scripts), @$local) {
                system(@identity, '/usr/bin/test', '-r', $file) == 0
                    or die "Application file not readable by $account:$group: $file\n";
            }
            my ($missing, $ok) = command_output(@as_service, $o{perl}, '-e',
                'for my $m (@ARGV) { (my $f = "$m.pm") =~ s{::}{/}g; print "$m\n" unless grep { !ref && -r "$_/$f" } @INC }',
                @$external);
            die "Cannot check Perl modules as $account:$group\n" unless $ok;
            die "Missing Perl modules for $account:$group ($c): " . join(', ', split /\n/, $missing) . "\n"
                if length $missing;
        }
        if ($listener_scheme{$c} eq 'https') {
            for my $file (unit_env($unit{$c}, 'DXWEB_TLS_CERT'), unit_env($unit{$c}, 'DXWEB_TLS_KEY')) {
                die "Missing TLS file for $c\n" unless defined $file;
                system(@identity,
                    '/usr/bin/test', '-r', $file) == 0
                    or die "TLS file not readable by $account:$group: $file\n";
            }
        }
    }
}

if ($o{action} eq 'plan' || !$o{apply}) {
    if ($> == 0) {
        preflight_application(0);
        print "PREFLIGHT OK: identities, module files and TLS access. Syntax is checked on apply.\n";
    } else {
        print "PREFLIGHT SKIPPED: run the plan as root to check dependencies and TLS access.\n";
    }
}

my @changed;
for my $t (@targets) {
    my ( $from, $dest, $override ) = @$t;
    my $new = defined($override) ? $override : read_file($from);
    my $status =
        !-e $dest                                          ? 'CREATE'
      : sha256_hex( read_file($dest) ) eq sha256_hex($new) ? 'UNCHANGED'
      :                                                      'UPDATE';
    print "TARGET $dest $status\n";
    push @changed, $t unless $status eq 'UNCHANGED';
}
if ( !@changed ) {
    print "NO CONFIG CHANGES: service units and proxy already match.\n";
    if ( $o{action} eq 'plan' || !$o{apply} ) {
        print
"Run --action install --apply after Git updates to restart services.\n";
        exit 0;
    }
}
if ( $o{action} eq 'plan' || !$o{apply} ) {
    print
"DRY RUN: no files or services changed. Use --action install --apply to deploy.\n";
    exit 0;
}
die "Root required\n" unless $> == 0;

preflight_application(1);
if ($nginx) {
    system('nginx', '-t') == 0 or die "Existing Nginx configuration invalid; abort\n";
}
for my $t (@targets) {
    my $d   = $t->[1];
    my $dir = dirname($d);
    while ( $dir ne '/' && $dir ne '.' ) {
        die "Symlink parent forbidden: $dir\n" if -l $dir;
        $dir = dirname($dir);
    }
    die "Symlink target forbidden: $d\n" if -l $d;
}

my %stop_before_proxy = check_ports();
my ( %active, %enabled, %existed_unit );
my %was_installed;
my %original_endpoint;
my %original_probeable;
for my $c (@components) {
    my $p         = $c eq 'dxweb' ? 7380 : 7381;
    my $unit_path = '/etc/systemd/system/'
      . ( $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service' );
    if ( -f $unit_path ) {
        my $u   = read_file($unit_path);
        my $var = $c eq 'dxweb' ? 'HTTP_PORT' : 'DXWEB_PORT';
        $p = $1 if $u =~ /^Environment=$var=(\d+)\s*$/m;
    }

    # Reconstruct the OLD listener from the installed unit, never from the
    # requested new deployment. A failed HTTPS or Nginx migration must probe
    # the original protocol/port after rollback.
    my $old_scheme = 'http';
    my $old_host   = '127.0.0.1';
    if ( -f $unit_path ) {
        my $old_unit = read_file($unit_path);
        $old_scheme = $1
          if $old_unit =~ /^Environment=DXWEB_SCHEME=(https?)\s*$/m;
        if ( $old_scheme eq 'https' ) {

        # The old certificate's DNS identity is not necessarily available to the
        # installer. Do not claim that an IP-based HTTPS check can verify it.
            $old_host = undef;
        }
    }
    $original_probeable{$c} = defined($old_host) ? 1 : 0;
    $original_endpoint{$c} =
      defined($old_host)
      ? "$old_scheme://$old_host:$p"
      . ( $c eq 'dxweb' ? '/software-version.json' : '/admin-version.json' )
      : undef;
}
for my $c (@components) {
    my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
    $existed_unit{$c} = -f "/etc/systemd/system/$s" ? 1 : 0;
    my $load = service_property($s, 'LoadState') // die "Cannot query $s\n";
    my $file_state = service_property($s, 'UnitFileState') // '';
    die "Masked unit: $s\n" if $load eq 'masked' || $file_state =~ /^masked/;
    die "Unsupported external unit: $s; inspect its FragmentPath first\n"
        if $load ne 'not-found' && !$existed_unit{$c};
    die "Unsupported unit state: $s ($load/$file_state)\n"
        unless ($load eq 'not-found' && !$existed_unit{$c})
            || ($load eq 'loaded' && $file_state =~ /\A(?:enabled|disabled)\z/);
    my $state = service_property($s, 'ActiveState') // die "Cannot query active state: $s\n";
    die "Transitional/failed state: $s ($state); inspect before installing\n"
        unless $state eq 'active' || $state eq 'inactive';
    $active{$c} = $state eq 'active' ? 1 : 0;
    $enabled{$c} = $file_state eq 'enabled' ? 1 : 0;
    die "Pending systemd job for $s; retry after it completes\n" unless service_has_no_jobs($s);
    $was_installed{$c} = $existed_unit{$c};
}
my $stamp  = strftime( '%Y%m%d-%H%M%S', localtime ) . "-$$";
my $backup = "$o{backup_dir}/$stamp";
new_checkpoint_dir($backup);
my @journal;
my $nginx_link_created = 0;
my (%health_ok, %public_ok);
my $success            = eval {
    for my $t (@changed) {
        my ( $from, $dest, $override, $config ) = @$t;
        die "Symlink destination forbidden: $dest\n"
          if -l $dest || -l dirname($dest);
        my $existed = -e $dest;
        die "Nonregular target: $dest\n" if $existed && !-f $dest;
        my $old = $existed           ? read_file($dest) : undef;
        my $new = defined($override) ? $override        : read_file($from);
        next if $existed && sha256_hex($old) eq sha256_hex($new);
        my @stat  = $existed ? stat($dest) : ();
        my $entry = {
            dest    => $dest,
            existed => $existed ? JSON::PP::true    : JSON::PP::false,
            mode => $existed ? ( $stat[2] & 07777 ) : ( $config ? 0644 : 0644 ),
            uid  => $existed ? $stat[4]             : ( $config ? 0    : $uid ),
            gid  => $existed ? $stat[5]             : ( $config ? 0    : $gid )
        };

        if ($existed) {
            my $p = "$backup/" . scalar(@journal) . '.bak';
            write_atomic( $p, $old, 0600, 0, 0 );
            $entry->{backup} = $p;
        }
        push @journal, $entry;

     # Persist recovery instructions BEFORE modifying the destination.  A failed
     # write must never leave a changed file absent from the on-disk journal.
        write_atomic(
            "$backup/manifest.json",
            JSON::PP->new->canonical->pretty->encode(
                {
                    format          => 'dxweb-transaction-v1',
                    root            => $o{root},
                    components      => \@components,
                    journal         => \@journal,
                    initial_active  => \%active,
                    initial_enabled => \%enabled
                }
            ),
            0600, 0, 0
        );
        make_path( dirname($dest) );
        write_atomic( $dest, $new, $entry->{mode}, $entry->{uid},
            $entry->{gid} );
    }
    write_atomic(
        "$backup/manifest.json",
        JSON::PP->new->canonical->pretty->encode(
            {
                format          => 'dxweb-transaction-v1',
                root            => $o{root},
                components      => \@components,
                journal         => \@journal,
                initial_active  => \%active,
                initial_enabled => \%enabled
            }
        ),
        0600, 0, 0
    );
    system( 'systemctl', 'daemon-reload' ) == 0
      or die "systemd reload failed\n";
    check_turnstile_access();
    if ($nginx) {
        for my $c (sort keys %stop_before_proxy) {
            my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            stop_service_bounded($svc, 30) or die "Cannot release old direct listener: $svc\n";
        }
        die "Existing conflicting DXWeb Nginx site; manual migration required\n"
          if -e '/etc/nginx/sites-enabled/dxweb.conf';
        my $link = '/etc/nginx/sites-enabled/dxweb-installer.conf';
        if ( !-e $link && !-l $link ) {
            write_atomic(
                "$backup/manifest.json",
                JSON::PP->new->canonical->pretty->encode({
                    format => 'dxweb-transaction-v1', root => $o{root},
                    components => \@components, journal => \@journal,
                    initial_active => \%active, initial_enabled => \%enabled,
                    nginx_link_created => JSON::PP::true,
                }), 0600, 0, 0);
            symlink('/etc/nginx/sites-available/dxweb-installer.conf', $link)
                or die "Nginx enable failed: $!";
            $nginx_link_created = 1;
        }
        system( 'nginx', '-t' ) == 0 or die "Nginx configuration invalid\n";
        system( 'systemctl', 'reload', 'nginx' ) == 0
          or die "Nginx reload failed\n";
    }
    for my $c (@components) {

        # Git may have changed application code without changing systemd units.
        my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        if ( $active{$c} ) {
            system( 'systemctl', 'restart', $s ) == 0
              or die "Restart failed: $s\n";
        }
        elsif ( !$was_installed{$c} ) {
            system( 'systemctl', 'start', $s ) == 0 or die "Start failed: $s\n";
        }
        else { print "PRESERVED STOPPED: $s\n"; }
    }
    for my $c (@components) {
        next if !$active{$c} && $was_installed{$c};
        my $p = $c eq 'dxweb' ? $wp : $ap;
        my $path = $c eq 'dxweb' ? '/software-version.json' : '/admin-version.json';
        my $checkhost = $listener_host{$c};
        my $checkscheme = $listener_scheme{$c};
        my $url = "$checkscheme://$checkhost:$p$path";
        my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        $health_ok{$c} = probe_service($svc, $url, $c, $expected_version{$c});
        if ($proxy_component{$c}) {
            # Public HTTP can be checked locally. HTTPS uses the configured
            # hostname, preserving SNI/certificate verification. A DNS/NAT
            # failure is reported rather than silently accepting it.
            my $host = $public_scheme{$c} eq 'https' ? $access_host{$c} : '127.0.0.1';
            $public_ok{$c} = probe_service($svc, "$public_scheme{$c}://$host:$public_port{$c}$path", $c, $expected_version{$c});
        }
        # The combined Admin/DXWeb versions need an Admin session (CORR-390):
        # each component is checked through its own version URL above.
    }

    # New services must survive reboot. Never change the enabled state of an
    # existing service, including a deliberately disabled one.
    for my $c (@components) {
        next if $was_installed{$c};
        my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        restore_enabled_state($s, 1) or die "Enable failed: $s\n";
    }
    1;
};
if ( !$success ) {
    my $err = $@ || 'Unknown error';
    warn "INSTALL FAILED: $err";
    my @recovery_errors;
    my $recovery_error = sub {
        my ($message) = @_;
        push @recovery_errors, $message;
        warn "RECOVERY ERROR: $message\n";
    };
    for my $c (@components) {
        my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        service_diagnostics($s);
        stop_service_bounded($s, 30) or $recovery_error->("Cannot stop $s");
    }
    # Disable newly enabled units while their definition still exists.
    if (!@recovery_errors) {
        for my $c (@components) {
            next if $was_installed{$c};
            my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
            restore_enabled_state($s, 0) or $recovery_error->("Cannot disable $s before removing unit");
        }
    }
    die "INSTALL FAILED; RECOVERY ABORTED before restoring files. Original failure: $err Backup: $backup\n"
        if @recovery_errors;
    for my $entry ( reverse @journal ) {
        my $restored = eval {
            if ( $entry->{existed} ) {
                write_atomic( $entry->{dest}, read_file( $entry->{backup} ),
                    $entry->{mode}, $entry->{uid}, $entry->{gid} );
            }
            elsif ( -e $entry->{dest} ) {
                unlink $entry->{dest}
                  or die "Cannot unlink $entry->{dest}: $!\n";
            }
            1;
        };
        $recovery_error->(
            "Cannot restore $entry->{dest}: " . ( $@ || 'unknown error' ) )
          unless $restored;
    }
    if ($nginx) {
        if ($nginx_link_created) {
            my $link = '/etc/nginx/sites-enabled/dxweb-installer.conf';
            if ( -l $link
                && readlink($link) eq
                '/etc/nginx/sites-available/dxweb-installer.conf' )
            {
                unlink $link
                  or $recovery_error->("Cannot remove created Nginx link: $!");
            }
            else {
                $recovery_error->(
                    'Created Nginx link changed unexpectedly; not removing it');
            }
        }
        if ( system( 'nginx', '-t' ) == 0 ) {
            system( 'systemctl', 'reload', 'nginx' ) == 0
              or $recovery_error->('Cannot reload Nginx');
        }
        else {
            $recovery_error->('Nginx configuration invalid after restoration');
        }
    }
    system( 'systemctl', 'daemon-reload' ) == 0
      or $recovery_error->('systemd daemon-reload failed');
    for my $c (@components) {
        my $s = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
        restore_service_state($s, $active{$c}, $enabled{$c})
            or $recovery_error->("Cannot restore service state for $s");
        if ( $active{$c} ) {
            if ( system( 'systemctl', 'is-active', '--quiet', $s ) != 0 ) {
                $recovery_error->("Service not active after recovery: $s");
            }
            elsif ( !$original_probeable{$c} ) {
                warn
"RECOVERY HEALTH UNVERIFIED: $s used HTTPS; original TLS hostname unknown\n";
            }
            else {
                my $url = $original_endpoint{$c};
                my $healthy = eval { probe_service($s, $url, $c, undef); 1 };
                $recovery_error->("Health check failed after recovery: $url") unless $healthy;
            }
        }
    }
    if (@recovery_errors) {
        die "INSTALL FAILED; RECOVERY INCOMPLETE ("
          . scalar(@recovery_errors)
          . " errors). Original failure: $err Backup: $backup\n";
    }
    die
"INSTALL FAILED; RECOVERY VERIFIED for probeable endpoints. Original failure: $err Backup: $backup\n";
}
print "\nINSTALL OK. Configuration backup: $backup\n";
print "INSTALLATION / UPDATE COMPLETED SUCCESSFULLY\n\n";
my %running;
my $all_ready = 1;
printf "%-16s %-7s %-12s %-14s %s\n", 'Application', 'Port', 'Status', 'Autostart', 'HTTP';
for my $c (@components) {
    my $svc = $c eq 'dxweb' ? 'dxweb.service' : 'dxweb-admin.service';
    my $state = service_property($svc, 'ActiveState') // 'unknown';
    $running{$c} = $state eq 'active';
    my $enabled = service_property($svc, 'UnitFileState') // 'unknown';
    my $http = 'NOT TESTED';
    if ($running{$c} && $health_ok{$c}) {
        $http = $health_ok{$c} == 200 ? '200 OK' : "HTTP $health_ok{$c}";
        if ($proxy_component{$c}) {
            $http .= $public_ok{$c} && $public_ok{$c} == $health_ok{$c}
                ? ' (backend + proxy)' : ' (backend); proxy ' . ($public_ok{$c} // 'not tested');
        }
    }
    $all_ready &&= $running{$c} && $enabled eq 'enabled' && $health_ok{$c}
        && (!$proxy_component{$c} || $public_ok{$c});
    printf "%-16s %-7d %-12s %-14s %s\n", $c eq 'dxweb' ? 'DXWeb' : 'DXWeb Admin',
        $public_port{$c}, $running{$c} ? 'RUNNING' : $state eq 'inactive' ? 'STOPPED' : uc($state), uc($enabled), $http;
}
print "\nAccess URLs (subject to routing/firewall):\n";
my @addresses = (grep { $running{$_} && $access_host{$_} eq 'SERVER_IP' } @components) ? access_addresses() : ();
for my $c (@components) {
    my $label = $c eq 'dxweb' ? 'DXWeb' : 'DXWeb Admin';
    if (!$running{$c}) { print "  $label: not running; no active access URL.\n"; next; }
    if ($access_host{$c} ne 'SERVER_IP') {
        print "  $label: $public_scheme{$c}://$access_host{$c}:$public_port{$c}/\n";
    } elsif (@addresses) {
        print "  $label: $public_scheme{$c}://$_->{ip}:$public_port{$c}/ ($_->{interface})\n" for @addresses;
    } else {
        print "  $label: $public_scheme{$c}://SERVER_IP:$public_port{$c}/ (replace SERVER_IP with the reachable server address)\n";
    }
}
if ($all_ready) {
    print "\nAll affected services are running and configured to start automatically at system boot.\n";
    print "No further action is required to start these services.\n";
} else {
    print "\nExisting stopped or disabled services are preserved. Review the status above before accessing them.\n";
}
print "HTTP checks do not verify login or DXSpider connectivity.\n";


# Strictly recognize only blocks generated by this installer.  Never
# silently preserve unexpected directives during partial updates.
sub validate_managed_nginx {
    my ($existing) = @_;
    die "Unrecognized managed Nginx layout; refusing partial update\n"
      unless defined($existing) && length($existing);
    my @blocks = split /(?<=\n\}\n)(?=server \{\n)/, $existing;
    my (%old, %ports);
    for my $block (@blocks) {
        my ( $port, $ssl, $hostname, $tls, $backend ) = $block =~
m{\Aserver \{\nlisten ([0-9]{1,5})( ssl)?;\nserver_name ([a-zA-Z0-9][a-zA-Z0-9.-]*);\n((?:ssl_certificate [^\n;]+;\nssl_certificate_key [^\n;]+;\n)?)location / \{\nproxy_http_version 1\.1;\nproxy_set_header Host \$http_host;\nproxy_set_header X-Real-IP \$remote_addr;\nproxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;\nproxy_set_header X-Forwarded-Proto \$scheme;\nproxy_set_header Upgrade \$http_upgrade;\nproxy_set_header Connection "upgrade";\nproxy_read_timeout 3600s;\nproxy_pass http://127\.0\.0\.1:(748[01]);\n\}\n\}\n\z};
        die "Unrecognized managed Nginx layout; refusing partial update\n"
          unless defined($port)
          && $port >= 1 && $port <= 65535
          && !$ports{0 + $port}++
          && !exists( $old{$backend == 7480 ? 'dxweb' : 'admin'} )
          && ( ( $ssl && length($tls) ) || ( !$ssl && !length($tls) ) );
        $old{$backend == 7480 ? 'dxweb' : 'admin'} = $block;
    }
    die "Unrecognized managed Nginx layout; refusing partial update\n"
      unless join( '', @blocks ) eq $existing && @blocks <= 2;
    return %old;
}

sub openssl_output {
    my @args = @_;
    open my $fh, '-|', 'openssl', @args or die "OpenSSL launch failed: $!\n";
    local $/;
    my $out = <$fh>;
    close $fh or die "OpenSSL command failed\n";
    return $out;
}

sub read_file {
    my ($p) = @_;
    open my $f, '<', $p or die "Read $p: $!";
    binmode $f or die "binmode $p: $!\n";
    my $data = '';
    while (1) {
        my $n = sysread($f, my $chunk, 65536);
        if (!defined $n) {
            next if $!{EINTR};
            die "Read $p: $!\n";
        }
        last unless $n;
        $data .= $chunk;
    }
    close $f or die "Close $p: $!\n";
    return $data;
}

sub write_atomic {
    my ( $p, $data, $mode, $uid, $gid ) = @_;
    make_path( dirname($p) );
    my ( $fh, $tmp ) =
      tempfile( '.dxweb-XXXXXX', DIR => dirname($p), UNLINK => 0 );
    my $ok = eval {
        binmode $fh;
        print {$fh} $data or die "Write $tmp: $!";
        close $fh or die "Close $tmp: $!";
        chmod $mode, $tmp or die "chmod $tmp: $!";
        chown $uid, $gid, $tmp or die "chown $tmp: $!";
        rename $tmp, $p or die "rename $tmp, $p: $!";
        1;
    };
    unless ($ok) {
        my $err = $@ || 'atomic write failed';
        close $fh if defined fileno($fh);
        unlink $tmp if -e $tmp;
        die $err;
    }
}
