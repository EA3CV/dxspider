package DXSSH::Manager;
use strict;
use warnings;
use POSIX qw(WNOHANG _exit);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK O_WRONLY O_CREAT O_EXCL);
use Errno qw(EINTR ECHILD);
use Cwd qw(realpath);
use File::Temp qw(tempdir);
use DXDebug;
use DXSSH::Wire qw(native_root private_dir private_file valid_ip valid_port);
use DXSSH::Spider;
sub new {
    my ($class,$root,$entries)=@_;
    die "DXSSH requires Linux and non-root UID\n" unless $^O eq 'linux' && $> != 0;
    $root=realpath($root) or die "DXSSH: invalid root\n";
    native_root($root);
    die "Invalid SSH listener configuration\n" unless ref($entries) eq 'ARRAY' && @$entries;
    my @listeners; my %seen;
    for my $entry (@$entries) {
        die "Invalid SSH listener configuration\n" unless ref($entry) eq 'ARRAY' && @$entry==3 && $entry->[2] eq 'SSH';
        my ($addr,$port)=@$entry;
        die "Invalid SSH listener address or port\n" unless valid_ip($addr) && valid_port($port);
        die "Duplicate SSH listener\n" if $seen{"$addr,$port"}++;
        push @listeners, "$addr,$port";
    }
    return bless {root=>$root,listeners=>\@listeners,dir=>"$root/local_data/ssh",next=>0},$class;
}
sub _prepare_directory {
    my ($s)=@_; my $dir=$s->{dir};
    unless (lstat($dir)) { mkdir($dir,0700) or die "DXSSH: cannot create SSH directory\n"; }
    private_dir($dir);
    my $known="$dir/known_hosts";
    unless (lstat($known)) {
        sysopen(my $fh,$known,O_WRONLY|O_CREAT|O_EXCL,0600) or die "DXSSH: cannot create known_hosts\n";
        close($fh) or die "DXSSH: cannot close known_hosts\n";
    }
    private_file($known);
}
sub tick {
    my ($s)=@_;
    $s->_drain;
    return if $s->{pid} || $s->{stopping} || time < $s->{next};
    $s->{next}=time+15;
    eval { $s->_spawn; 1 } or do { dbg("DXSSH startup failed: $@"); $s->_cleanup; };
}
sub _spawn {
    my ($s)=@_;
    $s->_prepare_directory;
    my $dir=$s->{runtime}=tempdir('run-XXXXXXXX',DIR=>$s->{dir},CLEANUP=>0);
    $s->{listener}=DXSSH::Spider::start($dir);
    pipe(my $r,my $w) or die "DXSSH pipe: $!";
    my $flags=fcntl($r,F_GETFL,0); defined($flags) && fcntl($r,F_SETFL,$flags|O_NONBLOCK) or die "DXSSH nonblocking pipe: $!";
    my $parent=$$; my $pid=fork(); die "DXSSH fork: $!" unless defined $pid;
    if (!$pid) {
        close $r;
        open STDIN,'<','/dev/null' or _exit(126);
        open STDOUT,'>&',$w or _exit(126); open STDERR,'>&',$w or _exit(126); close $w;
        # Never retain core database, lock, network or debug descriptors.
        opendir my $dh,'/proc/self/fd' or _exit(126);
        my @fds=grep { /\A\d+\z/ && $_>2 } readdir $dh; closedir $dh;
        POSIX::close($_) for @fds;
        $SIG{$_}='DEFAULT' for qw(INT TERM CHLD PIPE HUP);
        exec {$^X} $^X,"$s->{root}/perl/DXSSH/gateway.pl",'--parent',$parent,'--runtime',$dir,'--host-key',"$s->{dir}/ssh_host_ed25519_key",'--known-hosts',"$s->{dir}/known_hosts",map { ('--listener',$_) } @{$s->{listeners}} or _exit(127);
    }
    close $w; $s->{pipe}=$r; $s->{pid}=$pid;
    dbg("DXSSH gateway starting pid=$pid ".join(" ",@{$s->{listeners}}));
}
sub _drain {
    my ($s)=@_; my $r=$s->{pipe} or return;
    for (1..4) { my $n=sysread($r,my $b,4096); last unless $n; $s->{log}.=$b; }
    $s->{log} //= '';
    while ($s->{log} =~ s/\A([^\n]*)\n//) { my $line=$1; $line =~ s/[^\x20-\x7e]/?/g; dbg("DXSSH gateway: ".substr($line,0,1024)); }
    $s->{log}='' if length($s->{log}//'')>4096;
}
sub reaped {
    my ($s,$pid,$status)=@_; return unless ($s->{pid}//0)==$pid;
    delete $s->{pid}; $s->_drain; dbg("DXSSH gateway exited status=$status"); $s->_cleanup; $s->{next}=time+15;
}
sub _cleanup {
    my ($s)=@_; if(my $l=delete $s->{listener}){$l->close_server;}
    if(my $r=delete $s->{pipe}){close $r;} delete $s->{log};
    if(my $d=delete $s->{runtime}) { for my $n (qw(in.sock out.sock)) { my $p="$d/$n"; my @st=lstat($p); unlink $p if @st && -S _ && $st[4]==$>; } rmdir $d; }
}
sub stop {
    my ($s)=@_; $s->{stopping}=1;
    if(my $pid=$s->{pid}) {
        kill 'TERM',$pid;
        for (1..30) { my $r=waitpid($pid,WNOHANG); if($r==$pid || ($r==-1 && $! == ECHILD)){delete $s->{pid};last;} select undef,undef,undef,0.1; }
        if($s->{pid}) {kill 'KILL',$pid; while (waitpid($pid,0)==-1 && $! == EINTR) {} delete $s->{pid};}
    }
    $s->_drain; $s->_cleanup;
}
1;
