#!/usr/bin/env perl
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;

# Extract the exact production route, not a copied implementation.
my $mock_only = @ARGV && $ARGV[0] eq "--mock-only" ? shift(@ARGV) : 0;
my $path = shift // "$FindBin::Bin/../../../dxweb-admin/admin.pl";
open my $fh, '<', $path or die "$path: $!";
my $src = do { local $/; <$fh> }; close $fh;
my ($route) = $src =~ /(^get '\/software-versions\.json' => sub\(\$c\) \{.*?^\};)/ms;
my ($reader) = $src =~ /(^sub read_installed_release\(\$path\) \{.*?^\})/ms;
die 'Production route not found' unless defined $route && defined $reader;

{ package Local::UA;
  sub get { my ($self,$url,$cb)=@_; $self->{url}=$url; $self->{cb}=$cb; }
  sub complete { my ($self,$tx)=@_; delete($self->{cb})->($self,$tx); }
  package Local::Tx;
  sub result { die "Connection refused" unless $_[0]{success}; $_[0]{response} }
  package Local::Response;
  sub is_success { !$_[0]{redirect} && !$_[0]{http_error} }
  sub json { die 'Malformed JSON' if $_[0]{throws}; $_[0]{data} }
  package Local::Controller;
  sub render_later { $_[0]{later}++ }
  sub res { $_[0] }
  sub headers { $_[0] }
  sub cache_control { $_[0]{cache}=$_[1] }
  sub render { my ($self,%arg)=@_; $self->{renders}++; $self->{json}=$arg{json} }
}
my $root=tempdir(CLEANUP=>1);
make_path("$root/dxweb-admin", "$root/dxweb");
sub write_version { my ($p,$v)=@_; open my $f,'>',$p or die $!; print {$f} "$v\n"; close $f or die $!; }
write_version("$root/dxweb-admin/VERSION",'2.0.22');
write_version("$root/dxweb/VERSION",'4.0.7');
local $FindBin::Bin="$root/dxweb-admin";
local $ENV{DXWEB_CLIENT_SCHEME}='http';
local $ENV{DXWEB_CLIENT_HOST}='127.0.0.1';
my $ADMIN_VERSION='2.0.22';
my $DXWEB_CLIENT_PORT=7380;
my $software_version_ua=bless {},'Local::UA';
my %routes;
sub get { my ($name,$cb)=@_; $routes{$name}=$cb; }
eval "$reader\n$route\n1;" or die $@;
my @cases=(
 ['connection refused',0,undef,0,undef],
 ['request timeout',0,undef,0,undef],
 ['HTTP 503',1,undef,0,undef,0,1],
 ['HTTP 200 valid version',1,{running=>'4.0.7'},0,'4.0.7'],
 ['HTTP 302 with version payload',1,{running=>'4.0.7'},0,undef,1],
 ['HTTP 200 invalid JSON (undef)',1,undef,0,undef],
 ['HTTP 200 JSON decoder exception',1,undef,1,undef],
 ['HTTP 200 JSON array',1,[],0,undef],
 ['HTTP 200 missing running',1,{},0,undef],
 ['HTTP 200 null running',1,{running=>undef},0,undef],
 ['HTTP 200 invalid running',1,{running=>'bogus'},0,undef],
 ['HTTP 200 reference running',1,{running=>[]},0,undef],
 ['HTTP 200 newer running',1,{running=>'4.0.8'},0,'4.0.8'],
);
for my $case (@cases) {
 my ($name,$success,$data,$throws,$expected,$redirect,$http_error)=@$case;
 subtest $name => sub {
  my $c=bless {},'Local::Controller';
  my $res=bless {data=>$data,throws=>$throws,redirect=>$redirect,http_error=>$http_error},'Local::Response';
  my $tx=bless {success=>$success,response=>$res},'Local::Tx';
  $routes{'/software-versions.json'}->($c);
  is($c->{later},1,'deferred response');
  is($c->{renders}//0,0,'no early render');
  is($software_version_ua->{url},'http://127.0.0.1:7380/software-version.json','correct peer URL');
  my $ok=eval { $software_version_ua->complete($tx); 1 };
  ok($ok,'callback does not throw') or diag $@;
  is($c->{renders},1,'exactly one response');
  is($c->{cache},'no-store','cache disabled');
  is_deeply($c->{json},{admin=>{running=>'2.0.22',installed=>'2.0.22'},dxweb=>{running=>$expected,installed=>'4.0.7'}},'JSON contract preserved');
 };
}
subtest 'no DXWeb VERSION file' => sub {
 unlink "$root/dxweb/VERSION" or die $!;
 my $c=bless {},'Local::Controller';
 $routes{'/software-versions.json'}->($c);
 $software_version_ua->complete(bless {success=>0},'Local::Tx');
 is_deeply($c->{json},{admin=>{running=>'2.0.22',installed=>'2.0.22'},dxweb=>{running=>undef,installed=>undef}},'missing app represented by null values');
};
# The mock deliberately has no success() method. Also exercise the actual
# installed Mojo classes, without mocking their response/error API.
unless ($mock_only) {
 require Mojolicious;
 require Mojo::Transaction::HTTP;
 diag "Mojolicious $Mojolicious::VERSION (real transaction objects)";
 write_version("$root/dxweb/VERSION",'4.0.7');
 my @real = (
  ['connection refused',undef,undef,'Connection refused',undef],
  ['request timeout',undef,undef,'Request timeout',undef],
  ['HTTP 503',503,'{"running":"4.0.7"}',undef,undef],
  ['HTTP 302',302,'{"running":"4.0.7"}',undef,undef],
  ['valid JSON',200,'{"running":"4.0.7"}',undef,'4.0.7'],
  ['malformed JSON',200,'{invalid',undef,undef],
  ['wrong shape',200,'[]',undef,undef],
  ['invalid version',200,'{"running":[]}',undef,undef],
 );
 for my $case (@real) {
  my ($name,$code,$body,$error,$expected)=@$case;
  subtest "real Mojo: $name" => sub {
   my $tx=Mojo::Transaction::HTTP->new;
   if (defined $error) {
    $tx->res->error({message=>$error});
    my $ok=eval { $tx->result; 1 };
    ok(!$ok,'actual Mojo result throws on transport error');
   } else {
    $tx->res->code($code);
    $tx->res->headers->content_type('application/json');
    $tx->res->body($body);
   }
   my $c=bless {},'Local::Controller';
   $routes{'/software-versions.json'}->($c);
   my $ok=eval { $software_version_ua->complete($tx); 1 };
   ok($ok,'callback does not throw') or diag $@;
   is($c->{renders},1,'exactly one response');
   is($c->{cache},'no-store','cache disabled');
   is_deeply($c->{json},{admin=>{running=>'2.0.22',installed=>'2.0.22'},dxweb=>{running=>$expected,installed=>'4.0.7'}},'JSON contract preserved');
  };
 }
} else { diag 'Mock-only mode: real Mojolicious tests NOT executed'; }
done_testing;
