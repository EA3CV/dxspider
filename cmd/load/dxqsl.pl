#
# load the QSL file after changing it
#
my $self = shift;
return (1, $self->msg('e5')) if $self->priv < 9;
my $r = eval { QSL::init(1) };
my $err = $@ || "$!";
my @out;
push @out, $self->msg($r ? 'ok':'e2', $err);
return (1, @out);
