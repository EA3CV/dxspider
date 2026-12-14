#
#
# Map spotters to IP addresses (or maybe the other way around :-)
#
# We are looking for IP addresses that have many spotters and spotters that
# have many IP addresses
#
# Some of these may be suspicious...
#
# Associations with multiple originating nodes are informational.
#
# We are interested in incoming PC61 records.
#

use strict;

$| = 1;

use Socket qw(AF_INET AF_INET6 inet_pton inet_ntop);

package main;

my %ipspotter;
my %spotterip;
my %spotternode;
my %ipnode;

my $baseonly = 1;
my ($count, $valid, $invalid) = (0,0,0);

sub pc61_ip_key {
    my ($ip) = @_;
    my $p = eval { Socket::inet_pton(Socket::AF_INET(), $ip) };
    return Socket::inet_ntop(Socket::AF_INET(), $p) if defined $p;
    $p = eval { Socket::inet_pton(Socket::AF_INET6(), $ip) };
    return unless defined $p;
    return Socket::inet_ntop(Socket::AF_INET(), substr($p,12,4))
        if substr($p,0,12) eq ("\0" x 10 . "\xff\xff");
    return Socket::inet_ntop(Socket::AF_INET6(), $p);
}

sub handle {
    my ($line) = @_;
    return unless $line =~ /^(?:\d+\^|\d{2}:\d{2}:\d{2} )\([^)]*\) <- I ([-\w]+)(?::\d+)? (PC61\^.*)$/;
    my ($peer,$packet) = ($1,$2);
    ++$count;
    my @p = split /\^/, $packet, -1;
    unless (@p >= 10 && $p[6] =~ /^[A-Z0-9\/]+(?:-[A-Z0-9]+)?$/i &&
            $p[7] =~ /^[A-Z0-9\/]+(?:-[A-Z0-9]+)?$/i && $p[9] =~ /^H\d+$/) {
        ++$invalid; return;
    }
    my ($spotter,$node,$ip) = (uc($p[6]),uc($p[7]),pc61_ip_key($p[8] =~ s/,/:/gr));
    unless (defined $ip) { ++$invalid; return; }
    $spotter =~ s/-(?:[1-9]|[1-9][0-9])$// if $baseonly;
    ++$valid;
    ++$spotterip{$spotter}{$ip}; ++$ipspotter{$ip}{$spotter};
    ++$spotternode{$spotter}{$node}; ++$ipnode{$ip}{$node};
}

sub total {
    my @groups = (
        ['Suspect spotter-ips', \%spotterip], ['Info spotter-nodes', \%spotternode],
        ['Suspect ip-spotters', \%ipspotter], ['Info ip-nodes', \%ipnode]);
    my @counts;
    for my $g (@groups) {
        my ($label,$map) = @$g;
        my @keys = grep { keys %{$map->{$_}} > 1 } sort keys %$map;
        push @counts, scalar @keys;
        for my $k (@keys) {
            printf "%s: %-*s %s\n", $label,($label =~ /^(?:Suspect|Info) ip-/ ? 32 : 10),$k,join(', ',sort keys %{$map->{$k}});
        }
        print "\n\n";
    }
    printf "Totals: PC61 records read: %d  spotters: %d  ips: %d  suspect spotter-ips: %d  info spotter-nodes: %d  suspect ip-spotters: %d  info ip-nodes: %d\n",$count,scalar(keys %spotterip),scalar(keys %ipspotter),@counts;
}

# Standalone stream adapter for watchdbg (which does not load plugins).
unless (caller) {
    $SIG{INT} = $SIG{TERM} = sub { total(); exit 0 };
    handle($_) while <STDIN>;
    total();
}

1;
