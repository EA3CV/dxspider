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

my $if = IO::File->new("$fn") or return(1, $self->msg('e30', $fn));
my $count = 0;
while (<$if>) {
	next if /^\s+"/;
	chomp;
	my ($call, $manager, $c, $t, $by) = split /\s*,\s*/;
	if ($call && $manager && $by && defined($c) && $c =~ /\A[0-9]+\z/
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
		$q->put;
		++$count;
	}
}

$if->close;

return(0, $self->msg("db10", $count, $fn, 'dxqsl'));
