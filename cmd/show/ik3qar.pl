#
# Query the IK3QAR Database server for a callsign
#
# from an idea by Paolo,IK3QAR and Leo,IZ5FSA
#
# $Id$
#

sub handle
{
	my ($self, $line) = @_;
	my $op;
	my $call = $self->call;
	my @out;

	return (1, $self->msg('e24')) unless $Internet::allow;
	return (1, "SHOW/IK3QAR <callsign>\n  e.g. SH/IK3QAR II5I, SH/IK3QAR V51AS\n") unless $line;

	my $target = $Internet::ik3qar_url;
	my $url = "https://" . $target;

	$line = uc $line;
	dbg("IK3QAR: call = $line") if isdbg('ik3qar');
	require Mojo::Util;
	my ($qcall, $qnode, $qpw, $quser) = map { Mojo::Util::url_escape($_ // '') }
		$line, $main::mycall, $Internet::ik3qar_pw, $call;
	$op="call=$qcall\&node=$qnode\&passwd=$qpw\&user=$quser";
	my $path = "/manager/dxc/dxcluster.php?$op";
	dbg("IK3QAR: url=" . AsyncMsg::redact_url($path)) if isdbg('ik3qar');
	Log('call', "$call: SH/IK3QAR $line");
	
	my $r = AsyncMsg->get($self, $url, $path, prefix=>'qar> ',
						  'User-Agent' => "DxSpider;$main::version;$main::build;$^O;$main::mycall;$call");
	if ($r) {
		push @out, $self->msg('m21', "show/ik3qar");
	} else {
		push @out, $self->msg('e18', 'Open(IK3QAR.it)');
	}
 
	return (1, @out);
}
