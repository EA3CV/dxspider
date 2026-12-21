#
# Polled Timer handling
#
# This uses callbacks. BE CAREFUL!!!!
#
#
#
# Copyright (c) 2001 Dirk Koopman G1TLH
#

package DXTimer;

use Mojo::IOLoop;

use vars qw(@timerchain $notimers $lasttime);
use DXDebug;

@timerchain = ();
$notimers = 0;

$lasttime = 0;

sub new
{
    my ($pkg, $time, $proc, $recur) = @_;
	my $obj = ref($pkg);
	my $class = $obj || $pkg;
	my $self = bless { t=>$time + $main::systime, proc=>$proc }, $class;
	$self->{interval} = $time if $recur;
	push @timerchain, $self;
	$notimers = @timerchain;
	dbg("Timer created (notimers: $notimers)") if isdbg('connll');
	return $self;
}

sub del
{
	my $self = shift;
	delete $self->{proc};
	@timerchain = grep {$_ != $self} @timerchain;
	$notimers = @timerchain;
	dbg("Timer deleted (notimers: $notimers)") if isdbg('connll');
}

sub handler
{
	my $now = $main::systime;

	return unless $now != $lasttime;

	# Callbacks may delete timers or add new ones. Walk a snapshot so that
	# deleting an entry cannot skip the next timer in the chain.
	my @pending = @timerchain;
	foreach my $t (@pending) {
		next unless $t->{proc} && $now >= $t->{t};
		my $proc = $t->{proc};
		if (exists $t->{interval}) {
			_call($proc);
			$t->{t} = $now + $t->{interval} if $t->{proc};
		} else {
			# Retire one-shot timers before invoking their callback, even
			# if it disconnects a connection or throws an exception.
			$t->del;
			_call($proc);
		}
	}

	$lasttime = $now;
}

# A die in one callback must not stop the other timers. It is always logged;
# confess and croak exit the program and are not caught here.
sub _call
{
	my $proc = shift;
	local $@;
	unless (eval { &$proc(); 1 }) {
		dbg("DXTimer: callback failed: $@");
	}
}

sub DESTROY
{
	dbg("timer destroyed ($DXTimer::notimers)") if isdbg('connll');
}
1;
