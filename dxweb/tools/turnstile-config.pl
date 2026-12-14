#!/usr/bin/env perl
# DXSpider Web - Turnstile configuration (root writes; web services read).
# Copyright (c) 2026 Dirk Koopman G1TLH
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DXWeb::TurnstileConfig;
use Getopt::Long qw(GetOptions);
use File::Basename qw(dirname basename);
use File::Temp qw(tempfile);
use JSON::PP qw(encode_json);
use Fcntl qw(:flock :mode O_CREAT O_RDWR O_NOFOLLOW);
use Errno qw(ENOENT);
use POSIX qw(setuid setgid);

my ($status,$configure,$enable,$disable,$repair,$check,$path);
$path = $ENV{DXWEB_TURNSTILE_CONFIG} // '/etc/dxweb/turnstile.json';
GetOptions('status'=>\$status,'configure'=>\$configure,'enable'=>\$enable,
    'disable'=>\$disable,'repair-access'=>\$repair,'check-access'=>\$check,
    'path=s'=>\$path) or die "Invalid options\n";
die "Choose one action: --status, --configure, --enable, --disable, --repair-access, --check-access\n"
    unless grep($_, ($status,$configure,$enable,$disable,$repair,$check)) == 1;
die "Unsafe configuration path\n" unless $path =~ m{\A/[A-Za-z0-9_./-]+\z}
    && $path !~ m{(?:\A|/)\.\.?(/|\z)} && $path !~ m{/$};
my $dir = dirname($path);
my $d = DXWeb::TurnstileConfig::read_config($path);
die "Configuration inaccessible, unsafe or invalid: $path\n" if $d && $d->{broken};
if ($status) {
    print 'Turnstile credentials: ', ($d && DXWeb::TurnstileConfig::valid_keys($d) ? 'CONFIGURED' : 'NOT CONFIGURED'), "\n";
    print 'CAPTCHA protection: ', ($d && $d->{enabled} ? 'ENABLED' : 'DISABLED'), "\n";
    exit 0 unless $> == 0 && ($d || -d $dir);
    $check = 1;
}
die "Configuration requires root\n" unless $> == 0;
exit 0 if ($repair || $check) && !$d && !-d $dir;

sub prop {
    my ($unit,$prop)=@_;
    open my $fh,'-|','systemctl','show',"--property=$prop",'--value',$unit or die "systemctl: $!\n";
    my $v=<$fh> // ''; chomp $v; my $ok=close $fh;
    die "Cannot query $unit ($prop)\n" unless $ok || ($prop eq 'LoadState' && $v eq 'not-found');
    return $v;
}
# Discover effective systemd identities, including drop-ins. Restrict the
# shared group to one used by every non-root service. No world-readable keys.
my @accounts;
for my $unit (qw(dxweb.service dxweb-admin.service)) {
    my $load=prop($unit,'LoadState');
    next if $load eq 'not-found';
    die "Unexpected $unit LoadState=$load\n" unless $load eq 'loaded';
    die "DynamicUser is unsupported for shared Turnstile keys: $unit\n" if prop($unit,'DynamicUser') eq 'yes';
    my $user=prop($unit,'User') || 'root';
    my @pw=getpwnam($user); @pw=getpwuid($user) if !@pw && $user =~ /^\d+$/;
    die "Unknown service account: $user\n" unless @pw;
    my $group=prop($unit,'Group');
    my $gid=$pw[3];
    if (length $group) { my @gr=getgrnam($group); @gr=getgrgid($group) if !@gr && $group =~ /^\d+$/; die "Unknown service group: $group\n" unless @gr; $gid=$gr[2]; }
    my %groups=($gid=>1);
    setgrent(); while (my @gr=getgrent()) { $groups{$gr[2]}=1 if grep {$_ eq $pw[0]} split /\s+/, $gr[3]; } endgrent();
    # Only use normal account groups. Explicit SupplementaryGroups may add
    # permissions, but are not needed to verify the baseline identity.
    push @accounts,{unit=>$unit,user=>$pw[0],uid=>$pw[2],gid=>$gid,groups=>\%groups};
}
my @nonroot=grep {$_->{uid} != 0} @accounts;
my $gid=0;
if (@nonroot) {
    my @common=grep {my $g=$_; !grep {!$_->{groups}{$g}} @nonroot} keys %{$nonroot[0]{groups}};
    die "No common group for web services; use a shared service group and retry\n" unless @common;
    my %common=map {$_=>1} @common;
    $gid=$common{$nonroot[0]{gid}} ? $nonroot[0]{gid} : (sort {$a <=> $b} @common)[0];
} elsif (!@accounts && !$check) {
    die "Install at least one web service before configuring Turnstile\n";
}
sub verify_access {
    my ($target,$expected)=@_;
    for my $a (@accounts) {
        my $pid=fork(); die "fork: $!\n" unless defined $pid;
        if (!$pid) {
            if ($a->{uid}) {
                $(=$a->{gid};
                $)=join(' ', $a->{gid}, keys %{$a->{groups}});
                setgid($a->{gid}) == 0 or POSIX::_exit(2);
                setuid($a->{uid}) == 0 or POSIX::_exit(2);
                POSIX::_exit(2) unless $> == $a->{uid};
            }
            my $r=DXWeb::TurnstileConfig::read_config($target);
            POSIX::_exit(($expected ? ($r && !$r->{broken}) : !$r) ? 0 : 1);
        }
        waitpid($pid,0); die "Configuration access FAILED: $a->{unit} ($a->{user})\n" if $?;
        print "Configuration access OK: $a->{unit} ($a->{user})\n";
    }
}
if ($check) { verify_access($path,$d); exit 0; }
# Only manage a dedicated immediate directory; never chmod a shared parent.
die "Configuration must be named turnstile.json\n" unless basename($path) eq "turnstile.json";
if (!-d $dir) { mkdir($dir,0700) or die "mkdir $dir: $!\n"; }
my @ds=lstat($dir); die "Unsafe configuration directory\n" unless @ds && S_ISDIR($ds[2]) && $ds[4]==0 && !($ds[2]&0022);
# Serialize writers. The lock is private and is not read by the services.
sysopen my $lock,"$dir/.turnstile.lock",O_CREAT|O_RDWR|O_NOFOLLOW,0600 or die "Lock: $!\n";
my @ls=stat($lock); die "Unsafe lock\n" unless @ls && S_ISREG($ls[2]) && $ls[4]==0 && $ls[3]==1 && !($ls[2]&0077);
flock($lock,LOCK_EX) or die "flock: $!\n";
opendir my $dh,$dir or die "Open directory: $!\n";
my @other=grep {$_ ne '.' && $_ ne '..' && $_ ne 'turnstile.json' && $_ ne '.turnstile.lock'} readdir($dh);
closedir $dh;
die "Configuration directory must be dedicated to Turnstile; inspect unrelated files\n" if @other;
$d=DXWeb::TurnstileConfig::read_config($path);
die "Configuration inaccessible, unsafe or invalid\n" if $d && $d->{broken};
if ($repair && !$d) {
    my $ok = eval {
        chown 0,$gid,$dir or die "chown directory: $!\n";
        chmod 0750,$dir or die "chmod directory: $!\n";
        verify_access($path,undef); 1;
    };
    if (!$ok) { my $err=$@; chown $ds[4],$ds[5],$dir; chmod($ds[2]&07777,$dir); die $err; }
    exit 0;
}
my $data=$d || {version=>1,enabled=>JSON::PP::false};
if ($configure) {
    print "Site Key: "; chomp(my $site=<STDIN> // die "No input\n");
    print "Secret Key (hidden): "; my $tty=-t STDIN;
    if ($tty) { system('stty','-echo') == 0 or die "Cannot hide secret input\n"; }
    my $line; { local $SIG{INT}=sub { system('stty','echo') if $tty; die "Interrupted\n" }; local $SIG{TERM}=$SIG{INT}; $line=<STDIN>; }
    system('stty','echo') if $tty; print "\n" if $tty;
    die "No secret input\n" unless defined $line; chomp $line;
    $data={%$data,site_key=>$site,secret_key=>$line};
    die "Invalid keys\n" unless DXWeb::TurnstileConfig::valid_keys($data);
} elsif ($enable || $disable) {
    die "Configure keys first\n" if $enable && !DXWeb::TurnstileConfig::valid_keys($data);
    $data->{enabled}=$enable ? JSON::PP::true : JSON::PP::false;
}
# Write a root-owned, read-only-to-services replacement. Repair does not
# change credentials or enabled state. Restore directory metadata on error.
my ($fh,$tmp)=tempfile('.turnstile-XXXXXX',DIR=>$dir,UNLINK=>0);
my $ok=eval {
    print {$fh} encode_json($data),"\n" or die "Write: $!\n";
    close $fh or die "Close: $!\n";
    chown 0,$gid,$tmp or die "chown: $!\n";
    chmod 0640,$tmp or die "chmod: $!\n";
    chown 0,$gid,$dir or die "chown directory: $!\n";
    chmod 0750,$dir or die "chmod directory: $!\n";
    verify_access($tmp,1);
    rename $tmp,$path or die "Rename: $!\n";
    1;
};
if (!$ok) { my $err=$@; unlink $tmp; chown $ds[4],$ds[5],$dir; chmod($ds[2]&07777,$dir); die $err; }
print 'Turnstile ', ($data->{enabled} ? 'ENABLED' : 'DISABLED'), "; permissions verified.\n";
