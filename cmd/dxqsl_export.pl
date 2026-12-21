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

$fn =~ s/^\s+|\s+$//g;
my $count = 0;
# written to a temporary file: the previous export is only replaced on success
my $error = DXUtil::write_file_atomic($fn, sub {
    my $of = shift;
    $of->print(q{"call","manager","spots","unix timet","last spotter"}."\n")
        or die "QSL export: header write failed: $!";
    my $sth = $QSL::dbh->prepare(q{SELECT key,value FROM kv ORDER BY key})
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
});
return (1, "$error; rows read before failure: $count; $fn not replaced") if defined $error;
return (1, $self->msg("db13", $count, 'dxqsl', $fn));
