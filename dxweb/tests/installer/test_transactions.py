#!/usr/bin/env python3
"""Exercise the full manager against isolated file paths and fake service/HTTP APIs.
No host systemd, nginx, applications, or production paths are modified.
Only the copied manager's OS boundaries and sleeps are substituted.
"""
import getpass, grp, json, os, pathlib, pwd, shutil, subprocess, sys, tempfile, unittest

SOURCE = pathlib.Path(sys.argv.pop(1) if len(sys.argv)>1 else pathlib.Path(__file__).resolve().parents[2]/'dxweb-manager.pl').resolve()
MOCK = r'''#!/usr/bin/perl
use strict; use warnings; use JSON::PP; use File::Basename qw(basename);
my $root=$ENV{MOCK_ROOT}; my $f="$root/state.json";
open my $fh,'<',$f or die $!; local $/; my $d=decode_json(<$fh>); close $fh;
my @args=@ARGV; my $cmd=$args[0]; my $svc=$args[-1]; my $name=basename($0);
open my $log,'>>',"$root/calls" or die $!; print $log "$name @args\n"; close $log;
exit 0 if $name eq 'journalctl' || $name eq 'nginx';
if ($name eq 'setpriv') { shift @args while @args && $args[0] ne '--'; shift @args; exec {$args[0]} @args; die $!; }
exit 0 if $cmd eq 'daemon-reload' || $cmd eq 'reload';
if ($cmd eq 'list-jobs') { print $d->{jobs}//''; exit 0; }
$cmd=$args[1] if $cmd eq '--no-block';
my $loaded=-e "$root/etc/systemd/system/$svc" || grep {$_ eq $svc} @{$d->{external}//[]};
my $s=$d->{services}{$svc}//={state=>'inactive',enabled=>JSON::PP::false,pid=>0};
if ($cmd eq 'show') {
 if (!grep {$_ eq '--value'} @args) { print "Result=mock\n"; exit 0; }
 my ($prop)=map {/^--property=(.*)$/ ? $1 : ()} @args;
 my %p=(LoadState=>$loaded?'loaded':'not-found',ActiveState=>$s->{state},UnitFileState=>$loaded?($s->{enabled}?'enabled':'disabled'):'',MainPID=>$s->{pid},ControlPID=>0);
 print "$p{$prop}\n"; exit 0;
}
if ($cmd eq 'is-active') { exit($s->{state} eq 'active'?0:3); }
if ($cmd eq 'is-enabled') { exit($loaded && $s->{enabled}?0:1); }
if ($cmd eq 'start' || $cmd eq 'restart') { exit 5 unless $loaded; $s->{state}=$d->{fail_start}?'failed':'active'; $s->{pid}=$d->{fail_start}?0:$s->{pid}+100; }
elsif ($cmd eq 'stop') { exit 5 unless $loaded; exit 1 if $d->{fail_stop}; $s->{state}='inactive' unless $s->{state} eq 'failed';$s->{pid}=0; }
elsif ($cmd eq 'reset-failed') { $s->{state}='inactive'; }
elsif ($cmd eq 'enable') { exit 1 if !$loaded || $d->{fail_enable}; $s->{enabled}=JSON::PP::true; }
elsif ($cmd eq 'disable') { exit 1 unless $loaded; $s->{enabled}=JSON::PP::false; }
else { exit 1; }
open my $out,'>',$f or die $!; print $out encode_json($d); close $out; exit 0;
'''
HTTP = '''package HTTP::Tiny;
use strict; use warnings; use JSON::PP;
sub new { bless {}, shift }
sub get {
 my ($self,$url)=@_; my $root=$ENV{MOCK_ROOT};
 open my $log,'>>',"$root/calls" or die $!; print $log "HTTP $url\\n"; close $log;
 die 'proxy leaked' if grep {exists $ENV{$_}} qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY);
 open my $fh,'<',"$root/state.json" or die $!; local $/; my $d=decode_json(<$fh>);
 my $mode=$d->{http}//'ok';
 return {success=>0,status=>599,reason=>'Internal Exception',content=>'Connection refused (mock)'} if $mode eq 'refuse';
 return {success=>1,status=>200,content=>'invalid'} if $mode eq 'invalid';
 my $v=$mode eq 'wrong'?'9.9.9':'2.0.20';
 my $payload=$url=~/admin-version/ ? {version=>$v} : $url=~/software-versions/ ? {admin=>{running=>$v},dxweb=>{running=>$mode eq 'peer_bad'?undef:'4.0.7'}} : {running=>'4.0.7'};
 return {success=>1,status=>200,content=>encode_json($payload)};
} 1;
'''
class Transaction(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='dxweb-installer-test-'); self.addCleanup(self.tmp.cleanup); self.r=pathlib.Path(self.tmp.name)
  for p in ['etc/systemd/system','etc/nginx/sites-available','etc/nginx/sites-enabled','run/lock','backups','bin','mocklib/HTTP','spider/dxweb','spider/dxweb-admin','spider/perl']:(self.r/p).mkdir(parents=True,exist_ok=True)
  self.src=self.r/'spider'; self.alias=self.r/'alias'; self.alias.symlink_to(self.src,target_is_directory=True)
  for app,version,scripts in [('dxweb','4.0.7',['start.pl','app.pl']),('dxweb-admin','2.0.20',['admin.pl'])]:
   (self.src/app/'VERSION').write_text(version+'\n')
   for script in scripts:(self.src/app/script).write_text('use strict; use warnings; 1;\n')
  for cmd in ['systemctl','journalctl','nginx','setpriv']:
   p=self.r/'bin'/cmd;p.write_text(MOCK);p.chmod(0o755)
  (self.r/'mocklib/HTTP/Tiny.pm').write_text(HTTP)
  code=SOURCE.read_text()
  # Substitute fixed OS paths on the copy, never on the installed manager.
  for path in ['/etc/systemd/system','/etc/nginx','/run/lock']:
   code=code.replace(path,str(self.r)+path)
  code=code.replace('/usr/bin/setpriv',str(self.r/'bin/setpriv'))
  code=code.replace('unless $> == 0','unless 1')
  code=code.replace('chown $uid, $gid, $tmp or die "chown $tmp: $!";', '1; # test fixture: no chown')
  code=code.replace('sleep 1;', 'select(undef,undef,undef,0.001);')
  self.manager=self.r/'manager.pl';self.manager.write_text(code)
  self.env=dict(os.environ,PATH=str(self.r/'bin')+':'+os.environ['PATH'],PERL5LIB=str(self.r/'mocklib'),MOCK_ROOT=str(self.r),http_proxy='http://127.0.0.1:1',HTTP_PROXY='http://127.0.0.1:1')
  self.state={'services':{}};self.save()
  self.user=pwd.getpwuid(os.getuid()).pw_name; self.group=grp.getgrgid(os.getgid()).gr_name
 def save(self): (self.r/'state.json').write_text(json.dumps(self.state))
 def load(self): return json.loads((self.r/'state.json').read_text())
 def unit(self,name='dxweb-admin.service'):return self.r/'etc/systemd/system'/name
 def installed(self,active=True,enabled=True,name='dxweb-admin.service'):
  self.unit(name).write_text('OLD UNIT\n'); self.state['services'][name]={'state':'active' if active else 'inactive','enabled':enabled,'pid':42 if active else 0};self.save()
 def run_manager(self,action='install',component='admin',mode='direct',extra=()):
  args=['perl',str(self.manager),'--action',action,'--root',str(self.alias),'--components',component,'--mode',mode,'--scheme','http','--user',self.user,'--group',self.group,'--backup-dir',str(self.r/'backups')]
  if mode=='nginx': args+=['--hostname','example.test']
  if action!='plan':args+=['--apply']
  result=subprocess.run(args+list(extra),env=self.env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=45)
  return result
 def calls(self):return (self.r/'calls').read_text() if (self.r/'calls').exists() else ''
 def backup(self):return next(p for p in (self.r/'backups').iterdir() if not p.name.startswith('rollback-safety'))
 def assertOk(self,result):self.assertEqual(result.returncode,0,result.stdout)
 def assertRestored(self,result):
  self.assertNotEqual(result.returncode,0,result.stdout);self.assertIn('RECOVERY VERIFIED',result.stdout);self.assertFalse(self.unit().exists());self.assertNotIn('RECOVERY ERROR',result.stdout)
 def test_plan_no_mutation(self):
  self.assertOk(self.run_manager('plan'));self.assertFalse(self.unit().exists());self.assertFalse(list((self.r/'backups').iterdir()))
 def test_admin_only(self):
  self.assertOk(self.run_manager());self.assertIn('/admin-version.json',self.calls());self.assertNotIn('/software-versions.json',self.calls());self.assertTrue(self.load()['services']['dxweb-admin.service']['enabled']);self.assertIn(str(self.src),self.unit().read_text())
 def test_first_failure(self):
  self.state['http']='refuse';self.save();r=self.run_manager();self.assertRestored(r);self.assertIn('Connection refused',r.stdout);self.assertIn('journalctl',self.calls())
 def test_failed_process(self):
  self.state['fail_start']=True;self.save();r=self.run_manager();self.assertRestored(r);self.assertIn('reset-failed',self.calls());self.assertIn('service state=failed',r.stdout)
 def test_bad_json(self):
  self.state['http']='invalid';self.save();r=self.run_manager();self.assertRestored(r);self.assertIn('invalid JSON',r.stdout)
 def test_wrong_version(self):
  self.state['http']='wrong';self.save();r=self.run_manager();self.assertRestored(r);self.assertIn('unexpected running version',r.stdout)
 def test_enable_failure(self):
  self.state['fail_enable']=True;self.save();self.assertRestored(self.run_manager())
 def test_rollback_new(self):
  self.assertOk(self.run_manager());b=self.backup();self.assertOk(self.run_manager('rollback',extra=['--backup',str(b)]));self.assertFalse(self.unit().exists());self.assertOk(self.run_manager('rollback',extra=['--backup',str(b)]));self.assertFalse(self.unit().exists())
 def test_inactive_existing(self):
  self.installed(False,False);self.assertOk(self.run_manager());self.assertNotIn('HTTP ',self.calls());self.assertFalse(self.load()['services']['dxweb-admin.service']['enabled'])
 def test_active_existing(self):
  self.installed(True,False);self.assertOk(self.run_manager());self.assertFalse(self.load()['services']['dxweb-admin.service']['enabled']);self.assertIn('restart dxweb-admin.service',self.calls())
 def test_rollback_existing(self):
  self.installed(True,False);self.assertOk(self.run_manager());self.assertOk(self.run_manager('rollback',extra=['--backup',str(self.backup())]));self.assertEqual(self.unit().read_text(),'OLD UNIT\n');self.assertEqual(self.load()['services']['dxweb-admin.service']['state'],'active');self.assertFalse(self.load()['services']['dxweb-admin.service']['enabled'])
 def test_stop_failure_keeps_unit(self):
  self.state.update(http='refuse',fail_stop=True);self.save();r=self.run_manager();self.assertNotEqual(r.returncode,0);self.assertIn('RECOVERY ABORTED',r.stdout);self.assertTrue(self.unit().exists());self.assertTrue((self.backup()/'manifest.json').exists())
 def test_both(self):
  self.assertOk(self.run_manager(component='both'));self.assertIn('/software-versions.json',self.calls());self.assertIn('/software-version.json',self.calls());self.assertTrue(self.unit('dxweb.service').exists())
 def test_peer_bad(self):
  self.state['http']='peer_bad';self.save();r=self.run_manager(component='both');self.assertRestored(r);self.assertFalse(self.unit('dxweb.service').exists());self.assertIn('DXWeb running version unavailable',r.stdout)
 def test_admin_only_existing_peer(self):
  self.installed(name='dxweb.service');self.assertOk(self.run_manager());self.assertIn('/software-versions.json',self.calls());self.assertEqual(self.unit('dxweb.service').read_text(),'OLD UNIT\n')
 def test_nginx_admin(self):
  self.assertOk(self.run_manager(mode='nginx'));self.assertIn(':7481/admin-version.json',self.calls());self.assertTrue((self.r/'etc/nginx/sites-enabled/dxweb-installer.conf').is_symlink());self.assertOk(self.run_manager('rollback',mode='nginx',extra=['--backup',str(self.backup())]));self.assertFalse(self.unit().exists());self.assertFalse((self.r/'etc/nginx/sites-enabled/dxweb-installer.conf').is_symlink())
 def test_pending_job(self):
  self.state['jobs']='1 dxweb-admin.service start running';self.save();r=self.run_manager();self.assertNotEqual(r.returncode,0);self.assertIn('Pending systemd job',r.stdout);self.assertFalse(self.unit().exists())
 def test_external_unit(self):
  self.state['external']=['dxweb-admin.service'];self.save();r=self.run_manager();self.assertNotEqual(r.returncode,0);self.assertIn('Unsupported external unit',r.stdout);self.assertFalse(self.unit().exists())
 def test_app_compile(self):
  (self.src/'dxweb/app.pl').write_text('use NoSuchModuleForDXWebTest;');r=self.run_manager(component='dxweb');self.assertNotEqual(r.returncode,0);self.assertIn('app.pl',r.stdout);self.assertFalse(self.unit('dxweb.service').exists())
if __name__=='__main__': unittest.main(verbosity=2)
