#
# load the the keps file after changing it
#
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 5;

if ($line =~ /^(\d+)$/) {
	my $msgno = $1;
	my $mref = DXMsg::get($msgno);
	return (1, $self->msg('m4', $msgno)) unless $mref;
	return (1, $self->msg('sat5')) unless $mref->subject =~ /\b\d{3,6}\.AMSAT\b/i;
	my $fn = DXMsg::filename($msgno);
	local $ENV{DXSPIDER_ROOT} = $main::root;
	open my $fh, '-|', $^X, "$main::root/perl/convkeps.pl", $fn
		or return (1, "Cannot run convkeps.pl: $!");
	my @in = <$fh>;
	my $read_error = $fh->error;
	my $closed = close $fh;
	return (1, @in, 'Keps conversion failed') if $read_error || !$closed;
	my @load = Sun::load($self);
	return (1, @in, @load) if @in || @load;
	return (1, $self->msg('ok'));
}
my @out = Sun::load($self);
@out = ($self->msg('ok')) if !@out;
return (1, @out); 
