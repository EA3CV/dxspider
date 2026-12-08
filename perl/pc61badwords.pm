#
# Test incoming PC61 comments for badwords in existing chan debug logs.
# Use the installed BadWords engine, not a separate matching algorithm.
#

use strict;

package main;

my ($ready, $count, $matched, $invalid, $escaped) = (0, 0, 0, 0, 0);
my (%spotters, %rules, %spotter_rules);

sub init
{
    return if $ready;
    require BadWords;
    die "BadWords v0.35 required (found $BadWords::VERSION)\n"
        unless $BadWords::VERSION eq '0.35';
    my @status = BadWords::init();
    die "BadWords initialization failed: @status\n"
        unless grep { $_ eq 'filter: ACTIVE' } @status;
    die "BadWords: no active rules\n"
        unless grep { /^active_rules: [1-9]\d*$/ } @status;
    $ready = 1;
}

# grepdbg calls begin(), not init(), for each selected day.
sub begin
{
    init();
}

sub handle
{
    my $line = shift;
    return unless $line =~ /^(\d+)\^\([^)]*\) (?:<- )?I ([-\w]+)(?::\d+)? (PC61\^.*)$/;
    my ($time, $peer, $packet) = ($1, $2, $3);
    init();
    ++$count;
    chomp $packet;
    my @p = split /\^/, $packet, -1;
    unless (@p >= 10 && $p[9] =~ /^H\d+$/) { ++$invalid; return }
    my $text = $p[5];
    # DXDebug escapes non-ASCII and control octets as %HH. Literal
    # sequences of that form cannot be distinguished in historical logs.
    ++$escaped if $text =~ s/%([89A-F][0-9A-F]|0[0-8B-F]|1[0-9A-F]|7F)/chr(hex($1))/ge;
    my $evidence;
    my $deferred;
    my @bad = BadWords::check($text, \$deferred, \$evidence);
    return unless @bad;
    ++$matched;
    ++$spotters{$p[6]};
    my %seen;
    my @words = map { $_->{rule} } @{$evidence || []};
    @words = @bad unless @words;
    for my $word (grep { !$seen{$_}++ } @words) {
        ++$rules{$word};
        ++$spotter_rules{$p[6]}{$word};
    }
    my $rule = join(', ', map { $_->{rule} . ' [' . $_->{kind} . ']' } @{$evidence || []});
    $rule ||= join(', ', @bad);
    printf "%s Spotter: %s DX: %s Origin: %s IP: %s Peer: %s Badwords: %s Comment: %s\n",
        scalar(gmtime($time)), @p[6,2,7,8], $peer, bw_printable($rule), bw_printable($text);
}

sub bw_printable
{
    my $s = shift;
    $s =~ s/([\x00-\x1f\x7f-\x9f])/sprintf('\\x%02X',ord($1))/ge;
    return $s;
}

sub end
{
    # grepdbg invokes end() for every day; retain cumulative counters.
}

sub total
{
    init();
    my @status = BadWords::status_lines();
    die "BadWords matching errors: @status\n" unless grep { $_ eq 'match_errors: 0' } @status;
    printf "\nTotals: PC61 records read: %d  matched: %d  spotters: %d  rules: %d  invalid: %d  escaped comments: %d\n",
        $count, $matched, scalar keys %spotters, scalar keys %rules, $invalid, $escaped;
    print "\nMatches by word:\n";
    for my $word (sort { $rules{$b} <=> $rules{$a} || $a cmp $b } keys %rules) {
        printf "  %6d  %s\n", $rules{$word}, bw_printable($word);
    }
    print "\nMatches by spotter:\n";
    for my $spotter (sort { $spotters{$b} <=> $spotters{$a} || $a cmp $b } keys %spotters) {
        my $words = $spotter_rules{$spotter};
        my @words = sort { $words->{$b} <=> $words->{$a} || $a cmp $b } keys %$words;
        printf "  %6d  %-10s %s\n", $spotters{$spotter}, $spotter,
            join(', ', map { bw_printable($_) . '(' . $words->{$_} . ')' } @words);
    }
}

1;
