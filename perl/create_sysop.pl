#!/usr/bin/env perl
#
# create a NEW user database and the sysop record
#
# WARNING - running this will destroy any existing user database
#
# Copyright (c) 1998 Dirk Koopman G1TLH
#
#
# 

# make sure that modules are searched in the order local then perl
BEGIN {
	# root of directory tree for this system
	$root = "/spider"; 
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};

	unshift @INC, "$root/perl"; # this IS the right way round!
	unshift @INC, "$root/local";
}

use DXVars;
use SysVar;
use DXUser;
use DXUtil;

sub delete_it
{
	DXUser::del_file();
}

sub create_it
{
	create_node();
	create_alias();
}

# is there a stored record, readable or not?
sub have_record
{
	my $call = uc shift;
	if ($DXUser::dbh) {
		my ($n) = $DXUser::dbh->selectrow_array('SELECT COUNT(*) FROM users WHERE call = ?', undef, $call);
		return $n;
	}
	my $data;
	return $DXUser::dbm->get($call, $data) == 0;
}

sub create_node
{
	# Write the completed replacement directly; do not delete the old row first.
	my $old = DXUser::get(uc $mycall);	# a replaced record keeps its credentials and SSH identity
	my $self = DXUser->alloc(uc $mycall);
	$self->{alias} = uc $myalias;
	$self->{name} = $myname;
	$self->{qth} = $myqth;
	$self->{qra} = uc $mylocator;
	$self->{lat} = $mylatitude;
	$self->{long} = $mylongitude;
	$self->{email} = $myemail;
	$self->{bbsaddr} = $mybbsaddr;
	$self->{homenode} = uc $mycall;
	$self->{sort} = 'S';		# C - Console user, S - Spider cluster, A - AK1A, U - User, B - BBS
	$self->{priv} = 9;			# 0 - 9 - with 9 being the highest
	$self->{lastin} = 0;
	$self->{dxok} = 1;
	$self->{annok} = 1;

	# write it away
	DXUser::carry_credentials($old, $self) if $old;
	$self->close() or die "Cannot write DXUser $self->{call}\n";
}

sub create_alias
{
	my $old = DXUser::get(uc $myalias);
	my $self = DXUser->alloc(uc $myalias);
	$self->{name} = $myname;
	$self->{qth} = $myqth;
	$self->{qra} = uc $mylocator;
	$self->{lat} = $mylatitude;
	$self->{long} = $mylongitude;
	$self->{email} = $myemail;
	$self->{bbsaddr} = $mybbsaddr;
	$self->{homenode} = uc $mycall;
	$self->{sort} = 'U';		# C - Console user, S - Spider cluster, A - AK1A, U - User, B - BBS
	$self->{priv} = 9;			# 0 - 9 - with 9 being the highest
	$self->{lastin} = 0;
	$self->{dxok} = 1;
	$self->{annok} = 1;
	$self->{lang} = 'en';
	$self->{group} = [qw(local #9000)];

	# write it away
	DXUser::carry_credentials($old, $self) if $old;
	$self->close() or die "Cannot write DXUser $self->{call}\n";

}

die "\$myalias \& \$mycall are the same ($mycall)!, they must be different (hint: make \$mycall = '${mycall}-2';).\n" if $mycall eq $myalias;

$lockfn = "$main::local_data/cluster.lck";       # lock file name (now in local data)
if (-e $lockfn) {
	open(CLLOCK, "$lockfn") or die "Can't open Lockfile ($lockfn) $!";
	my $pid = <CLLOCK>;
	chomp $pid;
	die "Sorry, Lockfile ($lockfn) and process $pid exist, a cluster is running\n" if kill 0, $pid;
	close CLLOCK;
}

$DXUser::v3 = 1;

if (-e "$userfn.v2" || -e "$userfn.v3") {
	print "Do you wish to destroy your user database (THINK!!!) [y/N]: ";
	$ans = <STDIN>;
	if ($ans =~ /^[Yy]/) {
		delete_it();
		DXUser::init(1);
		create_it();
	} else {
		print "Do you wish to reset your cluster and sysop information? [y/N]: ";
		$ans = <STDIN>;
		if ($ans =~ /^[Yy]/) {
			DXUser::init(1);
			create_it();
		}
	}
  
} else {
	# SQL and users.v3j installations have no .v2/.v3 file, yet may
	# already hold these records: ask before replacing them
	DXUser::init(1);
	my @have = grep { have_record($_) } uc $mycall, uc $myalias;
	if (@have) {
		print "Existing records: @have. Replace the cluster and sysop information? [y/N]: ";
		$ans = <STDIN>;
		if (defined $ans && $ans =~ /^[Yy]/) {
			create_it();
		} else {
			# keep what is there, but the node needs both
			create_node() unless have_record($mycall);
			create_alias() unless have_record($myalias);
		}
	} else {
		create_it();
	}
}
DXUser::finish();
exit(0);

