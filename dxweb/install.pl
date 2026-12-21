#!/usr/bin/env perl

#
# DXSpider Web installer
#
# Installs DXWeb using a staged copy and preserves the previous tree.
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#
# Date: 2026-10-15
#

use strict;
use warnings;
use File::Copy     qw(move);
use Getopt::Long   qw(GetOptions);
use File::Basename qw(dirname);
use File::Spec;
use File::Path qw(remove_tree);
use File::Temp qw(tempdir);
use Cwd        qw(abs_path);

my $dry_run = 0;
GetOptions( 'dry-run' => \$dry_run )
  or die "Usage: perl install.pl [--dry-run] [source] [destination]\n";
my $src  = shift // '.';
my $root = $ENV{DXSPIDER_ROOT}
  // abs_path( File::Spec->catdir( dirname( abs_path(__FILE__) ), '..' ) );
my $dst = shift // File::Spec->catdir( $root, 'dxweb' );

die "source missing\n"               unless -f "$src/app.pl";
die "invalid DXSpider root: $root\n" unless -d "$root/perl";

my $src_real = abs_path($src)
  or die "Cannot resolve source: $src\n";

# Read the actual version from the source tree for backup naming.
open my $version_fh, '<', "$src_real/VERSION"
  or die "Cannot read source VERSION: $!\n";
my $version = do { local $/; <$version_fh> };
die "Cannot read source VERSION: $!\n" unless defined $version;
close $version_fh or die "Cannot close source VERSION: $!\n";
$version =~ s/\r?\n\z//;
die "invalid source VERSION\n"
  unless $version =~ /\A[0-9]+(?:\.[0-9]+)+\z/;

die "destination must not be a symlink\n" if -l $dst;

my $parent      = dirname($dst);
my $parent_real = abs_path($parent)
  or die "Cannot resolve destination parent: $parent\n";

my ($name) = File::Spec->splitpath($dst);
my @parts = File::Spec->splitpath($dst);
$name = $parts[2];

die "invalid destination name\n"
  unless length($name) && $name ne '.' && $name ne '..';

$dst = File::Spec->catdir( $parent_real, $name );

my $dst_real   = abs_path($dst);
my @owner_stat = stat( -e $dst ? $dst : $parent_real )
  or die "Cannot stat destination or parent for ownership: $!\n";
my ( $target_uid, $target_gid ) = @owner_stat[ 4, 5 ];
print
"Target owner uid=$target_uid gid=$target_gid (existing destination or parent)\n";
die "source and destination are identical\n"
  if defined($dst_real) && $src_real eq $dst_real;

die "destination cannot contain source\n"
  if index( "$src_real/", "$dst/" ) == 0;

die "source cannot contain destination\n"
  if index( "$dst/", "$src_real/" ) == 0;

die "source start.pl missing\n" unless -f "$src_real/start.pl";

if ($dry_run) {
    print "Dry-run: source=$src_real destination=$dst; no changes made\n";
    exit 0;
}

my $previous = -e $dst;
my $backup;
if ($previous) {
    $backup = "$dst.pre-$version-" . time;
    die "backup already exists: $backup\n"
      if -e $backup || -l $backup;
}

my $stage = tempdir(
    '.dxweb-stage-XXXXXXXX',
    DIR     => $parent_real,
    CLEANUP => 0
);

my $staged = "$stage/dxweb";

sub cleanup_stage {
    remove_tree($stage) if -d $stage;
}

if ( system( 'cp', '-a', '--', $src_real, $staged ) != 0 ) {
    cleanup_stage();
    die "staging copy failed\n";
}

# Apply the installation identity to the STAGING TREE only, never to /spider.
# GNU chown -hR changes symlink ownership without following symlink targets.
if ( system( 'chown', '-hR', "$target_uid:$target_gid", '--', $staged ) != 0 ) {
    cleanup_stage();
    die "staged ownership normalization failed\n";
}

unless ( -f "$staged/app.pl" && -f "$staged/start.pl" ) {
    cleanup_stage();
    die "staged application incomplete\n";
}

unless ( chmod 0755, "$staged/start.pl" ) {
    cleanup_stage();
    die "chmod staged start.pl failed: $!\n";
}

if ($previous) {
    if (-e $backup || -l $backup) {
        cleanup_stage();
        die "backup already exists: $backup\n";
    }
    unless ( move( $dst, $backup ) ) {
        cleanup_stage();
        die "backup failed: $!\n";
    }
}

unless ( move( $staged, $dst ) ) {
    my $error = "$!";
    if ($previous) {
        move( $backup, $dst )
          or die "activation failed ($error); restore failed: $!\n";
    }
    cleanup_stage();
    die "activation failed: $error\n";
}

cleanup_stage();

print "Installed $dst\n";
print "Backup: " . ( $backup // 'none' ) . "\n";
