#!/usr/bin/env perl

#
# DXSpider Web - Test script
#
# Copyright (c) 2026 Dirk Koopman G1TLH
#

use strict;
use warnings;
use File::Temp qw(tempdir);
use File::Spec;
use Test::More;
use Time::HiRes ();

my $source = shift @ARGV
  or die "Usage: perl tests/test_bounded_stop.pl dxweb/dxweb-manager.pl\n";
open my $in, '<', $source or die "$source: $!";
my $code = do { local $/; <$in> };
# Load the shared helper block without executing the command-line installer.
my ($sub) = $code =~ /(# Service operations shared.*?)(?=^my %o\s*=)/ms;
die 'service helper block not found' unless $sub;
my $dir  = tempdir( CLEANUP => 1 );
my $mock = File::Spec->catfile( $dir, 'systemctl' );
open my $out, '>', $mock or die $!;
print $out <<'MOCK';
#!/usr/bin/env perl
use strict;
use warnings;
my @args=@ARGV;
if (@args >= 2 && $args[0] eq '--no-block' && $args[1] eq 'stop') { exit(($ENV{MOCK_STOP_RC}//0)); }
if (@args && $args[0] eq 'show') { print(($args[1] =~ /LoadState/ ? 'loaded' : ($ENV{MOCK_STATE}//'inactive'))."\n"); exit 0; }
if (@args && $args[0] eq 'list-jobs') { print(($ENV{MOCK_JOBS}//'')); exit 0; }
exit 1;
MOCK
close $out;
chmod 0755, $mock or die $!;
local $ENV{PATH} = "$dir:$ENV{PATH}";
my $ok = eval "$sub; 1";
die $@ unless $ok;
{
    local $ENV{MOCK_STATE} = 'inactive';
    local $ENV{MOCK_JOBS}  = '';
    ok( stop_service_bounded( 'dxweb-admin.service', 1 ),
        'inactive with no job accepted' );
}
{
    local $ENV{MOCK_STATE} = 'failed';
    ok( !stop_service_bounded( 'dxweb-admin.service', 1 ), 'failed rejected' );
}
{
    local $ENV{MOCK_STATE} = 'active';
    ok( !stop_service_bounded( 'dxweb-admin.service', 1 ),
        'active timeout rejected' );
}
{
    local $ENV{MOCK_STATE} = 'inactive';
    local $ENV{MOCK_JOBS}  = '1 dxweb-admin.service stop running';
    ok( !stop_service_bounded( 'dxweb-admin.service', 1 ),
        'pending stop job rejected' );
}
{
    local $ENV{MOCK_STOP_RC} = 1;
    local $ENV{MOCK_STATE} = 'active';
    ok( !stop_service_bounded( 'dxweb-admin.service', 1 ),
        'failed stop request rejected' );
}
done_testing();
