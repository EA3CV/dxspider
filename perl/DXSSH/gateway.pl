#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/..";
use Getopt::Long qw(GetOptions);
use DXSSH::Wire qw(native_root private_dir private_file valid_port valid_ip);
my $parent; my @listeners;
my ($runtime,$key,$known,$address,$port,$timeout,$check,$keygen,$help,$verbose,$authkeygen,$authcheck);
$address='127.0.0.1'; $port=2222; $timeout=30;
GetOptions('auth-keygen'=>\$authkeygen,'auth-check'=>\$authcheck,'parent=i'=>\$parent,'runtime=s'=>\$runtime,'host-key=s'=>\$key,'known-hosts=s'=>\$known,'listen=s'=>\$address,'port=i'=>\$port,'listener=s@'=>\@listeners,'timeout=i'=>\$timeout,'check'=>\$check,'keygen=s'=>\$keygen,'help'=>\$help,'verbose'=>\$verbose) or die "Invalid options\n";
if($help){print "gateway.pl --check | --keygen /private/path/ssh_host_ed25519_key | --auth-keygen | --auth-check (private key on stdin) | --runtime DIR --host-key FILE --known-hosts FILE [--listener 127.0.0.1,7322 --listener ::1,7322 --timeout 30 --verbose]\n";exit 0;}
require DXSSH::LibSSH;
my $v=DXSSH::LibSSH::init();
# Helpers for the node's own authentication key pair. Short-lived, no network, no database, nothing written to disk:
# the pair travels only on this process's standard streams, to the DXSpider process that started it.
if($authkeygen){
    my ($pub,$priv)=DXSSH::LibSSH::generate_pair();
    print "$pub\n$priv"; exit 0;
}
if($authcheck){
    local $/; binmode(STDIN); my $pem=<STDIN>; $pem='' unless defined $pem;
    die "DXSSH: invalid key\n" if length($pem)>4096;
    my $pub=DXSSH::LibSSH::pub_from_priv($pem) or die "DXSSH: invalid key\n";
    print "$pub\n"; exit 0;
}
require Mojolicious;
require Mojo::IOLoop;
require DXSSH::Gateway;
if($check){print "libssh $v; Perl $^V; Mojolicious $Mojolicious::VERSION; FFI::Platypus $FFI::Platypus::VERSION\n";exit 0;}
die "DXSSH service must not run as root\n" if $>==0;
umask 0077;
require Cwd;
native_root(Cwd::realpath("$FindBin::Bin/../.."));
$|=1;
if(defined $keygen){require File::Basename;private_dir(File::Basename::dirname($keygen));DXSSH::LibSSH::generate_key($keygen);print "Host key generated\n";exit 0;}
die "DXSSH: runtime, host-key and known-hosts required\n" unless defined($runtime)&&defined($key)&&defined($known)&&valid_ip($address)&&valid_port($port);
die "DXSSH: parent is gone\n" if $parent && getppid() != $parent;
my @bind;
for my $entry (@listeners) {
    my ($a,$p)=split /,/, $entry,-1;
    die "DXSSH: invalid listener\n" unless $entry =~ /\A[^,]+,[^,]+\z/ && valid_ip($a) && valid_port($p);
    push @bind,[$a,$p];
}
push @bind,[$address,$port] unless @bind;
private_dir($runtime);
require File::Basename;
private_dir(File::Basename::dirname($key));
# Generate only on the first enabled startup. Export into a private directory
# then publish without replacing an existing key or public-key file.
unless (lstat($key)) {
    die "DXSSH: incomplete existing key pair\n" if lstat("$key.pub");
    require File::Temp;
    my $tmp=File::Temp::tempdir('key-XXXXXXXX',DIR=>File::Basename::dirname($key),CLEANUP=>1);
    DXSSH::LibSSH::generate_key("$tmp/key");
    link("$tmp/key.pub","$key.pub") or die "DXSSH: cannot publish public key\n";
    unless (link("$tmp/key",$key)) { unlink "$key.pub"; die "DXSSH: cannot publish private key\n"; }
    unlink "$tmp/key","$tmp/key.pub"; rmdir $tmp;
    print "DXSSH host key generated\n";
}
private_file($key); private_file("$key.pub");
my $g=DXSSH::Gateway->new(runtime=>$runtime,host_key=>$key,known_hosts=>$known,listeners=>\@bind,timeout=>$timeout,verbose=>$verbose);
my $ok=eval { $g->start; print "DXSSH listeners ".join(" ",map { join(":",@$_) } @bind)."; libssh $v\n";1 };
unless($ok){$g->stop;die "DXSSH: listener startup failed\n";}
# Perl safe signals can be deferred while the native reactor is idle.
# One gateway-wide timer guarantees a return to Perl; no per-session polling.
my $stop_requested=0;
$stop_requested=1 if $parent && getppid() != $parent;
$SIG{INT}=$SIG{TERM}=sub{$stop_requested=1;};
my $stop_tick=Mojo::IOLoop->recurring(1=>sub{Mojo::IOLoop->stop if $stop_requested || ($parent && getppid() != $parent);});
Mojo::IOLoop->start unless $stop_requested;
Mojo::IOLoop->remove($stop_tick);
$g->stop;
