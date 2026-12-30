#
# Package to handle US Callsign -> City, State translations
#
# Copyright (c) 2002 Dirk Koopman G1TLH
#

package USDB;

use strict;

use DXVars;
use SysVar;
use DXDebug;
use DXUtil;
use DBI;
use Fcntl qw(O_RDONLY);
use IO::File;
use File::Copy qw(copy);

use vars qw(%db $present $dbfn);

# Limits applied while a USDB input is read (the file is downloaded by DXWeb Admin and is untrusted).
# A valid record is CALL|CITY|STATE, far below the line limit; the total limit stops a decompression bomb.
our $MAX_LINE_BYTES  = 4096;
our $MAX_TOTAL_BYTES = 1073741824;

%db = ();                       # retained for external compatibility; storage is SQLite
$present = undef;
localdata_mv("usdb.v1");
$dbfn = localdata("usdb.v1");

my $dsn;
my $dbh;
my ($get_sth, $put_sth, $del_sth);
my $generation = 0;

# In-process revision of the active USDB contents.
sub generation { return $generation; }

sub _dsn
{
    return $main::usdbdsn if defined $main::usdbdsn && $main::usdbdsn;
    return "dbi:SQLite:dbname=" . localdata("usdb.db");
}

sub _sqlite_path
{
    my $d = shift;
    my ($path) = $d =~ /dbname=([^;]+)/i;
    die "USDB: cannot determine SQLite path from '$d'" unless defined $path && length $path;
    return $path;
}

sub _dsn_for_path
{
    my ($d, $path) = @_;
    my $copy = $d;
    $copy =~ s/(dbname=)[^;]+/$1$path/i
        or die "USDB: cannot replace SQLite path in '$d'";
    return $copy;
}

sub _connect
{
    my $d = shift;
    my $h = DBI->connect($d, '', '', {
        RaiseError => 1,
        PrintError => 0,
        AutoCommit => 1,
    }) or die "USDB: SQLite connect failed for $d: $DBI::errstr";
    $h->do('PRAGMA busy_timeout = 5000');
    return $h;
}

sub _create_schema
{
    my $h = shift;
    $h->do(q{CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value BLOB NOT NULL)});
}

sub _integrity_ok
{
    my $h = shift;
    my ($r) = $h->selectrow_array('PRAGMA integrity_check');
    return defined $r && lc($r) eq 'ok';
}

sub _migrate_legacy
{
    my ($legacy, $dest_dsn) = @_;
    my $dest = _sqlite_path($dest_dsn);
    return 0 if -e $dest;
    return 0 unless -e $legacy;

    # DB_File is loaded only for the one-time legacy import.
    eval { require DB_File; 1 }
        or die "USDB: DB_File is required to migrate $legacy: $@";

    my $tmp = "$dest.new";
    unlink $tmp if -e $tmp;

    my %old;
    tie %old, 'DB_File', $legacy, O_RDONLY, 0, $DB_File::DB_BTREE
        or die "USDB: cannot open legacy database $legacy: $!";

    my $tdsn = _dsn_for_path($dest_dsn, $tmp);
    my $h = _connect($tdsn);
    _create_schema($h);
    my $sth = $h->prepare(q{INSERT INTO kv (key,value) VALUES (?,?)});
    my $count = 0;

    my $ok = eval {
        $h->begin_work;
        while (my ($key, $value) = each %old) {
            $sth->execute($key, $value);
            ++$count;
        }
        $h->commit;
        1;
    };
    unless ($ok) {
        my $err = $@ || 'unknown migration error';
        eval { $h->rollback };
        $sth = undef;
        $h->disconnect;
        untie %old;
        unlink $tmp;
        die "USDB: migration failed: $err";
    }

    untie %old;
    my ($sql_count) = $h->selectrow_array('SELECT COUNT(*) FROM kv');
    die "USDB: migration count mismatch ($count != $sql_count)"
        unless $count == $sql_count;
    die "USDB: SQLite integrity_check failed for $tmp" unless _integrity_ok($h);
    $sth = undef;
    $h->disconnect;

    rename $tmp, $dest or die "USDB: cannot rename $tmp to $dest: $!";
    return $count;
}

# Validate a replacement connection before publishing it. Do not silently
# create a new empty database when recovering a failed replacement.
sub _open_existing
{
    my $d = shift;
    my $path = _sqlite_path($d);
    die "USDB: missing database $path" unless -e $path;
    my $h = _connect($d);
    my $ok = eval {
        my ($table) = $h->selectrow_array(
            q{SELECT name FROM sqlite_master WHERE type='table' AND name='kv'}
        );
        die "USDB: missing kv table in $path" unless defined $table;
        1;
    };
    unless ($ok) {
        my $err = $@ || 'USDB: database validation failed';
        eval { $h->disconnect };
        die $err;
    }
    return $h;
}

sub _activate
{
    my ($d, $h) = @_;
    $dsn = $d;
    $dbh = $h;
    $present = 1;
    ++$generation;
}

sub init
{
    my $new_dsn = _dsn();
    die "USDB: only SQLite is supported by usdbdsn" unless $new_dsn =~ /^dbi:SQLite:/i;

    my $path = _sqlite_path($new_dsn);
    my $migrated = _migrate_legacy($dbfn, $new_dsn) unless -e $path;
    dbg("USDB migrated $migrated KV records from $dbfn to $path") if $migrated && isdbg('sql');

    unless (-e $path) {
        # Missing legacy data is a valid fresh-install state.
        my $h = _connect($new_dsn);
        _create_schema($h);
        die "USDB: SQLite integrity_check failed for new database $path"
            unless _integrity_ok($h);
        $h->disconnect;
    }

    my $candidate = _open_existing($new_dsn);
    end();
    _activate($new_dsn, $candidate);
    return "US Database loaded";
}

sub end
{
    $get_sth = undef;
    $put_sth = undef;
    $del_sth = undef;
    $dbh->disconnect if $dbh;
    undef $dbh;
    ++$generation if $present;
    undef $present;
}

sub _get_value
{
    my ($h, $sth_ref, $key) = @_;
    $$sth_ref ||= $h->prepare(q{SELECT value FROM kv WHERE key = ?});
    $$sth_ref->execute($key);
    my ($value) = $$sth_ref->fetchrow_array;
    return $value;
}

sub _put_value
{
    my ($h, $sth_ref, $key, $value) = @_;
    $$sth_ref ||= $h->prepare(q{INSERT OR REPLACE INTO kv (key,value) VALUES (?,?)});
    return $$sth_ref->execute($key, $value);
}

sub get
{
    return () unless $present;
    my $ctyn = _get_value($dbh, \$get_sth, $_[0]);
    return () unless $ctyn;
    my $value = _get_value($dbh, \$get_sth, $ctyn);
    return () unless defined $value;
    return split /\|/, $value;
}

sub _add
{
    my ($h, $get_ref, $put_ref, $call, $city, $state) = @_;

    my $s = uc "$city|$state";
    my $ctyn = _get_value($h, $get_ref, $s);
    unless ($ctyn) {
        my $no = _get_value($h, $get_ref, '##') || 1;
        $ctyn = "#$no";
        _put_value($h, $put_ref, $s, $ctyn);
        _put_value($h, $put_ref, $ctyn, $s);
        ++$no;
        _put_value($h, $put_ref, '##', "$no");
    }
    _put_value($h, $put_ref, uc $call, $ctyn);
    return $ctyn;
}

sub add
{
    return unless $present;
    my $ret;
    my $ok = eval {
        $dbh->begin_work;
        $ret = _add($dbh, \$get_sth, \$put_sth, @_);
        $dbh->commit;
        1;
    };
    unless ($ok) {
        my $err = $@ || 'unknown USDB add error';
        eval { $dbh->rollback };
        die $err;
    }
    ++$generation;
    return $ret;
}

sub getstate
{
    return () unless $present;
    my @s = get($_[0]);
    return @s ? $s[1] : undef;
}

sub getcity
{
    return () unless $present;
    my @s = get($_[0]);
    return @s ? $s[0] : undef;
}

sub del
{
    return unless $present;
    my $call = uc(shift // '');
    # Only callsign records may be deleted: the kv table also holds the
    # internal city/state keys, their '#n' numbers and the '##' counter.
    return undef unless is_callsign($call);
    my $old = _get_value($dbh, \$get_sth, $call);
    return undef unless defined $old;
    $del_sth ||= $dbh->prepare(q{DELETE FROM kv WHERE key = ?});
    my $rows = $del_sth->execute($call);
    return undef unless defined($rows) && $rows > 0;
    ++$generation;
    return $old;
}

sub _open_input
{
    my $ofn = shift;
    return (undef, "Cannot find $ofn") unless -r $ofn;
    return (undef, "Not a regular file: $ofn") unless -f $ofn;

    if ($ofn =~ /\.gz$/i) {
        my $gz;
        # gzread can report EOF for a truncated gzip trailer. Validate every
        # member, including CRC and length, before allowing load() to commit.
        my $ok = eval {
            require IO::Uncompress::Gunzip;
            $gz = IO::Uncompress::Gunzip->new($ofn,
                Strict => 1, Transparent => 0, MultiStream => 1);
            1;
        };
        return (undef, "Cannot read compressed file $ofn: " .
            ($@ || $IO::Uncompress::Gunzip::GunzipError || $!)) unless $ok && $gz;
        return ({ gz => $gz, name => $ofn }, undef);
    }

    my $fh = IO::File->new($ofn);
    return (undef, "Cannot read $ofn $!") unless $fh;
    return ({ fh => $fh, name => $ofn }, undef);
}

sub _each_line
{
    my ($input, $cb) = @_;
    my $name = $input->{name};
    if ($input->{fh}) {
        my $fh = $input->{fh};
        my $total = 0;
        while (defined(my $line = $fh->getline)) {
            $total += length $line;
            die "USDB: $name is larger than $MAX_TOTAL_BYTES bytes; database not replaced\n" if $total > $MAX_TOTAL_BYTES;
            die "USDB: a line of $name is longer than $MAX_LINE_BYTES bytes; database not replaced\n" if length($line) > $MAX_LINE_BYTES;
            $cb->($line);
        }
        die "Cannot read $name: $!\n" if $fh->error;
        $fh->close or die "Cannot close $name: $!\n";
        return;
    }

    my $gz = $input->{gz};
    my ($len, $buf, $pending, $total) = (0, '', '', 0);
    while (($len = $gz->read($buf, 4096)) > 0) {
        $total += $len;
        die "USDB: $name expands to more than $MAX_TOTAL_BYTES bytes; database not replaced\n" if $total > $MAX_TOTAL_BYTES;
        $pending .= $buf;
        while ($pending =~ s/^(.*?\n)//) {
            my $line = $1;
            die "USDB: a line of $name is longer than $MAX_LINE_BYTES bytes; database not replaced\n" if length($line) > $MAX_LINE_BYTES;
            $cb->($line);
        }
        # what is left has no newline yet: it is the start of a line that is already too long
        die "USDB: a line of $name is longer than $MAX_LINE_BYTES bytes; database not replaced\n" if length($pending) > $MAX_LINE_BYTES;
    }
    die "Cannot read compressed file $name: " . $gz->error . "\n"
        unless defined $len && $len == 0 && !$gz->error;
    $gz->close or die "Cannot close compressed file $name: " . $gz->error . "\n";
    $cb->($pending) if length $pending;
}

# Invalid individual records are counted so that all of them can be reported;
# load() then refuses to publish. Reader and database errors abort at once.
# Limit diagnostic detail across the entire import, not per input file.
sub _read_records
{
    my ($input, $stats, $cb) = @_;
    my $lineno = 0;
    _each_line($input, sub {
        ++$lineno;
        ++$stats->{read};
        my $line = shift;
        $line =~ s/[\r\n]+$//;
        unless ($line =~ /\S/) {
            ++$stats->{blank};
            return;
        }
        my @fields = split /\|/, $line, -1;
        my $reason;
        if (@fields != 3) {
            $reason = 'invalid field count';
        } elsif ($fields[0] !~ /\S/) {
            $reason = 'empty callsign';
        } elsif ($fields[2] !~ /\S/) {
            $reason = 'empty state/province';
        }
        if (defined $reason) {
            ++$stats->{rejected};
            ++$stats->{reasons}{$reason};
            push @{$stats->{examples}}, "$input->{name} line $lineno: $reason"
                if @{$stats->{examples}} < 20;
            return;
        }
        $cb->(@fields);          # Let storage failures propagate to load().
        ++$stats->{accepted};
        ++$stats->{empty_city} unless $fields[1] =~ /\S/;
    });
}

my $last_load_stats;

# Keep the historical load() return value ("N records" on success).
# Report only the latest attempt; do not imply that staged rows were published.
sub load_report
{
    return () unless $last_load_stats;
    my $s = $last_load_stats;
    my @out = (
        'USDB import ' . ($s->{published} ? 'completed' : 'failed (not completed)'),
        sprintf('  Lines read          : %d', $s->{read}),
        sprintf('  Records %-11s: %d', $s->{published} ? 'imported' : 'staged', $s->{accepted}),
        sprintf('  Empty city          : %d', $s->{empty_city}),
        sprintf('  Records rejected    : %d', $s->{rejected}),
        sprintf('  Empty lines         : %d', $s->{blank}),
    );
    push @out, '  SQLite integrity    : OK' if $s->{published};
    for my $reason (sort keys %{$s->{reasons}}) {
        push @out, sprintf('  Rejected (%s): %d', $reason, $s->{reasons}{$reason});
    }
    push @out, map { "  Skipped $_" } @{$s->{examples}};
    my $more = $s->{rejected} - @{$s->{examples}};
    push @out, "  $more additional rejected records (details omitted)" if $more > 0;
    return @out;
}

# Rebuild the complete database from standard CALL|CITY|STATE files.
# Input files are never removed by this implementation.
sub load
{
    my $stats = $last_load_stats = {
        read => 0, accepted => 0, empty_city => 0, rejected => 0, blank => 0,
        reasons => {}, examples => [], published => 0,
    };
    return "Need a filename" unless @_;
    my $target_dsn = _dsn();
    die "USDB: only SQLite is supported by usdbdsn" unless $target_dsn =~ /^dbi:SQLite:/i;

    my @files = @_;
    for my $f (@files) {
        return "Cannot find $f" unless -r $f;
    }

    my $path = _sqlite_path($target_dsn);
    my $tmp = "$path.new";
    unlink $tmp if -e $tmp;
    my $tdsn = _dsn_for_path($target_dsn, $tmp);
    my $h;
    my $count = 0;

    my $ok = eval {
        $h = _connect($tdsn);
        _create_schema($h);
        my ($gst, $pst);
        $h->begin_work;

        for my $ofn (@files) {
            my ($input, $err) = _open_input($ofn);
            die "$err\n" if $err;
            _read_records($input, $stats, sub {
                _add($h, \$gst, \$pst, @_);
            });
        }

        $count = $stats->{accepted};
        die "USDB: no valid records in input\n" unless $count;
        die "USDB: $stats->{rejected} invalid records; database not replaced\n"
            if $stats->{rejected};
        $h->commit;
        die "USDB: SQLite integrity_check failed for $tmp" unless _integrity_ok($h);
        $gst = $pst = undef;
        $h->disconnect;
        undef $h;
        1;
    };
    unless ($ok) {
        my $err = $@ || 'USDB rebuild failed';
        eval { $h->rollback if $h };
        eval { $h->disconnect if $h };
        unlink $tmp;
        return $err;
    }

    # SQLite handles must be closed before moving the database files.
    # Remember the active connection so any failed publication can recover it.
    my $previous_dsn = $present ? $dsn : undef;
    my $old = "$path.old";
    my $had_old = -e $path;
    my ($backed_up, $published, $backup_linked) = (0, 0, 0);
    my $backup_tmp = "$old.$$";
    my $installed = eval {
        end();
        if ($had_old) {
            # Keep the active pathname until the replacement is ready. Both
            # paths are in the same directory; fail without replacing data
            # on filesystems that cannot create a hard link.
            link $path, $backup_tmp or die "cannot link $path -> $backup_tmp $!\n";
            $backup_linked = 1;
            rename $backup_tmp, $old or die "cannot rename $backup_tmp -> $old $!\n";
            # POSIX rename may be a no-op if both names already refer to
            # the same inode (e.g. retry after a failed publication).
            if (-e $backup_tmp) {
                unlink $backup_tmp or die "cannot remove backup staging file $backup_tmp: $!\n";
            }
            $backup_linked = 0;
            $backed_up = 1;
        }
        rename $tmp, $path or die "cannot rename $tmp -> $path $!\n";
        $published = 1;
        my $candidate = _open_existing($target_dsn);
        _activate($target_dsn, $candidate);
        1;
    };
    unless ($installed) {
        my $err = $@ || 'USDB: database replacement failed';
        chomp $err;
        my $restored = 1;
        if ($backup_linked && !unlink $backup_tmp) {
            $err .= "; cannot remove backup staging file $backup_tmp: $!";
        }
        if ($backed_up && $published) {
            unless (rename $old, $path) {
                $err .= "; cannot restore $old -> $path: $!";
                $restored = 0;
            }
        } elsif ($published) {
            unless (unlink $path) {
                $err .= "; cannot remove failed replacement $path: $!";
                $restored = 0;
            }
        }
        if (-e $tmp && !unlink $tmp) {
            $err .= "; cannot remove staging file $tmp: $!";
        }
        if ($restored && defined $previous_dsn && !$present) {
            my $reopened = eval {
                my $previous = _open_existing($previous_dsn);
                _activate($previous_dsn, $previous);
                1;
            };
            unless ($reopened) {
                my $why = $@ || 'unknown error';
                chomp $why;
                $err .= "; cannot reopen previous database: $why";
            }
        }
        return $err;
    }

    $stats->{published} = 1;
    return "$count records";
}

1;
