#!/usr/bin/env python3
"""Real loopback HTTP regression test (no Mojolicious/systemd required)."""
import http.server, os, pathlib, re, socket, subprocess, sys, threading
source=pathlib.Path(sys.argv[1] if len(sys.argv)>1 else pathlib.Path(__file__).resolve().parents[2]/'dxweb-manager.pl')
code=source.read_text(); helper=re.search(r'^sub direct_http_get \{.*?^\}',code,re.M|re.S).group(0)
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200);self.send_header('Content-Type','application/json');self.end_headers();self.wfile.write(b'{"version":"2.0.20"}')
 def log_message(self,*args): pass
with http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler) as server, socket.socket() as bad_proxy:
 bad_proxy.bind(('127.0.0.1',0)) # bound but deliberately not listening
 thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
 try:
  proxy='http://127.0.0.1:'+str(bad_proxy.getsockname()[1]);url='http://127.0.0.1:'+str(server.server_port)+'/admin-version.json'
  env=dict(os.environ)
  for key in ('http_proxy','HTTP_PROXY','https_proxy','HTTPS_PROXY','all_proxy','ALL_PROXY','no_proxy','NO_PROXY'):env.pop(key,None)
  env.update(http_proxy=proxy,HTTP_PROXY=proxy)
  script='use strict; use warnings; use HTTP::Tiny; use JSON::PP;\n'+helper+'''\nmy $url=shift;
my $old=HTTP::Tiny->new(timeout=>1)->get($url);
die "old probe unexpectedly passed\\n" if $old->{success};
print "PASS: original HTTP::Tiny probe fails with an unreachable proxy ($old->{status})\\n";
my $new=direct_http_get($url);
die "new probe failed: $new->{status}\\n" unless $new->{success} && decode_json($new->{content})->{version} eq '2.0.20';
die "proxy environment changed globally\\n" unless $ENV{http_proxy};
print "PASS: new probe succeeds over real loopback HTTP, proxy environment preserved\\n";'''
  subprocess.run(['perl','-e',script,url],env=env,check=True,timeout=10)
 finally:server.shutdown();thread.join()
