package DXSSH::LibSSH;
use strict;
use warnings;
use FFI::Platypus 2.00;
use FFI::Platypus::Buffer qw(scalar_to_buffer buffer_to_scalar);
use FFI::Platypus::Memory qw(calloc free);
use POSIX ();
# Linux ABI, libssh >= 0.10.6. No libssh2, no private symbols or struct layouts.
use constant {
 SSH_OK=>0, SSH_ERROR=>-1, SSH_AGAIN=>-2, SSH_EOF=>-127,
 SSH_AUTH_SUCCESS=>0, SSH_AUTH_AGAIN=>4, SSH_AUTH_METHOD_PASSWORD=>2,
 SSH_REQUEST_AUTH=>1, SSH_REQUEST_CHANNEL_OPEN=>2, SSH_REQUEST_CHANNEL=>3, SSH_REQUEST_SERVICE=>4,
 SSH_CHANNEL_SESSION=>1, SSH_CHANNEL_REQUEST_PTY=>1, SSH_CHANNEL_REQUEST_SHELL=>3, SSH_CHANNEL_REQUEST_WINDOW_CHANGE=>6,
 SSH_CLOSED=>1, SSH_CLOSED_ERROR=>4, SSH_WRITE_PENDING=>8,
 SSH_KNOWN_HOSTS_ERROR=>-2, SSH_KNOWN_HOSTS_NOT_FOUND=>-1, SSH_KNOWN_HOSTS_UNKNOWN=>0,
 SSH_KNOWN_HOSTS_OK=>1, SSH_KNOWN_HOSTS_CHANGED=>2, SSH_KNOWN_HOSTS_OTHER=>3,
 OPT_HOST=>0, OPT_PORT_STR=>2, OPT_FD=>3, OPT_USER=>4, OPT_KNOWNHOSTS=>8,
 OPT_GLOBAL_KNOWNHOSTS=>35, OPT_PROCESS_CONFIG=>38,
 BIND_HOSTKEY=>3, BIND_PROCESS_CONFIG=>19,
};
my $ffi;
sub init {
    return ssh_version(0) if $ffi;
    my $f=FFI::Platypus->new(api=>2);
    $f->lib('libssh.so.4');
    my @api=(
      [ssh_version=>['int'],'string'],[ssh_init=>[],'int'],
      [ssh_new=>[],'opaque'],[ssh_free=>['opaque'],'void'],
      [ssh_set_blocking=>['opaque','int'],'void'],[ssh_is_connected=>['opaque'],'int'],
      [ssh_get_status=>['opaque'],'int'],[ssh_get_poll_flags=>['opaque'],'int'],[ssh_get_fd=>['opaque'],'int'],
      [ssh_set_counters=>['opaque','opaque','opaque'],'void'],
      [ssh_disconnect=>['opaque'],'void'],[ssh_blocking_flush=>['opaque','int'],'int'],[ssh_silent_disconnect=>['opaque'],'void'],
      [ssh_bind_new=>[],'opaque'],[ssh_bind_free=>['opaque'],'void'],
      [ssh_bind_set_blocking=>['opaque','int'],'void'],
      [[ssh_bind_options_set=>'bind_str']=>['opaque','int','string'],'int'],
      [[ssh_bind_options_set=>'bind_bool']=>['opaque','int','uint8*'],'int'],
      [ssh_bind_accept_fd=>['opaque','opaque','int'],'int'],[ssh_handle_key_exchange=>['opaque'],'int'],
      [ssh_set_auth_methods=>['opaque','int'],'void'],
      [[ssh_options_set=>'opt_str']=>['opaque','int','string'],'int'],
      [[ssh_options_set=>'opt_int']=>['opaque','int','int*'],'int'],
      [[ssh_options_set=>'opt_bool']=>['opaque','int','uint8*'],'int'],
      [ssh_connect=>['opaque'],'int'],[ssh_session_is_known_server=>['opaque'],'int'],
      [ssh_session_update_known_hosts=>['opaque'],'int'],
      [ssh_userauth_password=>['opaque','string','string'],'int'],
      [ssh_message_get=>['opaque'],'opaque'],[ssh_message_type=>['opaque'],'int'],[ssh_message_subtype=>['opaque'],'int'],
      [ssh_message_free=>['opaque'],'void'],[ssh_message_reply_default=>['opaque'],'int'],
      [ssh_message_auth_set_methods=>['opaque','int'],'int'],[ssh_message_auth_user=>['opaque'],'string'],
      [ssh_message_auth_password=>['opaque'],'string'],[ssh_message_auth_reply_success=>['opaque','int'],'int'],
      [ssh_message_service_service=>['opaque'],'string'],[ssh_message_service_reply_success=>['opaque'],'int'],
      [ssh_message_channel_request_open_reply_accept=>['opaque'],'opaque'],
      [ssh_message_channel_request_channel=>['opaque'],'opaque'],[ssh_message_channel_request_reply_success=>['opaque'],'int'],
      [ssh_channel_new=>['opaque'],'opaque'],[ssh_channel_open_session=>['opaque'],'int'],
      [ssh_channel_request_shell=>['opaque'],'int'],[ssh_channel_is_open=>['opaque'],'int'],[ssh_channel_is_eof=>['opaque'],'int'],
      [ssh_channel_window_size=>['opaque'],'uint32'],[ssh_channel_read_nonblocking=>['opaque','opaque','uint32','int'],'int'],
      [ssh_channel_write=>['opaque','opaque','uint32'],'int'],[ssh_channel_free=>['opaque'],'void'],[ssh_channel_send_eof=>['opaque'],'int'],[ssh_channel_request_send_exit_status=>['opaque','int'],'int'],[ssh_channel_close=>['opaque'],'int'],
      [ssh_pki_generate=>['int','int','opaque*'],'int'],[ssh_key_free=>['opaque'],'void'],
      [ssh_pki_export_privkey_file=>['opaque','string','opaque','opaque','string'],'int'],
      [ssh_pki_export_pubkey_file=>['opaque','string'],'int'],
    );
    for my $a (@api) { $f->attach($a->[0]=>$a->[1]=>$a->[2]); }
    my $v=ssh_version(0)//'';
    my ($ma,$mi,$pa)=$v =~ /\A(\d+)\.(\d+)\.(\d+)/;
    die "DXSSH: requires libssh >= 0.10.6\n" unless defined($pa) && ($ma>0 || $mi>10 || ($mi==10 && $pa>=6));
    die "DXSSH: libssh init failed\n" unless ssh_init()==0;
    $ffi=$f;
    return $v;
}
sub new_bind {
    my ($key)=@_;
    my $b=ssh_bind_new() or die "DXSSH: bind allocation failed\n";
    my $false=0;
    unless (bind_bool($b,BIND_PROCESS_CONFIG,\$false)==0 && bind_str($b,BIND_HOSTKEY,$key)==0) {
        ssh_bind_free($b); die "DXSSH: host key configuration failed\n";
    }
    ssh_bind_set_blocking($b,0);
    return $b;
}
sub set_client_options {
    my ($s,$host,$port,$user,$known,$fd)=@_;
    my $false=0;
    return opt_bool($s,OPT_PROCESS_CONFIG,\$false)==0 && opt_str($s,OPT_HOST,$host)==0 &&
      opt_str($s,OPT_PORT_STR,"$port")==0 && opt_str($s,OPT_USER,$user)==0 &&
      opt_str($s,OPT_KNOWNHOSTS,$known)==0 && opt_str($s,OPT_GLOBAL_KNOWNHOSTS,'/dev/null')==0 &&
      opt_int($s,OPT_FD,\$fd)==0;
}
# Public libssh.h ssh_counter_struct: four consecutive uint64_t fields
# (in_bytes, out_bytes, in_packets, out_packets). Use an aligned C allocation.
# Compare the raw 8-byte packet stamp (no numeric/byte-order assumption).
# The caller owns the allocation until after ssh_free().
sub packet_counter_new {
    my $p=calloc(4,8) or die "DXSSH: counter allocation failed\n";
    return $p;
}
sub packet_counter_stamp {
    my ($p)=@_;
    die "DXSSH: missing packet counter\n" unless $p;
    return buffer_to_scalar($p+16,8);
}
sub packet_counter_free {
    my ($p)=@_; free($p) if $p;
}
sub read_channel {
    my ($ch,$stderr)=@_;
    my $b="\0"x16384;
    my ($ptr,$len)=scalar_to_buffer($b);
    my $n=ssh_channel_read_nonblocking($ch,$ptr,$len,$stderr||0);
    return ($n,$n>0?substr($b,0,$n):'');
}
sub write_channel {
    my ($ch,$b)=@_;
    my ($ptr,$len)=scalar_to_buffer($b);
    return ssh_channel_write($ch,$ptr,$len);
}
sub generate_key {
    my ($path)=@_;
    die "DXSSH: key path already exists\n" if lstat($path) || lstat("$path.pub");
    my $key;
    die "DXSSH: key generation failed\n" unless ssh_pki_generate(5,0,\$key)==0 && $key;
    my $old=umask(0077);
    my $ok=ssh_pki_export_privkey_file($key,undef,undef,undef,$path)==0 && ssh_pki_export_pubkey_file($key,"$path.pub")==0;
    umask($old); ssh_key_free($key);
    die "DXSSH: key export failed\n" unless $ok;
    chmod 0600,$path,"$path.pub";
    return 1;
}
1;
