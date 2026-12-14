#
# Export QSL information from the local database
#
# Copyright (c) 2010 Dirk Koopman G1TLH
#

my ($self, $line) = @_;
my ($fn) = $line;
return (1, $self->msg('e5')) if $self->priv < 9;
return (1, "export_dxqsl: <pathname to export to>") unless $fn;

#$DB::single=1;

return (1, $self->msg('db3', 'QSL')) unless $QSL::dbh;

my $of = IO::File->new(">$fn") or return(1, $self->msg('e30', $fn));
my $count = 0;
my $sth;
my $ok = eval {
    $of->print(q{"call","manager","spots","unix timet","last spotter"}."\n")
        or die "QSL export: header write failed: $!";
    $sth = $QSL::dbh->prepare(q{SELECT key,value FROM kv ORDER BY key})
        or die "QSL export: query preparation failed";
    defined($sth->execute) or die "QSL export: query execution failed";
    while (my ($k, $v) = $sth->fetchrow_array) {
        die "QSL export: missing key" unless defined($k) && length($k);
        my $q = QSL::decode($v);
        die "QSL export: invalid record for $k" unless $q && ref($q->[1]) eq 'ARRAY';
        for (@{$q->[1]}) {
            $of->print(join(',', $k, $_->[0], $_->[1], $_->[2], $_->[3])."\n")
                or die "QSL export: record write failed: $!";
            ++$count;
        }
    }
    die "QSL export: query read failed" if $sth->err;
    $sth->finish or die "QSL export: query finish failed";
    undef $sth;
    1;
};
my $error = $@ || 'QSL export failed';
eval { $sth->finish if $sth };
my $closed = $of->close;
return (1, "$error; rows written before failure: $count") unless $ok;
return (1, "QSL export: close failed: $!; rows written before failure: $count") unless $closed;
return(0, $self->msg("db13", $count, 'dxqsl', $fn));
