# Shared, read-only Turnstile configuration for both web applications.
package DXWeb::TurnstileConfig;
use strict;
use warnings;
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK :mode);
use Errno qw(ENOENT);
use File::Basename qw(dirname);
use JSON::PP qw(decode_json);

# undef = genuinely absent; broken = inaccessible, unsafe or invalid.
# A missing ancestor may mean an unconfigured installation; EACCES never does.
sub read_config {
    my ($path) = @_;
    return {broken => 1} unless defined($path) && $path =~ m{\A/[^\x00]+\z}
        && $path !~ m{(?:\A|/)\.\.?(/|\z)};
    my $parent = dirname($path);
    my @parts = grep {length} split m{/+}, $parent;
    my $dir = '';
    for my $part ('', @parts) {
        $dir .= '/' . $part if length $part;
        my $name = $dir || '/';
        my @st = lstat($name);
        return $! == ENOENT ? undef : {broken => 1} unless @st;
        return {broken => 1} unless S_ISDIR($st[2]) && $st[4] == 0;
        # A root-owned sticky ancestor (e.g. /tmp in isolated tests) is
        # acceptable; the immediate credential directory must not be writable.
        return {broken => 1} if ($st[2] & 0022)
            && ($name eq $parent || !($st[2] & 01000));
    }
    my @st = lstat($path);
    return $! == ENOENT ? undef : {broken => 1} unless @st;
    return {broken => 1} unless S_ISREG($st[2]);
    sysopen my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
        or return {broken => 1};
    @st = stat($fh);
    return {broken => 1} unless @st && S_ISREG($st[2])
        && $st[4] == 0 && $st[3] == 1
        && (($st[2] & 07777) == 0600 || ($st[2] & 07777) == 0640)
        && $st[7] <= 16384;
    my $raw = '';
    while (length($raw) <= 16384) {
        my $n = sysread($fh, my $chunk, 4096);
        return {broken => 1} unless defined $n;
        last unless $n;
        $raw .= $chunk;
    }
    close $fh or return {broken => 1};
    return {broken => 1} if length($raw) > 16384;
    my $d = eval { decode_json($raw) };
    return {broken => 1} unless ref($d) eq 'HASH'
        && exists($d->{enabled}) && defined($d->{enabled})
        && (JSON::PP::is_bool($d->{enabled}) || (!ref($d->{enabled}) && "$d->{enabled}" =~ /\A[01]\z/));
    return {broken => 1} if $d->{enabled} && !valid_keys($d);
    return $d;
}
sub valid_keys {
    my ($d) = @_;
    return !ref($d->{site_key}) && !ref($d->{secret_key})
        && ($d->{site_key} // '') =~ /\A[A-Za-z0-9_-]{8,256}\z/
        && ($d->{secret_key} // '') =~ /\A[A-Za-z0-9_-]{8,256}\z/;
}
1;
