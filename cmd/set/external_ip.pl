# DXSpider core public IP refresh. The command may also be called from the
# native crontab: run_cmd("set/external_ip")
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 8 && $self != $main::me;
require DXPublicIP;
my ($arg) = split /\s+/, ($line || '');
if ($arg) {
    return (1, 'set/external_ip: invalid public IP') unless DXPublicIP::valid_public_ip($arg);
    my $changed = DXPublicIP::set_explicit($arg);
    my $ip = DXPublicIP::public_address();
    return (1, $changed ? "set/external_ip: public IP set to $ip" : "set/external_ip: unchanged $ip (consumers synchronised)");
}
# Native cron uses the node channel; preserve the automatic discovery opt-out.
return (1, 'set/external_ip: automatic discovery disabled')
    if $self == $main::me && $DXProt::disable_set_external_ip;
my $accepted = DXPublicIP::refresh(sub {
    my ($ip, $changed) = @_;
    my $message = defined $ip
        ? "set/external_ip: " . ($changed ? "public IP changed to $ip" : "public IP unchanged $ip (consumers synchronised)")
        : 'set/external_ip: all public IP providers unavailable; ' .
          (DXPublicIP::published() ? 'keeping ' . DXPublicIP::published() : 'public address unknown');
    LogDbg('publicip', $message);
    my $current = DXChannel::get($self->call);
    $self->send($message) if $self != $main::me && $current && $current == $self;
});
return (1, $accepted ? 'set/external_ip: discovery started' : 'set/external_ip: discovery already in progress');
