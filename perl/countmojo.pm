# Show how many nodes have updated to the latest version
#
# To use: grepdbg countmojo.pm
#

package main;

my %count;
my %countold;
my %ccc;

my $gitbranch = 'none';
my $gitversion = 'none';
my $build = 'none';
my $version = 'none';
my $rank = 0;

sub begin
{
	# determine the real Git build number and branch
	my $desc;
	eval {$desc = `git --git-dir=$root/.git describe --long`};
	if (!$@ && $desc) {
		my ($v, $s, $b, $g) = $desc =~ /^([\d\.]+)(?:\.(\d+))?-(\d+)-g([0-9a-f]+)/;
		$version = $v;
		my $subversion = $s || 0; # not used elsewhere
		$build = $b || 0;
		$gitversion = "$g\[r]";
	}
	if (!$@) {
		my @branch;

		eval {@branch = `git --git-dir=$root/.git branch`};
		unless ($@) {
			for (@branch) {
				my ($star, $b) = split /\s+/;
				if ($star eq '*') {
					$gitbranch = $b;
					last;
				}
			}
		}
	}

	($version) = $version =~ /^\d+\.(\d+)/;
	$version = $version + 5400;

	# override build no
	while (@ARGV) {
		my $b = shift @ARGV;
		if ($b =~ /^\d+$/) {
			$build = $b;
		}
		if ($b eq 'rank') {
			$rank = 1;
		}
	}
}

sub handle
{
	my $line = $_;
	
	return unless $line =~ / I /;

	my ($call, $buildup) = $line =~ /PC92\^([^\^]+)\^[-\d+\.]+\^K\^([^\^]+)/;
	return unless $call;
	
	my ($vcall, $ver, $b) = split ':', $buildup;

	if ($ver eq $version) {
		$count{$call} = $b;
	} else {
		$ccc{$call} = $b if $ver >= 3000 && $ver < 4000;
		$countold{$call} = $b; 
	}
}

sub total
{
	my $good = 0;
	my $bad = 0;

	foreach my $k (keys %count) {
		my $b = $count{$k};
		if ($b == $build) {
			++$good;
		} else {
			++$bad;
		}
	}

	my $old = keys %countold;
	my $mojo = $good + $bad;
	
	if ($rank) {
		my @rankedkeys = sort {$count{$a} <=> $count{$b}} keys %count;
		my $c = 1;
		my $flag;
		my $rk = shift @rankedkeys;
		my $rv = $count{$rk};
		my $last = $rv;
		printf "%10s: %d", $rk, $rv;
		
		foreach $rk (@rankedkeys) {
			$rv = $count{$rk};
			if ($last != $rv) {
				print "  = $c build $last\n";
				$c = 0;
			} else {
				print "\n";
			}
			printf "%10s: %d", $rk, $rv;
			++$c;
			$last = $rv;
		}
		printf "  = $c build $last\n";
	}

	my $ccc = keys %ccc;
	my $all = $mojo + $old;
	my $percentall = $all ? $good * 100 / $all : 0;
	my $percentmojo = $mojo ? $good * 100 / $mojo : 0;
	my $total = $good + $bad + $old;
	
	printf "Current mojo version/build $version/$build updated $good/$mojo (%.2f%%) not updated: $bad others: $old (CCC: $ccc) total: $total\n", $percentmojo, $percentall; 
	
}

1;
