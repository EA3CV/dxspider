#
# Reload the DB list
#
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->priv < 9;
my $ok = eval { DXDb::load(); 1 };
return (1, $@ || "Cannot load database descriptors") unless $ok;
return (1, 'Ok');
