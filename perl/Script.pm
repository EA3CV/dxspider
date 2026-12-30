#
# module to do startup script handling
#
# Copyright (c) 2001 Dirk Koopman G1TLH
#
#
#

package Script;

use strict;

use DXUtil;
use DXDebug;
use DXChannel;
use DXCommandmode;
use DXVars;
use IO::File;
use File::Temp qw(tempfile);
use File::Copy qw(copy);
use Errno qw(EIO);

my $base = "$main::root/scripts";

sub clean
{
	my $s = shift;
	$s =~ s/[^-\w\.]//g;
	return $s;
}

sub new
{
	my $pkg = shift;
	my $script = clean(shift);
	my $mybase = shift || $base;
	my $fn = "$mybase/$script";

	my $self = {call => $script};
	my $fh = IO::File->new($fn);
	if ($fh) {
		$self->{fn} = $fn;
	} else {
		$fn = "$mybase/" . lc $script;
		$fh = IO::File->new($fn);
		if ($fh) {
			$self->{fn} = $fn;
		} else {
			return undef;
		}
	}
	my @lines;
	while (<$fh>) {
		chomp;
		push @lines, $_;
	}
	my $read_error = $fh->error;
	my $closed = $fh->close;
	return undef if $read_error || !$closed;
	$self->{lines} = \@lines;
	$self->{inscript} = 1;
	return bless $self, $pkg;
}

sub run
{
	my $self = shift;
	my $dxchan = shift;
	my $return_output = shift;
	my @out;
	
	foreach my $l (@{$self->{lines}}) {
		unless ($l =~ /^\s*\#/ || $l =~ /^\s*$/) {
			$dxchan->inscript(1) if $self->{inscript};
			my $ok = eval { push @out, DXCommandmode::run_cmd($dxchan, $l); 1 };
			my $error = $@;
			# never leave the channel marked as running a script
			$dxchan->inscript(0) if $self->{inscript};
			die $error unless $ok;
			last if @out && $l =~ /^pri?v?(?:\s|$)/i;
		}
	}
	if ($return_output) {
		return @out;
	} else {
		if ($dxchan->can('send_ans')) {
			$dxchan->send_ans(@out);
		} else {
			dbg($_) for @out;
		}
	}
	return ();
}

sub inscript
{
	my $self = shift;
	$self->{inscript} = shift if @_;
	return $self->{inscript};
}

sub store
{
	my $call = clean(lc shift);
	my $ref = ref $_[0] ? shift : \@_;
	my $fn = "$base/$call";
	my $count = scalar @$ref;

	# An empty script removes the active file, keeping its usual backup.
	# Do not create an empty replacement that would have to be removed again.
	if (!$count) {
		return undef unless -d $base;
		if (-e $fn) {
			return undef unless -f $fn && rename($fn, "$fn.o");
		}
		return 0;
	}

	my ($stage, $backup, $fh, $bh);
	my $ok = eval {
		($fh, $stage) = tempfile('.startup-XXXXXX', DIR => $base, UNLINK => 0);
		my $mode = 0666 & ~umask();
		chmod($mode, $stage) or die "chmod: $!";
		for (@$ref) {
			$fh->print("$_\n") or die "write: $!";
		}
		$fh->close or die "close: $!";
		undef $fh;

		# Prepare the historical .o copy without moving the active script.
		if (-e $fn) {
			my @st = stat($fn);
			die "Not a regular script" unless @st && -f _;
			($bh, $backup) = tempfile('.startup-XXXXXX', DIR => $base, UNLINK => 0);
			copy($fn, $bh) or die "backup copy: $!";
			$bh->close or die "backup close: $!";
			undef $bh;
			my @bst = stat($backup);
			die "backup stat: $!" unless @bst;
			if ($bst[4] != $st[4] || $bst[5] != $st[5]) {
				chown($st[4], $st[5], $backup) or die "backup owner: $!";
			}
			chmod($st[2] & 07777, $backup) or die "backup mode: $!";
			utime($st[8], $st[9], $backup) or die "backup time: $!";
			rename($backup, "$fn.o") or die "backup rename: $!";
			undef $backup;
		}
		rename($stage, $fn) or die "script rename: $!";
		undef $stage;
		1;
	};
	unless ($ok) {
		my $err = $! || EIO;
		$fh->close if $fh && defined fileno($fh);
		$bh->close if $bh && defined fileno($bh);
		unlink $stage if defined $stage;
		unlink $backup if defined $backup;
		$! = $err;
		return undef;
	}
	return $count;
}

sub lines
{
	my $self = shift;
	return @{$self->{lines}};
}

sub erase
{
	my $self = shift;
	unlink $self->{fn};
}
