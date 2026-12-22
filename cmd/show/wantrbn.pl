#
# Show the effective RBN/Skimmer settings.
#

my ($self, $line) = @_;
my @args = split ' ', uc $line;
return (1, $self->msg('e39', $line)) if @args > 1;
my $call = @args ? $args[0] : $self->call;
return (1, $self->msg('e5')) if $call ne $self->call && $self->priv < 9;
my $user = DXUser::get_current($call);
return (1, $self->msg('e3', "Show Skimmer", $call)) unless $user;

my $enabled = $user->wantrbn;
my @out = ('RBN feed : ' . ($enabled ? 'Enabled' : 'Disabled'), '',
	'Mode       Status      Processing',
	'---------  ----------  ----------');
for my $entry (
	[CW => 'wantcw'], [BCN => 'wantbeacon'], [DXF => 'wantbeacon'],
	[PSK => 'wantpsk'], [FSK => 'wantpsk'], [MSK => 'wantpsk'],
	[RTTY => 'wantrtty'], [FT8 => 'wantft'], [FT4 => 'wantft']
) {
	my ($mode, $field) = @$entry;
	my $active = $enabled && $user->$field();
	my $processing = $active ? ($field eq 'wantbeacon' && $user->wantbeaconraw ? 'RAW' : 'Normal') : '-';
	push @out, sprintf('%-9s  %-10s  %s', $mode, $active ? 'Enabled' : 'Disabled', $processing);
}
push @out, '';
return (1, @out);
