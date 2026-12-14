#
# A light shim over Mojo::IOLoop::Subprocess (or Mojo::IOLoop::ForkCall, if we need to go back to that)
#
# But we stop using Storable!
#

package DXSubprocess;

use DXUtil;
use DXDebug;
use DXLog;
use Mojo::IOLoop;
use	Mojo::IOLoop::Subprocess;
use JSON;

our @ISA = qw(Mojo::IOLoop::Subprocess);

sub new
{
	my $pkg = shift;
	my $class = ref $pkg || __PACKAGE__;
	my $ref = Mojo::IOLoop::Subprocess->new->serialize(\&freeze)->deserialize(\&thaw);
	return bless $ref, $class;
}

sub freeze
{
    my $j = shift;
    unless (ref($j) eq 'ARRAY' && @$j) {
        return encode_json(['DXSubprocess: invalid serialization envelope']);
    }
    my $r = eval { encode_json($j) };
    if ($@) {
        my $err = "$@";
        LogDbg('DXUser', "DXSubprocess::freeze: json error: $err");
        return encode_json([$err]);
    }
    return $r;
}

sub thaw
{
    my $j = shift;
    return ['DXSubprocess: empty serialization envelope'] unless defined($j) && length($j);
    my $r = eval { decode_json($j) };
    if ($@) {
        my $err = "$@";
        LogDbg('DXUser', "DXSubprocess::thaw: json error: $err");
        return [$err];
    }
    return ['DXSubprocess: invalid serialization envelope'] unless ref($r) eq 'ARRAY' && @$r;
    return $r;
}
1;
