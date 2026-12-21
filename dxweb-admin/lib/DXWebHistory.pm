#
# DXWebHistory - DXSpider web supervision history and maintenance
#
# Historical metrics, semantic queries, timeline data and controlled
# local historical-data maintenance for DXSpider Web Administration.
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#

package DXWebHistory;

use strict;
use warnings;
use utf8;
use Mojo::IOLoop;
use Mojo::IOLoop::Subprocess;
use Mojo::JSON     qw(encode_json decode_json);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempfile tempdir);
use Fcntl qw(S_ISREG);
use Errno qw(ENOENT);
use File::Path     qw(make_path remove_tree);
use File::Find     qw(find);
use Time::HiRes    qw(time);
use Time::Local    qw(timegm);
use DXHistoryCodec qw(pack_bytes unpack_bytes);

our $VERSION        = '0.41';
our $SCHEMA_VERSION = 2; # New databases use compressed schema v2

sub new {
    my ( $class, %opt ) = @_;
    my $self = bless {
        path            => $opt{path},
        local_data_root => $opt{local_data_root}
          // ( $ENV{DXSPIDER_ROOT} ? "$ENV{DXSPIDER_ROOT}/local_data" : undef ),
        max_queue  => $opt{max_queue}         // 256,
        max_rows   => $opt{max_rows} // (($ENV{DXHISTORY_MAX_ROWS} // '') =~ /\A[1-9][0-9]*\z/ ? 0+$ENV{DXHISTORY_MAX_ROWS} : 10000000),
        retention  => $opt{retention_seconds} // ((($ENV{DXHISTORY_RETENTION_DAYS} // '') =~ /\A[1-9][0-9]*\z/ ? 0+$ENV{DXHISTORY_RETENTION_DAYS} : 365) * 86400),
        queue      => [],
        busy       => 0,
        enabled    => 0,
        suspended  => $opt{suspended} ? 1 : 0,
        error      => undef,
        written    => 0,
        dropped    => 0,
        uncertain  => 0,
        last_write => undef,
        logger     => $opt{logger},
        create_v2 => 1,
        schema_version => 1,
        rank_shadow => ($opt{rank_shadow} || ($ENV{DXHISTORY_RANK_SHADOW} // q{}) eq q{1}) ? 1 : 0, # opt-in only; default OFF
        rank_fast => ($opt{rank_fast} || ($ENV{DXHISTORY_RANK_FAST} // q{}) eq q{1}) ? 1 : 0, # separate opt-in
    }, $class;
    unless ( $self->{path} ) {
        $self->{enabled} = 0;
        $self->{error}   = 'no_history_path';
        return $self;
    }
    # A persisted SYSOP limit overrides the environment/default after validation.
    $self->{limit_file} = File::Spec->catfile($self->{local_data_root}, 'dxhistory-max-rows.conf');
    if (open my $fh, '<', $self->{limit_file}) {
        my $value = <$fh>;
        close $fh;
        $self->{max_rows} = 0 + $value if defined $value && $value =~ /\A([1-9][0-9]{0,11})\s*\z/;
    }
    return $self if $self->{suspended};
    $self->activate;
    return $self;
}

sub activate {
    my ($self) = @_;
    return 1 if $self->{enabled} && !$self->{suspended};
    $self->{suspended} = 0;
    $self->{enabled} = 1;
    $self->_prepare_database;
    # Only explicit opt-in installs shadow tables/triggers. Never required for
    # normal history operation; installation failure disables shadow alone.
    if ($self->{enabled} && ($self->{rank_shadow} || $self->{rank_fast})) {
        my $ok = eval {
            require DBI;
            require DXHistoryRankShadow;
            my $db = DBI->connect('dbi:SQLite:dbname=' . $self->{path}, '', '',
                { RaiseError => 1, PrintError => 0, AutoCommit => 1,
                  sqlite_busy_timeout => 1000, sqlite_open_flags => 0x00000002 });
            DXHistoryRankShadow::install($db);
            $db->disconnect;
            1;
        };
        unless ($ok) {
            $self->{rank_shadow} = 0;
            $self->{rank_fast} = 0;
            $self->_log_event('error', "rank shadow disabled: $@");
        }
    }
    return $self->{enabled} ? 1 : 0;
}

sub suspend {
    my ($self) = @_;
    $self->{suspended} = 1;
    $self->{enabled} = 0;
    $self->{dropped} += scalar @{$self->{queue}};
    $self->{queue} = [];
    return 1;
}

sub _log_event {
    my ( $self, $level, $message ) = @_;
    return unless ref( $self->{logger} ) eq 'CODE';
    eval { $self->{logger}->( $level, $message ) };
}

sub _database_schema_version {
    my ($dbh) = @_;
    my ($version) = $dbh->selectrow_array('PRAGMA user_version');
    return 0 unless defined $version && ($version == 1 || $version == 2);
    my $cols = $dbh->selectall_arrayref('PRAGMA table_info(samples)');
    my @expected = $version == 1
      ? ([ 'id','INTEGER',0,1 ],['kind','TEXT',1,0],['collected_at','REAL',1,0],['payload_json','TEXT',1,0])
      : ([ 'id','INTEGER',0,1 ],['kind','TEXT',1,0],['collected_at','REAL',1,0],['payload','BLOB',1,0],['codec','INTEGER',1,0]);
    return 0 unless ref($cols) eq 'ARRAY' && @$cols == @expected;
    for my $i (0 .. $#expected) {
        my $c = $cols->[$i];
        my ($name,$type,$notnull,$pk) = @{$expected[$i]};
        return 0 unless ($c->[1] // '') eq $name
            && uc($c->[2] // '') eq $type
            && 0 + ($c->[3] || 0) == $notnull
            && 0 + ($c->[5] || 0) == $pk;
    }
    my ($idx_sql) = $dbh->selectrow_array(q{SELECT sql FROM sqlite_master WHERE type='index' AND name='samples_kind_time'});
    return 0 unless defined $idx_sql && $idx_sql =~ /ON\s+samples\s*\(\s*kind\s*,\s*collected_at\s*\)/i;
    return 0 if $version == 2 && !defined($dbh->selectrow_array(q{SELECT sql FROM sqlite_master WHERE type='index' AND name='samples_time'}));
    return $version;
}

sub _database_schema_ok { return _database_schema_version(@_) ? 1 : 0; }

sub _create_database_schema {
    my ($dbh,$version) = @_;
    $version ||= 1;
    die 'invalid_create_schema' unless $version == 1 || $version == 2;
    $dbh->do('PRAGMA journal_mode=WAL');
    $dbh->do('PRAGMA synchronous=NORMAL');
    if ($version == 1) {
        $dbh->do('CREATE TABLE samples (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, collected_at REAL NOT NULL, payload_json TEXT NOT NULL)');
    } else {
        $dbh->do('CREATE TABLE samples (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, collected_at REAL NOT NULL, payload BLOB NOT NULL, codec INTEGER NOT NULL CHECK(codec IN (0,1)))');
    }
    $dbh->do('CREATE INDEX samples_kind_time ON samples(kind,collected_at)');
    $dbh->do('CREATE INDEX samples_time ON samples(collected_at)');
    $dbh->do('PRAGMA user_version=' . $version);
}

sub _payload_columns { return $_[0] == 2 ? 'payload,codec' : 'payload_json'; }

# Stored samples that cannot be read are left out of the answer. Say so,
# once per query, instead of dropping them without a trace.
sub _warn_unreadable {
    my ( $query, $count ) = @_;
    warn "history $query: $count stored sample(s) unreadable, ignored\n" if $count;
}
sub _payload_decode {
    my ($schema,$json,$codec) = @_;
    return $schema == 2 ? unpack_bytes($codec,$json) : $json;
}

sub _ensure_performance_indexes {
    my ($dbh) = @_;

    # Performance-only index: adding it to a valid schema must never trigger
    # destructive recreation of an existing history database.
    $dbh->do(
        'CREATE INDEX IF NOT EXISTS samples_time ON samples(collected_at)');
    return 1;
}

# Called only on startup before this process opens the history writer.
# The application must be the only process using the DB. Rename (not copy)
# preserves the complete SQLite WAL triplet without multi-GB migration.
sub _archive_old_history {
    my ($path) = @_;
    my $parent = dirname($path);
    my $archive_root = "$parent/dxhistory-archives";
    make_path($archive_root) unless -d $archive_root;
    my $stamp = sprintf('%d-%d', time(), $$);
    my $archive = "$archive_root/dxhistory-v1-$stamp";
    mkdir($archive, 0700) or die "archive_mkdir_failed: $!";
    my @moved;
    my $ok = eval {
        for my $suffix ('', '-wal', '-shm') {
            my $from = "$path$suffix";
            next unless -e $from;
            my $to = "$archive/dxhistory.db$suffix";
            rename($from, $to) or die "archive_rename_failed: $from: $!";
            push @moved, [$from, $to];
        }
        die 'archive_empty' unless @moved && $moved[0][0] eq $path;
        1;
    };
    unless ($ok) {
        my $err = $@;
        for my $pair (reverse @moved) {
            rename($pair->[1], $pair->[0])
              or die "archive_rollback_failed: $pair->[1]: $!; original=$err";
        }
        rmdir($archive);
        die $err;
    }
    return $archive;
}

# Build a new database privately on the same filesystem. A failed schema
# creation must not leave an invalid database at the authoritative path.
sub _create_history_database {
    my ($self, $path, $version) = @_;
    for my $suffix ('-wal', '-shm', '-journal') {
        die 'history_orphan_sqlite_sidecars' if -e "$path$suffix" || -l "$path$suffix";
    }
    my $stage = tempdir('.dxhistory-create-XXXXXX', DIR => dirname($path), CLEANUP => 0);
    my $candidate = "$stage/dxhistory.db";
    my $writer;
    my $ok = eval {
        $writer = DBI->connect("dbi:SQLite:dbname=$candidate", '', '', {
            RaiseError => 1, PrintError => 0, AutoCommit => 1,
            sqlite_busy_timeout => 1000,
        }) or die 'history_create_connect_failed';
        _create_database_schema($writer, $version);
        die 'history_schema_verification_failed'
          unless _database_schema_version($writer) == $version;
        $writer->disconnect or die 'history_create_disconnect_failed';
        undef $writer;
        # Do not publish a database whose committed state still depends on
        # a private WAL or rollback journal. Normal last-close checkpoints it.
        for my $suffix ('-wal', '-shm', '-journal') {
            die 'history_create_sidecars_remaining' if -e "$candidate$suffix" || -l "$candidate$suffix";
            die 'history_orphan_sqlite_sidecars' if -e "$path$suffix" || -l "$path$suffix";
        }
        # link is atomic and refuses an unexpectedly existing destination.
        link($candidate, $path) or die "history_create_publish_failed: $!";
        1;
    };
    my $err = $@;
    if ($writer) {
        eval { $writer->disconnect };
        undef $writer;
    }
    my $clean = eval { remove_tree($stage, {error => \my $errors}); !@$errors && !-e $stage };
    unless ($clean) {
        my $msg = "history_create_cleanup_failed: $stage";
        die "$err; $msg" unless $ok;
        $self->_log_event('error', $msg);
    }
    die $err unless $ok;
    return 1;
}

sub _prepare_database {
    my ($self) = @_;
    my $path   = $self->{path};
    my $dir    = dirname($path);
    eval { make_path($dir) unless -d $dir; 1 } or do {
        $self->{enabled} = 0;
        $self->{error}   = "history_directory_failed: $@";
        $self->_log_event( 'error', $self->{error} );
        return 0;
    };

    require DBI;
    my $exists = -e $path;

    # Archive only a fully recognized older schema. Never treat an I/O failure,
    # unknown schema or corrupt database as permission to delete history.
    if ($exists) {
        my $current = eval {
            my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
                RaiseError => 1, PrintError => 0, AutoCommit => 1,
                sqlite_busy_timeout => 1000, sqlite_open_flags => 0x00000001
            }) or die 'history_read_connect_failed';
            my $v = _database_schema_version($dbh);
            $dbh->disconnect;
            $v;
        };
        if ($@) {
            $self->{enabled} = 0;
            $self->{error} = "history_schema_read_failed: $@";
            $self->_log_event('error', $self->{error});
            return 0;
        }
        if ($current == 1) {
            my $ok = eval { _archive_old_history($path); 1 };
            unless ($ok) {
                $self->{enabled} = 0;
                $self->{error} = "history_archive_failed: $@";
                $self->_log_event('error', $self->{error});
                return 0;
            }
            $exists = 0;
        } elsif ($current != $SCHEMA_VERSION) {
            $self->{enabled} = 0;
            $self->{error} = 'history_unknown_or_invalid_schema';
            $self->_log_event('error', $self->{error});
            return 0;
        }
    }

    # Existing databases are NEVER opened with SQLite's implicit-create flag.
    # A transient I/O/permission/busy error must not become schema mismatch.
    my $ok = eval {
        if ($exists) {
            my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
                RaiseError => 1, PrintError => 0, AutoCommit => 1,
                sqlite_busy_timeout => 1000, sqlite_open_flags => 0x00000001,
            }) or die 'history_connect_failed';
            my $valid = _database_schema_version($dbh);
            $dbh->disconnect;
            die 'history_schema_incompatible' unless $valid;

            # Adding optional indexes is non-destructive, but failure is fatal.
            my $writer = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   =>
                      0x00000002,    # SQLITE_OPEN_READWRITE, no CREATE
                }
            ) or die 'history_write_connect_failed';
            _ensure_performance_indexes($writer);
            $self->{schema_version} = $valid;
            $writer->disconnect;
        }
        else {
            my $version = $SCHEMA_VERSION;
            $self->_create_history_database($path, $version);
            $self->{schema_version} = $version;
            $self->_log_event( 'info',
                "history database created schema=$version path=$path" );
        }
        1;
    };
    unless ($ok) {
        $self->{enabled} = 0;
        $self->{error}   = "history_schema_prepare_failed: $@";
        $self->_log_event( 'error', $self->{error} );
        return 0;
    }
    $self->{error} = undef;
    $self->_log_event( 'debug',
        "history ready schema=$self->{schema_version} path=$path" );
    return 1;
}

sub status {
    my ($self) = @_;
    return {
        enabled    => $self->{enabled} ? 1 : 0,
        path       => $self->{path},
        queued     => scalar @{ $self->{queue} },
        busy       => $self->{busy} ? 1 : 0,
        written    => 0 + $self->{written},
        dropped    => 0 + $self->{dropped},
        uncertain  => 0 + $self->{uncertain},
        last_write => $self->{last_write},
        error      => $self->{error},
        schema_version => $self->{schema_version},
    };
}

sub enqueue {
    my ( $self, $kind, $payload ) = @_;
    return 0 unless $self->{enabled} && !$self->{closing};
    return 0 unless defined $kind && ref($payload) eq 'HASH';
    return 0
      unless $kind =~
      /^(?:status|connections|traffic|spot_ranks|rbn|self_health|system)$/;
    my $json = eval { encode_json($payload) };
    return 0 if $@ || !defined $json;
    if ( @{ $self->{queue} } >= $self->{max_queue} ) {
        shift @{ $self->{queue} };
        $self->{dropped}++;
    }
    push @{ $self->{queue} },
      {
        kind         => $kind,
        collected_at => 0 + ( $payload->{collected_at} // time ),
        payload_json => $json,
      };
    $self->_flush_async;
    return 1;
}


# Final flush for an orderly shutdown. New samples are refused from now on.
# $done->($queued, $busy) is called once: when everything queued has been
# written, or when $timeout seconds have passed.
sub drain {
    my ( $self, $timeout, $done ) = @_;
    $self->{closing} = 1;
    my $deadline = time + $timeout;
    my $step;
    $step = sub {
        my $queued = $self->{enabled} ? scalar @{ $self->{queue} } : 0;
        if ( ( !$queued && !$self->{busy} ) || time >= $deadline ) {
            $done->( $queued, $self->{busy} ? 1 : 0 );
            return;
        }
        eval { $self->_flush_async; 1 }
          or $self->_log_event( 'error', "history final flush failed: $@" );
        Mojo::IOLoop->timer( 0.1 => $step );
    };
    $step->();
    return;
}

sub _flush_async {
    my ($self) = @_;
    return unless $self->{enabled};
    return if $self->{busy} || $self->{limit_busy};
    return unless @{ $self->{queue} };

    # The database vanished during an earlier flush. Initialise it through the
    # normal startup path, which validates and creates the schema, instead of
    # letting the flush writer create an empty file.
    if ( $self->{reinit} ) {
        $self->{reinit} = 0;
        unless ( -e $self->{path} ) {
            $self->_log_event( 'error',
                "history database missing; initialising it again path=$self->{path}" );
            $self->{enabled} = 0;
            $self->activate;
            return unless $self->{enabled};
        }
    }
    my @batch = splice @{ $self->{queue} }, 0, 32;
    my ( $path, $max_rows, $retention ) = @$self{qw(path max_rows retention)};
    my $schema = $self->{schema_version};
    my $rank_shadow = ($self->{rank_shadow} || $self->{rank_fast}) ? 1 : 0;
    $self->{busy} = 1;
    my $completed = 0;
    my $phase = 'pre';    # 'pre': nothing can have been committed yet
    my $run = sub {
            my ($subprocess) = @_;
            require DBI;
            my $dir = dirname($path);
            make_path($dir) unless -d $dir;
            my $dbh = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000002,    # READWRITE, never CREATE
                }
            );
            $dbh->do('PRAGMA journal_mode=WAL');
            $dbh->do('PRAGMA synchronous=NORMAL');
            die 'history schema mismatch during flush'
              unless _database_schema_ok($dbh);
            die 'history schema changed during flush' unless _database_schema_version($dbh) == $schema;
            my $sth = $dbh->prepare($schema == 2
              ? 'INSERT INTO samples(kind,collected_at,payload,codec) VALUES(?,?,?,?)'
              : 'INSERT INTO samples(kind,collected_at,payload_json) VALUES(?,?,?)');
            $dbh->begin_work;
            for my $sample (@batch) {
                if ($schema == 2) {
                    my ($codec,$blob) = pack_bytes($sample->{payload_json});
                    $sth->execute($sample->{kind},$sample->{collected_at},$blob,$codec);
                } else {
                    $sth->execute($sample->{kind},$sample->{collected_at},$sample->{payload_json});
                }
            }
            my $cut = time - $retention;
            $dbh->do( 'DELETE FROM samples WHERE collected_at < ?',
                undef, $cut );
            my ($count) = $dbh->selectrow_array('SELECT COUNT(*) FROM samples');

            if ( $count > $max_rows ) {
                my $n = $count - $max_rows;
                $dbh->do(
"DELETE FROM samples WHERE id IN (SELECT id FROM samples ORDER BY id ASC LIMIT $n)"
                );
            }
            # From here on the outcome of the transaction is not certain: the
            # caller must not requeue (and so possibly duplicate) the batch.
            $phase = 'commit';
            eval { $dbh->commit; 1 } or die "history_commit_uncertain: $@";
            # Optional bounded shadow maintenance, strictly after original commit.
            # Failure cannot roll back or misreport already-committed samples.
            if ($rank_shadow) {
                eval {
                    require DXHistoryRankShadow;
                    DXHistoryRankShadow::rebuild($dbh, 2);
                    1;
                } or warn "rank shadow rebuild failed: $@";
            }
            eval { $dbh->disconnect };    # the batch is committed: never report a failure now
            return scalar @batch;
    };
    # A failure before the commit is known to have written nothing (the
    # transaction is rolled back) and can be retried. Any later failure is
    # reported as uncertain.
    my $work = sub {
            $phase = 'pre';
            my @r = eval { $run->(@_) };
            if ( my $e = $@ ) {
                $e = "$e";
                die $e if $e =~ /\Ahistory_commit_uncertain:/;
                die( ( $phase eq 'pre' ? 'history_precommit_failed: ' : 'history_commit_uncertain: ' ) . $e );
            }
            return @r;
    };
    my $complete = sub {
            my ( $subprocess, $err, $written ) = @_;
            return if $completed++;
            $self->{busy} = 0;
            if ($err) {
                $self->{error} = "$err";
                $self->{reinit} = 1 unless -e $path;
                if ( "$err" !~ /\A(?:history_precommit_failed|history_flush_launch_failed):/ ) {
                    # The batch may or may not be in the database (failed
                    # commit, lost worker, unknown error): it is neither
                    # requeued (duplicates) nor counted as dropped or written.
                    $self->{uncertain} += scalar @batch;
                    $self->_log_event( 'error',
                            "history flush outcome uncertain; samples="
                          . scalar(@batch)
                          . " not requeued and not counted as written: $err" );
                }
                else {
                    # Failure known to precede any commit. Each sample is
                    # requeued once, at the front and in order,
                    # and retried on the next scheduled flush. A sample that
                    # already failed once, or any sample while the history is
                    # disabled, is dropped. max_queue still applies: the oldest
                    # are dropped first, as in enqueue().
                    my ( @retry, $drop );
                    $drop = 0;
                    for my $s (@batch) {
                        if ( $s->{retried} || !$self->{enabled} ) { ++$drop }
                        else { $s->{retried} = 1; push @retry, $s }
                    }
                    unshift @{ $self->{queue} }, @retry;
                    my $over = @{ $self->{queue} } - $self->{max_queue};
                    if ( $over > 0 ) {
                        splice @{ $self->{queue} }, 0, $over;
                        $drop += $over;
                    }
                    $self->{dropped} += $drop;
                    $self->_log_event( 'error',
                            "history flush failed; requeued="
                          . scalar(@retry)
                          . " dropped=$drop: $err" );
                }
            }
            else {
                $self->{error} = undef;
                $self->{written} += 0 + ( $written // 0 );
                $self->{last_write} = time;
            }
            # No immediate retry after a failure: the next enqueue retries.
            Mojo::IOLoop->next_tick( sub { $self->_flush_async } )
              if !$err && $self->{enabled} && @{ $self->{queue} };
    };
    my $started = eval {
        my $sp = Mojo::IOLoop::Subprocess->new;
        $sp->run($work, $complete);
        1;
    };
    unless ($started) {
        my $err = $@;
        die $err if $completed;
        $complete->(undef, "history_flush_launch_failed: $err", undef);
    }
}

# Read-only requests share one completion contract.  Launch failures must
# reach the caller even when the worker cannot be constructed or started.
sub _run_read_async {
    my ($self, $cb, $work) = @_;
    my $completed = 0;
    my $complete = sub {
        my ($sp, $err, $result) = @_;
        return if $completed++;
        $cb->($err ? "$err" : undef, $result);
    };
    my $result;
    my $started = eval {
        my $sp = Mojo::IOLoop::Subprocess->new;
        $result = $sp->run($work, $complete);
        1;
    };
    unless ($started) {
        my $err = $@;
        die $err if $completed;
        $self->_log_event('error', "history read launch failed: $err");
        $complete->(undef, 'history_launch_failed', undef);
    }
    return $result;
}

sub latest_snapshots_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'latest_snapshots_async requires cb' unless ref($cb) eq 'CODE';
    my $path = $self->{path};
    my $schema = $self->{schema_version};
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my $dbh = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000001,
                }
            );
            # The reader may run while history collection is suspended.
            # Detect the actual on-disk schema inside this subprocess; never
            # trust the writer's cached/default schema for read-only queries.
            $schema = _database_schema_version($dbh);
            die 'history_unknown_or_invalid_schema' unless $schema;
            my %out;
            my $unreadable = 0;
            for my $kind (qw(status connections traffic rbn self_health)) {
                my $r = $dbh->selectrow_arrayref(
'SELECT collected_at,' . ($schema == 2 ? 'payload,codec' : 'payload_json,NULL') . ' FROM samples WHERE kind=? ORDER BY collected_at DESC,id DESC LIMIT 1',
                    undef, $kind
                );
                next unless $r;
                my $payload = eval { decode_json( _payload_decode($schema,$r->[1],$r->[2]) ) };
                unless ( ref($payload) eq 'HASH' ) { ++$unreadable; next }
                $out{$kind} =
                  { collected_at => 0 + $r->[0], payload => $payload };
            }
            _warn_unreadable( 'latest', $unreadable );
            $dbh->disconnect;
            return \%out;
        }
    );
}

sub query_window_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'query_window_async requires cb' unless ref($cb) eq 'CODE';
    my %windows = (
        '5m'  => 300,
        '15m' => 900,
        '1h'  => 3600,
        '6h'  => 21600,
        '24h' => 86400
    );
    my $window = $opt{window} // '15m';
    return $cb->( 'invalid_window', undef ) unless exists $windows{$window};
    my $path    = $self->{path};
    my $seconds = $windows{$window};
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my $now  = time;
            my $from = $now - $seconds;
            my $dbh  = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000001,    # SQLITE_OPEN_READONLY
                }
            );
            my $rows = $dbh->selectall_arrayref(
'SELECT kind, COUNT(*) AS n, MIN(collected_at), MAX(collected_at) FROM samples WHERE collected_at >= ? GROUP BY kind ORDER BY kind',
                undef, $from
            );
            my %kinds;
            for my $r (@$rows) {
                my ( $kind, $n, $first, $last ) = @$r;
                $kinds{$kind} = {
                    samples      => 0 + $n,
                    first_at     => defined($first) ? 0 + $first : undef,
                    last_at      => defined($last)  ? 0 + $last  : undef,
                    span_seconds =>
                      ( $n > 1 && defined($first) && defined($last) )
                    ? 0 + ( $last - $first )
                    : 0,
                    mean_interval_seconds =>
                      ( $n > 1 && defined($first) && defined($last) )
                    ? 0 + ( ( $last - $first ) / ( $n - 1 ) )
                    : undef,
                };
            }
            my ($total) = $dbh->selectrow_array('SELECT COUNT(*) FROM samples');
            my ( $oldest, $newest ) = $dbh->selectrow_array(
                'SELECT MIN(collected_at),MAX(collected_at) FROM samples');
            $dbh->disconnect;
            my $coverage_start =
              defined($oldest) && $oldest > $from ? $oldest : $from;
            my $coverage_end =
              defined($newest) && $newest < $now ? $newest : $now;
            my $coverage_seconds =
              (      defined($oldest)
                  && defined($newest)
                  && $coverage_end > $coverage_start )
              ? 0 + ( $coverage_end - $coverage_start )
              : 0;
            my $coverage_ratio =
              $seconds > 0 ? $coverage_seconds / $seconds : 0;
            $coverage_ratio = 1 if $coverage_ratio > 1;
            my $mean_interval;
            my @intervals = map { $kinds{$_}{mean_interval_seconds} }
              grep { defined $kinds{$_}{mean_interval_seconds} } keys %kinds;

            if (@intervals) {
                my $sum = 0;
                $sum += $_ for @intervals;
                $mean_interval = $sum / @intervals;
            }
            my $tolerance = defined($mean_interval) ? $mean_interval * 1.5 : 0;
            my $complete =
              ( $coverage_seconds + $tolerance >= $seconds ) ? 1 : 0;
            return {
                window           => $window,
                window_seconds   => $seconds,
                from_at          => $from,
                to_at            => $now,
                coverage_seconds => $coverage_seconds,
                coverage_ratio   => 0 + $coverage_ratio,
                complete         => $complete,
                kinds            => \%kinds,
                database         => {
                    rows      => 0 + ( $total // 0 ),
                    oldest_at => defined($oldest) ? 0 + $oldest : undef,
                    newest_at => defined($newest) ? 0 + $newest : undef,
                    path      => $path,
                },
            };
        }
    );
}

# Historical semantics are deliberately explicit.  A path not matched here is
# metadata/structural data and is never aggregated numerically by accident.
sub _semantic_class {
    my ( $kind, $path ) = @_;
    return 'counter'
      if $kind eq 'status'
      && $path =~ /^(?:cpu_self_seconds|cpu_children_seconds)$/;
    return 'gauge'
      if $kind eq 'status'
      && $path =~
/^(?:uptime_seconds|channels|nodes|users|web|rbn|other|direct_nodes|network_nodes|network_users|local_users|pending_connects|input_queue_max|input_queue_nonempty|input_queue_total|generation_ms)$/;
    return 'counter'
      if $kind eq 'self_health' && $path =~ /^health\.(?:requests|errors)$/;
    return 'gauge'
      if $kind eq 'self_health'
      && $path =~
/^(?:generation_ms|health\.last_generation_ms|health\.max_generation_ms)$/;
    return 'counter'
      if $kind eq 'connections'
      && $path =~ /^connection_totals\.(?:connects|disconnects|too_many)$/;
    return 'counter'
      if $kind eq 'connections'
      && $path =~
      /^connections\.\d+\.(?:connect_count|disconnect_count|too_many_count)$/;
    return 'gauge'
      if $kind eq 'rbn'
      && $path =~
/^(?:channels\.\d+\.(?:queue_depth|minute\.(?:raw|retrieved|delivered|users)|ten_minute\.(?:raw|retrieved|delivered|users)|hour\.(?:raw|retrieved|delivered|users))|totals\.(?:queue_depth|minute\.(?:raw|retrieved|delivered|users)|ten_minute\.(?:raw|retrieved|delivered|users)|hour\.(?:raw|retrieved|delivered|users)))$/;

    if ( $kind eq 'traffic' ) {
        return 'counter'
          if $path =~ /^transport\.(?:bytes_in|bytes_out|lines_in|lines_out)$/;
        return 'counter'
          if $path =~ /^spots\.(?:hf|vhf|total|local_generated)$/;
        return 'counter' if $path eq 'protocol.local_spots_generated';
        return 'counter'
          if $path =~
          /^protocol\.protocols\.PC\d+\.(?:in|out)\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
          /^protocol\.peers\.[^.]+\.PC\d+\.(?:in|out)\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
/^protocol\.logical\.PC\d+\.(?:accepted|forwarded|generated|reply)\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
/^protocol\.input_diagnostics\.(?:malformed|unknown_protocol)\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
/^protocol\.input_diagnostics\.malformed\.by_pc\.[^.]+\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
          /^protocol\.input_diagnostics\.peers\.[^.]+\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~ /^operator_events\.(?:badlist|pc61_drop)\.[^.]+\.total$/;
        return 'counter'
          if $path =~
/^operator_events\.(?:badlist|pc61_drop)\.[^.]+\.(?:by_neighbour|by_peer|by_origin|by_pc)\.[^.]+$/;
        return 'counter'
          if $path =~
/^operator_events\.spots\.duplicate_local_user\.(?:total|by_call\.[^.]+)$/;
        return 'counter'
          if $path =~
          /^operator_events\.connections\.badip\.(?:total|by_call\.[^.]+)$/;
        return 'counter'
          if $path =~
/^pc92\.(?:physical\.(?:in|out)\.[^.]+|totals\.(?:in|out))\.[ACDK]\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
/^pc92\.logical\.(?:received|generated|forwarded)\.[ACDK]\.(?:packets|bytes)$/;
        return 'counter'
          if $path =~
/^pc_spots\.(?:pc11_received|pc61_received|pc11_promotions|pc11_promoted_by_pc61|pc11_promoted_by_route)$/;
    }
    return undef;
}

sub _flatten_numeric {
    my ( $value, $prefix, $out ) = @_;
    if ( ref($value) eq 'HASH' ) {
        for my $k ( keys %$value ) {
            my $p = length($prefix) ? "$prefix.$k" : $k;
            _flatten_numeric( $value->{$k}, $p, $out );
        }
        return;
    }
    return if ref($value) || !defined($value);

    # Accept JSON numbers and numeric strings (notably local_spots_generated).
    return unless "$value" =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;
    $out->{$prefix} = 0 + $value;
}

sub semantic_window_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'semantic_window_async requires cb' unless ref($cb) eq 'CODE';
    my %windows = (
        '5m'  => 300,
        '15m' => 900,
        '1h'  => 3600,
        '6h'  => 21600,
        '24h' => 86400
    );
    my $window = $opt{window} // '15m';
    return $cb->( 'invalid_window', undef ) unless exists $windows{$window};
    my $seconds = $windows{$window};
    my $path    = $self->{path};
    my $schema = $self->{schema_version};
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my $now  = time;
            my $from = $now - $seconds;
            my $dbh  = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000001,
                }
            );
            # The reader may run while history collection is suspended.
            # Detect the actual on-disk schema inside this subprocess; never
            # trust the writer's cached/default schema for read-only queries.
            $schema = _database_schema_version($dbh);
            die 'history_unknown_or_invalid_schema' unless $schema;
            my $rows = $dbh->selectall_arrayref(
                'SELECT kind,collected_at,' . ($schema == 2 ? 'payload,codec' : 'payload_json,NULL') . q{
                     FROM samples
                    WHERE collected_at >= ?
                      AND kind IN ('status','connections','traffic','rbn','self_health','system')
                    ORDER BY kind,collected_at,id},
                undef, $from
            );
            my ( $oldest, $newest ) = $dbh->selectrow_array(
                'SELECT MIN(collected_at),MAX(collected_at) FROM samples');
            $dbh->disconnect;
            my %series;
            my $unreadable = 0;
            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                my $payload = eval { decode_json(_payload_decode($schema,$json,$codec)) };
                unless ( ref($payload) eq 'HASH' ) { ++$unreadable; next }
                push @{ $series{$kind} },
                  {
                    at      => 0 + $at,
                    payload => $payload,
                    boot_id => $payload->{boot_id}
                  };
            }
            _warn_unreadable( 'window', $unreadable );
            my %result;
            for my $kind ( sort keys %series ) {
                my $all = $series{$kind};
                next unless @$all;
                my $latest_boot = $all->[-1]{boot_id};
                my @cur         = grep {
                         defined( $_->{boot_id} )
                      && defined($latest_boot)
                      && $_->{boot_id} eq $latest_boot
                } @$all;
                @cur = @$all unless defined $latest_boot;
                my %boots;
                $boots{
                    defined( $_->{boot_id} )
                    ? $_->{boot_id}
                    : '<undef>'
                  }++
                  for @$all;
                my ( %values, %classes );
                for my $s (@cur) {
                    my %flat;
                    _flatten_numeric( $s->{payload}, '', \%flat );
                    for my $p ( keys %flat ) {
                        my $class = _semantic_class( $kind, $p );
                        next unless $class;
                        $classes{$p} = $class;
                        push @{ $values{$p} }, [ $s->{at}, $flat{$p} ];
                    }
                }
                my ( %counters, %gauges );
                for my $p ( sort keys %values ) {
                    my $v = $values{$p};
                    next unless @$v;
                    if ( $classes{$p} eq 'counter' ) {
                        my $resets = 0;
                        for ( my $i = 1 ; $i < @$v ; $i++ ) {
                            $resets++ if $v->[$i][1] < $v->[ $i - 1 ][1];
                        }
                        my $span  = @$v > 1 ? $v->[-1][0] - $v->[0][0] : 0;
                        my $delta = @$v > 1 ? $v->[-1][1] - $v->[0][1] : 0;
                        my $valid = ( @$v > 1 && !$resets ) ? 1        : 0;
                        $counters{$p} = {
                            samples         => scalar(@$v),
                            first           => 0 + $v->[0][1],
                            last            => 0 + $v->[-1][1],
                            delta           => $valid ? 0 + $delta : undef,
                            rate_per_second => ( $valid && $span > 0 )
                            ? 0 + ( $delta / $span )
                            : undef,
                            span_seconds => 0 + $span,
                            resets       => $resets,
                            valid        => $valid
                        };
                    }
                    else {
                        my @n = map { $_->[1] } @$v;
                        my ( $min, $max ) = ( $n[0], $n[0] );
                        for (@n) {
                            $min = $_ if $_ < $min;
                            $max = $_ if $_ > $max;
                        }
                        $gauges{$p} = {
                            samples => scalar(@$v),
                            first   => 0 + $n[0],
                            last    => 0 + $n[-1],
                            min     => 0 + $min,
                            max     => 0 + $max
                        };
                    }
                }
                my $boot_coverage = @cur > 1 ? $cur[-1]{at} - $cur[0]{at} : 0;
                $result{$kind} = {
                    samples        => scalar(@cur),
                    window_samples => scalar(@$all),
                    latest_boot_id => $latest_boot,
                    boot_count     => scalar( keys %boots ),
                    boot_changed   => ( keys(%boots) > 1 ? 1 : 0 ),
                    first_at       => 0 + $cur[0]{at},
                    last_at        => 0 + $cur[-1]{at},
                    current_boot_coverage_seconds => 0 + $boot_coverage,
                    current_boot_coverage_ratio   => $seconds > 0
                    ? 0 + ( $boot_coverage / $seconds )
                    : 0,
                    counters => \%counters,
                    gauges   => \%gauges,
                };
            }
            my $coverage_start =
              defined($oldest) && $oldest > $from ? $oldest : $from;
            my $coverage_end =
              defined($newest) && $newest < $now ? $newest : $now;
            my $coverage =
              (      defined($oldest)
                  && defined($newest)
                  && $coverage_end > $coverage_start )
              ? $coverage_end - $coverage_start
              : 0;
            my $ratio = $seconds > 0 ? $coverage / $seconds : 0;
            $ratio = 1 if $ratio > 1;
            return {
                schema_version          => 1,
                window                  => $window,
                window_seconds          => $seconds,
                from_at                 => $from,
                to_at                   => $now,
                window_coverage_seconds => 0 + $coverage,
                window_coverage_ratio   => 0 + $ratio,
                coverage_seconds        => 0 + $coverage,
                coverage_ratio          => 0 + $ratio,
                kinds                   => \%result,
                semantics               => {
                    counter_delta =>
                      'latest boot only; invalid if counter decreases',
                    coverage =>
'window coverage is distinct from current-boot and per-series span',
                    gauge    => 'first/last/min/max',
                    metadata => 'not aggregated'
                }
            };
        }
    );
}

sub metrics_series_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'metrics_series_async requires cb' unless ref($cb) eq 'CODE';
    my %windows = (
        '1h'  => 3600,
        '6h'  => 21600,
        '24h' => 86400,
        '7d'  => 604800,
        '30d' => 2592000,
        '1y'  => 31536000
    );
    my $window = $opt{window} // '24h';
    return $cb->( 'invalid_window', undef ) unless exists $windows{$window};
    my $selected_peer = $opt{peer} // '';
    return $cb->( 'invalid_peer', undef )
      if ref($selected_peer)
      || length($selected_peer) > 128
      || $selected_peer =~ /[\x00-\x1f]/;
    my $compact = $opt{compact} ? 1 : 0;
    my ( $seconds, $path ) = ( $windows{$window}, $self->{path} );
    my $schema = $self->{schema_version};
    my $rank_shadow = $self->{rank_shadow} ? 1 : 0;
    my $rank_fast = $self->{rank_fast} ? 1 : 0;
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my $now    = time;
            my $from   = $now - $seconds;
            my $bucket = $seconds / 120;
            $bucket = 5 if $bucket < 5;
            my $dbh = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000001
                }
            );
            # The reader may run while history collection is suspended.
            # Detect the actual on-disk schema inside this subprocess; never
            # trust the writer's cached/default schema for read-only queries.
            $schema = _database_schema_version($dbh);
            die 'history_unknown_or_invalid_schema' unless $schema;
            my $metrics_sql = q{
            SELECT s.kind,s.collected_at,s.payload_json
              FROM samples s
              JOIN (
                    SELECT kind,CAST((collected_at-?)/? AS INTEGER) AS bucket_no,MAX(collected_at) AS latest_at
                      FROM samples
                     WHERE collected_at>=?
                       AND kind IN ('status','connections','traffic','rbn','self_health','system')
                     GROUP BY kind,bucket_no
                   ) q ON s.id=(
                        SELECT MAX(t.id) FROM samples t
                         WHERE t.kind=q.kind AND t.collected_at=q.latest_at
                    )
            UNION ALL
            SELECT kind,collected_at,payload_json
              FROM samples
             WHERE kind='spot_ranks' AND collected_at>=?
            ORDER BY collected_at
        };
            if ($schema == 2) {
                $metrics_sql =~ s/s\.payload_json/s.payload,s.codec/g;
                $metrics_sql =~ s/SELECT kind,collected_at,payload_json/SELECT kind,collected_at,payload,codec/g;
            } else {
                $metrics_sql =~ s/s\.payload_json/s.payload_json,NULL/g;
                $metrics_sql =~ s/SELECT kind,collected_at,payload_json/SELECT kind,collected_at,payload_json,NULL/g;
            }
            my $fast_sql = $metrics_sql;
            $fast_sql =~ s/\s+UNION ALL\s+SELECT kind,collected_at,(?:payload_json,NULL|payload,codec)\s+FROM samples\s+WHERE kind='spot_ranks' AND collected_at>=\?//s
                or die 'rank fast SQL guard failed';
            my $rows = $dbh->selectall_arrayref(
                $rank_fast ? $fast_sql : $metrics_sql,
                undef, $from, $bucket, $from, ($rank_fast ? () : ($from))
            );
            my $rank_fast_result;
            if ($rank_fast) {
                my $ok = eval {
                    require DXHistoryRankShadow;
                    # This query uses complete-day rollups and original partial/dirty days.
                    my ($sum,$used,$fallback,$empty) = DXHistoryRankShadow::query($dbh,$from,$now);
                    $rank_fast_result = $sum;
                    warn sprintf("rank fast window=%s rollup_days=%d fallback_days=%d empty_days=%d\n",
                        $window,$used,$fallback,$empty);
                    1;
                };
                unless ($ok) {
                    warn "rank fast fallback to original: $@";
                    my $raw = $dbh->selectall_arrayref(
                        'SELECT kind,collected_at,' . ($schema == 2 ? 'payload,codec' : 'payload_json,NULL') . q{ FROM samples WHERE kind='spot_ranks' AND collected_at>=?},
                        undef,$from);
                    push @$rows,@$raw;
                }
            }
            my ( $oldest, $newest ) = $dbh->selectrow_array(
                'SELECT MIN(collected_at),MAX(collected_at) FROM samples');
            if ($rank_shadow && !$rank_fast) {
                eval {
                    require DXHistoryRankShadow;
                    my $comparison = DXHistoryRankShadow::compare($dbh, $from, $now);
                    warn sprintf("rank shadow window=%s equal=%s rollup_days=%d fallback_days=%d\n",
                        $window, $comparison->{equal} ? 'True' : 'False',
                        $comparison->{rollup_days}, $comparison->{fallback_days});
                    1;
                } or warn "rank shadow compare failed: $@";
            }
            $dbh->disconnect;

          # A metrics request walks the same traffic snapshots for fixed series,
          # neighbour rates and logical-origin rates. Decode each selected JSON
          # payload once and reuse it throughout this request.
            my %decoded_row;
            my $unreadable_seen;
            my $decode_row = sub {
                my ($r) = @_;
                my $key = "$r";
                return $decoded_row{$key} if exists $decoded_row{$key};
                my $x = eval { decode_json( _payload_decode($schema,$r->[2],$r->[3]) ) };
                # rows are decoded on demand: report the first one only
                warn "history metrics: unreadable stored sample(s), ignored\n"
                    if ref($x) ne 'HASH' && !$unreadable_seen++;
                return $decoded_row{$key} = ( ref($x) eq 'HASH' ? $x : undef );
            };
            my @fixed = (
                [
                    'traffic', 'transport.bytes_in',
                    'counter', 'transport_rx_bps'
                ],
                [
                    'traffic', 'transport.bytes_out',
                    'counter', 'transport_tx_bps'
                ],
                [ 'traffic', 'spots.total',      'counter', 'spots_per_s' ],
                [ 'status',  'cpu_self_seconds', 'counter', 'cpu_self_ratio' ],
                [ 'status',  'channels',         'gauge',   'channels' ],
                [ 'status',  'nodes',            'gauge',   'nodes' ],
                [ 'status',  'users',            'gauge',   'users' ],
                [ 'status',  'direct_nodes',     'gauge',   'direct_nodes' ],
                [ 'status',  'network_nodes',    'gauge',   'network_nodes' ],
                [ 'status',  'network_users',    'gauge',   'network_users' ],
                [ 'status',  'local_users',      'gauge',   'local_users' ],
                [ 'status',  'rbn',              'gauge',   'rbn' ],
                [ 'status',  'web',              'gauge',   'web' ],
                [ 'status', 'input_queue_total', 'gauge', 'input_queue_total' ],
                [ 'status', 'input_queue_max',   'gauge', 'input_queue_max' ],
                [
                    'status', 'input_queue_nonempty',
                    'gauge',  'input_queue_nonempty'
                ],
                [ 'status', 'pending_connects', 'gauge', 'pending_connects' ],
                [
                    'self_health', 'generation_ms',
                    'gauge',       'health_generation_ms'
                ],
                [ 'system', 'mem_used_bytes',  'gauge', 'host_mem_used' ],
                [ 'system', 'mem_total_bytes', 'gauge', 'host_mem_total' ],
                [ 'system', 'fs_used_percent', 'gauge', 'fs_used_percent' ],
                [
                    'system', 'history_queue_items',
                    'gauge',  'web_history_queue'
                ],
                [ 'system', 'fanout_queue_items', 'gauge', 'web_fanout_queue' ],
                [
                    'system', 'pending_requests',
                    'gauge',  'web_pending_requests'
                ],
                [
                    'system', 'browser_queued_clients',
                    'gauge',  'web_queued_clients'
                ],
                [ 'system', 'browser_queue_bytes', 'gauge', 'web_queue_bytes' ],
                [
                    'system', 'browser_queue_max_bytes',
                    'gauge',  'web_queue_max_bytes'
                ],
                [
                    'system',  'history_dropped_total',
                    'counter', 'web_history_dropped'
                ],
                [ 'system', 'ws_dropped_total', 'counter', 'web_ws_dropped' ],
                [
                    'system',  'ws_slow_disconnects_total',
                    'counter', 'web_slow_disconnects'
                ]
            );
            push @fixed,
              [
                'traffic', 'protocol.input_diagnostics.malformed.packets',
                'counter', 'reject_malformed'
              ],
              [
                'traffic',
                'protocol.input_diagnostics.unknown_protocol.packets',
                'counter', 'reject_unknown'
              ],
              [ 'traffic', 'pc_spots.pc11_received', 'counter', 'spot_pc11' ],
              [ 'traffic', 'pc_spots.pc61_received', 'counter', 'spot_pc61' ];
            push @fixed,
              [
                'connections', 'connection_totals.connects',
                'counter',     'connections_connect'
              ],
              [
                'connections', 'connection_totals.disconnects',
                'counter',     'connections_disconnect'
              ],
              [
                'connections', 'connection_totals.too_many',
                'counter',     'connections_too_many'
              ];
            push @fixed,
              [
                'connections', 'incoming_login.attempts',
                'counter',     'login_attempts'
              ],
              [
                'connections', 'incoming_login.successful',
                'counter',     'login_successful'
              ],
              [
                'connections', 'incoming_login.rapid_throttled',
                'counter',     'login_rapid_throttled'
              ];
            for my $reason (qw(baddx badspotter badnode badword)) {
                push @fixed,
                  [
                    'traffic', "operator_events.badlist.$reason.total",
                    'counter', "badlist_$reason"
                  ];
            }
            for my $reason (qw(badip non_public_ip)) {
                push @fixed,
                  [
                    'traffic', "operator_events.pc61_drop.$reason.total",
                    'counter', "pc61_drop_$reason"
                  ];
            }
            push @fixed,
              [
                'traffic', 'operator_events.spots.duplicate_local_user.total',
                'counter', 'spot_local_duplicate'
              ],
              [
                'traffic', 'operator_events.connections.badip.total',
                'counter', 'connection_badip'
              ];
            push @fixed,
              [ 'rbn', 'totals.minute.raw', 'gauge', 'rbn_raw_minute' ],
              [
                'rbn',   'totals.minute.retrieved',
                'gauge', 'rbn_retrieved_minute'
              ],
              [
                'rbn',   'totals.minute.delivered',
                'gauge', 'rbn_delivered_minute'
              ],
              [ 'rbn', 'totals.minute.users', 'gauge', 'rbn_users_minute' ],
              [ 'rbn', 'totals.queue_depth',  'gauge', 'rbn_queue_depth' ];
            for my $sub (qw(A C D K)) {
                push @fixed,
                  [
                    'traffic', "pc92.logical.received.$sub.packets",
                    'counter', "pc92_received_$sub"
                  ],
                  [
                    'traffic', "pc92.logical.generated.$sub.packets",
                    'counter', "pc92_generated_$sub"
                  ],
                  [
                    'traffic', "pc92.logical.forwarded.$sub.packets",
                    'counter', "pc92_forwarded_$sub"
                  ];
            }
            my %want = map { ( "$_->[0]\0$_->[1]" => $_ ) } @fixed;
            my ( %raw, %peer, %peers, %boots, %kind_span );
            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                $kind_span{$kind}{first} = $at
                  if !defined( $kind_span{$kind}{first} )
                  || $at < $kind_span{$kind}{first};
                $kind_span{$kind}{last} = $at
                  if !defined( $kind_span{$kind}{last} )
                  || $at > $kind_span{$kind}{last};
                my $x = $decode_row->($r);
                next unless ref $x eq 'HASH';
                my $boot = defined $x->{boot_id} ? "$x->{boot_id}" : '';
                $boots{$boot} = 1 if length $boot;
                my %flat;
                _flatten_numeric( $x, '', \%flat );

                for my $k ( keys %flat ) {
                    if ( my $w = $want{"$kind\0$k"} ) {
                        push @{ $raw{ $w->[3] } },
                          [ 0 + $at, 0 + $flat{$k}, $boot, $w->[2] ];
                    }
                    if (   $kind eq 'traffic'
                        && $k =~
                        /^protocol\.protocols\.(PC\d+)\.(in|out)\.packets$/ )
                    {
                        my ( $pc, $d ) = ( $1, $2 );
                        my $n = 'protocol_' . $pc . '_' . $d;
                        push @{ $raw{$n} },
                          [ 0 + $at, 0 + $flat{$k}, $boot, 'counter' ];
                    }
                    if (   $kind eq 'traffic'
                        && $k =~
                        /^protocol\.logical\.(PC\d+)\.forwarded\.packets$/ )
                    {
                        my $pc = $1;
                        push @{ $raw{ 'forwarded_' . $pc } },
                          [ 0 + $at, 0 + $flat{$k}, $boot, 'counter' ];
                    }
                    if (   $kind eq 'traffic'
                        && $k =~
                        /^protocol\.peers\.([^.]+)\.(PC\d+)\.(in|out)\.packets$/
                      )
                    {
                        my ( $pn, $pc, $d ) = ( $1, $2, $3 );
                        $peers{$pn} = 1;
                        next if length($selected_peer) && $pn ne $selected_peer;
                        my $key =
                          length($selected_peer) ? $selected_peer : '__all__';
                        $peer{$key}{$d}{$at}{v} += 0 + $flat{$k};
                        $peer{$key}{$d}{$at}{boot} = $boot;
                        if ( length($selected_peer) ) {
                            push @{ $raw{ 'peer_' . $pc . '_' . $d } },
                              [ 0 + $at, 0 + $flat{$k}, $boot, 'counter' ];
                        }
                    }
                }
            }
            if ( length($selected_peer) && !$peers{$selected_peer} ) {
                die "unknown_peer\n";
            }
            my $key = length($selected_peer) ? $selected_peer : '__all__';
            for my $d (qw(in out)) {
                my @a = map {
                    [
                        0 + $_,                    0 + $peer{$key}{$d}{$_}{v},
                        $peer{$key}{$d}{$_}{boot}, 'counter'
                    ]
                } sort { $a <=> $b } keys %{ $peer{$key}{$d} || {} };
                $raw{ $d eq 'in' ? 'peer_in_bps' : 'peer_out_bps' } = \@a if @a;
            }

   # Physical-neighbour rates are derived here from stored cumulative snapshots.
   # No burst counter is added to DXSpider and logical origin is never inferred.
            my ( %neighbour_samples, %neighbour_rates, @neighbour_summary );
            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                next unless $kind eq 'traffic';
                my $x = $decode_row->($r);
                next unless ref($x) eq 'HASH';
                my $boot = defined( $x->{boot_id} ) ? "$x->{boot_id}" : '';
                my $pp =
                     ref( $x->{protocol} ) eq 'HASH'
                  && ref( $x->{protocol}{peers} ) eq 'HASH'
                  ? $x->{protocol}{peers}
                  : {};
                for my $pn ( keys %$pp ) {
                    my ( $total, %pcs ) = (0);
                    next unless ref( $pp->{$pn} ) eq 'HASH';
                    for my $pc ( keys %{ $pp->{$pn} } ) {
                        next unless ref( $pp->{$pn}{$pc} ) eq 'HASH';
                        my $in = $pp->{$pn}{$pc}{in};
                        next unless ref($in) eq 'HASH';
                        my $n = 0 + ( $in->{packets} || 0 );
                        $total += $n;
                        $pcs{$pc} = $n;
                    }
                    push @{ $neighbour_samples{$pn} },
                      {
                        t     => 0 + $at,
                        total => 0 + $total,
                        pcs   => \%pcs,
                        boot  => $boot
                      };
                }
            }
            for my $pn ( sort keys %neighbour_samples ) {
                my $samples = $neighbour_samples{$pn};
                my @points;
                my ( $peak, $peak_at, $peak_pc ) = ( 0, undef, undef );
                for ( my $i = 1 ; $i < @$samples ; $i++ ) {
                    my ( $p, $q ) = ( $samples->[ $i - 1 ], $samples->[$i] );
                    next
                      if length( $p->{boot} )
                      && length( $q->{boot} )
                      && $p->{boot} ne $q->{boot};
                    my $dt = $q->{t} - $p->{t};
                    next if $dt <= 0;
                    my $dv = $q->{total} - $p->{total};
                    next if $dv < 0;
                    my ( $dom, $domdv ) = ( undef, -1 );
                    my %allpc = map { $_ => 1 }
                      ( keys %{ $p->{pcs} }, keys %{ $q->{pcs} } );

                    for my $pc ( keys %allpc ) {
                        my $d = ( 0 + ( $q->{pcs}{$pc} || 0 ) ) -
                          ( 0 + ( $p->{pcs}{$pc} || 0 ) );
                        next if $d < 0;
                        if ( $d > $domdv ) { ( $dom, $domdv ) = ( $pc, $d ) }
                    }
                    my $rate = $dv / $dt;
                    push @points,
                      {
                        t            => 0 + $q->{t},
                        rate_pps     => 0 + $rate,
                        packets      => 0 + $dv,
                        span_seconds => 0 + $dt,
                        dominant_pc  => $dom
                      };
                    if ( !defined($peak_at) || $rate > $peak ) {
                        ( $peak, $peak_at, $peak_pc ) =
                          ( $rate, 0 + $q->{t}, $dom );
                    }
                }
                next unless @points;
                $neighbour_rates{$pn} = \@points;

# Baseline is the median of prior valid intervals from the current boot.
# The latest interval is deliberately excluded so a burst cannot raise its own baseline.
                my @prior =
                  @points > 1
                  ? map { 0 + $_->{rate_pps} } @points[ 0 .. $#points - 1 ]
                  : ();
                @prior = sort { $a <=> $b } @prior;
                my ( $baseline, $deviation_ratio );
                if (@prior) {
                    my $m = int( @prior / 2 );
                    $baseline =
                        @prior % 2
                      ? $prior[$m]
                      : ( $prior[ $m - 1 ] + $prior[$m] ) / 2;
                    $deviation_ratio =
                      $baseline > 0
                      ? ( 0 + $points[-1]{rate_pps} ) / $baseline
                      : undef;
                }

# Burst classification is deliberately derived in dxweb-admin, never in DXSpider.
# A high ratio alone is insufficient: require a stable baseline and a meaningful absolute rate.
                my $burst_min_baseline_samples = 5;
                my $burst_min_pps              = 5;
                my $burst_min_ratio            = 3;
                my $latest_pps                 = 0 + $points[-1]{rate_pps};
                my $burst =
                  (      @prior >= $burst_min_baseline_samples
                      && defined($baseline)
                      && $baseline > 0
                      && $latest_pps >= $burst_min_pps
                      && defined($deviation_ratio)
                      && $deviation_ratio >= $burst_min_ratio ) ? 1 : 0;
                push @neighbour_summary,
                  {
                    neighbour        => $pn,
                    latest_pps       => $latest_pps,
                    peak_pps         => 0 + $peak,
                    peak_at          => $peak_at,
                    dominant_pc      => $points[-1]{dominant_pc},
                    peak_dominant_pc => $peak_pc,
                    samples          => scalar(@points),
                    baseline_pps => defined($baseline) ? 0 + $baseline : undef,
                    baseline_samples => scalar(@prior),
                    deviation_ratio  => defined($deviation_ratio)
                    ? 0 + $deviation_ratio
                    : undef,
                    burst => $burst
                  };
            }
            @neighbour_summary = sort {
                     $b->{peak_pps} <=> $a->{peak_pps}
                  || $a->{neighbour} cmp $b->{neighbour}
            } @neighbour_summary;

      # Logical-origin rates use only explicitly instrumented accepted counters.
      # They are independent of physical neighbour rates: no origin<->neighbour
      # association is invented here.
            my ( %origin_samples, %origin_rates, @origin_summary );
            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                next unless $kind eq 'traffic';
                my $x = $decode_row->($r);
                next unless ref($x) eq 'HASH';
                my $boot = defined( $x->{boot_id} ) ? "$x->{boot_id}" : '';
                my $oo =
                     ref( $x->{protocol} ) eq 'HASH'
                  && ref( $x->{protocol}{origins} ) eq 'HASH'
                  ? $x->{protocol}{origins}
                  : {};
                for my $origin ( keys %$oo ) {
                    next unless ref( $oo->{$origin} ) eq 'HASH';
                    my ( $total, %pcs ) = (0);
                    for my $pc ( keys %{ $oo->{$origin} } ) {
                        next unless ref( $oo->{$origin}{$pc} ) eq 'HASH';
                        my $a = $oo->{$origin}{$pc}{accepted};
                        next unless ref($a) eq 'HASH';
                        my $n = 0 + ( $a->{packets} || 0 );
                        $total += $n;
                        $pcs{$pc} = $n;
                    }
                    push @{ $origin_samples{$origin} },
                      {
                        t     => 0 + $at,
                        total => 0 + $total,
                        pcs   => \%pcs,
                        boot  => $boot
                      };
                }
            }
            for my $origin ( sort keys %origin_samples ) {
                my $samples = $origin_samples{$origin};
                my @points;
                my ( $peak, $peak_at, $peak_pc ) = ( 0, undef, undef );
                for ( my $i = 1 ; $i < @$samples ; $i++ ) {
                    my ( $p, $q ) = ( $samples->[ $i - 1 ], $samples->[$i] );
                    next
                      if length( $p->{boot} )
                      && length( $q->{boot} )
                      && $p->{boot} ne $q->{boot};
                    my $dt = $q->{t} - $p->{t};
                    next if $dt <= 0;
                    my $dv = $q->{total} - $p->{total};
                    next if $dv < 0;
                    my ( $dom, $domdv ) = ( undef, -1 );
                    my %allpc = map { $_ => 1 }
                      ( keys %{ $p->{pcs} }, keys %{ $q->{pcs} } );

                    for my $pc ( keys %allpc ) {
                        my $d = ( 0 + ( $q->{pcs}{$pc} || 0 ) ) -
                          ( 0 + ( $p->{pcs}{$pc} || 0 ) );
                        next if $d < 0;
                        if ( $d > $domdv ) { ( $dom, $domdv ) = ( $pc, $d ) }
                    }
                    my $rate = $dv / $dt;
                    push @points,
                      {
                        t            => 0 + $q->{t},
                        rate_pps     => 0 + $rate,
                        packets      => 0 + $dv,
                        span_seconds => 0 + $dt,
                        dominant_pc  => $dom
                      };
                    if ( !defined($peak_at) || $rate > $peak ) {
                        ( $peak, $peak_at, $peak_pc ) =
                          ( $rate, 0 + $q->{t}, $dom );
                    }
                }
                next unless @points;
                $origin_rates{$origin} = \@points;
                my @prior =
                  @points > 1
                  ? map { 0 + $_->{rate_pps} } @points[ 0 .. $#points - 1 ]
                  : ();
                @prior = sort { $a <=> $b } @prior;
                my ( $baseline, $ratio );
                if (@prior) {
                    my $m = int( @prior / 2 );
                    $baseline =
                        @prior % 2
                      ? $prior[$m]
                      : ( $prior[ $m - 1 ] + $prior[$m] ) / 2;
                    $ratio =
                      $baseline > 0
                      ? ( 0 + $points[-1]{rate_pps} ) / $baseline
                      : undef;
                }
                my $latest = 0 + $points[-1]{rate_pps};
                my $burst =
                  (      @prior >= 5
                      && defined($baseline)
                      && $baseline > 0
                      && $latest >= 5
                      && defined($ratio)
                      && $ratio >= 3 ) ? 1 : 0;
                push @origin_summary,
                  {
                    origin           => $origin,
                    latest_pps       => $latest,
                    peak_pps         => 0 + $peak,
                    peak_at          => $peak_at,
                    dominant_pc      => $points[-1]{dominant_pc},
                    peak_dominant_pc => $peak_pc,
                    samples          => scalar(@points),
                    baseline_pps => defined($baseline) ? 0 + $baseline : undef,
                    baseline_samples => scalar(@prior),
                    deviation_ratio  => defined($ratio) ? 0 + $ratio : undef,
                    burst            => $burst
                  };
            }
            @origin_summary = sort {
                     $b->{peak_pps} <=> $a->{peak_pps}
                  || $a->{origin} cmp $b->{origin}
            } @origin_summary;

       # Accepted-spot rankings are interval samples drained by the dedicated
       # dxweb-admin sampler.  Aggregate them here, outside DXSpider, and return
       # only Top-30 so browser payload size is bounded.
            my ( %rank_dx, %rank_spotter, %rank_origin );
            my ( $rank_total, $rank_overflow ) = ( 0, 0 );
            if ($rank_fast_result) {
                $rank_total = 0 + ($rank_fast_result->{total} || 0);
                $rank_overflow = 0 + ($rank_fast_result->{overflow} || 0);
                %rank_dx = %{ $rank_fast_result->{by_dx} || {} };
                %rank_spotter = %{ $rank_fast_result->{by_spotter} || {} };
                %rank_origin = %{ $rank_fast_result->{by_origin_node} || {} };
            }
            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                next unless $kind eq 'spot_ranks';
                my $x = $decode_row->($r);
                next unless ref($x) eq 'HASH';
                my $sr =
                  ref( $x->{spot_ranks} ) eq 'HASH' ? $x->{spot_ranks} : $x;
                $rank_total    += 0 + ( $sr->{total}    || 0 );
                $rank_overflow += 0 + ( $sr->{overflow} || 0 );
                for my $spec (
                    [ by_dx          => \%rank_dx ],
                    [ by_spotter     => \%rank_spotter ],
                    [ by_origin_node => \%rank_origin ]
                  )
                {
                    my ( $key, $dst ) = @$spec;
                    my $src = $sr->{$key};
                    next unless ref($src) eq 'HASH';
                    for my $name ( keys %$src ) {
                        $dst->{$name} += 0 + ( $src->{$name} || 0 );
                    }
                }
            }
            my $topn = sub {
                my ($h) = @_;
                my @k =
                  sort { ( $h->{$b} || 0 ) <=> ( $h->{$a} || 0 ) || $a cmp $b }
                  keys %$h;
                $#k = 29 if @k > 30;
                return [ map { { name => $_, count => 0 + ( $h->{$_} || 0 ) } }
                      @k ];
            };
            my $spot_rankings = {
                total            => 0 + $rank_total,
                overflow         => 0 + $rank_overflow,
                top_dx           => $topn->( \%rank_dx ),
                top_spotters     => $topn->( \%rank_spotter ),
                top_origin_nodes => $topn->( \%rank_origin )
            };

            my %series;
            for my $name ( keys %raw ) {
                my $samples = $raw{$name};
                next unless @$samples;
                my %b;
                if ( $samples->[0][3] eq 'counter' ) {
                    for ( my $i = 1 ; $i < @$samples ; $i++ ) {
                        my ( $t0, $v0, $b0 ) = @{ $samples->[ $i - 1 ] };
                        my ( $t1, $v1, $b1 ) = @{ $samples->[$i] };
                        next if length $b0 && length $b1 && $b0 ne $b1;
                        my $dt = $t1 - $t0;
                        my $dv = $v1 - $v0;
                        next if $dt <= 0 || $dv < 0;
                        my $n = int( ( $t1 - $from ) / $bucket );
                        next if $n < 0;
                        $b{$n}{dv} += $dv;
                        $b{$n}{dt} += $dt;
                        $b{$n}{t} = $from + ( $n + .5 ) * $bucket;
                    }
                    $series{$name} = [
                        map {
                            my $x = $b{$_};
                            {
                                t => 0 + $x->{t},
                                v => $name eq 'cpu_self_ratio'
                                ? (
                                    $x->{dt} > 0
                                    ? 0 + $x->{dv} / $x->{dt}
                                    : undef
                                  )
                                : 0 + $x->{dv}
                            }
                        } sort { $a <=> $b } keys %b
                    ];
                }
                else {
                    for my $x (@$samples) {
                        my ( $t, $v ) = @$x;
                        my $n = int( ( $t - $from ) / $bucket );
                        next if $n < 0;
                        $b{$n} =
                          { t => $from + ( $n + .5 ) * $bucket, v => 0 + $v };
                    }
                    $series{$name} = [
                        map  { { t => 0 + $b{$_}{t}, v => 0 + $b{$_}{v} } }
                        sort { $a <=> $b } keys %b
                    ];
                }
            }
            my $cs = defined $oldest && $oldest > $from ? $oldest : $from;
            my $ce = defined $newest && $newest < $now  ? $newest : $now;
            my $cov =
              ( defined $oldest && defined $newest && $ce > $cs )
              ? $ce - $cs
              : 0;
            my $ratio = $seconds ? $cov / $seconds : 0;
            $ratio = 1 if $ratio > 1;
            my %kind_coverage = map {
                my $k = $_;
                my $f = $kind_span{$k}{first};
                my $l = $kind_span{$k}{last};
                $k => {
                    samples => scalar( grep { $_->[0] eq $k } @$rows ),
                    seconds => (
                             defined $f
                          && defined $l
                          && $l > $f ? 0 + ( $l - $f ) : 0
                    )
                }
            } keys %kind_span;
            return {
                schema_version   => 2,
                window           => $window,
                window_seconds   => $seconds,
                from_at          => 0 + $from,
                to_at            => 0 + $now,
                bucket_seconds   => 0 + $bucket,
                coverage_seconds => 0 + $cov,
                coverage_ratio   => 0 + $ratio,
                boot_count       => scalar( keys %boots ),
                kind_coverage    => \%kind_coverage,
                selected_peer    => $selected_peer,
                peers            => [ sort keys %peers ],
                series           => \%series,
                traffic_rates    => {
                    neighbours        => $compact ? {} : \%neighbour_rates,
                    neighbour_summary => \@neighbour_summary,
                    origins           => $compact ? {} : \%origin_rates,
                    origin_summary    => \@origin_summary,
                    origin_available  => scalar(@origin_summary) ? 1 : 0
                },
                spot_rankings => $spot_rankings,
                semantics     => {
                    traffic_rates =>
'derived asynchronously from successive cumulative traffic snapshots; logical-origin accepted rates are primary for burst detection; physical-neighbour rates remain independent context and are never substituted or joined by inference; baseline is median of prior valid same-boot rates and excludes latest interval; burst requires at least 5 baseline intervals, latest rate >= 5 pkt/s and deviation ratio >= 3.0',
                    counters =>
'non-decreasing delta total per displayed bucket within one boot; cpu_self_ratio remains a per-second ratio for percent display',
                    gauges  => 'last observed value in each bucket',
                    missing => 'missing buckets are not zero'
                }
            };
        }
    );
}

sub timeline_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'timeline_async requires cb' unless ref($cb) eq 'CODE';
    my %windows = (
        '5m'  => 300,
        '15m' => 900,
        '1h'  => 3600,
        '6h'  => 21600,
        '24h' => 86400
    );
    my $window = $opt{window} // '15m';
    return $cb->( 'invalid_window', undef ) unless exists $windows{$window};
    my $limit = 0 + ( $opt{limit} // 300 );
    $limit = 1    if $limit < 1;
    $limit = 1000 if $limit > 1000;
    my ( $seconds, $path ) = ( $windows{$window}, $self->{path} );
    my $schema = $self->{schema_version};
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my $now  = time;
            my $from = $now - $seconds;
            my $dbh  = DBI->connect(
                "dbi:SQLite:dbname=$path",
                '', '',
                {
                    RaiseError          => 1,
                    PrintError          => 0,
                    AutoCommit          => 1,
                    sqlite_busy_timeout => 1000,
                    sqlite_open_flags   => 0x00000001
                }
            );
            # The reader may run while history collection is suspended.
            # Detect the actual on-disk schema inside this subprocess; never
            # trust the writer's cached/default schema for read-only queries.
            $schema = _database_schema_version($dbh);
            die 'history_unknown_or_invalid_schema' unless $schema;
            my $rows = $dbh->selectall_arrayref(
'SELECT kind,collected_at,' . ($schema == 2 ? 'payload,codec' : 'payload_json,NULL') . q{ FROM samples WHERE collected_at>=? AND kind IN ('status','self_health') ORDER BY collected_at,id},
                undef, $from
            );
            my ( $oldest, $newest ) = $dbh->selectrow_array(
                'SELECT MIN(collected_at),MAX(collected_at) FROM samples');
            $dbh->disconnect;
            my ( %prev, @events );
            my @state = qw(channels users nodes rbn web pending_connects);
            my $unreadable = 0;

            for my $r (@$rows) {
                my ( $kind, $at, $json, $codec ) = @$r;
                my $x = eval { decode_json(_payload_decode($schema,$json,$codec)) };
                unless ( ref $x eq 'HASH' ) { ++$unreadable; next }
                my $p = $prev{$kind};
                if ($p) {
                    my $pb = defined $p->{boot_id} ? "$p->{boot_id}" : '';
                    my $cb = defined $x->{boot_id} ? "$x->{boot_id}" : '';
                    my $boot_change = length($pb) && length($cb) && $pb ne $cb;
                    if ( $boot_change && $kind eq 'status' ) {
                        push @events,
                          {
                            at     => 0 + $at,
                            kind   => 'boot',
                            field  => 'boot_id',
                            label  => 'DXSpider restarted',
                            before => 'previous boot',
                            after  => 'new boot'
                          };
                    }
                    if ( $kind eq 'status' ) {
                        if ( !$boot_change ) {
                            for my $f (@state) {
                                next
                                  unless defined $p->{$f} && defined $x->{$f};
                                next if "$p->{$f}" eq "$x->{$f}";
                                push @events,
                                  {
                                    at     => 0 + $at,
                                    kind   => 'state',
                                    field  => $f,
                                    label  => ucfirst($f) . ' changed',
                                    before => $p->{$f},
                                    after  => $x->{$f}
                                  };
                            }
                        }
                        for my $f (qw(version build git_branch git_version)) {
                            next unless defined $p->{$f} && defined $x->{$f};
                            next if "$p->{$f}" eq "$x->{$f}";
                            push @events,
                              {
                                at     => 0 + $at,
                                kind   => 'software',
                                field  => $f,
                                label  => ucfirst($f) . ' changed',
                                before => $p->{$f},
                                after  => $x->{$f}
                              };
                        }
                    }
                    elsif ( $kind eq 'self_health' && !$boot_change ) {
                        my $a =
                          ref( $p->{health} ) eq 'HASH'
                          ? $p->{health}{errors}
                          : undef;
                        my $b =
                          ref( $x->{health} ) eq 'HASH'
                          ? $x->{health}{errors}
                          : undef;
                        if ( defined $a && defined $b && "$a" ne "$b" ) {
                            push @events,
                              {
                                at     => 0 + $at,
                                kind   => 'health',
                                field  => 'errors',
                                label  => 'Supervisor errors changed',
                                before => $a,
                                after  => $b
                              };
                        }
                    }
                }
                $prev{$kind} = $x;
            }
            _warn_unreadable( 'events', $unreadable );
            @events = sort { $b->{at} <=> $a->{at} } @events;
            splice( @events, $limit ) if @events > $limit;
            my $cs = defined $oldest && $oldest > $from ? $oldest : $from;
            my $ce = defined $newest && $newest < $now  ? $newest : $now;
            my $cov =
              ( defined $oldest && defined $newest && $ce > $cs )
              ? $ce - $cs
              : 0;
            my $ratio = $seconds ? $cov / $seconds : 0;
            $ratio = 1 if $ratio > 1;
            return {
                schema_version   => 1,
                window           => $window,
                window_seconds   => $seconds,
                from_at          => 0 + $from,
                to_at            => 0 + $now,
                coverage_seconds => 0 + $cov,
                coverage_ratio   => 0 + $ratio,
                event_count      => scalar(@events),
                events           => \@events,
                semantics        => {
                    source =>
'derived from consecutive dxhistory.db status/self_health samples',
                    traffic => 'traffic counters are intentionally excluded',
                    boot    =>
                      'state deltas are not inferred across boot boundaries'
                }
            };
        }
    );
}

sub _history_active_basename {
    my ( $family, $year, $name ) = @_;
    return 0 unless defined $year && defined $name;
    my @g  = gmtime(time);
    my $cy = $g[5] + 1900;
    return 0 unless 0 + $year == $cy;
    my $doy =
      sprintf( '%03d', $g[7] + 1 );    # DXSpider daily files: nnn (day of year)
    my $mon = sprintf( '%02d', $g[4] + 1 );    # DXSpider monthly files: nn
        # Daily families use Julian day nnn; monthly families use month nn.
    return 1
      if ( $family eq 'debug' || $family eq 'spots' )
      && $name =~ /^\Q$doy\E(?:\.|$)/;
    return 1
      if ( $family eq 'log' || $family eq 'wcy' || $family eq 'wwv' )
      && $name =~ /^\Q$mon\E(?:\.|$)/;
    return 0;
}

sub _history_scan_item {
    my ( $path, $family, $year ) = @_;
    my ( $bytes, $files, $dirs, $active ) = ( 0, 0, 0, 0 );
    my @z = lstat($path);
    return ( 0, 0, 0, 0 ) unless @z;
    return ( 0, 0, 0, 1 ) if -l _;
    if ( -f _ ) {
        my ($name) = $path =~ m{/([^/]+)$};
        return ( 0 + $z[7],
            1, 0, _history_active_basename( $family, $year, $name ) ? 1 : 0 );
    }
    if ( -d _ ) {
        find(
            {
                wanted => sub {
                    my @a = lstat($_);
                    return unless @a;
                    if ( -l _ ) { return }
                    if ( -f _ ) {
                        $bytes += $a[7];
                        $files++;
                        my ($name) = $_ =~ m{/([^/]+)$};
                        $active = 1
                          if _history_active_basename( $family, $year, $name );
                    }
                    elsif ( -d _ ) { $dirs++ }
                },
                no_chdir => 1
            },
            $path
        );
    }
    return ( $bytes, $files, $dirs, $active );
}

sub _history_tree_snapshot {
    my ( $root, $parts ) = @_;
    $parts = [] unless ref($parts) eq 'ARRAY';
    my @families = qw(debug log spots wcy wwv);
    my %family   = map { $_ => 1 } @families;
    my $active   = ( gmtime(time) )[5] + 1900;
    die 'invalid_history_path' if @$parts > 64;
    my ( $year, $fam, @rest ) = @$parts;
    die 'invalid_history_year'   if defined($year) && "$year" !~ /^\d{4}$/;
    die 'invalid_history_family' if defined($fam)  && !$family{$fam};

    for my $n (@rest) {
        die 'invalid_history_component'
          if !defined($n)
          || $n eq ''
          || $n eq '.'
          || $n eq '..'
          || $n =~ /[\x00\/]/;
    }
    my @items;
    if ( !defined $year ) {
        my %years;
        for my $f (@families) {
            my $b = "$root/$f";
            next unless -d $b;
            opendir( my $dh, $b ) or next;
            while ( my $y = readdir $dh ) {
                next unless $y =~ /^\d{4}$/ && -d "$b/$y" && !-l "$b/$y";
                $years{$y} = 1;
            }
            closedir $dh;
        }
        for my $y ( sort { $b <=> $a } keys %years ) {
            my ( $bytes, $files, $dirs, $hasactive ) = ( 0, 0, 0, 0 );
            for my $f (@families) {
                my $q = "$root/$f/$y";
                next unless -d $q && !-l $q;
                my ( $b, $fi, $di, $ac ) = _history_scan_item( $q, $f, $y );
                $bytes += $b;
                $files += $fi;
                $dirs  += $di;
                $hasactive ||= $ac;
            }
            push @items,
              {
                id              => "year:$y",
                name            => "$y",
                kind            => 'year',
                year            => 0 + $y,
                bytes           => $bytes,
                files           => $files,
                dirs            => $dirs,
                protected       => 0,
                contains_active => $hasactive ? 1 : 0,
                navigable       => 1
              };
        }
    }
    elsif ( !defined $fam ) {
        for my $f (@families) {
            my $q = "$root/$f/$year";
            next unless -d $q && !-l $q;
            my ( $bytes, $files, $dirs, $hasactive ) =
              _history_scan_item( $q, $f, $year );
            push @items,
              {
                id              => "family:$year:$f",
                name            => $f,
                kind            => 'directory',
                year            => 0 + $year,
                family          => $f,
                bytes           => $bytes,
                files           => $files,
                dirs            => $dirs,
                protected       => 0,
                contains_active => $hasactive ? 1 : 0,
                navigable       => 1
              };
        }
    }
    else {
        my $base = join( '/', "$root/$fam/$year", @rest );
        die 'history_path_not_found' unless -d $base && !-l $base;
        opendir( my $dh, $base ) or die "history_open_failed:$!";
        my @names = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $n ( sort @names ) {
            next if $n =~ /[\x00\/]/;
            my $q = "$base/$n";
            my @z = lstat($q);
            next unless @z;
            next if -l _;
            my $isdir = -d _;
            next unless $isdir || -f _;
            my ( $bytes, $files, $dirs, $hasactive ) =
              _history_scan_item( $q, $fam, $year );
            my @rel = ( @rest, $n );
            my $id  = 'entry:' . $year . ':' . $fam . ':' . join( '/', @rel );
            my $prot =
              ( !$isdir && _history_active_basename( $fam, $year, $n ) )
              ? 1
              : 0;
            push @items,
              {
                id              => $id,
                name            => $n,
                kind            => ( $isdir ? 'directory' : 'file' ),
                year            => 0 + $year,
                family          => $fam,
                relative        => join( '/', @rel ),
                bytes           => $bytes,
                files           => $files,
                dirs            => $dirs,
                protected       => $prot,
                contains_active => $hasactive ? 1 : 0,
                navigable       => ( $isdir ? 1 : 0 )
              };
        }
    }
    return {
        active_year => 0 + $active,
        path        => $parts,
        items       => \@items,
        families    => \@families,
        protection  =>
'active files are identified by DXSpider filename semantics: nnn = current UTC day-of-year, nn = current UTC month. Parents remain selectable and actions exclude active files'
    };
}

sub _history_assert_no_symlink_path {
    my ( $root, $rel ) = @_;
    die 'invalid_history_relative_path'
      unless defined $rel && !ref($rel) && length($rel);
    my @c = split m{/}, $rel, -1;
    die 'invalid_history_relative_path'
      if !@c
      || grep { !defined($_) || $_ eq '' || $_ eq '.' || $_ eq '..' || /\x00/ }
      @c;
    my $p = $root;
    for my $c (@c) {
        $p .= "/$c";
        my @st = lstat($p);
        die "history_path_not_found:$rel" unless @st;
        die "symlink_rejected:$rel" if -l _;
    }
    return $p;
}

# Remove temporaries left by an interrupted compression. Only regular files of
# ours with the exact generated name, unchanged for a day and not locked by a
# running compression are removed.
sub _history_remove_stale_temps {
    my ( $dir, $age ) = @_;
    require Fcntl;
    $age //= 86400;
    opendir( my $dh, $dir ) or return 0;
    my @names = grep { /\A\.dxweb-gzip-[A-Za-z0-9_]{6}\z/ } readdir $dh;
    closedir $dh;
    my $removed = 0;
    for my $name (@names) {
        my $path = "$dir/$name";
        my @named = lstat($path);
        next unless @named && -f _ && $named[4] == $> && time - $named[9] >= $age;
        sysopen( my $fh, $path, Fcntl::O_RDONLY() | Fcntl::O_NONBLOCK() | Fcntl::O_NOFOLLOW() )
          or next;
        my @held = stat($fh);
        if (   flock( $fh, Fcntl::LOCK_EX() | Fcntl::LOCK_NB() )
            && @held
            && $held[0] == $named[0]
            && $held[1] == $named[1] )
        {
            ++$removed if unlink $path;
        }
        close $fh;
    }
    return $removed;
}

sub _history_collect_safe_files {
    my ( $root, $family, $year, $rel ) = @_;
    my $path = _history_assert_no_symlink_path( $root, $rel );
    my @out;
    if ( -f $path ) {
        my ($name) = $path =~ m{/([^/]+)$};
        return () if $name =~ /\A\.dxweb-gzip-/ || _history_active_basename( $family, $year, $name );
        return ($rel);
    }
    return () unless -d $path;
    find(
        {
            wanted => sub {
                my @a = lstat($_);
                return unless @a;
                die "symlink_rejected:$_" if -l _;
                return unless -f _;
                my ($name) = $_ =~ m{/([^/]+)$};
                return if $name =~ /\A\.dxweb-gzip-/ || _history_active_basename( $family, $year, $name );
                my $r = $_;
                $r =~ s/^\Q$root\E\///;
                push @out, $r;
            },
            no_chdir => 1
        },
        $path
    );
    return @out;
}

# Snapshot identity and metadata from lstat/fstat. nlink==1 prevents
# compress/delete of hard-linked files (and copying unrelated content).
sub _history_file_identity {
    my (@st)=@_;
    return unless @st && ($st[2] & 0170000)==0100000 && $st[3]==1;
    return join(':',@st[0,1,2,3,4,5,7,9,10]);
}
# The original is removed only after the compressed copy is on disk and its
# contents have been read back and compared with the original.
sub _gzip_verify {
    my ($src,$gz,$label)=@_;
    require IO::Handle;
    require IO::Uncompress::Gunzip;
    open(my $out,'+<:raw',$gz) or die "compress_verify_failed:$label:$!";
    $out->sync or die "compress_sync_failed:$label:$!";
    close($out) or die "compress_sync_failed:$label:$!";
    open(my $in,'<:raw',$src) or die "compress_verify_failed:$label:$!";
    my $z=IO::Uncompress::Gunzip->new($gz,Transparent=>0,MultiStream=>1)
        or die "compress_verify_failed:$label";
    while (1) {
        my ($a,$b)=('','');
        my $n=$z->read($a,65536);
        die "compress_verify_failed:$label" unless defined($n) && $n>=0;
        my $want=$n||1;
        my $got=0;
        while ($got<$want) {
            my $r=read($in,$b,$want-$got,$got);
            die "compress_verify_failed:$label:$!" unless defined $r;
            last unless $r;
            $got+=$r;
        }
        die "compress_verify_mismatch:$label" unless $got==$n && substr($a,0,$n) eq $b;
        last unless $n;
    }
    $z->close or die "compress_verify_failed:$label";
    close($in) or die "compress_verify_failed:$label:$!";
    return 1;
}

# Best effort: not every file system allows a directory to be synchronised.
sub _gzip_sync_dir {
    my ($path)=@_;
    require IO::Handle;
    require File::Basename;
    if (open(my $dh,'<',File::Basename::dirname($path))) {
        eval { $dh->sync };
        close($dh);
    }
    return;
}

sub _gzip_file_safe {
    my ($src,$dst,$label,$expected)=@_;
    require Fcntl;
    require IO::Compress::Gzip;
    require File::Temp;
    require File::Basename;
    my $nofollow=Fcntl::O_NOFOLLOW();
    sysopen(my $in,$src,Fcntl::O_RDONLY()|Fcntl::O_NONBLOCK()|$nofollow)
        or die "compress_open_failed:$label:$!";
    my $identity=_history_file_identity(stat($in));
    die "compress_stat_failed:$label" unless defined $identity;
    die "compress_source_changed:$label" if defined($expected) && $identity ne $expected;
    _history_remove_stale_temps(File::Basename::dirname($dst));
    my ($out,$tmp)=File::Temp::tempfile('.dxweb-gzip-XXXXXX',DIR=>File::Basename::dirname($dst),UNLINK=>0);
    # held while the file is in use, so that a clean-up leaves it alone
    flock($out,Fcntl::LOCK_EX()|Fcntl::LOCK_NB());
    my @temp_stat=stat($out);
    my $published=0;
    my $same_inode=sub {
        my ($path)=@_;
        my @st=lstat($path);
        return @st && !-l _ && $st[0]==$temp_stat[0] && $st[1]==$temp_stat[1];
    };
    my ($family,$year)=split m{/},$label,3;
    my ($name)=$label =~ m{/([^/]+)\z};
    my $source_current=sub {
        my $now=_history_file_identity(lstat($src));
        return defined($now) && $now eq $identity && !_history_active_basename($family,$year,$name);
    };
    my $ok=eval {
        IO::Compress::Gzip::gzip($in=>$out,-Level=>9) or die "compress_failed:$label";
        close($out) or die "compress_close_failed:$label";
        close($in) or die "compress_input_close_failed:$label";
        die "compress_source_changed:$label" unless $source_current->();
        die "compress_temp_changed:$label" unless $same_inode->($tmp);
        _gzip_verify($src,$tmp,$label);
        link($tmp,$dst) or die "compress_publish_failed:$label:$!";
        $published=1;
        _gzip_sync_dir($dst);
        die "compress_destination_changed:$label" unless $same_inode->($dst);
        die "compress_temp_cleanup_failed:$label" unless $same_inode->($tmp) && unlink($tmp);
        # Recheck source immediately before deletion. This does not claim to
        # eliminate pathname races with an untrusted local writer.
        die "compress_source_changed:$label" unless $source_current->();
        die "compress_destination_changed:$label" unless $same_inode->($dst);
        unlink($src) or die "compress_unlink_failed:$label:$!";
        1;
    };
    my $err=$@;
    unless ($ok) {
        close($out) if defined(fileno($out));
        close($in) if defined(fileno($in));
        unlink($tmp) if $same_inode->($tmp);
        unlink($dst) if $published && $same_inode->($dst);
        die $err;
    }
    return 1;
}

# Limit changes are serialized with history writes. Destructive operations
# are never performed until the browser confirms a preview token.
sub limit_preview_async {
    my ($self, $limit, $cb) = @_;
    return $cb->('invalid_limit') unless defined $limit && !ref($limit) && "$limit" =~ /\A[1-9][0-9]{0,11}\z/;
    return $cb->('history_busy') if $self->{busy} || $self->{limit_busy};
    my $path = $self->{path};
    return $self->_run_read_async($cb, sub {
        require DBI;
        my $db = DBI->connect("dbi:SQLite:dbname=$path",'', '', {RaiseError=>1,PrintError=>0,sqlite_open_flags=>1,sqlite_busy_timeout=>1000});
        my ($count) = $db->selectrow_array('SELECT COUNT(*) FROM samples');
        $db->disconnect;
        return {current=>0+$count,limit=>0+$limit,delete_count=>($count>$limit?$count-$limit:0)};
    });
}

# Same-directory, exclusively created staging files. Record the path before
# writing so the transaction failure path can clean up partial files.
sub _limit_stage {
    my ($file,$label,$content,$mode,$path_ref)=@_;
    my ($fh,$path)=tempfile("$file.$label-XXXXXXXX",UNLINK=>0);
    $$path_ref=$path;
    binmode $fh or die "limit_config_binmode: $!";
    print {$fh} $content or die "limit_config_write: $!";
    close $fh or die "limit_config_close: $!";
    chmod($mode,$path) or die "limit_config_chmod: $!" if defined $mode;
}

sub limit_apply_async {
    my ($self, $limit, $expected_count, $cb) = @_;
    return $cb->('invalid_limit') unless defined $limit && !ref($limit) && "$limit" =~ /\A[1-9][0-9]{0,11}\z/;
    return $cb->('invalid_expected_count') unless defined $expected_count && !ref($expected_count) && "$expected_count" =~ /\A[0-9]{1,12}\z/;
    return $cb->('history_busy') if $self->{busy} || $self->{limit_busy};
    $self->{limit_busy}=1;
    my ($path,$file)=@$self{qw(path limit_file)};
    my $completed = 0;
    my $work = sub {
        require DBI;
        my $db=DBI->connect("dbi:SQLite:dbname=$path",'','',{
            RaiseError=>1,PrintError=>0,AutoCommit=>1,sqlite_busy_timeout=>2000,
            sqlite_open_flags=>2
        });
        my ($temp,$backup,$old_mode,$published,$transaction,$remove);
        my $ok=eval {
            $db->begin_work;
            $transaction=1;
            my ($count)=$db->selectrow_array('SELECT COUNT(*) FROM samples');
            die 'history_changed_repreview_required' unless $count == $expected_count;
            $remove=$count>$limit?$count-$limit:0;

            # Stage both versions before changing the database or config. An
            # empty previous file is still an existing file, not absence.
            my @st=lstat($file);
            if (@st) {
                die 'limit_config_not_regular' unless S_ISREG($st[2]);
                $old_mode=$st[2]&0777;
                open my $in,'<',$file or die "limit_config_read: $!";
                binmode $in or die "limit_config_binmode: $!";
                my $old='';
                while (1) {
                    my $n=read($in,my $chunk,4096);
                    die "limit_config_read: $!" unless defined $n;
                    last unless $n;
                    $old.=$chunk;
                }
                close $in or die "limit_config_read_close: $!";
                _limit_stage($file, 'rollback', $old, $old_mode, \$backup);
            } elsif ($! != ENOENT) {
                die "limit_config_stat: $!";
            }
            _limit_stage($file, 'new', "$limit\n", $old_mode, \$temp);
            if ($remove) {
                $db->do('DELETE FROM samples WHERE id IN (SELECT id FROM samples ORDER BY id ASC LIMIT ?)',undef,$remove);
            }
            rename $temp,$file or die "limit_config_rename: $!";
            undef $temp;
            $published=1;
            $db->commit;
            $transaction=0;
            1;
        };
        unless ($ok) {
            my $err=$@ || 'history_limit_apply_failed';
            if ($transaction) {
                eval {$db->rollback;1} or $err.="; limit_db_rollback_failed: $@";
            }
            if ($published) {
                if (defined $backup) {
                    if (rename $backup,$file) {undef $backup}
                    else {
                        $err.="; limit_config_restore_failed: $!; recovery=$backup";
                        # Do not delete the only recovery copy.
                        undef $backup;
                    }
                } elsif (!unlink $file) {
                    $err.="; limit_config_restore_failed: $!; published=$file";
                }
            }
            for my $staged ($temp,$backup) {
                next unless defined $staged;
                unlink $staged or $err.="; limit_config_cleanup_failed: $staged: $!";
            }
            eval {$db->disconnect;1} or $err.="; limit_db_disconnect_failed: $@";
            die $err;
        }
        # Commit completed. Cleanup failure must not report a failed deletion.
        if (defined $backup && !unlink $backup) {
            warn "limit_config_cleanup_failed: $backup: $!\n";
        }
        eval {$db->disconnect;1} or warn "limit_db_disconnect_failed: $@";
        return {limit=>0+$limit,deleted=>0+$remove};
    };
    my $complete = sub {
        my ($sp,$err,$r)=@_;
        return if $completed++;
        $self->{limit_busy}=0;
        $self->{max_rows}=0+$limit unless $err;
        # Release queued history before calling an external response handler.
        Mojo::IOLoop->next_tick(sub{$self->_flush_async})
            if $self->{enabled} && @{$self->{queue}};
        $cb->($err?"$err":undef,$r);
    };
    my $started = eval {
        my $sp=Mojo::IOLoop::Subprocess->new;
        $sp->run($work,$complete);
        1;
    };
    unless ($started) {
        my $err = $@;
        die $err if $completed;
        $self->_log_event('error', "history apply launch failed: $err");
        $complete->(undef,'history_apply_launch_failed',undef);
    }
}

sub maintenance_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'maintenance_async requires cb' unless ref($cb) eq 'CODE';
    my $path  = $self->{path};
    my $root  = $self->{local_data_root};
    my $parts = $opt{history_path};
    return $self->_run_read_async($cb,
        sub {
            require DBI;
            my %r = (
                schema_version => 2,
                collected_at   => time,
                history_db     => $path
            );
            my @st = stat($path);
            $r{db_bytes} = @st ? 0 + $st[7] : 0;
            for my $s (qw(-wal -shm)) {
                my @x = stat( $path . $s );
                $r{ $s eq '-wal' ? 'wal_bytes' : 'shm_bytes' } =
                  @x ? 0 + $x[7] : 0;
            }
            # Historical SQLite is optional for maintenance. Never let a missing,
            # incompatible or busy metrics database hide the filesystem browser.
            $r{samples} = undef;
            $r{oldest_at} = undef;
            $r{newest_at} = undef;
            $r{max_rows} = 0 + $self->{max_rows};
            $r{quick_check} = 'not checked';
            if (!$opt{include_db_stats}) {
                $r{history_db_error} = undef; # disabled collection: skip costly DB aggregate
            } elsif (-f $path) {
                my $ok = eval {
                    my $dbh = DBI->connect(
                        "dbi:SQLite:dbname=$path", '', '',
                        { RaiseError => 1, PrintError => 0, AutoCommit => 1,
                          sqlite_busy_timeout => 1000,
                          sqlite_open_flags => 0x00000001 }
                    ) or die 'history_db_open_failed';
                    my ($count,$oldest,$newest) = $dbh->selectrow_array(
                        'SELECT COUNT(*),MIN(collected_at),MAX(collected_at) FROM samples'
                    );
                    $r{samples} = 0 + ($count || 0);
                    $r{oldest_at} = defined($oldest) ? 0 + $oldest : undef;
                    $r{newest_at} = defined($newest) ? 0 + $newest : undef;
                    $dbh->disconnect;
                    1;
                };
                $r{history_db_error} = 'history_db_unavailable' unless $ok;
            } else {
                $r{history_db_error} = 'history_db_missing';
            }
            if ( open( my $df, '-|', 'df', '-Pk', $root ) ) {
                my @l = <$df>;
                close $df;
                if ( @l > 1 ) {
                    my @f = split /\s+/, $l[-1];
                    if ( @f >= 6 ) {
                        $r{fs_total_bytes}     = 1024 * ( 0 + $f[1] );
                        $r{fs_used_bytes}      = 1024 * ( 0 + $f[2] );
                        $r{fs_available_bytes} = 1024 * ( 0 + $f[3] );
                        $r{fs_used_percent}    = 0 + ( $f[4] =~ s/%//r );
                    }
                }
            }
            my @backups;
            if ( opendir( my $dh, $root ) ) {
                while ( my $n = readdir $dh ) {
                    next unless $n =~ /^dxweb-admin.*-backup-/;
                    my @x = stat("$root/$n");
                    push @backups, { name => $n, mtime => 0 + ( $x[9] || 0 ) }
                      if @x;
                }
                closedir $dh;
            }
            @backups            = sort { $b->{mtime} <=> $a->{mtime} } @backups;
            $r{backup_count}    = scalar @backups;
            $r{latest_backup}   = $backups[0] if @backups;
            # Bounded inventory, stat-only, no database opens or integrity scans.
            my @dbs;
            my @queue = ([$root,0], [dirname($root)."/data",0]);
            my $visited=0;
            while (@queue && $visited < 4000 && @dbs < 200) {
                my ($dir,$depth)=@{shift @queue};
                my $dh; next unless opendir($dh,$dir);
                while (defined(my $name=readdir $dh)) {
                    next if $name eq '.' || $name eq '..';
                    last if ++$visited > 4000;
                    my $full="$dir/$name";
                    next if -l $full;
                    if (-d $full && $depth < 3) {push @queue,[$full,$depth+1];next}
                    next unless -f $full && $name =~ /\.(?:db|sqlite|sqlite3)\z/i;
                    my @st=stat($full);
                    next unless @st;
                    my $total=0+$st[7];
                    for my $suffix ('-wal','-shm') {my @ss=stat($full.$suffix);$total+=0+$ss[7] if @ss}
                    push @dbs,{name=>$name,path=>$full,bytes=>0+$st[7],total_bytes=>$total,mtime=>0+$st[9]};
                    last if @dbs >= 200;
                }
                closedir $dh;
            }
            $r{databases}= [sort {$a->{path} cmp $b->{path}} @dbs];
            $r{history_browser} = _history_tree_snapshot( $root, $parts );
            $r{archive_dir}     = "$root/archives";
            return \%r;
        }
    );
}

sub _history_cancel_pipe {
    require IO::Select;
    pipe(my $reader,my $writer) or die 'history_cancel_pipe_failed';
    my $cancel=sub {
        return unless defined fileno($writer);
        local $SIG{PIPE}='IGNORE';
        my $n;
        do { $n=syswrite($writer,"x",1); } while (!defined($n) && $!{EINTR});
        close $writer;
    };
    my $worker=sub {
        close $writer if defined fileno($writer);
        my $select=IO::Select->new($reader);
        my $cancelled=0;
        return sub {
            return 1 if $cancelled;
            return 0 unless $select->can_read(0);
            my $n=sysread($reader,my $byte,1);
            return 0 if !defined($n) && $!{EINTR};
            $cancelled=1; # signal, EOF or read error: stop before next mutation
            return 1;
        };
    };
    return ($cancel,$worker);
}

sub history_maintenance_action_async {
    my ( $self, %opt ) = @_;
    my $cb = delete $opt{cb};
    die 'history_maintenance_action_async requires cb'
      unless ref($cb) eq 'CODE';
    my $action = lc( $opt{action} // '' );
    my $ids    = $opt{ids};
    return $cb->( 'invalid_action', undef )
      unless $action eq 'compress' || $action eq 'delete';
    return $cb->( 'invalid_targets', undef )
      unless ref($ids) eq 'ARRAY' && @$ids && @$ids <= 100;
    my $root = $self->{local_data_root};
    my ($cancel,$worker)=_history_cancel_pipe();
    my $sp   = Mojo::IOLoop::Subprocess->new;
    $sp->run(
        sub {
            my $is_cancelled=$worker->();
            my @results;
            my $result=sub { return {schema_version=>5,collected_at=>time,action=>$action,results=>\@results,cancelled=>$_[0]?1:0}; };
            my @families = qw(debug log spots wcy wwv);
            my %family   = map { $_ => 1 } @families;
            my @targets;
            my %seen;
            my %batch_files;
            for my $id (@$ids) {
                return $result->(1) if $is_cancelled->();
                die 'invalid_target' unless defined $id && !ref $id;
                next if $seen{$id}++;
                my ( $kind, $year, $fam, $tail ) = split /:/, $id, 4;
                die 'invalid_target_year'
                  unless defined $year && $year =~ /^\d{4}$/;
                my @roots;
                if ( $kind eq 'year' && !defined $fam ) {
                    for my $f (@families) {
                        my $p = "$root/$f/$year";
                        die "symlink_rejected:$f/$year" if -l $p;
                        push @roots, [ $f, "$f/$year" ] if -d $p;
                    }
                }
                elsif ( $kind eq 'family'
                    && defined $fam
                    && $family{$fam}
                    && !defined $tail )
                {
                    my $p = "$root/$fam/$year";
                    die "symlink_rejected:$fam/$year" if -l $p;
                    push @roots, [ $fam, "$fam/$year" ] if -d $p;
                }
                elsif ( $kind eq 'entry'
                    && defined $fam
                    && $family{$fam}
                    && defined $tail )
                {
                    my @c = split m{/}, $tail, -1;
                    die 'invalid_target' if !@c || grep {
                             !defined($_)
                          || $_ eq ''
                          || $_ eq '.'
                          || $_ eq '..'
                          || /\x00/
                    } @c;
                    my $rel = "$fam/$year/$tail";
                    my $p   = _history_assert_no_symlink_path( $root, $rel );
                    push @roots, [ $fam, $rel ] if -f $p || -d $p;
                }
                else { die 'invalid_target' }
                die "target_not_found:$id" unless @roots;
                my @files;
                for my $r (@roots) {
                    push @files,
                      _history_collect_safe_files( $root, $r->[0], $year,
                        $r->[1] );
                }
                my %f;
                @files = grep { !$f{$_}++ } @files;
                die "active_item_only:$id" unless @files;
                @files = grep { !$batch_files{$_}++ } @files;
                push @targets,
                  { id => $id, year => 0 + $year, files => \@files };
            }

 # Full batch preflight before the first destructive mutation.  This cannot make
 # filesystem operations transactional, but predictable missing/replaced targets
 # and gzip collisions fail before any selected file is changed.
            my %identities;
            for my $t (@targets) {
                for my $rel ( @{ $t->{files} } ) {
                    return $result->(1) if $is_cancelled->();
                    my $p  = _history_assert_no_symlink_path( $root, $rel );
                    my $identity=_history_file_identity(lstat($p));
                    die "target_changed_before_action:$rel" unless defined $identity;
                    $identities{$rel}=$identity;
                    if ( $action eq 'compress' && $rel !~ /\.gz\z/i ) {
                        my $dest = "$p.gz";
                        die "compressed_target_exists:$rel.gz"
                          if -e $dest || -l $dest;
                    }
                }
            }
            for my $t (@targets) {
                return $result->(1) if $is_cancelled->();
                my $stopped=0;
                if ( $action eq 'compress' ) {
                    my ( @compressed, @skipped );
                    for my $rel ( @{ $t->{files} } ) {
                        if ($is_cancelled->()) { $stopped=1; last; }
                        my $p = _history_assert_no_symlink_path( $root, $rel );
                        my $identity=_history_file_identity(lstat($p));
                        die "target_changed_during_action:$rel" unless defined($identity) && $identity eq $identities{$rel};
                        my ($family, $year) = split m{/}, $rel, 3;
                        my ($name) = $rel =~ m{/([^/]+)\z};
                        die "active_item:$rel" if _history_active_basename($family, $year, $name);
                        if ( $p =~ /\.gz\z/i ) { push @skipped, $rel; next }
                        my $dest = "$p.gz";
                        die "compressed_target_exists:$rel.gz" if -e $dest;
                        _gzip_file_safe( $p, $dest, $rel, $identities{$rel} );
                        die "compress_output_missing:$rel.gz" unless -f $dest;
                        my $new = $rel . '.gz';
                        push @compressed, { from => $rel, to => $new };
                    }
                    push @results,
                      {
                        id         => $t->{id},
                        action     => 'compress',
                        compressed => \@compressed,
                        skipped    => \@skipped,
                        files      => scalar @compressed
                      };
                }
                else {
                    my @removed;
                    for my $rel ( @{ $t->{files} } ) {
                        if ($is_cancelled->()) { $stopped=1; last; }
                        my $p = _history_assert_no_symlink_path( $root, $rel );
                        my $identity=_history_file_identity(lstat($p));
                        die "target_changed_during_action:$rel" unless defined($identity) && $identity eq $identities{$rel};
                        my ($family, $year) = split m{/}, $rel, 3;
                        my ($name) = $rel =~ m{/([^/]+)\z};
                        die "active_item:$rel" if _history_active_basename($family, $year, $name);
                        my $before=_history_file_identity(lstat($p));
                        die "delete_stat_failed:$rel" unless defined($before) && $before eq $identities{$rel};
                        unlink $p or die "delete_failed:$rel:$!";
                        push @removed, $rel;
                    }
                    my %dirs;
                    for my $rel (@removed) {
                        my @p = split m{/}, $rel;
                        pop @p;
                        while ( @p >= 2 ) {
                            $dirs{ join( '/', @p ) } = 1;
                            pop @p;
                        }
                    }
                    for my $d ( sort { length($b) <=> length($a) } keys %dirs )
                    {
                        if ($stopped || $is_cancelled->()) { $stopped=1; last; }
                        my $p = "$root/$d";
                        next unless -d $p && !-l $p;
                        rmdir $p;
                    }
                    push @results,
                      {
                        id      => $t->{id},
                        action  => 'delete',
                        removed => \@removed
                      };
                }
                return $result->(1) if $stopped;
            }
            return $result->(0);
        },
        sub { my ( $sp, $err, $r ) = @_; $cb->( $err ? "$err" : undef, $r ) }
    );
    return $cancel;
}

1;
