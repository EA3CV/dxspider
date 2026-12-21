#
# This class is the internal subclass that does various Async connects and
# retreivals of info. Typical uses (and specific support) include http get and
# post.
# 
# This merely starts up a Msg handler (and no DXChannel) ($conn in other words)
# does the GET, parses out the result and the data and then (assuming a positive
# result and that the originating callsign is still online) punts out the data
# to the caller.
#
# It isn't designed to be very clever.
#
# Copyright (c) 2013 - Dirk Koopman G1TLH
#

package AsyncMsg;

use Msg;
use DXDebug;
use DXUtil;
use DXChannel;

use vars qw(@ISA $deftimeout);

@ISA = qw(Msg);
$deftimeout = 15;

my %outstanding;

# hide credentials carried in a URL before it is written to a trace
sub redact_url
{
	my $s = shift;
	return $s unless defined $s;
	$s =~ s/\b((?:user|username|password|passwd|pw|key|api_?key|token)=)[^;&\s]*/$1***/gi;
	$s =~ s|(://)[^/\s\@]+\@|$1***\@|g;
	return $s;
}

sub new
{
	my $pkg = shift;
	my $call = shift;
	my $handler = shift;
	my $actor = ref($call) && ($call->isa('Web::Actor') || $call->isa('Web::UserChannel')) ? $call : undef;
	
	my $conn = $pkg->SUPER::new($handler);
	$conn->{caller} = ref $call ? $call->call : $call;
	$conn->{web_actor} = $actor if $actor;

	# make it persistent
	$outstanding{$conn} = $conn;
	
	return $conn;
}

# Bind each persistent web request to the exact command and channel.
# One-shot actors and ordinary native calls retain their original semantics.
sub _bind_web_command
{
	my $conn = shift;
	my $actor = $conn->{web_actor} or return;
	return unless $actor->isa('Web::UserChannel');
	$conn->{_web_async_generation} = $actor->{_web_command_generation} || 0;
	$actor->{_async_pending}++ if $conn->_web_command_current;
}

sub _web_command_current
{
	my $conn = shift;
	my $actor = $conn->{web_actor} or return;
	return unless defined $conn->{_web_async_generation};
	return if $actor->{_disconnected} || $actor->{web_released}
		|| $actor->{web_disconnecting} || $actor->{web_credential_revoked};
	return unless $actor->{_web_command_capture};
	return unless ($actor->{_web_command_generation} || 0)
		== $conn->{_web_async_generation};
	my $current = DXChannel::get($conn->{caller});
	return unless $current && $current == $actor;
	return $actor;
}

sub _async_dxchan
{
	my $conn = shift;
	return $conn->_web_command_current if exists $conn->{_web_async_generation};
	return $conn->{web_actor} || DXChannel::get($conn->{caller});
}

sub handle_getpost
{
	my ($conn, $ua, $tx) = @_;
	return if $conn->{_asyncmsg_closed};

	# no point in going on if there is no-one wanting the output anymore
	my $dxchan = $conn->_async_dxchan;
	unless ($dxchan && !$dxchan->{_disconnected}) {
		$conn->disconnect;
		return;
	}
	
	# a failed connection or an HTTP error is reported, not shown as a result
	if (my $error = $tx->error) {
		my $what = $error->{code} ? "HTTP $error->{code} $error->{message}" : $error->{message};
		$what = 'unknown error' unless defined $what && length $what;
		$what =~ s/[\r\n]+/ /g;
		dbg("AsyncMsg: $conn->{_asstate} error: $what") if isdbg('async');
		my $prefix = $conn->{prefix} || '';
		$dxchan->send("${prefix}request failed: $what");
		$conn->disconnect;
		return;
	}

	my @lines = split qr{\r?\n}, $tx->res->body;
	
	foreach my $msg(@lines) {
		dbg("AsyncMsg: $conn->{_asstate} $msg") if isdbg('async');
		
		if (my $filter = $conn->{_asfilter}) {
			no strict 'refs';
			# this will crash if the command has been redefined and the filter is a
			# function defined there whilst the request is in flight,
			# but this isn't exactly likely in a production environment.
			unless (eval { $filter->($conn, $msg, $dxchan); 1 }) {
				my $err = $@;
				$err =~ s/[\r\n]+/ /g;
				dbg("AsyncMsg: $conn->{_asstate} filter failed: $err");
				$dxchan->send(($conn->{prefix} || '') . 'request failed: filter error');
				$conn->disconnect;
				return;
			}
		} else {
			my $prefix = $conn->{prefix} || '';
			$dxchan->send("$prefix$msg");
		}
	}
	
	$conn->disconnect;
}

# This does a http get on a path on a host and
# returns the result (through an optional filter)
#
# expects to be called something like from a cmd.pl file:
#
# AsyncMsg->get($self, <host>, <path>, [<key=>value>...]
# 
# Standard key => value pairs are:
#
# filter => CODE ref (e.g. sub { ... })
# prefix => <string>                 prefix output with this string
# port => <number>                   HTTP port (default 80)
#
# Anything else is taken and sent as (extra) http header stuff e.g:
#
# 'User-Agent' => qq{DXSpider;$main::version;$main::build;$^O}
# 'Content-Type' => q{text/xml; charset=utf-8}
# 'Content-Length' => $lth
#
# Host: is always set to the name of the host (unless overridden)
# User-Agent: is set to default above (unless overridden)
#
sub _getpost
{
	my $pkg = shift;
	my $sort = shift;
	my $call = shift;
	my $host = shift;
	my $path = shift;
	my %args = @_;
	

	my $conn = $pkg->new($call);
	if ($conn->{web_actor}) {
		if ($conn->{web_actor}->isa('Web::UserChannel')) {
			$conn->_bind_web_command;
			unless ($conn->_web_command_current) {
				$conn->disconnect;
				return undef;
			}
		} else {
			$conn->{web_actor}{_async_pending}++;
		}
	}
	$conn->{_asargs} = [@_];
	$conn->{_asstate} = 'waitreply';
	$conn->{_asfilter} = delete $args{filter} if exists $args{filter};
	$conn->{prefix} = delete $args{prefix} if exists $args{prefix};
	$conn->{prefix} ||= '';
	$conn->{on_disconnect} = delete $args{on_disc} || delete $args{on_disconnect};
	$conn->{path} = $path;
	$conn->{host} = $conn->{peerhost} = $host;
	$conn->{port} = $conn->{peerport} = delete $args{port} || 80;
	$conn->{sort} = 'outgoing';
	$conn->{_assort} = $sort;
	$conn->{csort} = 'http';

	my $data = delete $args{data};

	my $ua =  Mojo::UserAgent->new;
	my $s;
	$s .= $host;
	$s .= ":$conn->{port}" unless $conn->{port} == 80;
	$s .= $path;
	dbg("AsyncMsg: $sort " . redact_url($s)) if isdbg('async');
	
	my $tx = $ua->build_tx($sort => $s);
	$ua->on(error => sub { $conn->_error(@_); });
#	$tx->on(error => sub { $conn->_error(@_); });
#	$tx->on(finish => sub { $conn->disconnect; });

	$ua->on(start => sub {
				my ($ua, $tx) = @_;
				while (my ($k, $v) = each %args) {
					dbg("AsyncMsg: attaching header $k: $v") if isdbg('async');
					$tx->req->headers->header($k => $v);
				}
				if (defined $data) {
					dbg("AsyncMsg: body ='$data'") if isdbg('async'); 
					$tx->req->body($data);
				}
			});
	

	$ua->start($tx => sub { $conn->handle_getpost(@_) }); 

	
	$conn->{mojo} = $ua;
	return $conn if $tx;

	$conn->disconnect;
	return undef;
}

sub _dxchan_send
{
	my $conn = shift;
	my $msg = shift;
	my $dxchan = $conn->_async_dxchan;
	$dxchan->send($msg) if $dxchan && !$dxchan->{_disconnected};
}

sub _error
{
	my ($conn, $ua, $err) = @_;
	return if $conn->{_asyncmsg_closed};
	$err = "HTTP request failed" unless defined $err && length $err;
	dbg(redact_url("AsyncMsg: $conn->{host}:$conn->{port} path $conn->{path} error $err")) if isdbg('async');
	$conn->_dxchan_send("$conn->{prefix}$err");
	$conn->disconnect;
}
	
sub get
{
	my $pkg = shift;
	_getpost($pkg, "GET", @_);
}

sub post
{
	my $pkg = shift;
	_getpost($pkg, "POST", @_);
}

# do a raw connection
#
# Async->raw($self, <host>, <port>, [handler => CODE ref], [prefix => <string>]);
#
# With no handler defined, everything sent by the connection will be sent to
# the caller.
#
# One can send stuff out on the connection by doing a standard "$conn->send_later(...)" 
# inside the (custom) handler.

sub raw
{
	my $pkg = shift;
	my $call = shift;
	my $host = shift;
	my $port = shift;

	my %args = @_;

	my $handler = delete $args{handler} || \&handle_raw;
	
	my $conn = $pkg->new($call, $handler);
	if ($conn->{web_actor} && $conn->{web_actor}->isa('Web::UserChannel')) {
		$conn->_bind_web_command;
		unless ($conn->_web_command_current) {
			$conn->disconnect;
			return undef;
		}
		$conn->{rproc} = sub {
			my $c = shift;
			return if $c->{_asyncmsg_closed};
			unless ($c->_web_command_current) {
				$c->disconnect;
				return;
			}
			return $handler->($c, @_);
		};
	}
	$conn->{prefix} = delete $args{prefix} if exists $args{prefix};
	$conn->{prefix} ||= '';
	$conn->{on_disconnect} = delete $args{on_disc} || delete $args{on_disconnect};
	my $r = $conn->connect($host, $port, on_connect => \&_on_raw_connect);
	unless ($r) {
		$conn->disconnect if exists $conn->{_web_async_generation};
		return undef;
	}
	return $conn;
}

# 
# simple raw handler
#
# Just outputs everything
#
sub handle_raw
{
	my $conn = shift;
	my $msg = shift;

	# no point in going on if there is no-one wanting the output anymore
	my $dxchan = exists $conn->{_web_async_generation}
		? $conn->_web_command_current : DXChannel::get($conn->{caller});
	unless ($dxchan) {
		$conn->disconnect;
		return;
	}

	# send out the data
	$dxchan->send("$conn->{prefix}$msg");
}


sub _on_raw_connect
{
	my $conn = shift;
	my $handle = shift;
	dbg("AsyncMsg: Connected $conn->{cnum} to $conn->{host}:$conn->{port}") if isdbg('async');
}

sub _on_error
{
	my $conn = shift;
	my $msg = shift;
	dbg("AsyncMsg: ***Connect $conn->{cnum} Failed to $conn->{host}:$conn->{port} $!") if isdbg('async');	
}

sub connect
{
	my $conn = shift;
	my $host = shift;
	my $port = shift;
	
	# start a connection
	my $r = $conn->SUPER::connect($host, $port, @_);

	return $r;
}

sub disconnect
{
	my $conn = shift;
	return if $conn->{_asyncmsg_closed}++;
	my $guarded = exists $conn->{_web_async_generation};
	my $actor = $conn->{web_actor};
	delete $conn->{web_actor} unless $guarded;

	if (my $ondisc = $conn->{on_disconnect}) {
		my $dxchan = $guarded ? $conn->_web_command_current : DXChannel::get($conn->{caller});
		if ($dxchan) {
			no strict 'refs';
			if ($guarded) {
				# A failing web callback must not strand the pending counter.
				my $ok = eval { $ondisc->($conn, $dxchan); 1 };
				$dxchan->send('Asynchronous callback failed') if !$ok && $conn->_web_command_current;
			} else {
				$ondisc->($conn, $dxchan);
			}
			delete $conn->{on_disconnect};
		}
	}
	delete $conn->{on_disconnect} if $guarded;
	delete $conn->{mojo};
	delete $outstanding{$conn};
	my $finish = $actor && (!$guarded || $conn->_web_command_current);
	delete $conn->{web_actor};
	$conn->SUPER::disconnect;
	$actor->_async_finished if $finish;
}

sub _send_later
{
	my $conn = shift;
	my $m = shift;
	
	if (isdbg('async')) {
		my $s = $m;
		$s =~ s/([\%\x00-\x1f\x7f-\xff])/sprintf("%%%02X", ord($1))/eg;
		dbg("AsyncMsg: send $s");
	}
	$conn->send_later($m);
}

sub DESTROY
{
	my $conn = shift;
	delete $outstanding{$conn};
	$conn->SUPER::DESTROY;
}

1;

