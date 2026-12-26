package DXSSH::Wire;
use strict;
use warnings;
use Exporter 'import';
use JSON::PP;
use MIME::Base64 qw(encode_base64 decode_base64);
use Socket qw(AF_INET AF_INET6 inet_pton);
use Cwd qw(realpath);
use File::Basename qw(dirname);
our @EXPORT_OK = qw(native_root frame take_frame password_to_wire password_from_wire valid_ip valid_host valid_port private_dir private_file socket_path LIMIT QUEUE_LIMIT shell_output shell_decode
    pubkey_normalize pubkey_fingerprint privkey_valid privkey_to_wire privkey_from_wire);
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
# SSH public keys (authorization and wire). Pure Perl: the node never loads libssh. A key is accepted only as the
# single-line "TYPE BASE64 [comment]" form printed by OpenSSH and PuTTYgen; options, several lines, RFC 4716 and anything
# whose blob is not exactly the declared type are refused, not repaired. The canonical form is "TYPE BASE64" re-encoded
# from the blob, so two spellings of one key compare equal as strings. Allowed: ssh-ed25519, ecdsa-sha2-nistp256/384/521
# and ssh-rsa of at least 3072 bits (RSA signatures use SHA-2 only; SHA-1 is not accepted by the gateway).
use constant PUBKEY_MAX => 2048;
my %ECC_POINT = ('nistp256'=>65, 'nistp384'=>97, 'nistp521'=>133);
sub _blob_strings {
    my ($blob)=@_; my @s; my $pos=0;
    while ($pos < length($blob)) {
        return unless $pos+4 <= length($blob);
        my $n=unpack('N',substr($blob,$pos,4)); $pos+=4;
        return unless $n <= length($blob)-$pos;
        push @s,substr($blob,$pos,$n); $pos+=$n;
    }
    return @s;
}
sub pubkey_normalize {
    my ($line)=@_;
    return undef unless defined($line) && !ref($line) && length($line) && length($line)<=PUBKEY_MAX && $line !~ /[\0\r\n]/;
    my ($type,$b64,$rest)=$line =~ /\A[ \t]*(ssh-ed25519|ecdsa-sha2-nistp(?:256|384|521)|ssh-rsa)[ \t]+([A-Za-z0-9+\/]+={0,2})(?:[ \t]+(.*))?\z/s or return undef;
    return undef if defined($rest) && $rest =~ /[\x00-\x08\x0b-\x1f\x7f]/;
    my $blob=decode_base64($b64);
    return undef unless length($blob) && length($blob)<=1536;
    my @s=_blob_strings($blob) or return undef;
    return undef unless $s[0] eq $type;
    if ($type eq 'ssh-ed25519') {
        return undef unless @s==2 && length($s[1])==32;
    } elsif ($type =~ /\Aecdsa-sha2-(nistp(?:256|384|521))\z/) {
        my $curve=$1;
        return undef unless @s==3 && $s[1] eq $curve && length($s[2])==$ECC_POINT{$curve} && substr($s[2],0,1) eq "\x04";
    } else {
        return undef unless @s==3;
        my $n=$s[2]; $n =~ s/\A\0+//;
        return undef unless length($n) && unpack('C',substr($n,0,1))>0;
        my $bits=(length($n)-1)*8 + length(sprintf('%b',unpack('C',substr($n,0,1))));
        return undef unless $bits>=3072 && $bits<=16384;
    }
    my $canon=encode_base64($blob,'');
    return "$type $canon";
}
sub pubkey_fingerprint {
    my ($key)=@_;
    my $k=pubkey_normalize($key) or return undef;
    my (undef,$b64)=split / /,$k,2;
    require Digest::SHA;
    my $fp=MIME::Base64::encode_base64(Digest::SHA::sha256(decode_base64($b64)),'');
    $fp =~ s/=+\z//;
    return "SHA256:$fp";
}
# Private key (OpenSSH PEM text exported by libssh). Only the shape is checked here; libssh imports it. Never logged.
sub privkey_valid {
    my ($p)=@_;
    return 0 unless defined($p) && !ref($p) && length($p)>=100 && length($p)<=3072;
    return $p =~ /\A-----BEGIN OPENSSH PRIVATE KEY-----\n[A-Za-z0-9+\/=\n]+-----END OPENSSH PRIVATE KEY-----\n?\z/ ? 1 : 0;
}
sub privkey_to_wire {
    my ($p)=@_;
    die "DXSSH: invalid private key\n" unless privkey_valid($p) && utf8::downgrade($p,1);
    return encode_base64($p,'');
}
sub privkey_from_wire {
    my ($s)=@_;
    die "DXSSH: invalid private key field\n" unless defined($s) && !ref($s) && length($s)<=4200 && $s =~ /\A[A-Za-z0-9+\/]+={0,2}\z/;
    my $p=decode_base64($s);
    die "DXSSH: invalid private key field\n" unless privkey_valid($p) && encode_base64($p,'') eq $s;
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
        my $why=_parent_problem($parent,\@a,$isdir,$islnk,$>,\@gids,$native_root);
        die _parent_message($parent,\@a,$why,$>,\@gids) if $why;
        last if $parent eq '/';
        $parent=dirname($parent);
    }
    return $p;
}
# Classify one parent directory of a private runtime directory: '' if acceptable,
# otherwise a reason code. Pure function of its arguments (no NSS, no file access),
# so it can be tested with injected values.
# The user and group that run DXSpider are the administrator's choice. A parent is
# acceptable when root or the service user own it, it is a real directory and it is
# not writable by others. Group write on a directory owned by the service user is
# accepted whatever its group: that user, and whoever the administrator placed in
# the group, already control the DXSpider installation that the service runs.
# Root-owned directories with group write are refused, except the DXSpider root and
# local_data when their group is a group of the process (the service needs it to
# use them). Others-writable directories and other owners stay refused.
sub _parent_problem {
    my ($path,$a,$isdir,$islnk,$uid,$gids,$root)=@_;
    return 'stat' unless @$a;
    return 'notdir' unless $isdir && !$islnk;
    return 'owner' unless $a->[4]==0 || $a->[4]==$uid;
    my $mode=$a->[2];
    return '' unless $mode&0022;
    return '' if $a->[4]==0 && ($mode&01000);          # root-owned sticky directory, e.g. /tmp
    return 'others' if $mode&0002;
    # Only group write is set.
    return '' if $a->[4]!=0;                           # owned by the service user: the group is the administrator's choice
    # Owned by root: only the DXSpider root and local_data keep accepting a group of the process.
    return '' if defined($root) && ($path eq $root || $path eq "$root/local_data") && grep { $_==$a->[5] } @$gids;
    return 'group_root';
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
    );
    my $fix=$code eq 'group_root' || $code eq 'others'
        ? ' Remove group/other write (for example chmod g-w, o-w).' : '';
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
