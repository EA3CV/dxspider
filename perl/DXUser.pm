#
# DX cluster user routines
#
# Copyright (c) 1998 - Dirk Koopman G1TLH
#
#
#

package DXUser;

use DXLog;
use DB_File;
use Data::Dumper;
use Fcntl;
use Fcntl qw(:flock);
use IO::File;
use DXDebug;
use DXUtil;
use LRU;
use File::Copy;
use Data::Structure::Util qw(unbless);
use Time::HiRes qw(gettimeofday tv_interval);
use IO::File;
use DXChannel;
use DXJSON;
use DBI;
use JSON::PP ();
use IO::Handle ();
use Encode ();

use strict;

use vars qw(%u $dbm $filename %valid $lastoperinterval $lasttime $lru $lrusize $tooold $veryold $ephold  $v3);

%u = ();
$dbm = undef;
$filename = undef;
$lastoperinterval = 60*24*60*60;
$lasttime = 0;
$lrusize = 5000;
my $day = 86400;
$ephold = $day * 90;		    # bare callsigns with no extra info that come in via protocol
$tooold = $day * 365 * 2;		# this marks an old user who hasn't given enough info to be useful
$veryold = $tooold * 3;	        # Ancient default 9 years
$v3 = 0;
our $maxconnlist = 3;			# remember this many connection time (duration) [start, end] pairs
our $sync_interval = 5;	    # no of secs between commit / begin_work syncs


my $json;
my $dsn;
our $dbh;


# hash of valid elements and a simple prompt
%valid = (
		  'sort' => '0,Type of User', # A - ak1a, U - User, S - spider cluster, B - BBS
		  addr => '0,Full Address',
		  alias => '0,Real Callsign',
		  annok => '9,Accept Announces?,yesno', # accept his announces?
		  autoftx => '0,Allow AutoFTx,yesno',
		  bbs => '0,Home BBS',
		  believe => '1,Believable nodes,parray',
		  buddies => '0,Buddies,parray',
		  build => '1,Build',
		  call => '0,Callsign',
		  clientoutput => '0,User OUT Format',
		  clientinput => '0,User IN Format',
		  connlist => '1,Connections,parraydifft',
		  dxok => '9,Accept DX Spots?,yesno', # accept his dx spots?
		  email => '0,E-mail Address,parray',
		  ftx => '0,Allow FTx,yesno',
		  group => '0,Group,parray',	# used to create a group of users/nodes for some purpose or other
		  hmsgno => '0,Highest Msgno',
		  homenode => '0,Home Node',
		  isolate => '9,Isolate network,yesno',
		  K => '9,Seen on PC92 K,yesno',
		  lang => '0,Language',
		  lastin => '0,Last Time in,cldatetime',
		  lastoper => '9,Last for/oper,cldatetime',
		  lastping => '1,Last Ping at,ptimelist',
		  lastseen => '0,Last Seen,cldatetime',
		  lat => '0,Latitude,slat',
		  lockout => '9,Locked out?,yesno',	# won't let them in at all
		  long => '0,Longitude,slong',
		  maxconnect => '1,Max Connections',
		  name => '0,Name',
		  nextlogin => '9,Next poss.login,htime',
		  nexloginatmax => '9, At max login,htime',
		  node => '0,Last Node',
		  nopings => '9,Ping Obs Count',
		  nothere => '0,Not Here Text',
		  pagelth => '0,Current Pagelth',
		  passphrase => '9,Pass Phrase,yesno',
		  passwd => '9,Password,yesno',
		  pingint => '9,Node Ping interval',
		  priv => '9,Privilege Level',
		  prompt => '0,Required Prompt',
		  qra => '0,Locator',
		  qth => '0,Home QTH',
		  rbnseeme => '0,RBN See Me,yesno',
		  registered => '9,Registered?,yesno',
		  startt => '0,Start Time,cldatetime',
		  user_interval => '0,Prompt IdleTime',
		  version => '1,Version',
		  wantann => '0,Req Announce,yesno',
		  wantann_talk => '0,Talklike Anns,yesno',
		  wantbeacon => '0,Want RBN Beacon,yesno',
		  wantbeaconraw => '0,Want RBN Beacon RAW,yesno',
		  wantbeep => '0,Req Beep,yesno',
		  wantcw => '0,Want RBN CW,yesno',
		  wantdx => '0,Req DX Spots,yesno',
		  wantdxcq => '0,Show CQ Zone,yesno',
		  wantdxitu => '0,Show ITU Zone,yesno',
		  wantecho => '0,Req Echo,yesno',
		  wantemail => '0,Req Msgs as Email,yesno',
		  wantft => '0,Want RBN FT4/8,yesno',
		  wantgtk => '0,Want GTK interface,yesno',
		  wantlogininfo => '0,Login Info Req,yesno',
		  wantpc16 => '9,Want Users from node,yesno',
		  wantpc9x => '0,Want PC9X interface,yesno',
		  wantpsk => '0,Want RBN PSK,yesno',
		  wantrbn => '0,Want RBN spots,yesno',
		  wantroutepc19 => '9,Route PC19,yesno',
		  wantrtty => '0,Want RBN RTTY,yesno',
		  wantsendpc16 => '9,Send PC16,yesno',
		  wanttalk => '0,Req Talk,yesno',
		  wantusstate => '0,Show US State,yesno',
		  wantwcy => '0,Req WCY,yesno',
		  wantwwv => '0,Req WWV,yesno',
		  wantwx => '0,Req WX,yesno',
		  width => '0,Preferred Width',
		  xpert => '0,Expert Status,yesno',
          wantgrid => '0,Show DX Grid,yesno',
		 );

# RBN category aliases. The legacy SET command also accepts the historical
# prefixes; UNSET uses exact category names so callsigns such as FT8ABC
# remain valid targets for a sysop.
sub rbn_category
{
	my ($word, $legacy) = @_;
	$word = uc($word // '');
	my %category = (
		CW => 'wantcw',
		BEACON => 'wantbeacon', BEA => 'wantbeacon', BCN => 'wantbeacon', DXF => 'wantbeacon',
		PSK => 'wantpsk', FSK => 'wantpsk', MSK => 'wantpsk',
		RTTY => 'wantrtty', RTT => 'wantrtty',
		FT => 'wantft', FT8 => 'wantft', FT4 => 'wantft',
		NONE => 'none', NO => 'none',
	);
	return $category{$word} if exists $category{$word};
	return unless $legacy;
	my ($prefix) = $word =~ /^(FT|BCN|BEA|DXF|CW|PSK|MSK|FSK|RTT|NO)/;
	return defined($prefix) ? $category{$prefix} : undef;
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

my $readonly;

#use strict;

#
# initialise the system
#
sub init
{
	my $mode = shift;

	$json = DXJSON->new->canonical(1);

	my $fn = "users";

    my ($user, $pass);

	# initialise the cache
	$lru = LRU->newbase("DXUser", $lrusize);

	if (defined $main::userdsn && $main::userdsn) {
		if ($main::userdsn =~ /:sqlite:/i) {

			my ($db_path) = $main::userdsn =~ /dbname=([^;]+)/;
			my $db_missing = !-e $db_path;

			# Restore only when SQLite is absent; preserve native users.v3j priority.
			_restore_from_user_json_if_missing($main::root, $main::userdsn)
				if $mode != 3 && $db_missing;

			# Fail closed at node start (mode 4): never start with a new, empty user database when there is nothing to restore or import. Installation
			# (create_sysop.pl and the other tools use another mode) still creates it, and a legacy users.v3j is still imported below.
			if ($mode == 4 && !-e $db_path && !-l $db_path && !-e "$main::root/local_data/users.v3j") {
				die "DXUser: user database $db_path does not exist and there is nothing to restore or import (users.v3j, user_json); refusing to start with an empty user database. Restore it, or run create_sysop.pl to create a new one\n";
			}


			$dbh = DBI->connect($main::userdsn, $main::dbuser, $main::dbpass, {
													 RaiseError     => 1,
													 AutoCommit     => 1,
													 sqlite_unicode => 1,
													}) or die "SQLite connect error: $DBI::errstr";

			my $table_exists = _table_exists();

			unless ($table_exists) {
				if ($mode == 4 && !-e "$main::root/local_data/users.v3j") {
					eval { $dbh->disconnect }; undef $dbh;
					die "DXUser: $db_path has no users table and there is nothing to import (users.v3j); refusing to start with an empty user database. Restore it from user_json (remove the empty file first), or run create_sysop.pl to create a new one\n";
				}
				print "[DXUser] Creating SQLite table and importing from users.v3j...\n";
				_create_sqlite_users($mode);
			}

		} elsif ($main::userdsn =~ /:mysql:/i) {
			$dbh = open_database($main::userdsn, $main::dbuser, $main::dbpass) or die qw("cannot open $main::userdsn" );

			my $table_exists = _table_exists('users');
			unless ($table_exists) {
				print "[DXUser] Creating MySQL table and importing from users.v3j...\n";
				_create_table();
				_import_from_v3j() unless $mode == 3;
			}
		} else {
			die "Unsupported DXUser SQL DSN '$main::userdsn'";
		}

	} else {
		# 'original system'

		$filename = localdata("$fn.v3j");

		unless (-e $filename || $mode == 2 ) {
			if (-e localdata("$fn.v3") || -e localdata("$fn.v2")) {
				LogDbg('`dxuser', "New User File version $filename does not exist, running conversion from users.v3 or v2, please wait");
				system('/spider/perl/convert-users-v3-to-v3j.pl');
				init(1);
				export();
				return;
			}
		}
		# Fail closed at node start (mode 4): do not create an empty user file in place of a missing one.
		die "DXUser: user file $filename does not exist; refusing to start with an empty user file. Restore it, or run create_sysop.pl to create a new one\n"
			if $mode == 4 && !-e $filename;
		if (-e $filename || $mode) {
			if ($mode) {
				$dbm = tie (%u, 'DB_File', $filename, O_CREAT|O_RDWR, 0666, $DB_BTREE) or confess "can't open user file: $fn ($!) [rebuild it from user_json?]";
			} else {
				$dbm = tie (%u, 'DB_File', $filename, O_RDONLY, 0666, $DB_BTREE) or confess "can't open user file: $fn ($!) [rebuild it from user_json?]";
			}
		}
		$readonly = !$mode;

		die "Cannot open $filename ($!)\n" unless $dbm || $mode == 2;
	}

	return;
}

sub using_database
{
	return $main::userdsn && $dbh;
}

# get a (nother) data base connection
sub open_database
{
	my $tmp;
	my $dsn = shift  || $main::userdsn;
	my $user = shift || $main::dbuser;
	my $pass = shift || $main::dbpass;

	if ($main::userdsn) {
		$tmp = DBI->connect($dsn, $user, $pass, {
														   RaiseError => 1,
														   AutoCommit => 1,
														   mysql_enable_utf8mb4 => 1,
														  }) or die "User Database '$main::userdsn' connect error: $DBI::errstr";
	}
	return $tmp;
}

# get existing database handle
# WARNING use open_database in spawned connections
# create a call/data table called users in a QSL database, if required
sub _create_table {
	LogDbg("dxuser", "Creating new 'users' table in SQL DSN $main::userdsn");
    my $sql = $main::userdsn =~ /:mysql:/i
		? "CREATE TABLE users (call VARCHAR(32) PRIMARY KEY, data LONGTEXT NOT NULL) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
		: "CREATE TABLE users (call TEXT PRIMARY KEY, data TEXT)";
    my $r = $dbh->do($sql);
	die "Failed to create SQL user file in $main::userdsn" unless $r;
#	$sql = "CREATE UNIQUE INDEX on users ( call )";
#	$r = $dbh->do($sql);
#	die "Failed to create index on call field in $main::userdsn" unless $r;
}

# check to see if a table exists in a SQL database
sub _table_exists {
    my ($t) = @_;
	$t ||= 'users';
    if ($main::userdsn =~ /:sqlite:/i) {
		return $dbh->selectrow_array(
			"SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
			undef,
			$t
		) ? 1 : 0;
    } elsif ($main::userdsn =~ /:mysql:/i) {
		my $sth = $dbh->table_info(undef, undef, $t, 'TABLE');
		my $row = $sth->fetchrow_arrayref;
		$sth->finish;
		return $row ? 1 : 0;
    }
	return 0;
}

# delete files with extreme prejudice
sub del_file
{
	# with extreme prejudice
	unlink "$main::data/users.v3j";
	unlink "$main::local_data/users.v3j";
	unlink "$main::local_data/dxusers.db";
}

#
# periodic processing
#
sub process
{
	if ($main::systime > $lasttime +$sync_interval) {
		sync();
		$lasttime = $main::systime;
	}
}

#
# close the system
#

#
# new - create a new user
#

sub alloc
{
	my $pkg = shift;
	my $call = uc shift;
	$call = "$call";
	my $self = bless {call => "$call", 'sort'=>'U'}, $pkg;
	return $self;
}

sub new
{
	my $pkg = shift;
	my $call = uc shift;
	$call = "$call";
	#  $call =~ s/-\d+$//o;

	#	confess "can't create existing call $call in User\n!" if $u{$call};

	my $self = $pkg->alloc($call);
	return $self->put;
}

#
# get - get an existing user - this seems to return a different reference everytime it is
#       called - see below
#

my $getsth;

sub get
{
	my $call = uc shift;
	$call = "$call";
	my $data;

	# is it in the LRU cache?
	my $ref = $lru->get($call);
	if ($ref && ref $ref eq 'DXUser') {
		return $ref;
	}

	# search for it in the appropriate source
	if ($dbh) {
		unless ($getsth) {
			my $sql = "SELECT data FROM users WHERE call = ?";
			dbg("DXUser get: sql $sql") if isdbg('sql');
			$getsth = $dbh->prepare($sql);
		}
		$getsth->execute($call);
		my $row = $getsth->fetchrow_arrayref;
		return undef unless $row;
		$data = $row->[0];
	} else {
		$dbm->get($call, $data);
		return undef unless $data;
	}

	eval { $ref = decode($data); };

	if ($ref) {
		if (!UNIVERSAL::isa($ref, 'DXUser')) {
			dbg("DXUser::get: got strange answer from decode of $call". ref $ref. " ignoring");
			return undef;
		}

		# we have a reference and it *is* a DXUser
		$lru->put($call, $ref);
		return $ref;
	} else {
		if ($@) {
			LogDbg('dxuser', "DXUser::get decode error on $call (record omitted)");
		} else {
			dbg("DXUser::get: no reference returned from decode of $call $!");
		}
		return undef;
	}

	return undef;
}

#
# get an existing either from the channel (if there is one) or from the database
#
# It is important to note that if you have done a get (for the channel say) and you
# want access or modify that you must use this call (and you must NOT use get's all
# over the place willy nilly!)
#

sub get_current
{
	my $call = uc shift;
	$call = "$call";

	my $dxchan = DXChannel::get($call);
	if ($dxchan) {
		my $ref = $dxchan->user;
		return $ref if $ref && UNIVERSAL::isa($ref, 'DXUser');

		dbg("DXUser::get_current: got invalid user ref for $call from dxchan $dxchan->{call} ". ref $ref. " ignoring");
	}
	return get($call);
}

#
# get all callsigns in the database
#

sub get_all_calls
{
	if ($dbh) {
		my $sql = "SELECT call FROM users ORDER BY call";
		dbg("DXUser get_all_calls: sql $sql") if isdbg('sql');
		 my $sth = $dbh->prepare($sql);
		return undef unless $sth->execute();
		my $ref = $sth->fetchall_arrayref;
		return undef unless $ref;
		return map {$_->[0]} @$ref;
	} else {
		return (sort keys %u);
	}
}

#
# put - put a user
#

my $putsth;

sub put
{
	my $self = shift;
	my %opt = @_;
	confess "Trying to put nothing!" unless $self && ref $self;
	my $call = $self->{call};

	unless ($call) {
		LogDbg('dxuser', "DXUser::put undefined/zero callsign");
		return;
	}

	$self->{lastseen} = $main::systime unless $opt{preserve_lastseen};
	# Keep legacy DB_File field cleanup consistent in memory and on disk.
	# Do not remove fields from the caller until the write succeeds.
	my $record = $self;
	if (!$dbh && (exists $self->{annok} || exists $self->{dxok})) {
		$record = bless { %$self }, ref $self;
		delete $record->{annok};
		delete $record->{dxok};
	}
	my $js = $record->encode;
	unless (defined $js) {
		LogDbg('dxuser', "DXUser::put serialization failed for $call");
		return undef;
	}
	my $written;

	if ($dbh) {
		my $sql;
		if ($main::userdsn =~ /:mysql:/i ) {
			$sql = q{INSERT INTO users (call, data) VALUES (?, ?) ON DUPLICATE KEY UPDATE data = VALUES(data)};
		} else {
			$sql = qq{INSERT OR REPLACE INTO users (call, data) VALUES (?, ?)};
		}
#		dbg("DXUser put: sql $sql") if isdbg('sql');
		$putsth ||= $dbh->prepare($sql);
		$written = $putsth->execute($call, $js);
	} else {
		# DB_File::put replaces an existing key; deleting first risks data loss.
		my $rc = $dbm->put($call, $js);
		$written = defined($rc) && $rc == 0;
	}
	unless ($written) {
		LogDbg('dxuser', "DXUser::put write failed for $call");
		return undef;
	}
	unless ($dbh) {
		delete $self->{annok};
		delete $self->{dxok};
	}

	# Publish only after a successful write, using the actual DXUser.
	$lru->put($call, $self);
	DXChannel::refresh_user($call, $self);

	return $self;
}

# Registration is infrequent and synchronous. Stage all changes, commit the
# family as one SQL transaction, then save its separate history file. On a
# history failure compensate with the exact original stored bytes. Only publish
# live objects after persistence. SQLite stores the history intent in the same
# transaction as the family; DXReg publishes it durably and clears it.
sub _registration_read
{
    my ($call) = @_;
    if ($dbh) {
        my $sth = $dbh->prepare('SELECT data FROM users WHERE call = ?')
            or die "registration read prepare failed\n";
        $sth->execute($call) or die "registration read failed\n";
        my $row = $sth->fetchrow_arrayref;
        die "registration fetch failed\n" if $sth->err;
        my $data = $row ? $row->[0] : undef;
        $sth->finish;
        return $data;
    }
    my $data;
    my $rc = $dbm->get($call, $data);
    die "registration DBM read failed\n" unless $rc == 0 || $rc == 1;
    return $rc == 0 ? $data : undef;
}

sub _registration_equal
{
    my ($a, $b) = @_;
    return defined($a) == defined($b) && (!defined($a) || $a eq $b);
}

# Entries: [exact call, expected stored bytes or undef, desired bytes or undef].
# Return ok, failed (verified no mutation), or uncertain (manual recovery).
# SQLite-only recovery outbox. The history payload is ASCII JSON (no DXUser
# records). The existing users table and DB_File/MySQL semantics are unchanged.
sub registration_outbox_supported
{
    return $dbh && ($dbh->{Driver}{Name} // '') eq 'SQLite';
}

sub registration_outbox_pending
{
    return undef unless registration_outbox_supported();
    local $dbh->{PrintError} = 0;
    local $dbh->{RaiseError} = 1;
    my ($exists) = $dbh->selectrow_array(q{SELECT 1 FROM sqlite_master WHERE type='table' AND name='dxreg_pending_history'});
    return undef unless $exists;
    my ($payload) = $dbh->selectrow_array('SELECT payload FROM dxreg_pending_history WHERE id=1');
    return $payload;
}

sub registration_outbox_clear
{
    return 0 unless registration_outbox_supported() && $dbh->{AutoCommit};
    local $dbh->{PrintError} = 0;
    local $dbh->{RaiseError} = 1;
    return eval { my $n = $dbh->do('DELETE FROM dxreg_pending_history WHERE id=1'); defined($n) && $n == 1 } || 0;
}

sub _registration_write
{
    my ($rows, $outbox) = @_;
    my ($own, $committing, @touched);
    local $dbh->{RaiseError} = 1 if $dbh;
    my $ok = eval {
        if ($dbh) {
            die "registration transaction barrier missing\n" unless $dbh->{AutoCommit};
            $dbh->begin_work or die "registration begin failed\n";
            $own = 1;
        }
        for my $r (@$rows) {
            my ($call, $old, $new) = @$r;
            die "registration source changed\n" unless _registration_equal(_registration_read($call), $old);
            next if _registration_equal($old, $new);
            if ($dbh) {
                my $n = !defined($new) ? $dbh->do('DELETE FROM users WHERE call = ?', undef, $call)
                    : defined($old) ? $dbh->do('UPDATE users SET data = ? WHERE call = ?', undef, $new, $call)
                    : $dbh->do('INSERT INTO users (call, data) VALUES (?, ?)', undef, $call, $new);
                die "registration SQL write failed\n" unless defined($n) && $n == 1;
            } else {
                push @touched, $r; # include a failed write in verification
                my $rc = defined($new) ? $dbm->put($call, $new) : $dbm->del($call);
                die "registration DBM write failed\n" unless $rc == 0;
            }
            die "registration write verification failed\n" unless _registration_equal(_registration_read($call), $new);
        }
        if ($dbh) {
            if ($outbox) {
                die "registration outbox backend mismatch\n" unless registration_outbox_supported();
                if ($outbox->[0] eq 'put') {
                    my $n = $dbh->do('INSERT INTO dxreg_pending_history (id,payload) VALUES (1,?)',undef,$outbox->[1]);
                    die "registration outbox insert failed\n" unless defined($n) && $n == 1;
                } elsif ($outbox->[0] eq 'clear') {
                    my $n = $dbh->do('DELETE FROM dxreg_pending_history WHERE id=1');
                    die "registration outbox absent\n" unless $n == 1;
                } else { die "invalid registration outbox action\n"; }
            }
            $committing = 1;
            $dbh->commit or die "registration commit failed\n";
            $own = 0;
        } else {
            die "registration DBM sync failed\n" unless $dbm->sync == 0;
        }
        1;
    };
    return 'ok' if $ok;
    if ($dbh) {
        return 'uncertain' if $own && !eval { !$dbh->{AutoCommit} && $dbh->rollback };
        return 'uncertain' if $committing; # driver commit failure may be ambiguous
        return 'failed';
    }
    my $restored = eval {
        for my $r (reverse @touched) {
            my ($call, $old) = @$r;
            my $current = _registration_read($call);
            next if _registration_equal($old, $current);
            my $rc = defined($old) ? $dbm->put($call, $old) : $dbm->del($call);
            die "registration DBM recovery failed\n" unless $rc == 0;
        }
        die "registration DBM recovery sync failed\n" if @touched && $dbm->sync != 0;
        for my $r (@touched) {
            die "registration DBM recovery verification failed\n" unless _registration_equal(_registration_read($r->[0]), $r->[1]);
        }
        1;
    };
    return $restored ? 'failed' : 'uncertain';
}

sub registration_batch
{
    my ($changes, $save_history, $prepare_history) = @_;
    return 'failed' unless ref($changes) eq 'ARRAY' && @$changes && ref($save_history) eq 'CODE';
    return 'failed' unless $dbh || $dbm;
    # Never roll back unrelated native batched writes. A successful barrier
    # ends batching until the next regular DXUser::sync.
    local $dbh->{PrintError} = 0 if $dbh;
    if ($dbh && !$dbh->{AutoCommit}) {
        return 'uncertain' unless eval { $dbh->commit };
    }
    my (@rows, %seen);
    my $staged = eval {
        for my $c (@$changes) {
            my ($call, $live, $next) = @$c;
            die "invalid registration change\n" unless $call && !$seen{$call}++
                && (!$live || (ref($live) eq 'DXUser' && $live->{call} eq $call))
                && (!$next || (ref($next) eq 'DXUser' && $next->{call} eq $call));
            my $old = _registration_read($call);
            die "registration record mismatch\n" unless defined($old) == !!$live;
            my $new;
            if ($next) {
                $next->{lastseen} = $main::systime;
                $new = JSON::PP->new->canonical(1)->ascii(1)->encode({%$next});
            }
            push @rows, [$call, $old, $new];
        }
        1;
    };
    return 'failed' unless $staged;
    my $outbox;
    if (registration_outbox_supported()) {
        # Never overwrite an earlier committed intent. If it cannot be
        # recovered, registration is disabled until a clean restart.
        my $ready = eval {
            die "pending registration recovery\n" if defined registration_outbox_pending();
            if ($prepare_history) {
                local $dbh->{RaiseError} = 1;
                my $payload = $prepare_history->();
                die "invalid history payload\n" unless defined($payload) && length($payload) && $payload !~ /[^\x00-\x7f]/;
                $dbh->do('CREATE TABLE IF NOT EXISTS dxreg_pending_history (id INTEGER PRIMARY KEY CHECK(id=1), payload TEXT NOT NULL)');
                $outbox = ['put', $payload];
            }
            1;
        };
        return 'uncertain' unless $ready;
    }
    my $status = _registration_write(\@rows, $outbox);
    return $status unless $status eq 'ok';
    my ($saved, $published);
    my $called = eval { ($saved, $published) = $save_history->($outbox ? $outbox->[1] : undef); 1 };
    my $pending = 0;
    if (!$called || !$saved) {
        if ($outbox && (!$called || $published)) {
            # Rename may already have occurred. The committed SQLite intent
            # is authoritative. Publish live objects and revoke sessions;
            # retain the intent and stop further registration until recovery.
            $pending = 1;
        } else {
            my @inverse = map { [$_->[0], $_->[2], $_->[1]] } @rows;
            return _registration_write(\@inverse, $outbox ? ['clear'] : undef) eq 'ok' ? 'history_failed' : 'uncertain';
        }
    } elsif ($outbox) {
        $pending = 1 unless registration_outbox_clear();
    }
    for my $c (@$changes) {
        my ($call, $live, $next) = @$c;
        if ($next) {
            if ($live) { %$live = %$next; } # preserve session's object identity
            $lru->put($call, $live || $next);
        } else {
            $lru->remove($call);
        }
    }
    return $pending ? 'ok_pending' : 'ok';
}


# Persist an explicit password mutation before publishing it in RAM.  Do not
# use put(): its normal write is batched and updates the live object early.
# Return (success, effective credential changed); never log driver arguments.
sub change_password
{
    my ($self, $new) = @_;
    return (0, 0) unless ref($self) eq 'DXUser' && $self->{call};
    return (0, 0) if ref($new);
    my $old = $self->{passwd};
    my $changed = ($old // '') ne ($new // '');
    return (1, 0) if !$changed && (defined($old) == defined($new));

    my $call = $self->{call};
    my $copy = bless { %$self }, ref($self);
    if (defined $new) { $copy->{passwd} = $new; }
    else { delete $copy->{passwd}; }
    $copy->{lastseen} = $main::systime;
    my $own_transaction = 0;
    my ($legacy_old, $legacy_written);
    my $ok = eval {
        my $data = JSON::PP->new->canonical(1)->encode({%$copy});
        die "credential encoding failed\n" unless defined($data) && length($data);
        if ($dbh) {
            local $dbh->{PrintError} = 0;
            # Finish unrelated pending work first.  Never roll back the shared
            # transaction on failure of that barrier.  The periodic sync will
            # restart normal batching after this operation.
            unless ($dbh->{AutoCommit}) {
                $dbh->commit or die "credential commit barrier failed\n";
            }
            $dbh->begin_work or die "credential begin failed\n";
            $own_transaction = 1;
            my $rows = $dbh->do('UPDATE users SET data = ? WHERE call = ?',
                                 undef, $data, $call);
            die "credential record update failed\n" unless defined($rows) && $rows == 1;
            $dbh->commit or die "credential commit failed\n";
            $own_transaction = 0;
        } else {
            die "credential DBM unavailable\n" unless $dbm;
            die "credential record missing\n" unless $dbm->get($call, $legacy_old) == 0;
            die "credential DBM write failed\n" unless $dbm->put($call, $data) == 0;
            $legacy_written = 1;
            die "credential DBM sync failed\n" unless $dbm->sync == 0;
        }
        1;
    };
    unless ($ok) {
        my $recovered = 1;
        if ($own_transaction) {
            $recovered = eval { !$dbh->{AutoCommit} && $dbh->rollback ? 1 : 0 } || 0;
        } elsif ($legacy_written) {
            $recovered = eval { $dbm->put($call, $legacy_old) == 0 && $dbm->sync == 0 } || 0;
        }
        LogDbg('err', "DXUser credential persistence failed for $call" .
                       ($recovered ? '' : ' (storage outcome uncertain; reconcile)'));
        return (0, 0);
    }
    if (defined $new) { $self->{passwd} = $new; }
    else { delete $self->{passwd}; }
    $self->{lastseen} = $copy->{lastseen};
    $lru->put($call, $self);
    return (1, $changed ? 1 : 0);
}

# SSH public-key authentication fields. They are deliberately NOT in %valid: fields()/print_all_fields (stat/user,
# set/uservar) never print or wrap them, and AUTOLOAD does not create accessors. They are stored in the same JSON record
# as every other field, so DB_File (users.v3j), SQLite and MySQL need no schema change.
#   ssh_pubkey        the one authorized public key of this exact callsign ("TYPE BASE64", see DXSSH::Wire::pubkey_normalize)
#   ssh_node_pubkey   the node's own outbound-authentication public key   (record $main::mycall only)
#   ssh_node_privkey  the matching private key                              (record $main::mycall only; never printed)
#   ssh_host_pubkey   the SSH listener's host public key (one line)          (record $main::mycall only)
#   ssh_host_privkey  the matching private host key (OpenSSH format)         (record $main::mycall only; never printed)
#   ssh_known_hosts   the gateway's known_hosts file (trust on first use)    (record $main::mycall only)
# The host key pair and known_hosts are mirrored from/to local_data/ssh by DXSSH::Manager, which keeps the files as the
# operative copy (libssh reads them) and rebuilds them from the record when they are missing.
sub ssh_pubkey { return $_[0]->{ssh_pubkey}; }

sub _without_ssh_node
{
	my $rec = shift;
	my %c = %$rec;
	delete @c{qw(ssh_node_pubkey ssh_node_privkey ssh_host_pubkey ssh_host_privkey ssh_known_hosts)};
	return bless \%c, ref($rec) || __PACKAGE__;
}

# Does this record carry key material that a named export must not contain?
sub _has_ssh_secret
{
	my $rec = shift;
	return (ref($rec) && (exists $rec->{ssh_node_privkey} || exists $rec->{ssh_host_privkey} || exists $rec->{ssh_host_pubkey} || exists $rec->{ssh_known_hosts})) ? 1 : 0;
}

# update_sysop / create_sysop: when a record is rebuilt for the SAME callsign, its credentials (passwd, passphrase) and its
# SSH fields are carried over to the new record (in memory; the caller stores it). Nothing is ever carried to a different
# callsign, whatever the relation between them. Returns the number of fields carried.
sub carry_credentials
{
	my ($old, $new) = @_;
	return 0 unless ref($old) && ref($new) && defined($old->{call}) && defined($new->{call}) && $old->{call} eq $new->{call};
	my $n = 0;
	for my $k (qw(passwd passphrase ssh_pubkey ssh_node_pubkey ssh_node_privkey ssh_host_pubkey ssh_host_privkey ssh_known_hosts)) {
		if (defined $old->{$k}) { $new->{$k} = $old->{$k}; ++$n; }
	}
	return $n;
}

# Atomically set ($set: name=>value) and/or delete ($del: [names]) top-level fields of ONE persistent record.
# Same transactional shape as change_password (copy, one SQL transaction or DBM put with rollback, nothing logged
# but the callsign). Values are never logged. Returns (saved, changed).
sub change_fields
{
	my ($self, $set, $del) = @_;
	return (0, 0) unless ref($self) eq 'DXUser' && $self->{call};
	$set ||= {};
	$del ||= [];
	return (0, 0) if ref($set) ne 'HASH' || ref($del) ne 'ARRAY';
	for my $k (keys %$set, @$del) {
		return (0, 0) unless $k =~ /\A(?:ssh_pubkey|ssh_node_pubkey|ssh_node_privkey|ssh_host_pubkey|ssh_host_privkey|ssh_known_hosts)\z/;
	}
	for my $v (values %$set) { return (0, 0) if !defined($v) || ref($v) || $v =~ /[\0]/; }

	my $changed = 0;
	for my $k (keys %$set) { $changed = 1 if !defined($self->{$k}) || $self->{$k} ne $set->{$k}; }
	for my $k (@$del) { $changed = 1 if exists $self->{$k}; }
	return (1, 0) unless $changed;

	my $call = $self->{call};
	my $copy = bless { %$self }, ref($self);
	$copy->{$_} = $set->{$_} for keys %$set;
	delete $copy->{$_} for @$del;
	my $own_transaction = 0;
	my ($legacy_old, $legacy_written);
	my $ok = eval {
		my $data = JSON::PP->new->canonical(1)->encode({%$copy});
		die "field encoding failed\n" unless defined($data) && length($data);
		if ($dbh) {
			local $dbh->{PrintError} = 0;
			unless ($dbh->{AutoCommit}) {
				$dbh->commit or die "field commit barrier failed\n";
			}
			$dbh->begin_work or die "field begin failed\n";
			$own_transaction = 1;
			my $rows = $dbh->do('UPDATE users SET data = ? WHERE call = ?', undef, $data, $call);
			die "field record update failed\n" unless defined($rows) && $rows == 1;
			$dbh->commit or die "field commit failed\n";
			$own_transaction = 0;
		} else {
			die "field DBM unavailable\n" unless $dbm;
			die "field record missing\n" unless $dbm->get($call, $legacy_old) == 0;
			die "field DBM write failed\n" unless $dbm->put($call, $data) == 0;
			$legacy_written = 1;
			die "field DBM sync failed\n" unless $dbm->sync == 0;
		}
		1;
	};
	unless ($ok) {
		my $recovered = 1;
		if ($own_transaction) {
			$recovered = eval { !$dbh->{AutoCommit} && $dbh->rollback ? 1 : 0 } || 0;
		} elsif ($legacy_written) {
			$recovered = eval { $dbm->put($call, $legacy_old) == 0 && $dbm->sync == 0 } || 0;
		}
		LogDbg('err', "DXUser SSH key persistence failed for $call" .
			($recovered ? '' : ' (storage outcome uncertain; reconcile)'));
		return (0, 0);
	}
	$self->{$_} = $set->{$_} for keys %$set;
	delete $self->{$_} for @$del;
	$lru->put($call, $self);
	return (1, 1);
}

# Is this command session backed by a verified credential (password or SSH key), or is it the direct local console?
# Same predicate that decides privilege in DXCommandmode (a callsign alone, Telnet without password or AX.25 are not).
sub ssh_session_verified
{
	my $chan = shift;
	my $conn = ref($chan) ? $chan->conn : undef;
	return 0 unless $conn && ref($conn);
	return 0 if ($conn->{csort} || '') eq 'ax25';
	return 1 if $conn->{usedpasswd};
	return ($conn->isa('IntMsg') && ExtMsg::_direct_local($conn)) ? 1 : 0;
}

# Authorization for set/unset/show sshkey. $arg is the callsign argument (or empty for the session's own callsign).
# Returns the exact DXUser record, or (undef, message-key[, text]) to be passed to $self->msg. Rules:
#  - never from a remote command or a script, never without a verified credential (so an unauthenticated session can
#    not take over a callsign), never over AX.25;
#  - another callsign: privilege 9 only; the callsign is matched exactly (no SSID or prefix inheritance, no creation);
#  - own callsign: the session privilege must reach the record's privilege.
sub ssh_key_target
{
	my ($chan, $arg) = @_;
	return (undef, 'e5') if $chan->remotecmd || $chan->inscript;
	return (undef, 'e5') unless ssh_session_verified($chan);
	my $me = uc $chan->call;
	my $call = (defined $arg && length $arg) ? uc $arg : $me;
	return (undef, 'e5') if $call ne $me && $chan->priv < 9;
	my $ref = get_current($call);
	return (undef, 'e3', 'User record for', $call) unless $ref && ($ref->{call} || '') eq $call;
	return (undef, 'e5') unless $ref->is_user || $ref->is_node;
	return (undef, 'e5') if $call eq $me && $chan->priv < ($ref->priv || 0);
	return $ref;
}

# The node's own key pair lives in the record of $main::mycall (always present: cluster.pl refuses to start without it).
sub ssh_node_keys
{
	my $u = defined($main::mycall) && length($main::mycall) ? get_current($main::mycall) : undef;
	return unless $u;
	return ($u->{ssh_node_pubkey}, $u->{ssh_node_privkey});
}

# Both fields are written in ONE record update, or neither is.
sub set_ssh_node_keys
{
	my ($pub, $priv) = @_;
	return (0, 0) unless defined($main::mycall) && length($main::mycall);
	my $u = get_current($main::mycall) or return (0, 0);
	return (0, 0) unless ($u->{call} // '') eq $main::mycall;
	return $u->change_fields({ssh_node_pubkey => $pub, ssh_node_privkey => $priv}) if defined $pub && defined $priv;
	return (0, 0) if defined $pub || defined $priv;
	return $u->change_fields({}, ['ssh_node_pubkey', 'ssh_node_privkey']);
}

# The SSH listener's host key pair and known_hosts live in the same record as the node's own pair. Read-only accessors:
# (host public line, host private key text, known_hosts text); an absent field is undef.
sub ssh_host_data
{
	my $u = defined($main::mycall) && length($main::mycall) ? get_current($main::mycall) : undef;
	return unless $u;
	return ($u->{ssh_host_pubkey}, $u->{ssh_host_privkey}, $u->{ssh_known_hosts});
}

# Host pair: both fields in ONE record update (never one without the other). Never called to replace an existing pair.
sub set_ssh_host_keys
{
	my ($pub, $priv) = @_;
	return (0, 0) unless defined($main::mycall) && length($main::mycall) && defined($pub) && defined($priv);
	my $u = get_current($main::mycall) or return (0, 0);
	return (0, 0) unless ($u->{call} // '') eq $main::mycall;
	return $u->change_fields({ssh_host_pubkey => $pub, ssh_host_privkey => $priv});
}

# known_hosts text (may be empty: an emptied file is a state worth mirroring).
sub set_ssh_known_hosts
{
	my ($text) = @_;
	return (0, 0) unless defined($main::mycall) && length($main::mycall) && defined($text) && !ref($text);
	my $u = get_current($main::mycall) or return (0, 0);
	return (0, 0) unless ($u->{call} // '') eq $main::mycall;
	return $u->change_fields({ssh_known_hosts => $text});
}

# iterate through the complete users file
#
# This expects a reference to a function with the shape &process([decoded] DXUser reference)
#

sub interate
{
	my $dxuser = shift;

	if ($dbh) {
	} else {

	}
}

# thaw the user
sub decode
{
	return eval {$json->decode(shift, __PACKAGE__, 1)};
}

# freeze the user
sub encode
{
	return $json->encode(shift, 1);
}


#
# del - delete a user
#

sub del
{
	my $thing = shift;
	my $call = ref $thing ? $thing->{call} : uc "$thing";
	return 0 unless $call;
	my $deleted;
	if ($dbh) {
		my $sql = "DELETE FROM users WHERE call = ?";
		my $sth = $dbh->prepare($sql);
		my $rows = $sth ? $sth->execute($call) : undef;
		$sth->finish if $sth;
		$deleted = defined($rows) && $rows > 0;
	} elsif ($dbm) {
		my $rc = $dbm->del($call);
		$deleted = defined($rc) && $rc == 0;
	}
	unless ($deleted) {
		LogDbg('dxuser', "DXUser::del deletion failed for $call");
		return 0;
	}
	$lru->remove($call);
	return 1;
}

#
# close - close down a user
#

sub close
{
	my $self = shift;
	my $startt = shift;
	my $ip = shift;
	my $skip_connlist = shift;
	# Preserve last activity and persistence, but do not feed TML with
	# trusted local SYSOP console sessions.
	$self->{lastin} = $main::systime;
	unless ($skip_connlist) {
		my $ref = [$self->{startt} || $startt, $main::systime];
		push @$ref, $ip if $ip;
		push @{$self->{connlist}}, $ref;
		shift @{$self->{connlist}} if @{$self->{connlist}} > $maxconnlist;
	}
	$self->put();
}

#
# sync the database
#

sub sync
{
	if ($dbh) {
		unless ($dbh->{AutoCommit}) {
			my $r;
			my $ok = eval { $r = $dbh->commit; 1 };
			unless ($ok && $r) {
				LogDbg('dxuser', 'SQL ERROR commit failed');
				return;
			}
			dbg('SQL commit succeeded') if isdbg('sql');
		}
		# During shutdown a successful commit is all that is needed.
		# Never start another transaction after a failed commit.
		if ($dbh->{AutoCommit} && !$main::ending) {
			my $r;
			my $ok = eval { $r = $dbh->begin_work; 1 };
			unless ($ok && $r) {
				LogDbg('dxuser', 'SQL ERROR begin work failed');
				return;
			}
			dbg('SQL begin_work succeeded') if isdbg('sql');
		}
	}
	else {
		$dbm->sync;
	}
}

# Recovery fallback for missing SQLite DB, after native users.v3j precedence.
sub _restore_from_user_json_if_missing {
    my ($root, $dsn) = @_;
    return 'SKIP_NON_SQLITE' unless defined($dsn) && $dsn =~ /^dbi:SQLite:dbname=([^;]+)$/i;
    my $db = $1;
    die "DXUser recovery: database outside local_data\n" unless $db eq "$root/local_data/dxusers.db";
    my $dir = "$root/local_data";
    my $legacy = "$dir/users.v3j";
    my $source = "$dir/user_json";
    # Never touch an existing DB, including corrupt DBs and symlinks.
    return 'SKIP_DB_EXISTS' if -e $db || -l $db;
    return 'SKIP_LEGACY' if -e $legacy || -l $legacy;
    return 'SKIP_NO_EXPORT' unless -f $source && !-l $source;
    die "DXUser recovery: unsafe destination directory\n" if -l $dir || !-d $dir;
    my $lock = "$dir/.dxuser-auto-restore.lock";
    sysopen(my $lf, $lock, O_CREAT|O_RDWR, 0600) or die "DXUser recovery: lock open: $!\n";
    flock($lf, LOCK_EX) or die "DXUser recovery: lock: $!\n";
    return 'SKIP_DB_EXISTS' if -e $db || -l $db;
    return 'SKIP_LEGACY' if -e $legacy || -l $legacy;
    for my $suffix ('-wal', '-shm', '-journal') {
        die "DXUser recovery: SQLite sidecar present: $suffix\n" if -e "$db$suffix" || -l "$db$suffix";
    }
    my @ss = stat($source);
    die "DXUser recovery: export unavailable\n" unless @ss && -f $source && !-l $source;
    open(my $fh, '<:raw', $source) or die "DXUser recovery: export open: $!\n";
    my $tmp = "$dir/.dxusers.db.restore.$$";
    die "DXUser recovery: temp exists\n" if -e $tmp || -l $tmp;
    my ($dbh, $count);
    my $ok = eval {
        $dbh = DBI->connect("dbi:SQLite:dbname=$tmp", '', '', {RaiseError=>1, PrintError=>0, AutoCommit=>1, sqlite_unicode=>1}) or die 'DBI connect failed';
        $dbh->do('PRAGMA journal_mode=DELETE');
        $dbh->do('PRAGMA synchronous=FULL');
        $dbh->do('CREATE TABLE users (call TEXT PRIMARY KEY, data TEXT)');
        $dbh->begin_work;
        my $sth = $dbh->prepare('INSERT INTO users (call,data) VALUES (?,?)');
        my $json = JSON::PP->new->utf8;
        my ($in_data, %seen) = (0);
        $count = 0;
        while (my $line = <$fh>) {
            if (!$in_data) { $in_data = 1 if $line =~ /^__DATA__\s*$/; next; }
            $line =~ s/\r?\n\z//;
            die "DXUser recovery: blank record\n" unless length $line;
            my ($call, $raw) = split(/\t/, $line, 2);
            die "DXUser recovery: malformed record\n" unless defined $raw && length($call) && !$seen{$call}++;
            my $decoded = eval { $json->decode($raw) };
            die "DXUser recovery: invalid JSON record\n" if $@ || ref($decoded) ne 'HASH';
            die "DXUser recovery: record callsign mismatch\n"
                if exists $decoded->{call} && $decoded->{call} ne $call;
            $sth->execute($call, $raw);
            $count++;
        }
        die "DXUser recovery: missing DATA marker or empty export\n" unless $in_data && $count;
        $sth->finish;
        $dbh->commit;
        my ($integrity) = $dbh->selectrow_array('PRAGMA integrity_check');
        die "DXUser recovery: integrity failed\n" unless defined $integrity && $integrity eq 'ok';
        my ($readback) = $dbh->selectrow_array('SELECT COUNT(*) FROM users');
        die "DXUser recovery: count mismatch\n" unless $readback == $count;
        $dbh->disconnect; undef $dbh;
        close($fh) or die "DXUser recovery: export close failed\n";
        my @now = stat($source);
        die "DXUser recovery: source changed during read\n" unless @now && $ss[0] == $now[0] && $ss[1] == $now[1] && $ss[7] == $now[7] && $ss[9] == $now[9];
        open(my $syncfh, '<', $tmp) or die "DXUser recovery: temp open for sync: $!\n";
        $syncfh->sync or die "DXUser recovery: temp fsync: $!\n";
        close $syncfh;
        die "DXUser recovery: DB appeared during rebuild\n" if -e $db || -l $db;
        die "DXUser recovery: legacy appeared during rebuild\n" if -e $legacy || -l $legacy;
        for my $suffix ('-wal','-shm','-journal') { die "DXUser recovery: sidecar appeared\n" if -e "$db$suffix" || -l "$db$suffix"; }
        link($tmp, $db) or die "DXUser recovery: publish failed: $!\n";
        unlink($tmp) or die "DXUser recovery: cannot remove temporary hardlink: $!\n";
        # Sync the directory for durability. Failure is reported, not silently ignored.
        sysopen(my $dfh, $dir, O_RDONLY) or die "DXUser recovery: directory open: $!\n";
        $dfh->sync or die "DXUser recovery: directory fsync: $!\n";
        close $dfh;
        1;
    };
    my $error = $@;
    eval { $dbh->rollback if $dbh && !$dbh->{AutoCommit}; $dbh->disconnect if $dbh; };
    close($fh) if fileno($fh);
    unlink($tmp) if -f $tmp && !-l $tmp;
    die $error unless $ok;
    return "RESTORED:$count";
}

# SQLite supports transactional DDL. Keep the table and all migrated rows
# in one transaction so a failed first import cannot leave a completed schema.
# Existing tables and the MySQL migration path are deliberately unchanged.
sub _create_sqlite_users {
    my ($mode) = @_;
    my $file = "$main::root/local_data/users.v3j";
    my $import = $mode != 3 && -e $file;
    my $count = 0;
    my $ok = eval {
        $dbh->begin_work or die "DXUser: cannot begin SQLite migration\n";
        _create_table();
        if ($import) {
            my %legacy;
            tie %legacy, 'DB_File', $file, O_RDONLY, 0644, $DB_BTREE
                or die "DXUser: cannot open legacy users for migration\n";
            my $sth = $dbh->prepare('INSERT INTO users (call,data) VALUES (?,?)');
            while (my ($call, $raw) = each %legacy) {
                my $data = $json->decode($raw, undef, 1);
                die "DXUser: invalid legacy record during migration\n"
                    unless ref($data) eq 'HASH' && defined($data->{call})
                        && length($call) && $data->{call} eq $call;
                my $encoded = $json->encode($data, 1);
                die "DXUser: cannot serialize legacy record\n" unless defined $encoded;
                $sth->execute($call, $encoded) or die "DXUser: migration insert failed\n";
                ++$count;
            }
            $sth->finish;
            untie %legacy;
            my ($actual) = $dbh->selectrow_array('SELECT COUNT(*) FROM users');
            die "DXUser: migration count mismatch\n" unless defined $actual && $actual == $count;
        }
        $dbh->commit or die "DXUser: migration commit failed\n";
        1;
    };
    unless ($ok) {
        my $error = $@ || "DXUser: SQLite migration failed\n";
        eval { $dbh->rollback unless $dbh->{AutoCommit} };
        eval { $dbh->disconnect };
        undef $dbh;
        die $error;
    }
    if ($import) {
        LogDbg('dxuser', "[DXUser] Imported $count users into SQLite");
        $dbh->begin_work;
    }
}

sub _import_from_v3j {

	if ($dbh) {
		my $secs = time;
		my $file = "$main::root/local_data/users.v3j";
		return unless -e $file;

		LogDbg("dxuser", "[DXUser] Importing users from users.v3j...");

		my %u;
		tie %u, 'DB_File', $file, O_RDONLY, 0644, $DB_BTREE or return;

		my $count = 0;
		my ($mod, $last);
		$dbh->begin_work if $dbh->{AutoCommit};
		my @skipped;
		foreach my $call (keys %u) {
			my $data = eval { $json->decode($u{$call}, undef, 1) };
			unless ($data && ref $data eq 'HASH') {
				push @skipped, $call;
				next;
			}
			my $u = bless $data, 'DXUser';
			$u->put(preserve_lastseen => 1);
			++$count;
			$mod = int $count % 10000;
			if ($mod == 0) {
				dbg("Imported $count user records");
			}
		}
		$dbh->commit;
		LogDbg("dxuser", sprintf("[DXUser] Import $count users finished in %d secs", time - $secs));
		if (@skipped) {
			# name them all: users.v3j is the only copy of these records
			LogDbg("dxuser", "[DXUser] " . @skipped . " records could not be decoded and were NOT imported (still in $file)");
			my @names = map { (my $c = $_) =~ s/([^ -~])/sprintf('%%%02X', ord $1)/eg; $c } sort @skipped;
			while (my @chunk = splice @names, 0, 20) {
				LogDbg("dxuser", "[DXUser] not imported: @chunk");
			}
		}
		untie %u;

		# start normal work
		$dbh->begin_work;
	}
}


#
# return a list of valid elements
#

sub fields
{
	return keys(%valid);
}


#
# group handling
#

# add one or more groups
sub add_group
{
	my $self = shift;
	my $ref = $self->{group} || [ 'local' ];
	$self->{group} = $ref if !$self->{group};
	push @$ref, @_ if @_;
}

# remove one or more groups
sub del_group
{
	my $self = shift;
	my $ref = $self->{group} || [ 'local' ];
	my @in = @_;

	$self->{group} = $ref if !$self->{group};

	my %remove = map { uc($_) => 1 } @in;
	@$ref = grep { !$remove{uc($_)} } @$ref;
}

# does this thing contain all the groups listed?
sub union
{
	my $self = shift;
	my $ref = $self->{group};

	return 0 unless $ref && @$ref && @_;

	my %groups = map { uc($_) => 1 } @$ref;
	for my $group (@_) {
		return 0 unless defined $group && exists $groups{uc($group)};
	}
	return 1;
}

# simplified group test just for one group
sub in_group
{
	my $self = shift;
	my $s = shift;
	my $ref = $self->{group};

	return 0 if !$ref;
	return grep {uc $_ eq uc $s} @$ref;
}

# set up a default group (only happens for them's that connect direct)
sub new_group
{
	my $self = shift;
	$self->{group} = [ 'local' ];
}

# set up empty buddies (only happens for them's that connect direct)
sub new_buddies
{
	my $self = shift;
	$self->{buddies} = [  ];
}

#
# return a prompt for a field
#

sub field_prompt
{
	my ($self, $ele) = @_;
	return $valid{$ele};
}

# some variable accessors
sub sort
{
	my $self = shift;
	@_ ? $self->{'sort'} = shift : $self->{'sort'} ;
}

# some accessors

# want is default = 1
sub _want
{
	my $n = shift;
	my $self = shift;
	my $val = shift;
	my $s = "want$n";
	$self->{$s} = $val if defined $val;
	return exists $self->{$s} ? $self->{$s} : 1;
}

# wantnot is default = 0
sub _wantnot
{
	my $n = shift;
	my $self = shift;
	my $val = shift;
	my $s = "want$n";
	$self->{$s} = $val if defined $val;
	return exists $self->{$s} ? $self->{$s} : 0;
}

sub wantbeep
{
	return _want('beep', @_);
}

sub wantann
{
	return _want('ann', @_);
}

sub wantwwv
{
	return _want('wwv', @_);
}

sub wantwcy
{
	return _want('wcy', @_);
}

sub wantecho
{
	return _want('echo', @_);
}

sub wantwx
{
	return _want('wx', @_);
}

sub wantdx
{
	return _want('dx', @_);
}

sub wanttalk
{
	return _want('talk', @_);
}

sub wantgrid
{
	return _wantnot('grid', @_);
}

sub wantemail
{
	return _want('email', @_);
}

sub wantann_talk
{
	return _want('ann_talk', @_);
}

sub wantpc16
{
	return _want('pc16', @_);
}

sub wantsendpc16
{
	return _want('sendpc16', @_);
}

sub wantroutepc16
{
	return _want('routepc16', @_);
}

sub wantusstate
{
	return _want('usstate', @_);
}

sub wantdxcq
{
	return _wantnot('dxcq', @_);
}

sub wantdxitu
{
	return _wantnot('dxitu', @_);
}

sub wantgtk
{
	return _want('gtk', @_);
}

sub wantpc9x
{
	return _want('pc9x', @_);
}

sub wantlogininfo
{
	my $self = shift;
	my $val = shift;
	$self->{wantlogininfo} = $val if defined $val;
	return $self->{wantlogininfo};
}

sub is_node
{
	my $self = shift;
	return $self->{sort} =~ /^[ACRSXL]$/;
}

sub is_local_node
{
	my $self = shift;
	return grep $_ eq 'local_node', @{$self->{group}};
}

sub is_user
{
	my $self = shift;
	return $self->{sort} =~ /^[UW]$/;
}

sub is_web
{
	my $self = shift;
	return $self->{sort} eq 'W';
}

sub is_bbs
{
	my $self = shift;
	return $self->{sort} eq 'B';
}

sub is_spider
{
	my $self = shift;
	return $self->{sort} eq 'S';
}

sub is_clx
{
	my $self = shift;
	return $self->{sort} eq 'C';
}

sub is_dxnet
{
	my $self = shift;
	return $self->{sort} eq 'X';
}

sub is_arcluster
{
	my $self = shift;
	return $self->{sort} eq 'R';
}

sub is_ak1a
{
	my $self = shift;
	return $self->{sort} eq 'A';
}

sub is_rbn
{
	my $self = shift;
	return $self->{sort} eq 'N'
}

sub is_ccluster
{
	my $self = shift;
	return $self->{sort} eq 'L'
}

sub unset_passwd
{
	my $self = shift;
	delete $self->{passwd};
}

sub unset_passphrase
{
	my $self = shift;
	delete $self->{passphrase};
}

sub set_believe
{
	my $self = shift;
	my $call = uc shift;
	$call = "$call";
	$self->{believe} ||= [];
	push @{$self->{believe}}, $call unless grep $_ eq $call, @{$self->{believe}};
}

sub unset_believe
{
	my $self = shift;
	my $call = uc shift;
	$call = "$call";
	if (exists $self->{believe}) {
		$self->{believe} = [grep {$_ ne $call} @{$self->{believe}}];
		delete $self->{believe} unless @{$self->{believe}};
	}
}

sub believe
{
	my $self = shift;
	return exists $self->{believe} ? @{$self->{believe}} : ();
}

sub lastping
{
	my $self = shift;
	my $call = uc shift;
	$call = "$call";
	$self->{lastping} ||= {};
	$self->{lastping} = {} unless ref $self->{lastping};
	my $b = $self->{lastping};
	$b->{$call} = shift if @_;
	return $b->{$call};
}

#
# export the database to an ascii file
#

# Publish a complete export. The current file keeps its name until the new one
# replaces it, and the older generations are only rotated after that.
# Returns undef on success or an error message.
# Exports hold passwords: take away any access by other users. Owner and
# group permissions stay as the umask left them.
sub _protect_export
{
	my $fn = shift;
	my @st = stat $fn;
	return @st && chmod($st[2] & 07770, $fn) == 1;
}

sub _publish_export
{
	my ($fn, $tmpfn) = @_;
	my $prev;

	if (-e $fn) {
		$prev = "$fn.prev.$$";
		unlink $prev;
		unless (link($fn, $prev) || copy($fn, $prev)) {
			my $err = $!;
			unlink $prev, $tmpfn;
			return "cannot preserve $fn ($err)";
		}
	}
	unless (rename($tmpfn, $fn)) {
		my $err = $!;
		unlink $tmpfn;
		unlink $prev if defined $prev;
		return "cannot publish $fn ($err)";
	}

	move "$fn.oooo", "$fn.ooooo" if -e "$fn.oooo";
	move "$fn.ooo", "$fn.oooo" if -e "$fn.ooo";
	move "$fn.oo", "$fn.ooo" if -e "$fn.oo";
	move "$fn.o", "$fn.oo" if -e "$fn.o";
	if (defined $prev) {
		# never replace a generation that could not be moved out of the way
		if (-e "$fn.o" || !rename($prev, "$fn.o")) {
			LogDbg('dxuser', "Export: previous export left as $prev");
		}
	}
	return undef;
}

sub export
{
	my $name = shift || 'user_json';

	my $fn = $name ne 'user_json' ? $name : "$main::local_data/$name";                       # force use of local

	# Publish the new export only after SQL cleanup succeeds.
	my $tmpfn = "$fn.tmp.$$";

	my $ta = [gettimeofday];
	my $count = 0;
	my $err = 0;
	my $del = 0;
	my $spurious = 0;
	my $unlocked = 0;
	my $old =  0;
	my $ancient =  0;
	my $nodes = 0;
	my $renamed = 0;
	my $eph =  0;
	my $phantom = 0;

	my %del;
	my %rename;
	my %source_data;
	my %delete_reason;
	my %omit_export;

	my $exsth;

	my $fh = new IO::File ">$tmpfn" or return "cannot open $tmpfn ($!)";
	binmode($fh, ":raw") or die "cannot set raw output for $tmpfn ($!)";
	# before any record is written
	unless (_protect_export($tmpfn)) {
		my $perr = $!;
		unlink $tmpfn;
		return "cannot protect $tmpfn ($perr)";
	}
	if ($fh) {
		my $key = 0;
		my $val = undef;
		my $action = R_FIRST;
		my $t = scalar localtime;
		my $r;

		print $fh export_preamble();

		if ($dbh) {
			sync();
			$exsth = $dbh->prepare("select * from users order by call");
			$exsth->execute;
		}  else {
			$action = R_FIRST;
		}

		for (;;) {

			if ($dbh) {
				$r = $exsth->fetch;
				last unless $r;
				($key, $val) = @$r;
			} else {
				$r = $dbm->seq($key, $val, $action);
				last if $r;
				$action = R_NEXT;
			}
			unless ($key && $val) {
				$key = 'missing' unless $key;
				$val = 'missing' unless $val;
				LogDbg('error', "Export_user: key($key) val($key) has missing info, ignoring");
				next;
			}

			my $ref;
			$source_data{$key} = $val if $dbh;
			eval {$ref = decode($val); };

			if ($ref) {
				# #WEB-n are internal web channels, not amateur callsigns.
				# Q-prefix calls are invalid regardless of stored administrative fields.
				my $internal_web = $key =~ /^#WEB-[0-9]+$/;
				if ($key =~ /^(?:Q|0)/i || (!$internal_web && (!is_callsign($key) || $key =~ /^\d+$/))) {
					my $eval = $val;
					my $ekey = $key;
					$eval =~ s/([\%\x00-\x1f\x7f-\xff])/sprintf("%%%02X", ord($1))/eg;
					$ekey =~ s/([\%\x00-\x1f\x7f-\xff])/sprintf("%%%02X", ord($1))/eg;
					LogDbg('dxuser', "Export Error1: invalid call (record omitted)");

					$del{$key} = $ref;
					++$del unless $dbh && $main::userdsn =~ /:sqlite:/i;
					++$err;
					next;
				}

				# is this a misprint?
				# Some software is adding a digit onto the front of an existing callsign in PC92 sentences
				# We try to remove them here
#				my ($p, $c) = ($key =~ /(\d)(\w+)/);
#				if (is_callsign($c) && get_current($c)) {
#					LogDbg('dxuser', "$ref->{call} deleted, PC92 PHANTOM call of $c");
#					++$del;
#					++$phantom;
#					$del{$key} = $ref;
#					next;
#				}

				my $t = 0;
				my $flag ;
				if (exists $ref->{lastseen} && $ref->{lastseen})  {
					$flag = 'lastseen';
					$t = $ref->{lastseen};
				}
				if (exists $ref->{lastin} && $ref->{lastin} && $ref->{lastin} > $t) {
					$flag = 'lastin';
					$t = $ref->{lastin};
				}
				if (exists $ref->{lastoper} && $ref->{lastoper} && $ref->{lastoper} > $t) {
					$flag = 'lastoper';
					$t = $ref->{lastoper};
				}
				dbg(sprintf ("EXPORT:  call=$ref->{call} time=$t  flag: $flag diff=%d", $main::systime-$t) ) if isdbg('export');

				if ($internal_web) {
					# Preserve special internal web channels, including their export row.
				} elsif ($ref->is_user && $ref->{call} ne $main::myalias) {
					# Protect administrative/authentication records from age-based pruning.
					# Do not use 'next': protected records must still reach the export writer.
					my $protected = $ref->{registered} || $ref->{priv}
					    || (defined($ref->{homenode}) && length($ref->{homenode})
					        && defined($main::mycall) && length($main::mycall)
					        && $ref->{homenode} eq $main::mycall)
					    || $ref->{lockout}
					    || (defined($ref->{passwd}) && length($ref->{passwd}))
					    || (defined($ref->{passphrase}) && length($ref->{passphrase}));

					# A missing activity timestamp is not evidence of inactivity.
					# Preserve the original behavior of skipping normalization for
					# protected records; neither case skips writing the export row.
					unless ($protected || $t <= 0) {
						if ($t > 0 && $main::systime > $t + $veryold) {
							LogDbg('dxuser', sprintf("$ref->{call} deleted, POSITIVELY ANCIENT at %s", difft($t, ' ')));
							++$del;
							++$ancient;
							$delete_reason{$key} = "ancient";
							$del{$key} = $ref;
							next;
						}

						if ($t > 0 && $main::systime > $t + $tooold) {
							unless ($ref->{homenode} || $ref->{name} || $ref->{qra} || $ref->{qth} || exists $ref->{lat} || exists $ref->{long}) {
								LogDbg('dxuser', sprintf("Stale $ref->{call} deleted at %s", difft($t, ' ')));
								++$del;
								++$old;
								$delete_reason{$key} = "old";
								$del{$key} = $ref;
								next;
							}
						}

						# ephmerals
						if ($t > 0 && $main::systime > $t + $ephold) {
							unless ($ref->{homenode} || $ref->{name} || $ref->{qra} || $ref->{qth} || exists $ref->{lat} || exists $ref->{long}) {
								LogDbg('dxuser', sprintf("Ephmeral $ref->{call} deleted at %s", difft($t, ' ')));
								++$del;
								++$eph;
								$delete_reason{$key} = "eph";
								$del{$key} = $ref;
								next;
							}

						}

	#					if (exists $ref->{lockout} && $ref->{lockout} == 1 && exists $ref->{priv} && $ref->{priv} == 1) {
	#						LogDbg('dxuser', "$ref->{call} depriv'd and unlocked");
	#						$ref->{lockout} = $ref->{priv} = 0;
	#						$ref->put;
	#						++$unlocked;
	#					}

						my $normcall = normalise_call($key);
						if (!defined($normcall) || !is_callsign($normcall) || $normcall =~ /^\d+$/) {
							LogDbg('dxuser', "Export: invalid normalised call for '$key', keeping original record");
						} elsif ($normcall ne $key) {
							if ($dbh && $main::userdsn =~ /:sqlite:/i) {
								# Defer changes until the read cursor is closed. Compare
								# against the exact source value read during this export.
								$rename{$key} = [$normcall, $ref];
							} else {
								my $nref = DXUser::get_current($normcall);
								unless ($nref) {
									$ref->{call} = $normcall;
									$ref->put(preserve_lastseen => 1);
									++$renamed;
								}
								$del{$key} = $ref;
								++$spurious;
								++$del;
							}
							next;
						}
					} # end cleanup for unprotected users with valid activity time
				} elsif ($ref->is_node && $ref->{call} ne $main::mycall) {
					# Node administrative state and unknown activity dates must survive.
					my $protected_node = $ref->{registered} || $ref->{priv} || $ref->{lockout}
					    || (defined($ref->{homenode}) && length($ref->{homenode})
					        && defined($main::mycall) && $ref->{homenode} eq $main::mycall)
					    || (defined($ref->{passwd}) && length($ref->{passwd}))
					    || (defined($ref->{passphrase}) && length($ref->{passphrase}));
					if (!$protected_node && $t > 0 && $main::systime > $t + $veryold) {
						LogDbg('dxuser', sprintf("NODE $ref->{call} deleted (%s) POSITIVELY ANCIENT at %s", difft($t, ' ')));
						++$del;
						++$nodes;
						$delete_reason{$key} = "nodes";
						$del{$key} = undef;
						next;
					}
				}
			} else {
				LogDbg('dxuser', "Export Error3: '$key' decode error (record omitted)");
				$omit_export{$key} = 1 if $dbh && $main::userdsn =~ /:sqlite:/i;
#				$del{$key} = $ref;
				++$err;
				next;
			}

			# only store users that are reasonably active or have useful information
			# The canonical user_json keeps the node's own SSH key pair (it is the backup/restore source, like the passwords);
			# an export to an explicitly named file never carries the private key.
			my $out = ($name eq 'user_json' || !_has_ssh_secret($ref)) ? $ref : _without_ssh_node($ref);
			print $fh "$key\t" . Encode::encode("UTF-8", encode($out)) . "\n";
			++$count;
		}
	}
	unless ($fh->close) { unlink $tmpfn; return "cannot close $tmpfn ($!)"; }

	if ($dbh && $main::userdsn =~ /:sqlite:/i) {
		$del = 0; $spurious = 0; $renamed = 0;
		$old = 0; $ancient = 0; $nodes = 0; $eph = 0;
		# Release the SELECT cursor and its read transaction before writing.
		# SQLite serialises writers; comparisons below guard against stale data.
		$exsth->finish if $exsth;
		undef $exsth;
		# The export begins with sync(); close that transaction before acquiring
		# the SQLite writer lock. This is the existing export sync boundary.
		$dbh->commit unless $dbh->{AutoCommit};
		my $failed;
		my @cache_remove;
		eval {
			# Acquire the writer lock before inspecting any candidates.
			defined($dbh->do('BEGIN IMMEDIATE')) or die 'BEGIN IMMEDIATE failed';
			my $current = $dbh->prepare('SELECT data FROM users WHERE call = ?');
			my $delete = $dbh->prepare('DELETE FROM users WHERE call = ? AND data = ?');
			my $insert = $dbh->prepare('INSERT OR IGNORE INTO users (call, data) VALUES (?, ?)');
			# A concurrent writer may have changed any exported record or
			# inserted/deleted a row during the scan. Never publish that stale
			# snapshot as a successful export.
			# One sequential table scan instead of one indexed SELECT per user.
			# BEGIN IMMEDIATE prevents other writers changing the snapshot
			# during verification; check missing, added and modified rows.
			my $verify = $dbh->prepare('SELECT call, data FROM users');
			$verify->execute;
			my $verified = 0;
			while (my $row = $verify->fetchrow_arrayref) {
				my ($key, $live_data) = @$row;
				die "Export snapshot changed: $key"
					unless exists($source_data{$key}) && defined($live_data)
					&& $live_data eq $source_data{$key};
				++$verified;
			}
			$verify->finish;
			die 'Export snapshot changed: row count'
				unless $verified == scalar(keys %source_data);
			for my $key (sort keys %rename) {
				my ($dest, $ref) = @{$rename{$key}};
				$current->execute($key);
				my ($live) = $current->fetchrow_array;
				$current->finish;
				next unless defined($live) && $live eq $source_data{$key};
				$current->execute($dest);
				my ($existing) = $current->fetchrow_array;
				$current->finish;
				my $created = 0;
				if (!defined $existing) {
					my %copy = %$ref;
					$copy{call} = $dest;
					my $newref = bless \%copy, ref($ref);
					$insert->execute($dest, $newref->encode);
					$created = ($insert->rows == 1);
					# A competing writer may have inserted the destination.
					$current->execute($dest);
					($existing) = $current->fetchrow_array;
					$current->finish;
				}
				# Existing destination is not proof of equivalence. Keep the
				# source record unless this transaction created the destination.
				next unless $created;
				$delete->execute($key, $source_data{$key});
				my $removed = $delete->rows == 1;
				die "Export rename source changed: $key" if $created && !$removed;
				if ($removed) {
					++$del; ++$spurious;
					++$renamed if $created;
					push @cache_remove, $key;
					push @cache_remove, $dest if $created;
				}
			}
			for my $key (sort keys %del) {
				$delete->execute($key, $source_data{$key});
				if ($delete->rows == 1) {
					++$del;
					my $reason = $delete_reason{$key} || '';
					++$old if $reason eq 'old';
					++$ancient if $reason eq 'ancient';
					++$nodes if $reason eq 'nodes';
					++$eph if $reason eq 'eph';
					push @cache_remove, $key;
				} else {
					++$err;
					LogDbg('dxuser', "Export: preserved concurrently modified key $key");
				}
			}
			# Build the export from the verified post-cleanup SQLite state,
			# excluding records rejected by the initial decode pass.
			# Keep the writer lock until the complete file is written; the earlier
			# scan is only for deciding which records to delete or rename.
			open my $finalfh, '>:raw', $tmpfn or die "Export final open $tmpfn: $!";
			print {$finalfh} export_preamble() or die "Export preamble write: $!";
			my $final = $dbh->prepare('SELECT call, data FROM users ORDER BY call');
			$final->execute;
			my $final_count = 0;
			while (my $row = $final->fetchrow_arrayref) {
				my ($call, $data) = @$row;
				next if $omit_export{$call};
				if ($name ne 'user_json' && $data =~ /ssh_(?:node_privkey|host_privkey|host_pubkey|known_hosts)/) {
					my $rec = eval { decode($data) };
					my $clean = $rec ? encode(_without_ssh_node($rec)) : undef;
					unless (defined $clean) {
						# never write the private key to a named export: fail closed
						LogDbg('dxuser', "Export: record omitted from named export (cannot remove SSH node key)");
						next;
					}
					$data = $clean;
				}
				print {$finalfh} "$call\t" . Encode::encode('UTF-8', $data) . "\n"
					or die "Export final row write: $!";
				++$final_count;
			}
			$final->finish;
			close($finalfh) or die "Export final close: $!";
			$count = $final_count;
			defined($dbh->do('COMMIT')) or die 'COMMIT failed';
			1;
		} or do {
			$failed = $@ || 'unknown SQLite error';
			eval { $dbh->do('ROLLBACK') };
		};
		my $restart_ok = eval { $dbh->begin_work if $dbh->{AutoCommit}; 1 };
		$failed ||= "unable to restart transaction: $@" unless $restart_ok;
		if (!$failed) { $lru->remove($_) for @cache_remove; }
		if ($failed) {
			LogDbg('dxuser', "Export: SQLite cleanup aborted (driver details omitted)");
			unlink $tmpfn;
			return "Export failed during SQLite cleanup (driver details omitted)";
		}
	} else {
		while (my ($k, $v) = each %del) {
			if ($dbh) {
				del($k);
			} else {
				# Use the common deletion API to invalidate the cache only
				# after a successful persistent deletion.
				my $ok = eval { del($k) };
				unless ($ok) {
					LogDbg('dxuser', "Export: legacy deletion failed for $k");
					unlink $tmpfn;
					return "Export failed during legacy cleanup";
				}
			}
			LogDbg('dxuser', "Error deleting key: $k (record and driver error omitted)") if $@;
			undef $@;
		}
		sync() if $dbh;
	}
	# Rotate backups only after the database phase succeeded.
	# save old ones
	unless (-e "$fn.keep") {
		_protect_export("$fn.keep") if copy $fn, "$fn.keep";
	}
	if (-e "$fn.ooooo" && !-e "$fn.backstop") {
		_protect_export("$fn.backstop") if copy "$fn.ooooo", "$fn.backstop";
	}

	my $perr = _publish_export($fn, $tmpfn);
	return $perr if defined $perr;
	my $diff = _diffms($ta);
	my $s = qq{Exported users to $fn - $count Users,  $del Deleted ($eph ephmeral, $old empty \& too old, $ancient ancient, $nodes ancient nodes, $spurious spurious), $renamed renamed, $unlocked Unlocked, $err Errors in $diff mS ('sh/log Export' for details)};
	LogDbg('dxuser', $s);
	return ($s);
}

sub export_preamble
{
	return q{#!/usr/bin/perl
#
# The exported userfile for a DXSpider System
#
# Input file: $filename
#       Time: $t
#

package main;

# search local then perl directories
BEGIN {
	umask 002;

	# root of directory tree for this system
	$root = "/spider";
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};

	unshift @INC, "$root/perl";	# this IS the right way round!
	unshift @INC, "$root/local";

	# try to detect a lockfile (this isn't atomic but
	# should do for now
	$lockfn = "$root/local_data/cluster.lck";       # lock file name
	if (-e $lockfn) {
		open(CLLOCK, "$lockfn") or die "Can't open Lockfile ($lockfn) $!";
		my $pid = <CLLOCK>;
		chomp $pid;
		die "Lockfile ($lockfn) and process $pid exists - cluster must be stopped first\n" if kill 0, $pid;
		close CLLOCK;
	}
}

use SysVar;
use DXUtil;
use DXUser;
use DXChannel;
use JSON;
use Time::HiRes qw(gettimeofday tv_interval);
package DXUser;

our $json = JSON->new->canonical(1);

my $ta = [gettimeofday];
our $filename = "$main::local_data/users.v3j";
my $exists = -e $filename ? "OVERWRITING" : "CREATING";
print "perl user_json $exists $filename\n";

del_file();
init(3);
%u = ();
my $count = 0;
my $err = 0;

DXUser::sync();
binmode(DATA, q{:encoding(UTF-8)}) or die q{Cannot enable UTF-8 on DATA};
while (<DATA>) {
	chomp;
	my @f = split /\t/;
	my $ref = decode($f[1]);
	if ($ref) {
		$ref->put(preserve_lastseen => 1);
		$count++;
        if ($count % 500 == 0) {
            print "\rCount: $count";
            STDOUT->flush;
            DXUser::sync();
        }
	} else {
		print "# Error: $f[0]\t$f[1]\n";
		$err++
	}
}
DXUser::sync(); DXUser::finish();
my $diff = _diffms($ta);
print "There are $count user records and $err errors in $diff mS\n";

exit $err ? -1 : 0;

__DATA__
};

}

sub recover
{
	my $name = shift || 'recover_json';

	my $fn = $name ne 'recover_json' ? $name : "$main::local_data/$name";                       # force use of local

	my $ta = [gettimeofday];
	my $count = 0;
	my $errs = 0;
	my $total = 0;

	# The result is built in a separate file. The current file and its older
	# copies are only touched once the recovery has produced a usable result.
	return "cannot open input $filename" unless -f $filename && -r _;
	open(my $ifh, '-|', 'strings', $filename) or return "cannot open input $filename ($!)";

	my $stage = "$fn.recover";
	my $werr = DXUtil::write_file_atomic($stage, sub {
		my $fh = shift;
		print $fh export_preamble() or die "cannot write: $!";

		my $l;
		my $last = '';
		while (defined ($l = <$ifh>)) {
			next unless  $l =~ /^{"call":"[-\d\w\/]+"/;
			dbg("recover: record length=" . length($l));
			$l =~ s/[^}]+$//;
			my $data = $l;
			if ($data) {
				my $v;

				eval{ $v = decode($data); };
				if ($@) {
					++$errs;
					++$total;
				} else {
					next if $data eq $last;
					print $fh  "$v->{call}\t$l\n" or die "cannot write: $!";
					++$count;
					++$total;
					$last = $l;
				}
			}
		}
		close($ifh) or die "cannot read $filename (strings failed)\n";
		die "no user records found in $filename\n" unless $count;
	});
	if (defined $werr) {
		unlink $stage;
		chomp $werr;
		LogDbg('dxuser', "recover: $werr; $fn not changed");
		return "recover failed: $werr; $fn not changed";
	}

	# keep the previous generations; $fn exists until it is replaced
	if (-e $fn) {
		chmod((stat _)[2] & 07777, $stage);
		move "$fn.oooo", "$fn.ooooo" if -e "$fn.oooo";
		move "$fn.ooo", "$fn.oooo" if -e "$fn.ooo";
		move "$fn.oo", "$fn.ooo" if -e "$fn.oo";
		move "$fn.o", "$fn.oo" if -e "$fn.o";
		unless (link($fn, "$fn.o") || copy($fn, "$fn.o")) {
			my $err = "cannot keep a copy of $fn ($!)";
			unlink $stage;
			return "recover failed: $err; $fn not changed";
		}
	}
	unless (rename $stage, $fn) {
		my $err = "cannot replace $fn ($!)";
		unlink $stage;
		return "recover failed: $err; $fn not changed";
	}

	my $diff = _diffms($ta);
	my $s = qq{Recovered users to $fn - $count Users, $errs errors $total possible records read in $diff mS ('sh/log recover' for details)};
	LogDbg('dxuser', $s);
	return ($s);
}

sub finish
{
	dbg('DXUser finished') unless $readonly;
	if ($dbh) {
		unless ($dbh->{AutoCommit}) {
			my $r = $dbh->commit;
			unless (defined $r && $r == 1) {
				LogDbg('dxuser', "SQL ERROR commit: \$r = " . (defined $r ? $r : 'undef'));
			}
		}
		undef $putsth;
		undef $getsth;
		$dbh->disconnect;
		undef $dbh;
	} elsif ($dbm) {
		$dbm->sync;
		undef $dbm;
		untie %u;
	}
}


sub END
{
	if ($dbm || $dbh) {
		print "DXUser Ended\n" unless $readonly;
		finish();
	}
}

1;
__END__




