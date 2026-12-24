package DXSSH::Wire;
use strict;
use warnings;
use Exporter 'import';
use JSON::PP;
use MIME::Base64 qw(encode_base64 decode_base64);
use Socket qw(AF_INET AF_INET6 inet_pton);
use Cwd qw(realpath);
use File::Basename qw(dirname);
our @EXPORT_OK = qw(native_root frame take_frame password_to_wire password_from_wire valid_ip valid_host valid_port private_dir private_file socket_path LIMIT QUEUE_LIMIT shell_output shell_decode);
use constant LIMIT => 8192;
use constant QUEUE_LIMIT => 262144;
my $json = JSON::PP->new->utf8->canonical->allow_nonref(0)->max_depth(5);
sub frame {
    my ($obj) = @_;
    die "DXSSH: invalid control frame\n" unless ref($obj) eq 'HASH';
    my $b = $json->encode($obj);
    die "DXSSH: control frame too large\n" unless length($b) <= LIMIT;
    return pack('N',length($b)).$b;
}
sub take_frame {
    my ($r) = @_;
    return unless length($$r) >= 4;
    my $n = unpack('N',substr($$r,0,4));
    die "DXSSH: invalid control length\n" unless $n && $n <= LIMIT;
    return unless length($$r) >= 4+$n;
    substr($$r,0,4,'');
    my $b = substr($$r,0,$n,'');
    my $o = eval { $json->decode($b) };
    die "DXSSH: invalid control frame\n" unless ref($o) eq 'HASH';
    return $o;
}
# Optional backend->gateway USER stream extension. Ordinary bytes except NUL
# remain identical; NUL NUL is data, NUL SOH is an explicit final success.
# The terminal marker cannot occur in escaped application output.
sub shell_output {
    my ($b)=@_;
    $b =~ s/\0/\0\0/g;
    return $b;
}
sub shell_decode {
    my ($b,$pending,$ended)=@_;
    die "DXSSH: data after exit marker\n" if $$ended && length($b);
    return '' unless length($b);
    if ($$pending) { $b="\0".$b; $$pending=0; }
    return $b if index($b,"\0")<0;
    # Disjoint, possessive alternatives: never backtrack through payload.
    my ($data,$tail)=$b=~/\A((?:[^\0]++|\0\0)*+)(.*)\z/s;
    if ($tail eq "\0") { $$pending=1; }
    elsif ($tail eq "\0\1") { $$ended=1; }
    elsif (length $tail) { die "DXSSH: invalid shell control\n"; }
    $data=~s/\0\0/\0/g;
    return $data;
}
sub password_to_wire {
    my ($p)=@_;
    die "DXSSH: nonempty byte password required\n" unless defined($p) && !ref($p) && length($p) && length($p)<=1024 && $p !~ /[\0\r\n]/ && utf8::downgrade($p,1);
    return encode_base64($p,'');
}
sub password_from_wire {
    my ($s)=@_;
    die "DXSSH: invalid password field\n" unless defined($s) && !ref($s) && length($s)<=1368 && $s =~ /\A[A-Za-z0-9+\/]+={0,2}\z/;
    my $p = decode_base64($s);
    die "DXSSH: invalid password field\n" unless password_to_wire($p) eq $s;
    return $p;
}
sub valid_ip {
    my ($s)=@_;
    return 0 unless defined($s) && !ref($s) && length($s)<=64;
    return defined(inet_pton(AF_INET,$s)) || defined(inet_pton(AF_INET6,$s));
}
sub valid_host { defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A[A-Za-z0-9][A-Za-z0-9._:%-]{0,252}\z/ || defined($_[0]) && !ref($_[0]) && valid_ip($_[0]) }
sub valid_port { defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A[0-9]{1,5}\z/ && $_[0]>=1 && $_[0]<=65535 }
my $native_root;
sub native_root {
    my ($root)=@_;
    die "DXSSH: invalid native root\n" unless defined($root) && $root =~ m!\A/! && (realpath($root)//'') eq $root;
    $native_root=$root;
}
sub private_dir {
    my ($p)=@_;
    die "DXSSH: runtime must be an absolute canonical path\n" unless defined($p) && $p =~ m!\A/! && length($p)<=85 && (realpath($p)//'') eq $p;
    my @s=lstat($p);
    die "DXSSH: runtime must be a private directory (0700, service UID)\n" unless @s && -d _ && !-l _ && $s[4]==$> && ($s[2]&0777)==0700;
    my $parent=dirname($p);
    my @gids=split / /, $);
    while (1) {
        my @a=lstat($parent);
        my ($isdir,$islnk)=@a ? ((-d _)?1:0, (-l _)?1:0) : (0,0);
        my $why=_parent_problem($parent,\@a,$isdir,$islnk,$>,\@gids,$native_root,
            sub { my @r=lstat($native_root); return \@r });
        die _parent_message($parent,\@a,$why,$>,\@gids) if $why;
        last if $parent eq '/';
        $parent=dirname($parent);
    }
    return $p;
}
# Classify one parent directory of a private runtime directory: '' if acceptable,
# otherwise a reason code. Pure function of its arguments (no NSS, no file access
# except the lazy $rootst callback), so it can be tested with injected values.
sub _parent_problem {
    my ($path,$a,$isdir,$islnk,$uid,$gids,$root,$rootst)=@_;
    return 'stat' unless @$a;
    return 'notdir' unless $isdir && !$islnk;
    return 'owner' unless $a->[4]==0 || $a->[4]==$uid;
    my $mode=$a->[2];
    return '' unless $mode&0022;
    return '' if $a->[4]==0 && ($mode&01000);          # root-owned sticky directory, e.g. /tmp
    return 'others' if $mode&0002;
    # Only group write is set. The native root and local_data keep accepting any group of the process.
    if (defined($root) && ($path eq $root || $path eq "$root/local_data")) {
        return (grep { $_==$a->[5] } @$gids) ? '' : 'group_untrusted';
    }
    return 'group_root' if $a->[4]==0;
    return _group_write_trusted($path,$a,$gids,$root,$rootst) ? '' : 'group_untrusted';
}
# A directory above the native root, owned by the service UID, may be group writable
# when its group is the service's effective primary group or the group of the
# installation (the native root's group, which must itself be group writable).
sub _group_write_trusted {
    my ($path,$a,$gids,$root,$rootst)=@_;
    return 0 unless defined($root) && $path ne $root &&
        ($path eq '/' || index($root,"$path/")==0);
    return 1 if @$gids && $a->[5]==$gids->[0];
    my $r=$rootst ? $rootst->() : undef;
    return $r && @$r && ($r->[2]&0020) && $r->[5]==$a->[5] && (grep { $_==$a->[5] } @$gids) ? 1 : 0;
}
# One-line diagnostic for a rejected parent directory. It never changes permissions.
sub _parent_message {
    my ($path,$a,$code,$uid,$gids)=@_;
    my $info=@$a ? sprintf(' (owner uid %d, group gid %d, mode %04o)',$a->[4],$a->[5],$a->[2]&07777) : '';
    my %why=(
        stat => 'cannot be inspected',
        notdir => 'is a symbolic link or not a directory',
        owner => sprintf('must be root or the service user (uid %d)',$uid),
        others => 'is writable by others',
        group_root => 'is owned by root and writable by its group',
        group_untrusted => sprintf('is group writable but its group is neither the primary group of the service (gid %s) nor the group of the DXSpider installation',defined($gids->[0])?$gids->[0]:'?'),
    );
    my $fix=$code eq 'group_untrusted' || $code eq 'group_root' || $code eq 'others'
        ? ' Remove group/other write (for example chmod g-w, o-w) or give the directory the service primary group.' : '';
    return sprintf("DXSSH: unsafe runtime parent %s%s: %s. DXSSH never changes permissions.%s\n",
        $path,$info,$why{$code}//$code,$fix);
}
sub private_file {
    my ($p)=@_;
    my @s=lstat($p);
    die "DXSSH: unsafe private file\n" unless @s && -f _ && !-l _ && $s[4]==$> && ($s[2]&0077)==0;
    return $p;
}
sub socket_path {
    my ($dir,$name,$exists)=@_;
    private_dir($dir);
    die "DXSSH: invalid socket name\n" unless $name eq 'in.sock' || $name eq 'out.sock';
    my $p="$dir/$name";
    my @s=lstat($p);
    if ($exists) {
        die "DXSSH: unavailable or unsafe socket\n" unless @s && -S _ && !-l _ && $s[4]==$> && ($s[2]&0077)==0;
    } else {
        die "DXSSH: socket already exists; inspect before removal\n" if @s;
    }
    return $p;
}
1;
