package DXSSH::Manager;
use strict;
use warnings;
use POSIX qw(WNOHANG _exit);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK O_WRONLY O_CREAT O_EXCL);
use Errno qw(EINTR ECHILD);
use Cwd qw(realpath);
use File::Temp qw(tempdir);
use IPC::Open2 qw(open2);
use DXSSH::Wire ();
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
# ---- The node's own authentication key pair (outbound "auth key" links). Kept in the DXUser record of $main::mycall
# (fields ssh_node_pubkey / ssh_node_privkey, one record update), separate from the gateway's host key file.
# Run gateway.pl in a helper mode: no network, no database, nothing on disk; the key travels on its standard streams.
sub _helper {
    my ($s,$mode,$stdin)=@_;
    my ($out,$in); local $SIG{PIPE}='IGNORE';
    my $pid=eval { open2($out,$in,$^X,"$s->{root}/perl/DXSSH/gateway.pl",$mode) } or return undef;
    binmode($in); binmode($out);
    print $in $stdin if defined $stdin; close $in;
    my $buf=''; my $ok=eval { local $SIG{ALRM}=sub { die "timeout\n" }; alarm 20; local $/; $buf=<$out>; alarm 0; 1 };
    alarm 0; close $out;
    kill 'KILL',$pid unless $ok;
    waitpid($pid,0); my $st=$?;
    # cluster.pl counts SIGCHLD in $zombies and reaps with waitpid(-1); this child was reaped here
    { no warnings 'once'; $main::zombies-- if defined($main::zombies) && $main::zombies>0; }
    return ($ok && $st==0 && defined($buf) && length($buf)) ? $buf : undef;
}
sub _canon_pair {
    my ($out)=@_;
    return unless defined $out;
    my ($p,$k)=split /\n/,$out,2;
    my $pub=DXSSH::Wire::pubkey_normalize($p);
    return unless defined($pub) && $pub =~ /\Assh-ed25519 / && defined($k) && DXSSH::Wire::privkey_valid($k);
    return ($pub,$k);
}
sub _store_new_pair {
    my ($s)=@_;
    my ($pub,$priv)=_canon_pair($s->_helper('--auth-keygen')) or return 'error';
    my ($saved)=DXUser::set_ssh_node_keys($pub,$priv);
    my ($rp,$rk)=DXUser::ssh_node_keys();
    return ($saved && defined($rp) && $rp eq $pub && defined($rk) && $rk eq $priv) ? 'ok' : 'error';
}
# Once per node process (and after ssh/keygen). Never replaces an existing pair, whatever its state.
sub prepare_node_key {
    my ($s)=@_;
    return $DXSSH::Spider::node_key_state if $s->{node_key_checked};
    my ($pub,$priv)=DXUser::ssh_node_keys();
    my $state;
    if (!defined($pub) && !defined($priv)) {
        $state=$s->_store_new_pair;
        dbg("DXSSH node key pair ".($state eq 'ok' ? 'generated' : 'generation failed'));
    } elsif (defined($pub) && defined($priv)) {
        my $out=$s->_helper('--auth-check',$priv);
        # the helper prints the key as one line: drop that single line terminator only; pubkey_normalize stays strict (any other CR or LF is refused)
        $out=~s/\n\z// if defined $out;
        my $derived=defined($out) ? DXSSH::Wire::pubkey_normalize($out) : undef;
        my $stored=DXSSH::Wire::pubkey_normalize($pub);
        $state=(defined($derived) && defined($stored) && $derived eq $stored && $derived =~ /\Assh-ed25519 / && DXSSH::Wire::privkey_valid($priv)) ? 'ok' : 'inconsistent';
        dbg("DXSSH node key pair is inconsistent; it was NOT replaced (use ssh/keygen replace)") if $state eq 'inconsistent';
    } else {
        $state='inconsistent';
        dbg("DXSSH node key pair is incomplete; it was NOT replaced (use ssh/keygen replace)");
    }
    $DXSSH::Spider::node_key_state=$state;
    $s->{node_key_checked}=1 unless $state eq 'error';   # a failed write is retried at the next gateway start
    return $state;
}
# ssh/keygen: create the pair when there is none, or (with $replace) replace whatever is there. Returns 'ok', 'exists' or 'error'.
sub node_key_new {
    my ($s,$replace)=@_;
    my ($pub,$priv)=DXUser::ssh_node_keys();
    return 'exists' if (defined($pub) || defined($priv)) && !$replace;
    my $state=$s->_store_new_pair;
    $DXSSH::Spider::node_key_state=$state;
    $s->{node_key_checked}=1 if $state eq 'ok';
    dbg("DXSSH node key pair ".($replace ? 'replaced' : 'generated')." by command") if $state eq 'ok';
    return $state;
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
    # The node's own authentication pair is prepared once; a problem with it never prevents the listener from starting.
    eval { $s->prepare_node_key; 1 } or dbg("DXSSH node key preparation failed");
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
