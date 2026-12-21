#!/usr/bin/perl -w
#
# Database Handler module for DXSpider
#
# Copyright (c) 1999 Dirk Koopman G1TLH
#

package DXDb;

use strict;
use DXVars;
use DXLog;
use DXUtil;
use DB_File;
use Data::Dumper ();
use Scalar::Util qw(blessed reftype);
use DXDebug;

use vars qw($opentime $dbbase %avail %valid $lastprocesstime $nextstream %stream);

$opentime = 5*60;				# length of time a database stays open after last access
$dbbase = "$main::root/db";		# where all the databases are kept;
%avail = ();					# The hash contains a list of all the databases
%valid = (
		  accesst => '9,Last Accs Time,atime',
		  allowread => '9,Allowed read,parray',
		  allowupd => '9,Allow upd,parray',
		  atemplate => '9,App Templates,parray',
		  cal => '0,No Key txt',
		  chain => '0,Search these,parray',
		  createt => '9,Create Time,atime',
		  db => '9,DB Tied hash',
		  denyread => '9,Deny read,parray',
		  denyupd => '9,Deny upd,parray',
		  disable => '0,Disabled?,yesno',
		  fwdupd => '9,Forw upd to,parray',
		  help => '0,Help txt,parray',
		  lastt => '9,Last Upd Time,atime',
		  localcmd => '0,Local Command',
		  name => '0,Name',
		  nf => '0,Not Found txt',
		  post => '0,Tail txt',
		  pre => '0,Heading txt',
		  remote => '0,Remote Database',
		  tae => '9,End App txt',
		  te => '9,End Upd txt',
		  template => '9,Upd Templates,parray',
		 );

$lastprocesstime = time;
$nextstream = 0;
%stream = ();

# allocate a new stream for this request
sub newstream
{
	my $call = uc shift;
	my $node = shift;			# the node which is being asked
	my $n = ++$nextstream;
	$stream{$n} = { n=>$n, call=>$call, t=>$main::systime };
	$stream{$n}->{node} = uc $node if $node;
	return $n;
}

# does a reply for this stream say that it comes from the node which was asked?
# This is the originating node in the frame, not the neighbour which carried
# it, and it is a consistency check: it does not authenticate the sender.
sub _from_asked_node
{
	my ($stream, $node) = @_;
	return 1 unless $stream->{node};
	return 1 if uc($node // '') eq $stream->{node};
	dbg("DXDb: reply for stream $stream->{n} from $node, but $stream->{node} was asked, ignored") if isdbg('chanerr');
	return 0;
}

# delete a stream
sub delstream
{
	my $n = shift;
	delete $stream{$n};
}

# get a stream
sub getstream
{
	my $n = shift;
	return $stream{$n};
}

# Preserve the historical uppercase descriptor filename preference.
sub _descriptor_file
{
	return -e "$dbbase/DBS.pl" || -l "$dbbase/DBS.pl"
		? "$dbbase/DBS.pl" : "$dbbase/dbs.pl";
}

# Load the candidate before discarding the active descriptors.
sub load
{
	my $fn = _descriptor_file();
	unless (-e $fn || -l $fn) {
		die "Missing database descriptor file $fn\n" if %avail;
		return 1;
	}
	open my $fh, '<', $fn or die "Cannot read $fn: $!\n";
	local $/;
	my $s = <$fh>;
	my $read_error = $fh->error;
	my $closed = close $fh;
	die "Cannot read complete database descriptor file $fn\n" if $read_error || !$closed;
	die "Invalid empty database descriptor file $fn\n" unless defined $s && length $s;
	my $a;
	eval "\$a = $s";
	die "Cannot load database descriptors $fn: $@" if $@;
	die "Invalid database descriptor table $fn\n" unless ref($a) eq 'HASH';
	for my $name (keys %$a) {
		my $v = $a->{$name};
		die "Invalid database descriptor $name in $fn\n"
			unless blessed($v) && $v->isa('DXDb') && reftype($v) eq 'HASH'
			&& defined $v->{name} && $v->{name} eq $name;
	}
	closeall();
	%avail = %$a;
	return 1;
}

# Persist a candidate descriptor map without serialising open DB handles.
sub save
{
	my $candidate = shift || \%avail;
	my %snapshot;
	for my $name (keys %$candidate) {
		my $desc = $candidate->{$name};
		my %fields = %$desc;
		delete $fields{db};
		$snapshot{$name} = bless \%fields, ref($desc);
	}
	my $dd = Data::Dumper->new([\%snapshot]);
	$dd->Indent(1)->Terse(1)->Quotekeys(0);
	my $err = DXUtil::write_file_atomic(_descriptor_file(), $dd->Dumpxs);
	die "Cannot save database descriptors: $err\n" if defined $err;
	closeall();
	return 1;
}

# get the descriptor of the database you want.
sub getdesc
{
	return undef unless %avail;
	
	my $name = lc shift;
	my $r = $avail{$name};

	# search for a partial if not found direct
	unless ($r) {
		for (sort { $a->{name} cmp $b->{name} }values %avail) {
			if ($_->{name} =~ /^\Q$name\E/) {
				$r = $_;
				last;
			}
		}
	}
	return $r;
}

# open it
sub open
{
	my $self = shift;
	$self->{accesst} = $main::systime;
	return $self->{db} if $self->{db};
	my %hash;
	$self->{db} = tie %hash, 'DB_File', "$dbbase/$self->{name}";
#	untie %hash;
	return $self->{db};
}

# close it
sub close
{
	my $self = shift;
	if ($self->{db}) {
		undef $self->{db};
		delete $self->{db};
	}
}

# close all
sub closeall
{
	if (%avail) {
		for (values %avail) {
			$_->close();
		}
	}
}

# get a value from the database
sub getkey
{
	my $self = shift;
	my $key = uc shift;
	my $value;

	# massage the key
	$key =~ s/[\@\$\&\%\*]+//g;
	$key =~ s/^[\.\/]+//g;
	
	# make sure we are open (but do not let a lookup create a missing database file)
	$self->open if $self->{localcmd} || -e "$dbbase/$self->{name}";
	if ($self->{localcmd}) {
		my $dxchan = $main::me;
		$dxchan->{remotecmd} = 1; # for the benefit of any command that needs to know
		my $oldpriv = $dxchan->{priv};
		$dxchan->{priv} = 0;
		my @in = (DXCommandmode::run_cmd($dxchan, "$self->{localcmd} $key"));
		$dxchan->{priv} = $oldpriv;
		delete $dxchan->{remotecmd};
		return @in ? join("\n", @in) : undef;
	} elsif ($self->{db}) {
		my $s = $self->{db}->get($key, $value);
		return $s ? undef : $value;
	}
	return undef;
}

# put a value to the database
sub putkey
{
	my $self = shift;
	my $key = uc shift;
	my $value = shift;

	# massage the key in the same way as getkey, otherwise the value could
	# never be found again. Keys that getkey can find are not changed.
	$key =~ s/[\@\$\&\%\*]+//g;
	$key =~ s/^[\.\/]+//g;

	# make sure we are open
	$self->open;
	if ($self->{db}) {
		my $s = $self->{db}->put($key, $value);
		return $s ? undef : 1;
	}
	return undef;
}

# flush the records written by putkey to the database file.
# DB_File::sync returns 0 on success and -1 (setting $!) on error
sub sync
{
	my $self = shift;
	return undef unless $self->{db};
	return $self->{db}->sync == 0 ? 1 : undef;
}

# create a new database params: <name> [<remote node call>]
sub new
{
	my $self = bless {};
	my $name = shift;
	my $remote = shift;
	my $chain = shift;
	my $cmd = shift;
	
	$self->{name} = lc $name;
	$self->{remote} = uc $remote if $remote;
	$self->{chain} = $chain if $chain && ref $chain;
	$self->{accesst} = $self->{createt} = $self->{lastt} = $main::systime;
	$self->{localcmd} = lc $cmd if $cmd;
	
	unless (-d $dbbase) {
		mkdir $dbbase, 02775 or die "Cannot create database directory $dbbase: $!\n";
	}
	my %candidate = (%avail, $self->{name} => $self);
	save(\%candidate);
	%avail = %candidate;
	return $self;
}

# delete a database
sub delete
{
	my $self = shift;
	my %candidate = %avail;
	delete $candidate{$self->{name}};
	# Publish the descriptor change first; a failed save must not delete data.
	save(\%candidate);
	$self->close;
	my $fn = "$dbbase/$self->{name}";
	unless (unlink($fn) || $!{ENOENT}) {
		my $err = "$!";
		my $restored = eval { save(\%avail); 1 };
		unless ($restored) {
			my $rollback_error = $@;
			%avail = %candidate;
			die "Cannot remove database file $fn: $err; descriptor restoration failed: $rollback_error";
		}
		die "Cannot remove database file $fn: $err\n";
	}
	%avail = %candidate;
	return 1;
}


#
# process intermediate lines for an update
# NOTE THAT THIS WILL BE CALLED FROM DXCommandmode and the
# object will be a DXChannel (actually DXCommandmode)
#
sub normal
{
	
}

#
# periodic maintenance
#
# just close any things that haven't been accessed for the default
# time 
#
#
sub process
{
	if ($main::systime - $lastprocesstime >= 60) {
		if (%avail) {
			for (values %avail) {
				if ($main::systime - $_->{accesst} > $opentime) {
					$_->close;
				}
			}
		}
		$lastprocesstime = $main::systime;
	}
}

sub handle_37
{		

}

sub handle_44
{	
	my $self = shift;

	# incoming DB Request
	my @in = DXCommandmode::run_cmd($self, "dbshow $_[4] $_[5]");
	sendremote($self, $_[2], $_[3], @in);
}

sub handle_45
{		
	my $self = shift;

	# incoming DB Information
	my $n = getstream($_[3]);
	if ($n && _from_asked_node($n, $_[2])) {
		my $mchan = DXChannel::get($n->{call});
		$mchan->send($_[2] . ":$_[4]") if $mchan;
	}
}

sub handle_46
{		
	my $self = shift;

	# incoming DB Complete
	my $n = getstream($_[3]);
	delstream($_[3]) if $n && _from_asked_node($n, $_[2]);
}

sub handle_47
{
}

sub handle_48
{
}

# send back a trache of data to the remote
# remember $dxchan is a dxchannel
sub sendremote
{
	my $dxchan = shift;
	my $tonode = shift;
	my $stream = shift;

	for (@_) {
		$dxchan->send(DXProt::pc45($main::mycall, $tonode, $stream, $_));
	}
	$dxchan->send(DXProt::pc46($main::mycall, $tonode, $stream));
}

# print a value from the db reference
sub print
{
	my $self = shift;
	my $s = shift;
	return $self->{$s} ? $self->{$s} : undef; 
} 

# various access routines

#
# return a list of valid elements 
# 

sub fields
{
	return keys(%valid);
}

#
# return a prompt for a field
#

sub field_prompt
{ 
	my ($self, $ele) = @_;
	return $valid{$ele};
}

#no strict;
sub AUTOLOAD
{
	no strict;
	my $name = $AUTOLOAD;
	return if $name =~ /::DESTROY$/;
	$name =~ s/^.*:://o;
  
	confess "Non-existant field '$AUTOLOAD'" if !$valid{$name};
	# this clever line of code creates a subroutine which takes over from autoload
	# from OO Perl - Conway
	*$AUTOLOAD = sub {@_ > 1 ? $_[0]->{$name} = $_[1] : $_[0]->{$name}};
        goto &$AUTOLOAD;
}

1;
