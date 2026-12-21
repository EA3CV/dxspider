#
# Import QSL information to the local database
#
# Copyright (c) 2010 Dirk Koopman G1TLH
#

my ($self, $line) = @_;
my ($fn) = $line;
return (1, $self->msg('e5')) if $self->priv < 9;
return (1, "import_dxqsl: <pathname to import from>") unless $fn;

#$DB::single=1;

return (1, $self->msg('db3', 'QSL')) unless $QSL::dbh;

$fn =~ s/^\s+|\s+$//g;
# three argument open: the name is only ever a file to read
open(my $if, '<', $fn) or return(1, $self->msg('e30', $fn));
my $count = 0;
my $rejected = 0;
while (<$if>) {
	next if /^\s*"call","manager","spots","unix timet","last spotter"\s*$/;
	chomp;
	my @fields = split /\s*,\s*/, $_, -1;
	my ($call, $manager, $c, $t, $by) = @fields;
	if (@fields == 5 && $call && $manager && $by && defined($c) && $c =~ /\A[0-9]+\z/
			&& defined($t) && $t =~ /\A[0-9]+\z/) {
		$call = uc $call;
		my $q = QSL::get($call) || QSL->new($call);
		my ($r) = grep {$_->[0] eq $manager} @{$q->[1]};
		if ($r) {
			$r->[1] += $c;
			if ($t > $r->[2]) {
				$r->[2] = $t;
				$r->[3] = $by;
			}
		} else {
			$r = [$manager, 0 + $c, 0 + $t, $by];
			unshift @{$q->[1]}, $r;
		}
		my $saved = eval { $q->put };
		unless ($saved) {
			$if->close;
			return (1, $self->msg("db10", $count, $fn, 'dxqsl'),
				"QSL import: record write failed; rejected rows: $rejected");
		}
		++$count;
	} else {
		++$rejected;
	}
}

my $read_error = $if->error;
my $closed = $if->close;
my $summary = $self->msg("db10", $count, $fn, 'dxqsl');
return (1, $summary, "QSL import: read failed; rejected rows: $rejected") if $read_error;
return (1, $summary, "QSL import: close failed: $!") unless $closed;
return (1, $summary, "QSL import: rejected rows: $rejected") if $rejected;
return (1, $summary);
