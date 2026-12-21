#!/usr/bin/perl -w
#
# Local 'autoqsl' module for DXSpider
#
# Copyright (c) 2003 Dirk Koopman G1TLH
#

package QSL;

use strict;
use SysVar;
use DXUtil;
use DXDebug;
use Prefix;
use DXJSON;
use DBI;
use Fcntl qw(O_RDONLY);
use Digest::SHA;
use File::Copy qw(copy);
use File::Temp qw(tempfile);

our $qslfn;
our $dbh;
our $maxentries;
our $dsn;

$qslfn ||= 'dxqsl';

$maxentries = 50;

my $json;
my $readonly;

my ($get_sth, $put_sth);

# Do not move or overwrite the legacy source.  It is our recovery copy.
sub _legacy_path
{
    my $local = "$main::local_data/$qslfn.v1j";
    my $old = "$main::data/$qslfn.v1j";
    if (-e $local || -l $local) {
        dbg("QSL: using $local; additional legacy source $old left untouched")
            if $old ne $local && (-e $old || -l $old);
        return $local;
    }
    return $old;
}

sub _dsn
{
    return $main::qsldsn if defined $main::qsldsn && $main::qsldsn;
    my $path = "$main::local_data/$qslfn.db";
    # Retain the old initial-copy behaviour, but never let localdata()
    # replace an existing live SQLite database on the basis of mtime.
    unless (-e $path || -l $path) {
        my $old = "$main::data/$qslfn.db";
        if ($old ne $path && (-e $old || -l $old)) {
            die "QSL: SQLite database $old must be moved to $path offline before startup"
                if -l $old || -e "$old-wal" || -e "$old-shm" || -e "$old-journal";
            my ($fh, $tmp) = tempfile("$qslfn-copy-XXXXXX", DIR => $main::local_data, UNLINK => 0);
            close $fh or die "QSL: cannot close $tmp: $!";
            my $ok = eval {
                copy($old, $tmp) or die "QSL: cannot copy $old: $!";
                my $check = _connect("dbi:SQLite:dbname=$tmp", 1);
                _check_schema($check, $old);
                my $valid = _integrity_ok($check);
                $check->disconnect;
                die "QSL: invalid SQLite source $old" unless $valid;
                die "QSL: destination appeared during copy: $path" if -e $path || -l $path;
                rename $tmp, $path or die "QSL: cannot rename $tmp to $path: $!";
                1;
            };
            unless ($ok) {
                my $err = $@;
                unlink $tmp;
                die $err;
            }
        }
    }
    return "dbi:SQLite:dbname=$path";
}

sub _sqlite_path
{
    my $d = shift;
    my ($path) = $d =~ /dbname=([^;]+)/i;
    die "QSL: cannot determine SQLite path from '$d'" unless defined $path && length $path;
    return $path;
}

sub begin_work
{
	$dbh->begin_work;
}

sub commit
{
	$dbh->commit;
}

sub _connect
{
    my ($d, $ro) = @_;
    my %attr = (
        RaiseError => 1,
        PrintError => 0,
        AutoCommit => 1,
    );
    $attr{sqlite_open_flags} = 1 if $ro; # SQLITE_OPEN_READONLY

    my $dbh = DBI->connect($d, '', '', \%attr)
        or die "QSL: SQLite connect failed for $d: $DBI::errstr";
    $dbh->do('PRAGMA busy_timeout = 5000');
    return $dbh;
}

sub _create_schema
{
    my $dbh = shift;
    $dbh->do(q{CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value BLOB NOT NULL)});
}

# Check the actual read statement as well as the table name before
# publishing a candidate. SQLite resolves the column names at prepare time.
sub _check_schema
{
    my ($h, $path) = @_;
    my ($table) = $h->selectrow_array(
        q{SELECT name FROM sqlite_master WHERE type='table' AND name='kv'});
    die "QSL: missing kv table in $path" unless defined $table;
    my $probe = $h->prepare(q{SELECT value FROM kv WHERE key = ?})
        or die "QSL: invalid kv schema in $path";
    return 1;
}

sub _integrity_ok
{
    my $dbh = shift;
    my ($r) = $dbh->selectrow_array('PRAGMA integrity_check');
    return defined $r && lc($r) eq 'ok';
}

# QSL records are JSON arrays: [call, [[manager, count, last_time, reporter], ...]].
# Validate before touching the destination.  A malformed record aborts the
# complete import rather than silently discarding historical information.
# Only the quarantine path may validate a record with an empty key.
sub _migration_record
{
    my ($key, $value, $source, $allow_empty) = @_;
    my $r = eval { $json->decode($value, undef, 1) };
    die "QSL: invalid record for '$key' in $source"
        unless defined($key) && (length($key) || $allow_empty) && ref($r) eq 'ARRAY'
        && @$r == 2 && defined($r->[0]) && !ref($r->[0])
        && $r->[0] eq $key && ref($r->[1]) eq 'ARRAY';
    my %seen;
    for my $e (@{$r->[1]}) {
        die "QSL: invalid manager entry for '$key' in $source"
            unless ref($e) eq 'ARRAY' && @$e == 4
            && defined($e->[0]) && !ref($e->[0]) && length($e->[0])
            && !$seen{$e->[0]}++
            && defined($e->[1]) && !ref($e->[1]) && $e->[1] =~ /\A[0-9]+\z/
            && defined($e->[2]) && !ref($e->[2]) && $e->[2] =~ /\A[0-9]+\z/
            && !ref($e->[3]);
    }
    return $r;
}

sub _merge_legacy_record
{
    my ($current, $legacy) = @_;
    my %manager = map { $_->[0] => $_ } @{$current->[1]};
    for my $old (@{$legacy->[1]}) {
        my $new = $manager{$old->[0]};
        unless ($new) {
            push @{$current->[1]}, [@$old];
            next;
        }
        # The aggregates contain no event IDs.  Identical last observations
        # may be from overlapping copies: retain the larger count.  Otherwise
        # treat the old and newly collected observations as separate histories.
        if ($new->[2] == $old->[2]
                && ($new->[3] // '') eq ($old->[3] // '')) {
            $new->[1] = 0 + $old->[1] if $old->[1] > $new->[1];
        } else {
            $new->[1] += $old->[1];
        }
        if ($old->[2] > $new->[2]) {
            @$new[2,3] = @$old[2,3];
        }
    }
    return $current;
}

sub _legacy_digest
{
    my $path = shift;
    die "QSL: legacy source is not a regular file: $path" unless -f $path;
    open my $fh, '<:raw', $path or die "QSL: cannot read $path: $!";
    my $sha = Digest::SHA->new(256)->addfile($fh)->hexdigest;
    close $fh or die "QSL: cannot close $path: $!";
    return $sha;
}

sub _migrate_legacy
{
    my ($legacy, $h) = @_;
    return unless -e $legacy || -l $legacy;
    my ($stats, $source_sha, $old_db);
    my %old;
    my $ok = eval {
        # The marker and all KV changes are committed in the SAME transaction.
        # DBD::SQLite uses an immediate write transaction for begin_work.
        $h->{sqlite_use_immediate_transaction} = 1;
        $h->begin_work;
        $h->do(q{CREATE TABLE IF NOT EXISTS qsl_legacy_migration (
            id INTEGER PRIMARY KEY CHECK(id=1), source_sha256 TEXT NOT NULL,
            source_path TEXT NOT NULL, imported_at INTEGER NOT NULL,
            legacy_keys INTEGER NOT NULL, inserted_keys INTEGER NOT NULL,
            merged_keys INTEGER NOT NULL)});
        my ($previous) = $h->selectrow_array(
            'SELECT source_sha256 FROM qsl_legacy_migration WHERE id=1');
        if (defined $previous) {
            $source_sha = eval { _legacy_digest($legacy) };
            dbg("QSL: legacy source unavailable or changed after migration; not reimporting $legacy")
                if !defined($source_sha) || $previous ne $source_sha;
        } else {
            $source_sha = _legacy_digest($legacy);
            die "QSL: SQLite integrity_check failed before legacy migration"
                unless _integrity_ok($h);
            eval { require DB_File; 1 }
                or die "QSL: DB_File is required to migrate $legacy: $@";
            $old_db = tie %old, 'DB_File', $legacy, O_RDONLY, 0, $DB_File::DB_BTREE
                or die "QSL: cannot open legacy database $legacy: $!";
            my ($before) = $h->selectrow_array('SELECT COUNT(*) FROM kv');
            my ($count, $inserted, $merged, $quarantined) = (0,0,0,0);
            my $get = $h->prepare('SELECT value FROM kv WHERE key=?');
            my $put = $h->prepare('INSERT OR REPLACE INTO kv (key,value) VALUES (?,?)');
            my ($key, $value);
            my $status = $old_db->seq($key, $value, DB_File::R_FIRST());
            while ($status == 0) {
                if (defined($key) && $key eq '') {
                    # A legacy aggregate without a callsign cannot be assigned
                    # to a station. Validate it and retain its exact bytes,
                    # but never expose it as an ordinary QSL record.
                    _migration_record($key, $value, $legacy, 1);
                    $h->do(q{CREATE TABLE IF NOT EXISTS qsl_legacy_orphans (
                        key TEXT PRIMARY KEY NOT NULL CHECK(key=''), value BLOB NOT NULL)});
                    my $save = $h->prepare('INSERT INTO qsl_legacy_orphans (key,value) VALUES (?,?)');
                    $save->bind_param(1, $key);
                    $save->bind_param(2, $value, DBI::SQL_BLOB());
                    $save->execute;
                    ++$quarantined;
                } else {
                    my $r = _migration_record($key, $value, $legacy);
                    $get->execute($key);
                    my ($existing) = $get->fetchrow_array;
                    $get->finish;
                    if (defined $existing) {
                        $r = _merge_legacy_record(_migration_record($key, $existing, 'SQLite'), $r);
                        $value = $json->encode($r, 1);
                        die "QSL: cannot encode merged record '$key'" unless defined $value;
                        ++$merged;
                    } else {
                        ++$inserted; # Preserve the original JSON bytes for old-only records.
                    }
                    $put->execute($key, $value);
                }
                ++$count;
                $status = $old_db->seq($key, $value, DB_File::R_NEXT());
            }
            die "QSL: legacy database read failed ($status): $legacy" unless $status == 1;
            undef $old_db;
            untie %old;
            die "QSL: legacy source changed during migration: $legacy"
                unless _legacy_digest($legacy) eq $source_sha;
            my ($after) = $h->selectrow_array('SELECT COUNT(*) FROM kv');
            die "QSL: migration count mismatch" unless $count == $inserted + $merged + $quarantined
                && $after == $before + $inserted;
            die "QSL: SQLite integrity_check failed after legacy migration"
                unless _integrity_ok($h);
            # legacy_keys includes quarantined records; inserted and merged
            # count only ordinary KV records.
            $h->do(q{INSERT INTO qsl_legacy_migration
                (id,source_sha256,source_path,imported_at,legacy_keys,inserted_keys,merged_keys)
                VALUES (1,?,?,?,?,?,?)}, undef, $source_sha, $legacy, time,
                $count, $inserted, $merged);
            $stats = [$count, $inserted, $merged, $quarantined];
        }
        $h->commit;
        1;
    };
    unless ($ok) {
        my $err = $@ || 'unknown migration error';
        undef $old_db;
        untie %old if tied %old;
        eval { $h->rollback unless $h->{AutoCommit} };
        die "QSL: legacy migration failed (original retained): $err";
    }
    dbg("QSL: processed $stats->[0] legacy keys ($stats->[1] inserted, $stats->[2] merged, $stats->[3] quarantined) from $legacy")
        if $stats;
    return $stats;
}

sub init
{
    my ($mode, $rebuild) = @_;
    $json ||= DXJSON->new;

    # Manager callsigns are checked with the prefix data: do not go on, and do
    # not touch the QSL database or the active connection, without it.
    unless (Prefix::loaded()) {
        my $perr = Prefix::load();
        die "QSL: cannot load the prefix data: $perr\n" if $perr;
    }

    # Keep the active connection and its cached statements until the
    # candidate has been opened, checked and (if needed) migrated.
    my $new_readonly = !$mode;
    my ($new_dsn, $h);
    my $ok = eval {
        $new_dsn = _dsn();
        die "QSL: only SQLite is supported by qsldsn" unless $new_dsn =~ /^dbi:SQLite:/i;

        my $path = _sqlite_path($new_dsn);
        my $legacy = _legacy_path();
        my $fresh = !-e $path || (-f $path && !-s $path);

        if ($fresh) {
            # Initialise a fresh installation before opening in the requested mode.
            $h = _connect($new_dsn, 0);
            _create_schema($h);
            die "QSL: SQLite integrity_check failed for new database $path"
                unless _integrity_ok($h);
            $h->disconnect;
            undef $h;
        }

        $h = _connect($new_dsn, $new_readonly && !$fresh);
        _check_schema($h, $path);
        # An explicit offline rebuild starts exclusively from spot history.
        _migrate_legacy($legacy, $h) unless $rebuild || ($new_readonly && !$fresh);
        if ($new_readonly && $fresh) {
            $h->disconnect;
            undef $h;
            $h = _connect($new_dsn, 1);
            _check_schema($h, $path);
        }
        1;
    };
    unless ($ok) {
        my $err = $@ || 'QSL: candidate initialisation failed';
        eval { $h->disconnect if $h };
        die $err;
    }

    finish() if $dbh;
    $readonly = $new_readonly;
    $dsn = $new_dsn;
    return $dbh = $h;
}

sub finish
{
    dbg("DXQSL finished");
    $get_sth = undef;
    $put_sth = undef;
    $dbh->disconnect if $dbh;
    undef $dbh;
}

sub new
{
    my ($pkg, $call) = @_;
    # Callers expect an object even if an old spot has no callsign.
    return bless [defined($call) ? uc($call) : '', []], $pkg;
}

# called $self->update(comment, time, spotter)
# $self has the callsign as the first argument in an array of array references
# the format of each entry is [manager, times found, last time, last reporter]
sub update
{
    return unless $dbh && !$readonly;
    my $self = shift;
    return unless defined($self->[0]) && length($self->[0]);
    my $line = shift;
    my $t = shift;
    my $by = shift;
    my $changed;
    return unless length $line && $line =~ /\b(?:QSL|VIA)\b/i;
    # A migrated union may already contain more than maxentries.  Do not
    # discard that history on the first update; retain its existing capacity.
    my $limit = @{$self->[1]} > $maxentries ? scalar @{$self->[1]} : $maxentries;
    foreach my $man (split /\b/, uc $line) {
        my $tok;

        if (is_callsign($man) && !is_qra($man)) {
            my @pre = Prefix::extract($man);
            $tok = $man if @pre && $pre[0] ne 'Q';
        } elsif ($man =~ /^BUR/) {
            $tok = 'BUREAU';
        } elsif ($man =~ /^LOTW/) {
            $tok = 'LOTW';
        } elsif ($man eq 'HC' || $man =~ /^HOM/ || $man =~ /^DIR/) {
            $tok = 'HOME CALL';
        } elsif ($man =~ /^QRZ/) {
            $tok = 'QRZ.com';
        } else {
            next;
        }
        if ($tok) {
            my ($r) = grep {$_->[0] eq $tok} @{$self->[1]};
            if ($r) {
                $r->[1]++;
                if ($t > $r->[2]) {
                    $r->[2] = $t;
                    $r->[3] = $by;
                }
                $changed++;
            } else {
                $r = [$tok, 1, $t, $by];
                unshift @{$self->[1]}, $r;
                $changed++;
            }
            pop @{$self->[1]} while (@{$self->[1]} > $limit);
        }
    }
    $self->put if $changed;
}

sub get
{
    return undef unless $dbh;
    my $call = shift;
    return undef unless defined($call) && length($call);
    my $key = uc $call;
    $get_sth ||= $dbh->prepare(q{SELECT value FROM kv WHERE key = ?});
    $get_sth->execute($key);
    my ($value) = $get_sth->fetchrow_array;
    return undef unless defined $value;
    return decode($value);
}

sub put
{
    return unless $dbh && !$readonly;
    my $self = shift;
    my $key = $self->[0];
    return unless defined($key) && length($key);
    my $value = encode($self);
    $put_sth ||= $dbh->prepare(q{INSERT OR REPLACE INTO kv (key,value) VALUES (?,?)});
    return $put_sth->execute($key, $value);
}

sub remove_files
{
    finish() if $dbh;
    unlink "$main::data/$qslfn.v1j";
    unlink "$main::local_data/$qslfn.v1j";

    my $path = _sqlite_path(_dsn());
    unlink $path;
    unlink "$path-journal";
    unlink "$path-wal";
    unlink "$path-shm";
    unlink "$path.new";
}

sub decode
{
    return $json->decode($_[0], __PACKAGE__);
}

sub encode
{
    return $json->encode($_[0]);
}

sub END
{
    if ($dbh) {
        dbg "DXQSL ENDing";
        finish();
    }
}

1;
