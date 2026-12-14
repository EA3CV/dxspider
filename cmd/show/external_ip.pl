sub handle
{
    my $self = shift;
    return (1, $self->msg('e5')) if $self->priv < 8;
    require DXPublicIP;
    my $ip = DXPublicIP::published() // 'unknown';
    my $channel = $main::me ? ($main::me->{hostname} || 'unknown') : 'unknown';
    my $route = $main::routeroot ? ($main::routeroot->ip || 'unknown') : 'unknown';
    return (1, "Public IP: $ip", "Node hostname: $channel", "Routing IP: $route",
        "Internal listener: $main::clusteraddr",
        "Client hostname: " . ($self->{hostname} || 'unknown'));
}
