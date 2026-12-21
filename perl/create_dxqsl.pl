#!/usr/bin/env perl
#
# Implement a 'GO' database list
#
# Copyright (c) 2003 Dirk Koopman G1TLH
#
#
#

# search local then perl directories
BEGIN {
	use vars qw($root);
	
	# root of directory tree for this system
	$root = "/spider"; 
	$root = $ENV{'DXSPIDER_ROOT'} if $ENV{'DXSPIDER_ROOT'};
	
	unshift @INC, "$root/perl";	# this IS the right way round!
	unshift @INC, "$root/local";
}

use strict;

use IO::File;
use SysVar;
use DXUtil;
use Spot;
use QSL;
use DBI;
use File::Temp qw(tempdir);
use File::Basename qw(dirname);
use File::Path qw(remove_tree);


use vars qw($end $lastyear $lastday $lasttime);

$end = 0;
$SIG{TERM} = $SIG{INT} = sub { $end++ };

$main::systime = time;

# This is an offline rebuild. Never remove the live database or legacy
# sources while reading history; construct an independent candidate first.
my $qslfn = $QSL::qslfn;
my $dsn = $main::qsldsn || "dbi:SQLite:dbname=$main::local_data/$qslfn.db";
die "QSL: only SQLite is supported by qsldsn\n" unless $dsn =~ /^dbi:SQLite:/i;
my $path = QSL::_sqlite_path($dsn);
die "QSL: rebuild requires a filesystem database\n" if $path eq ':memory:' || $path =~ /^file:/i;
my @legacy;
my %seen;
for my $entry (["$main::data/$qslfn.v1j", 'legacy-system.v1j'],
               ["$main::local_data/$qslfn.v1j", 'legacy-local.v1j']) {
    push @legacy, $entry unless $seen{$entry->[0]}++;
}

sub check_offline {
    die "QSL: rebuild target is not a regular file: $path\n"
        if -l $path || (-e $path && !-f $path);
    for my $suffix (qw(-wal -shm -journal)) {
        die "QSL: existing SQLite sidecar $path$suffix; stop the cluster and recover offline\n"
            if -e "$path$suffix" || -l "$path$suffix";
    }
    for my $entry (@legacy) {
        my $f = $entry->[0];
        die "QSL: legacy source is not a regular file: $f\n"
            if -l $f || (-e $f && !-f $f);
    }
}

check_offline();
my $work = tempdir("$qslfn-rebuild-XXXXXX", DIR => dirname($path), CLEANUP => 0);
my $candidate = "$work/candidate.db";
my $candidate_dsn = $dsn;
$candidate_dsn =~ s/(dbname=)[^;]+/$1$candidate/i or die "QSL: invalid DSN\n";
my @archived;
my $has_backup = 0;
my $ok = eval {
    {
        local $main::qsldsn = $candidate_dsn;
        QSL::init(1, 1) or die "cannot open candidate QSL file\n";
    }
    my $base = localdata("spots");
    opendir my $years, $base or die "$base: $!\n";
    my @years;
    {
        local $! = 0;
        @years = sort readdir $years;
        die "$base: readdir: $!\n" if $!;
    }
    closedir $years or die "$base: $!\n";
    foreach my $year (@years) {
        next if $year =~ /^\./;
        die "QSL: rebuild interrupted\n" if $end;
        my $baseyear = "$base/$year";
        opendir my $days, $baseyear or die "$baseyear: $!\n";
        my @days;
        {
            local $! = 0;
            @days = sort readdir $days;
            die "$baseyear: readdir: $!\n" if $!;
        }
        closedir $days or die "$baseyear: $!\n";
        foreach my $day (@days) {
            next unless $day =~ /(\d+)\.dat$/;
            die "QSL: rebuild interrupted\n" if $end;
            my $fn = "$baseyear/$day";
            die "QSL: not a regular spot file: $fn\n" unless -f $fn;
            my $f = IO::File->new($fn) or die "$fn ($!)\n";
            print "doing: $fn\n";
            QSL::begin_work() or die "QSL: begin_work failed\n";
            while (1) {
                die "QSL: rebuild interrupted\n" if $end;
                local $! = 0;
                my $line = <$f>;
                unless (defined $line) {
                    die "QSL: read failed for $fn: $!\n" if $! || $f->error;
                    last;
                }
                if ($line =~ /(QSL|VIA)/i) {
                    my ($freq, $call, $t, $comment, $by, @rest) = split /\^/, $line;
                    my $q = QSL::get($call) || QSL->new($call);
                    $q->update($comment, $t, $by);
                    $lasttime = $t;
                }
            }
            $f->close or die "QSL: close failed for $fn: $!\n";
            QSL::commit() or die "QSL: commit failed\n";
        }
    }
    die "QSL: rebuild interrupted\n" if $end;
    QSL::_check_schema($QSL::dbh, $candidate);
    die "QSL: candidate integrity_check failed\n" unless QSL::_integrity_ok($QSL::dbh);
    QSL::finish();
    for my $suffix (qw(-wal -shm -journal)) {
        die "QSL: candidate has SQLite sidecar $candidate$suffix\n"
            if -e "$candidate$suffix" || -l "$candidate$suffix";
    }
    check_offline();
    if (-e $path) {
        my @st = stat($path) or die "QSL: stat $path: $!\n";
        my @new = stat($candidate) or die "QSL: stat $candidate: $!\n";
        if ($st[4] != $new[4] || $st[5] != $new[5]) {
            chown($st[4], $st[5], $candidate) or die "QSL: chown $candidate: $!\n";
        }
        chmod($st[2] & 07777, $candidate) or die "QSL: chmod $candidate: $!\n";
        link($path, "$work/previous.db") or die "QSL: backup $path: $!\n";
        $has_backup = 1;
    }
    # The historical converter discarded legacy databases rather than merging
    # them into a spot rebuild. Archive them instead so they cannot be imported
    # again, but remain available for recovery. Roll back on publication failure.
    for my $entry (@legacy) {
        my ($from, $name) = @$entry;
        next unless -e $from;
        my $to = "$work/$name";
        rename($from, $to) or die "QSL: archive $from: $!\n";
        push @archived, [$from, $to];
        $has_backup = 1;
    }
    die "QSL: rebuild interrupted\n" if $end;
    rename($candidate, $path) or die "QSL: publish $path: $!\n";
    1;
};
unless ($ok) {
    my $err = $@ || 'QSL: rebuild failed';
    eval { QSL::finish() if $QSL::dbh };
    my @errors;
    for my $entry (reverse @archived) {
        my ($from, $to) = @$entry;
        push @errors, "QSL: restore $from from $to: $!" unless rename($to, $from);
    }
    if (@errors) {
        warn "$err\n", join("\n", @errors), "\nRecovery files retained in $work\n";
    } else {
        remove_tree($work);
        warn $err;
    }
    exit(1);
}
if ($has_backup) {
    print "Previous QSL data retained in $work\n";
} else {
    remove_tree($work);
}
exit(0);
