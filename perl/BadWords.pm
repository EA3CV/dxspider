#
# BadWords.pm
#
# Internal matching engine.
#
# Copyright (c) - 1998-2026 Dirk Koopman G1TLH
#

package BadWords::Engine;

use strict;
use warnings;
use Encode qw(decode FB_CROAK LEAVE_SRC);
use Config;
use DXUtil ();
our $VERSION = '0.41';

# Mixed alphanumeric primary spellings retain their exact identity.
# They are deliberately exact-only: do not infer an intended letter.
# Compound rules are literal identities; no user-supplied regex or spaces.
# Limit the stored syntax, not the punctuation accepted in incoming text.

sub _compound { $_[0]             =~ /[^A-Z0-9]/i }
sub _compact  { my $w = shift; $w =~ s/[^A-Z0-9]//gi; return $w }

sub valid_rule {
    my ($w) = @_;
    return 0
      unless defined($w)
      && !ref($w)
      && length($w) >= 3
      && length($w) <= 32
      && $w =~ /[A-Za-z]/;
    return 1 if $w     =~ /\A[A-Za-z0-9]+\z/;
    return 0 unless $w =~ /\A[A-Za-z0-9]+(?:[.,;:_\/+\-]+[A-Za-z0-9]+)+\z/;
    my $c = _compact($w);
    return
      length($c) >= 3 && ( $c =~ /[0-9]/ || length( _canon( uc $c ) ) >= 5 );
}

# Short alphabetic rules require evidence of distortion. Numeric rules
# retain exact identity. No per-word exceptions.
sub _guarded_short { $_[0] =~ /\A[A-Z]+\z/ && length( _canon( $_[0] ) ) < 5 }

sub approximate_rule {
    valid_rule( $_[0] )
      && $_[0] !~ /[0-9]/
      && ( _guarded_short( uc $_[0] )
        || length( _canon( uc _compact( $_[0] ) ) ) >= 5 );
}

sub _short_evidence {
    my ($fragment) = @_;

    # Numeric-only input must never become a short word. Mixed digits are
    # intentionally guarded: e.g. K1LL can be an ordinary callsign.
    return 0 unless $fragment =~ /[A-Z]/;

    # A short match must not reinterpret a decimal technical assignment.
    return 0 if $fragment =~ /\A[A-Z]{1,3}\s*=\s*[+-]?[0-9]+[.,][0-9]+\z/;
    return 1 if $fragment =~ /([A-Z0-9])\1{2,}/;
    my $n = () = $fragment =~ /(?<=[A-Z0-9])[^A-Z0-9\s]+(?=[A-Z0-9])/g;
    return 1 if $n >= 2;
    return 0 if $fragment =~ /[0-9]/;
    return 1 if $n;

    # Isolated letter spelling is different from concatenating two words.
    return 1 if $fragment =~ /\A[A-Z](?:\s+[A-Z]){2,}\z/;

    # A duplicated character is a weak but useful signal for alphabetic
    # short rules. Literal identities still take precedence.
    return $fragment =~ /([A-Z])\1/ ? 1 : 0 if $fragment !~ /\s/;
    return 0;
}

# Bounded whitespace policy. A and I are standalone English words, not
# arbitrary letter fragments. Do not join them to an ordinary adjacent
# word without distortion. Adjacent double letters qualify as evidence.
# Fully spelled singleton sequences still work.

sub _join_tokens {
    my ( $s, $a, $end, $single, $one, $prev, $p, $raw ) = @_;
    return 0 unless defined($end) && $a - $end <= 8;
    my $gap = substr( $s, $end, $a - $end );
    return 1 if $gap !~ /\s/;

    # Evaluate complete raw alphanumeric tokens before leet substitution.
    # DXUtil provides the existing syntactic callsign test. Only whitespace
    # joins are affected; a single token and explicit exact rules are unchanged.
    my $left  = substr( $raw, $end - length($prev), length($prev) );
    my $right = substr( $raw, $a,                   length($p) );
    return 0
      if ( $left =~ /[0-9]/ && DXUtil::is_callsign($left) )
      || ( $right =~ /[0-9]/ && DXUtil::is_callsign($right) );
    return 1 if $prev =~ /([A-Z0-9])\1{1,}\z/ || $p =~ /\A([A-Z0-9])\1{1,}/;
    return 1 if $single && $one;
    return 0
      if ( $prev =~ /\A[AI]\z/ && !$one ) || ( $p =~ /\A[AI]\z/ && !$single );
    return 1 if $single || $one;
    return 0;
}
my %RUN = map { my $c = $_; $c => qr/\G(?:[^A-Z0-9]{1,2}\Q$c\E(?![A-Z0-9]))+/ }
  ( "A" .. "Z", "0" .. "9" );

sub _canon {
    my $s = shift;
    $s =~ tr/034578@$/OEASTBAS/;
    $s =~ s/([A-Z0-9])\1+/$1/g;
    return $s;
}

sub _skeleton {
    my $s = uc shift;
    $s =~ tr/034578@$1L/OEASTBASII/;
    $s =~ tr/A-Z0-9//cd;
    $s =~ tr/A-Z0-9//s;
    return $s;
}

sub _project {
    my $s = shift;
    $s =~
s/([\p{L}\p{M}\p{N}\@\$]+)/do {my $t=$1; $t =~ \/[^\x00-\x7f]\/ ? '9' x length($t) : $t}/ge;
    $s =~ s/([^\x00-\x7f])/$1 =~ \/\s\/ ? ' ' : '.'/ge;
    return $s;
}

sub _decode {
    my ($s) = @_;
    die 'expected octets, not wide characters' if $s =~ /[^\x00-\xff]/;
    return $s                                  if $s !~ /[^\x00-\x7f]/;
    return decode( 'UTF-8', $s, FB_CROAK | LEAVE_SRC );
}

sub check_utf8 {
    my ( $self, $s ) = @_;
    return $self->check_chars( _decode($s) );
}

sub matches_utf8 {
    my ( $self, $s ) = @_;
    return $self->matches_chars( _decode($s) );
}
sub _word_bits { 8 * $Config{uvsize} }

sub _one {
    my ( $s, $spec ) = @_;
    my ( $m, $accept, $root, $full, $labels ) = @$spec;
    if ( grep { _guarded_short( $_->[1] ) } @$labels ) {
        my %hit;
        _collect( _tokens($s), $spec, \%hit, 0, $s );
        return keys(%hit) ? 1 : 0;
    }
    my ( $state, $prev, $end, $single, $stable ) = ( 0, undef, undef, 0, 0 );

    # All non-ambiguous substitutions are one-to-one in character count.
    my $raw = $s;
    $s =~ tr/034578@$/OEASTBAS/;
    while ( $s =~ /([A-Z0-9]+)/g ) {
        my ( $p, $a, $b ) = ( $1, $-[0], $+[0] );
        my $same = defined($prev) && $p eq $prev;
        my $one  = $same ? $single : ( $p =~ /\A(.)\1*\z/ ? 1 : 0 );
        my $join = _join_tokens( $s, $a, $end, $single, $one, $prev, $p, $raw );
        if ( $same && $join && $stable ) { $end = $b; next; }
        my $old = $state;

        # Bit i represents consuming at least the first i letters. Each input
        # character either repeats the last letter or advances exactly one.
        $state = ( $join ? $state : 0 ) | $root;
        my $inject = $full ? 1 : 0;
        for my $ch ( split //, $p ) {
            $state =
              ( $state | ( $state << 1 ) | $inject ) & ( $m->{$ch} || 0 );
            $inject = 0;
            last unless $state;
        }
        return 1 if $state & $accept;
        $stable = $join && $state == $old;
        ( $prev, $end, $single ) = ( $p, $b, $one );
        if ( $stable && length($p) == 1 ) {

            # With the same singleton and an admissible gap the transition is
            # identical, and the accepting state was already tested above.
            my $re = $RUN{$p};
            if ( $s =~ /$re/gc ) { $end = pos($s); }
        }
    }
    return 0;
}

# Track only legal start/end positions: the first or last character of
# a complete token, respectively. A skeleton match embedded entirely in
# a larger token cannot be a directional match. Repeated characters may
# merge across token boundaries, so retain earliest start/latest end.

sub _run_bounds {
    my ($s) = @_;
    my ( @lo, @hi );
    my $last = '';
    my $sk   = '';
    while ( $s =~ /([A-Z0-9@\$]+)/g ) {
        my ( $p, $a, $b ) = ( $1, $-[0], $+[0] );
        $p =~ tr/034578@$1L/OEASTBASII/;
        $p =~ s/([A-Z0-9])\1+/$1/g;
        my $i = 0;
        my $n = length($p);
        for my $ch ( split //, $p ) {
            if ( $ch ne $last ) {
                push @lo, undef;
                push @hi, undef;
                $sk .= $ch;
                $last = $ch;
            }
            $lo[-1] = $a if !$i && !defined( $lo[-1] );
            $hi[-1] = $b if ++$i == $n;
        }
    }
    return ( $sk, \@lo, \@hi );
}

sub _tokens {
    my ($s) = @_;
    my @tok;
    my ( $end, $single, $prev );
    my $raw = $s;
    $s =~ tr/034578@$/OEASTBAS/;
    while ( $s =~ /([A-Z0-9]+)/g ) {
        my ( $p, $a, $b ) = ( $1, $-[0], $+[0] );
        my $one  = $p =~ /\A(.)\1*\z/ ? 1 : 0;
        my $join = _join_tokens( $s, $a, $end, $single, $one, $prev, $p, $raw );
        push @tok, [ $p, $a, $b, $join ];
        ( $end, $single, $prev ) = ( $b, $one, $p );
    }
    return \@tok;
}

# Given the first accepting token end, run the reversed rule exactly once.
# Starting only at that end and walking across legal gaps identifies the
# earliest legal start for the same rule and end, including ambiguity.

sub _earliest {
    my ( $tok, $i, $w ) = @_;
    my ( %m, $k );
    $k = 0;
    for my $ch ( reverse split //, $w ) { $m{$ch} |= 1 << $k++; }
    $m{'1'} = ( $m{I} || 0 ) | ( $m{L} || 0 );
    my $accept = 1 << ( $k - 1 );
    my ( $state, $inject, $start ) = ( 0, 1, undef );
    for ( my $j = $i ; $j >= 0 ; $j-- ) {
        last if $j < $i && !$tok->[ $j + 1 ][3];
        for my $ch ( reverse split //, $tok->[$j][0] ) {
            $state  = ( $state | ( $state << 1 ) | $inject ) & ( $m{$ch} || 0 );
            $inject = 0;
            last unless $state;
        }
        last unless $state;
        $start = $tok->[$j][1] if $state & $accept;
    }
    die 'internal error: reverse matcher lost accepting span'
      unless defined $start;
    return $start;
}

sub _collect {
    my ( $tok, $spec,   $out,  $base, $source ) = @_;
    my ( $m,   $accept, $root, $full, $labels ) = @$spec;
    my $remaining = $accept;
    for my $label (@$labels) {
        $remaining &= ~$label->[0] if exists $out->{ $label->[1] };
    }
    return unless $remaining;
    my $state = 0;
    for my $i ( 0 .. $#$tok ) {
        my ( $p, undef, $b, $join ) = @{ $tok->[$i] };
        $state = ( $join ? $state : 0 ) | $root;
        my $inject = $full ? 1 : 0;
        for my $ch ( split //, $p ) {
            $state =
              ( $state | ( $state << 1 ) | $inject ) & ( $m->{$ch} || 0 );
            $inject = 0;
            last unless $state;
        }
        my $hit = $state & $remaining;
        next unless $hit;
        for my $label (@$labels) {
            my ( $bit, $w ) = @$label;
            next unless $hit & $bit;
            my $start = _earliest( $tok, $i, $w );
            next
              if _guarded_short($w)
              && !_short_evidence( substr( $source, $start, $b - $start ) );
            $out->{$w} = {
                rule  => $w,
                kind  => 'normalized',
                start => $base + $start,
                end   => $base + $b
            };
            $remaining &= ~$bit;
        }
        last unless $remaining;
    }
}

# Compound prefilter: A and S are omitted to allow @ and $ to act either
# as substitutions or separators in the same message. Only candidates are
# selected here; all original letters and their minimum counts are verified.

sub _compound_key {
    my $s = shift;
    $s =~ tr/034578@$1L/OEASTBASII/;
    $s =~ tr/B-RT-Z0-9//cd;
    $s =~ tr/A-Z0-9//s;
    return $s;
}

sub _compound_mask {
    my ($w) = @_;
    my %m;
    my $i = 0;
    for my $c ( split //, $w ) { $m{$c} |= 1 << $i++ }
    $m{'1'} = ( $m{I} || 0 ) | ( $m{L} || 0 );

    # Precompute non-ambiguous substitutions, keeping @/$ optional at runtime.
    my @from = split //, q(034578@$);
    my @to   = split //, q(OEASTBAS);
    for my $i ( 0 .. $#from ) {
        $m{ $from[$i] } = $m{ $to[$i] } if exists $m{ $to[$i] };
    }
    return \%m;
}

sub _append_compound {
    my ( $c, $w ) = @_;
    ++$c->{count};
    $c->{exact_start}{ substr( $w, 0, 1 ) }{ length($w) } = 1;
    unless ( approximate_rule($w) ) { ++$c->{exact_only}; return }
    my $compact = _compact($w);
    my $k       = _compound_key($compact);
    my $n       = length($k);
    $c->{lens}{$n} = 1;
    $c->{prefix_lengths}{ substr( $k, 0, 3 ) }{$n} = 1 if $n >= 3;
    push @{ $c->{groups}{$k} },
      [
        $w,
        _compound_mask($compact),
        _compound_mask( scalar reverse $compact ),
        1 << ( length($compact) - 1 ),
        index( $w, '.' ) >= 0
      ];
}

# Complete alphanumeric boundaries; a dotted rule must not match only the
# prefix of a longer dotted hostname. Terminal punctuation is permitted.

sub _compound_start {
    my ( $s, $a, $domain ) = @_;
    return 1 unless $a;
    my $prev = substr( $s, $a - 1, 1 );
    return 0 if $prev =~ /[A-Z0-9]/;
    return 0
      if $domain
      && $a >= 2
      && $prev eq '-'
      && substr( $s, $a - 2, 1 ) =~ /[A-Z0-9]/;
    return 1;
}

sub _compound_end {
    my ( $s, $b, $domain ) = @_;
    return 0 if substr( $s, $b, 1 ) =~ /[A-Z0-9]/;
    if ( $domain && substr( $s, $b, 1 ) =~ /[.-]/ ) {
        pos($s) = $b;
        return 0 if $s =~ /\G[.-]+[A-Z0-9]/gc;
    }
    return 1;
}

sub _compound_earliest {
    my ( $s, $b, $spec )                         = @_;
    my ( undef, undef, $mask, $accept, $domain ) = @$spec;
    my ( $state, $start )                        = ( 0, undef );
    for ( my $i = $b - 1 ; $i >= 0 ; --$i ) {
        my $ch = substr( $s, $i, 1 );
        next unless $ch =~ /[A-Z0-9@\$]/;
        my $optional = $ch eq '@' || $ch eq '$';
        my $next     = ( $state | ( $state << 1 ) | ( $i == $b - 1 ? 1 : 0 ) ) &
          ( $mask->{$ch} || 0 );
        $state = $next | ( $optional ? $state : 0 );
        last unless $state;
        $start = $i
          if ( $next & $accept ) && _compound_start( $s, $i, $domain );
    }
    return $start;
}

sub _compound_verify {
    my ( $s, $spec, $evidence ) = @_;
    my ( $rule, $mask, undef, $accept, $domain ) = @$spec;
    my $state = 0;
    pos($s) = 0;
    while ( $s =~ /([A-Z0-9@\$])/g ) {
        my ( $ch, $a, $b ) = ( $1, $-[0], $+[0] );
        my $optional = $ch eq '@'   || $ch eq '$';
        my $m        = $mask->{$ch} || 0;
        my $root     = ( $m & 1 ) && _compound_start( $s, $a, $domain ) ? 1 : 0;
        my $next     = ( $state | ( $state << 1 ) | $root ) & $m;
        $state = $next | ( $optional ? $state : 0 );
        next     unless ( $next & $accept ) && _compound_end( $s, $b, $domain );
        return 1 unless $evidence;
        my $start = _compound_earliest( $s, $b, $spec );
        die 'internal error: compound reverse matcher lost accepting span'
          unless defined $start;
        return {
            rule  => $rule,
            kind  => 'normalized',
            start => $start,
            end   => $b
        };
    }
    return;
}

sub _compound_hits {
    my ( $self, $s, $out, $text, $shared ) = @_;
    my $c = $self->{compound};
    return 0 unless $c->{count};

   # Prefilter before looking for literal spans. An eligible exact match
   # necessarily has a candidate key; exact-only identities need their own scan.
    my %keys;
    if ( %{ $c->{groups} } ) {
        my $sk;
        if ( defined $shared ) {
            $sk = $shared;
            $sk =~ tr/A-Z0-9//s if $sk =~ tr/AS//d;
        }
        else { $sk = _compound_key($s) }
        my $n = length($sk);
        my $g = $c->{groups};
        if ( keys(%$g) <= 4 ) {
            for my $k ( keys %$g ) { $keys{$k} = 1 if index( $sk, $k ) >= 0 }
        }
        else {
            $keys{''} = 1 if exists $g->{''};
            my $p = $c->{prefix_lengths};
            my ( $one, $two ) = @{ $c->{lens} }{ 1, 2 };
            for ( my $i = 0 ; $i < $n ; ++$i ) {
                if ($one) {
                    my $k = substr( $sk, $i, 1 );
                    $keys{$k} = 1 if exists $g->{$k};
                }
                if ( $two && $i + 2 <= $n ) {
                    my $k = substr( $sk, $i, 2 );
                    $keys{$k} = 1 if exists $g->{$k};
                }
                if ( $i + 3 <= $n && ( my $l = $p->{ substr( $sk, $i, 3 ) } ) )
                {
                    for my $len ( keys %$l ) {
                        next if $i + $len > $n;
                        my $k = substr( $sk, $i, $len );
                        $keys{$k} = 1 if exists $g->{$k};
                    }
                }
            }
        }
    }
    return 0 unless %keys || $c->{exact_only};

    # A handful of candidate rules can be searched directly with index().
    # The old literal scan remains the fallback for exact-only rules or broad
    # candidate sets. A verified exact hit still takes priority over evidence.

    my @specs;
    my $direct = !$c->{exact_only};
    if ($direct) {
        for my $k ( keys %keys ) {
            my $g = $c->{groups}{$k};
            if ( @specs + @$g > 4 ) { $direct = 0; last }
            push @specs, @$g;
        }
    }
    if ($direct) {
        for my $spec (@specs) {
            my ( $w, undef, undef, undef, $domain ) = @$spec;
            my $n = length($w);
            my $a = -1;
            while ( ( $a = index( $s, $w, $a + 1 ) ) >= 0 ) {
                next
                  unless _compound_start( $s, $a, $domain )
                  && _compound_end( $s, $a + $n, $domain )
                  && uc( substr( $text, $a, $n ) ) eq $w;
                return 1 unless $out;
                $out->{$w} //=
                  { rule => $w, kind => 'exact', start => $a, end => $a + $n };
                last;
            }
        }
    }
    else {
        # Literal fast path; evidence prefers exact identity over normalized.
        pos($s) = 0;
        while ( $s =~ /[A-Z0-9]+/g ) {
            my $a       = $-[0];
            my $lengths = $c->{exact_start}{ substr( $s, $a, 1 ) } or next;
            for my $n ( keys %$lengths ) {
                next if $a + $n > length($s);
                my $w = substr( $s, $a, $n );
                next
                  unless _compound($w)
                  && $self->{gate}{exact}{$w}
                  && uc( substr( $text, $a, $n ) ) eq $w
                  && _compound_start( $s, $a, index( $w, '.' ) >= 0 )
                  && _compound_end( $s, $a + $n, index( $w, '.' ) >= 0 );
                return 1 unless $out;
                $out->{$w} //=
                  { rule => $w, kind => 'exact', start => $a, end => $a + $n };
            }
        }
    }
    for my $k ( keys %keys ) {
        for my $spec ( @{ $c->{groups}{$k} } ) {
            next if $out && exists $out->{ $spec->[0] };
            my $r = _compound_verify( $s, $spec, $out );
            next     unless $r;
            return 1 unless $out;
            $out->{ $spec->[0] } = $r;
        }
    }
    return 0;
}

sub empty {
    bless {
        gate           => { exact => {} },
        groups         => {},
        lens           => {},
        prefix_lengths => {},
        compound       => {
            count          => 0,
            exact_only     => 0,
            groups         => {},
            lens           => {},
            prefix_lengths => {},
            exact_start    => {}
        },
        legacy              => {},
        legacy_start        => {},
        legacy_first        => {},
        legacy_gate         => {},
        legacy_gate_lengths => {},
        legacy_punctuation  => {}
      },
      shift;
}

sub build {
    my ( $class, @words ) = @_;
    my $s = $class->empty;
    while (@words) { $s->append_chunk( [ splice @words, 0, 64 ] ); }
    return $s;
}

sub append_chunk {
    my ( $s, $words ) = @_;
    my %by;
    my $bits = $s->_word_bits;
    for my $raw (@$words) {
        die 'undefined rule' unless defined($raw) && !ref($raw);
        die
"invalid rule (expected 3..32 ASCII letters, alphanumeric or supported compound)"
          unless valid_rule($raw);
        my $w = uc $raw;
        next if exists $s->{gate}{exact}{$w};
        $s->{gate}{exact}{$w} = 1;
        if ( _compound($w) ) { _append_compound( $s->{compound}, $w ); next }
        next unless approximate_rule($w);
        push @{ $by{ _skeleton($w) } }, $w;
    }

    # Same bit representation as EngineCompact. A group can be split across
    # build chunks, but a rule is never split and no state crosses roots.
    for my $k ( keys %by ) {
        my ( %m, @labels, $root, $accept, $offset );
        ( $root, $accept, $offset ) = ( 0, 0, 0 );
        $s->{lens}{ length($k) } = 1;
        $s->{prefix_lengths}{ substr( $k, 0, 3 ) }{ length($k) } = 1;
        for my $w ( @{ $by{$k} } ) {
            if ( length($w) == $bits ) {
                my %full;
                my $i = 0;
                for my $c ( split //, $w ) { $full{$c} |= 1 << $i++; }
                $full{'1'} = ( $full{I} || 0 ) | ( $full{L} || 0 );
                push @{ $s->{groups}{$k} },
                  [
                    \%full, 1 << ( $bits - 1 ),
                    0, 1, [ [ 1 << ( $bits - 1 ), $w ] ]
                  ];
                next;
            }
            die 'rule exceeds native word width' if length($w) > $bits;
            if ( $offset + length($w) + 1 > $bits ) {
                push @{ $s->{groups}{$k} },
                  [ {%m}, $accept, $root, 0, [@labels] ];
                (%m) = ();
                @labels = ();
                ( $root, $accept, $offset ) = ( 0, 0, 0 );
            }
            $root |= 1 << $offset;
            my $i = $offset;
            for my $c ( split //, $w ) { $m{$c} |= 1 << ++$i; }
            $m{'1'} = ( $m{I} || 0 ) | ( $m{L} || 0 );
            $accept |= 1 << $i;
            push @labels, [ 1 << $i, $w ];
            $offset = $i + 1;
        }
        push @{ $s->{groups}{$k} }, [ {%m}, $accept, $root, 0, [@labels] ]
          if $offset;
    }

    # Compile or extend one bounded prefilter per build chunk. It only rejects
    # skeletons that contain none of the keys; matching still uses the original
    # directional verifier. Disable this optimization for larger dictionaries.

    if ( %by && !$s->{fast_gate_disabled} ) {
        my $gate = $s->{fast_gate}      ||= [];
        my $tail = $s->{fast_gate_tail} ||= [];
        my @keys = sort keys %by;
        if ( @$tail && @$tail + @keys <= 64 ) {
            push @$tail, @keys;
            pop @$gate;
        }
        else { $tail = $s->{fast_gate_tail} = [@keys]; }
        if ( keys( %{ $s->{groups} } ) > 256 || @$tail > 64 || @$gate >= 8 ) {
            delete $s->{fast_gate};
            delete $s->{fast_gate_tail};
            $s->{fast_gate_disabled} = 1;
        }
        else {
            my $alternation = join( '|', map { quotemeta($_) } @$tail );
            push @$gate, qr/(?:$alternation)/;
        }
    }
}

sub _prepare {
    my ($text) = @_;
    return uc( $text =~ /[^\x00-\x7f]/ ? _project($text) : $text );
}

sub _keys_at {
    my ( $self, $sk, $i, $n ) = @_;
    my $p = $self->{prefix_lengths};
    my @keys;

    # I/L collapse can yield one- and two-character skeletons even when
    # the original rule is eligible for approximate matching.

    for my $len ( 1, 2 ) {
        next if $i + $len > $n || !$self->{lens}{$len};
        my $k = substr( $sk, $i, $len );
        push @keys, $k if exists $self->{groups}{$k};
    }
    if ( $i + 3 <= $n ) {
        my $l = $p->{ substr( $sk, $i, 3 ) };
        if ($l) {
            for my $len ( keys %$l ) {
                next if $i + $len > $n;
                my $k = substr( $sk, $i, $len );
                push @keys, $k if exists $self->{groups}{$k};
            }
        }
    }
    return @keys;
}

sub _windows {
    my ( $self, $s ) = @_;
    my ( $sk, $lo, $hi ) = _run_bounds($s);
    my %windows;
    my $n = length($sk);
    for my $i ( 0 .. $#$lo ) {
        next unless defined $lo->[$i];
        for my $k ( $self->_keys_at( $sk, $i, $n ) ) {
            my $b = $hi->[ $i + length($k) - 1 ];
            next unless defined $b;
            my $a = $lo->[$i];
            next unless $a < $b;
            my $w = $windows{$k} ||= [];
            if ( @$w && $a <= $w->[-1][1] ) {
                $w->[-1][1] = $b if $b > $w->[-1][1];
            }
            else { push @$w, [ $a, $b ] }
        }
    }
    return \%windows;
}

sub _mark_projection {
    my ($text) = @_;
    return ( $text, undef ) unless $text =~ /\p{M}/;
    my @map    = (0);
    my $result = '';
    my $end    = 0;
    while ( $text =~ /([\p{L}\p{M}\p{N}\@\$]+|[^\p{L}\p{M}\p{N}\@\$]+)/g ) {
        my $token  = $1;
        my $marked = () = $token =~ /[A-Za-z]\p{M}+/g;
        my $fold =
          $marked >= 2 && $token =~ /\A(?:[A-Za-z]\p{M}*|[0-9\@\$])+\z/;
        for my $ch ( split //, $token ) {
            ++$end;
            if ( $fold && $ch =~ /\p{M}/ ) { $map[-1] = $end; next; }
            $result .= $ch;
            push @map, $end;
        }
    }
    return ( $text,   undef ) if length($result) == length($text);
    return ( $result, \@map );
}

sub check_chars {
    my ( $self, $text, $shared ) = @_;
    ($text) = _mark_projection($text) if $text =~ /[^\x00-\x7f]/;
    my $s = _prepare($text);
    $$shared = $s if $shared;
    while ( $s =~ /([A-Z0-9@\$]+)/g ) { return 1 if $self->{gate}{exact}{$1} }
    my $sk;
    if ( $self->{compound}{count} ) {
        $sk = _skeleton($s)
          if %{ $self->{lens} } && %{ $self->{compound}{groups} };
        return 1 if $self->_compound_hits( $s, undef, $text, $sk );
    }
    return 0 unless %{ $self->{lens} };
    $sk = _skeleton($s) unless defined $sk;
    my $n = length($sk);
    my ( %seen, @groups );

    # A negative prefilter is conclusive; a positive is only a candidate.
    if ( my $gate = $self->{fast_gate} ) {
        my $possible = 0;
        for my $re (@$gate) {
            if ( $sk =~ /$re/ ) { $possible = 1; last }
        }
        return 0 unless $possible;
    }

    # For a narrow set of lengths, the flat hash avoids extra dispatch.
    my @len = keys %{ $self->{lens} };
    if ( @len <= 3 ) { return $self->_flat_candidates( $s, $sk, $n, \@len ) }
    my $p      = $self->{prefix_lengths};
    my $short1 = $self->{lens}{1};
    my $short2 = $self->{lens}{2};
    for ( my $i = 0 ; $i < $n ; ++$i ) {
        my @keys;
        push @keys, substr( $sk, $i, 1 ) if $short1;
        push @keys, substr( $sk, $i, 2 ) if $short2 && $i + 2 <= $n;
        if ( $i + 3 <= $n ) {
            my $l = $p->{ substr( $sk, $i, 3 ) };
            if ($l) {
                push @keys,
                  map { substr( $sk, $i, $_ ) } grep { $i + $_ <= $n } keys %$l;
            }
        }
        for my $k (@keys) {
            my $g = $self->{groups}{$k} or next;
            next if $seen{$k}++;
            push @groups, @$g;
            return $self->_verify_windows($s) if @groups > 4;
        }
    }
    for my $g (@groups) { return 1 if _one( $s, $g ) }
    return 0;
}

sub _flat_candidates {
    my ( $self, $s, $sk, $n, $lens ) = @_;
    my ( %seen, @groups );
    for my $len (@$lens) {
        for ( my $i = 0 ; $i + $len <= $n ; ++$i ) {
            my $k = substr( $sk, $i, $len );
            my $g = $self->{groups}{$k} or next;
            next if $seen{$k}++;
            push @groups, @$g;
            return $self->_verify_windows($s) if @groups > 4;
        }
    }
    for my $g (@groups) { return 1 if _one( $s, $g ) }
    return 0;
}

sub _verify_windows {
    my ( $self, $s ) = @_;
    my $windows = $self->_windows($s);
    for my $key ( keys %$windows ) {
        for my $w ( @{ $windows->{$key} } ) {
            my $sub = substr( $s, $w->[0], $w->[1] - $w->[0] );
            for my $spec ( @{ $self->{groups}{$key} } ) {
                return 1 if _one( $sub, $spec );
            }
        }
    }
    return 0;
}

sub matches_chars {
    my ( $self, $original ) = @_;
    my ( $text, $map )      = _mark_projection($original);
    my $s = _prepare($text);
    my %out;
    while ( $s =~ /([A-Z0-9@\$]+)/g ) {
        my ( $w, $a, $b ) = ( $1, $-[0], $+[0] );
        $out{$w} //= { rule => $w, kind => 'exact', start => $a, end => $b }
          if $self->{gate}{exact}{$w};
    }
    $self->_compound_hits( $s, \%out, $text ) if $self->{compound}{count};
    my $windows = %{ $self->{lens} } ? $self->_windows($s) : {};
    for my $key ( keys %$windows ) {
        for my $w ( @{ $windows->{$key} } ) {
            my @pending = grep {
                my $g = $_;
                grep { !exists $out{ $_->[1] } } @{ $g->[4] }
            } @{ $self->{groups}{$key} };
            last unless @pending;
            my ( $a, $b ) = @$w;
            my $tok = _tokens( substr( $s, $a, $b - $a ) );
            _collect( $tok, $_, \%out, $a, substr( $s, $a, $b - $a ) )
              for @pending;
        }
    }
    return [
        map {
            my $r = $out{$_};
            if ($map) {
                my ( $a, $b ) = @$r{qw(start end)};
                $r->{start} = $map->[$a];
                $r->{end}   = $map->[$b];
                $r->{kind} = 'normalized' if $r->{end} - $r->{start} != $b - $a;
            }
            $r->{fragment} =
              substr( $original, $r->{start}, $r->{end} - $r->{start} );
            $r
        } sort keys %out
    ];
}

1;

package BadWords;
use strict;
use warnings;
use DXHash  ();
use DXDebug ();
use Mojo::IOLoop;
use Fcntl        qw(O_NONBLOCK O_RDONLY O_NOFOLLOW);
use Time::HiRes  qw(clock_gettime CLOCK_MONOTONIC);
use Encode       qw(decode FB_QUIET);
use File::Temp   qw(tempfile);
use Data::Dumper ();
use IO::Handle   ();
our $VERSION = '0.41';

# Administrative source limits. No message is truncated. Limits apply to administrative
# sources only. A single job, including retirement, is allowed.

our $MAX_RULES        = 10_000;
our $MAX_SOURCE_BYTES = 2 * 1024 * 1024;
our $MAX_FILES        = 64;
our $TIMEOUT          = 30;
our $INTERVAL         = 0.005;
our $CHUNK            = 16;
my $active     = BadWords::Engine->empty;
my $generation = 0;
my $job;
my $retired;
my $timer;
my $status         = 'UNINITIALIZED';
my $last_result    = 'NONE';
my $detail         = 'No valid generation; filter inactive';
my $next_id        = 0;
my $invalid_utf8   = 0;
my $match_errors   = 0;
my $last_slice_us  = 0;
my $max_slice_us   = 0;
my $max_request_us = 0;
our $phase_max_us;
my $source_count = 0;
my $rules_count  = 0;

# Physical unsupported entries ignored by the active generation.
my $ignored_rules = 0;

# Process-lifetime counters, independent of debug and reloads. Count actual
# check() calls, not administrative evidence() probes or distinct packets.
my ( $checks, $clean_checks, $matched_checks, $inactive_checks, $failed_checks )
  = ( 0, 0, 0, 0, 0 );
my (
    $exact_matches,       $normalized_matches, $legacy_matches,
    $unattributed_checks, $untracked_rule_hits
) = ( 0, 0, 0, 0, 0 );
my %rule_stats;
my %job_stats =
  map { $_ => 0 } qw(COMPLETED REJECTED FAILED CANCELLED UNCERTAIN);
my $jobs_queued         = 0;
my $slow_source_reads   = 0;
my $source_read_slices  = 0;
my $max_read_source     = '';
my $max_read_us         = 0;
my $max_read_offset     = 0;
my $max_read_file_bytes = 0;
my $max_read_scan       = '';
my $max_read_job        = 0;

# Keep historical matched rule identities bounded even across many reloads.
use constant RULE_STATS_LIMIT => 10_000;
use constant SLOW_READ_US     => 10_000;

sub _now { clock_gettime(CLOCK_MONOTONIC) }

# Public matching contract: original callers receive a list, one fragment
# per distinct rule. Preserve scalar list-count semantics. No disk.
sub _chars {
    my ($s) = @_;
    $s = '' unless defined $s;
    return $s if utf8::is_utf8($s) || $s !~ /[^\x00-\x7f]/;

    # FB_QUIET leaves undecoded octets in its source. Use a private copy
    # so a partial decode cannot modify the input or the Latin-1 fallback.
    # An expected encoding mismatch must not invoke DXDebug's __DIE__ hook.

    my $remaining = $s;
    my $d         = decode( 'UTF-8', $remaining, FB_QUIET );
    return $d unless length $remaining;
    ++$invalid_utf8;

    # Encoding policy: invalid UTF-8 bytes are interpreted as Latin-1.
    return decode( 'ISO-8859-1', $s );
}

# Native debug category, with the original check trace format. Reuse the
# already computed evidence; never invoke the matcher again for logging.

sub _trace_check {
    my ( $s, $out, $matches ) = @_;
    DXDebug::dbg( "BadWords: check '"
          . uc( $s // '' ) . "' = '"
          . join( ', ', @$out )
          . "'" );
    for my $m ( @{ $matches || [] } ) {
        DXDebug::dbg(
"BadWords: match $m->{rule} [$m->{kind}] $m->{start}..$m->{end}: $m->{fragment}"
        ) if DXDebug::isdbg('badword');
    }
}

# Legacy sources are literal tokens, not regex supplied by the operator.
# Mojo compiled \b(c1+[\s\W]*c2+...cn). Reproduce the greedy capture
# with suffix dynamic programming, rather than backtracking. The last
# character has no quantifier. There is no required trailing word boundary.
# Work per candidate: O(text length * rule length), O(text length) space.
# The cheap literal subsequence test cannot reject a genuine match.

sub _legacy_match {
    my ( $word, $text, $chars, $nonword, $starts ) = @_;
    my @rule = split //, $word;
    my $n    = @$chars;
    return unless @rule && @$starts && @rule <= $n;
    my $pos = $starts->[0];
    for my $ch (@rule) {
        $pos = index( $text, $ch, $pos );
        return if $pos < 0;
        ++$pos;
    }

    # For distinct adjacent word characters, the greedy run and gap
    # cannot consume the next literal. This common path is deterministic
    # without building a DP table. Punctuation and repeated neighbours
    # use the general algorithm below.

    if ( $word =~ /\A[A-Z0-9_]+\z/ && $word !~ /(.)\1/ ) {
      START: for my $a (@$starts) {
            my $i = $a;
            for my $j ( 0 .. $#rule ) {
                my $ch = $rule[$j];
                next START if $i >= $n || $chars->[$i] ne $ch;
                ++$i;
                return ( $a, $i ) if $j == $#rule;
                ++$i while $i < $n && $chars->[$i] eq $ch;
                ++$i while $i < $n && $nonword->[$i];
            }
        }
        return;
    }

    # Each cell stores the greedy endpoint of a successful suffix (undef
    # means no match). A gap prefers consuming one more nonword character;
    # a repeated literal prefers consuming one more copy before the gap.

    my @suffix;
    my $last = pop @rule;
    for my $i  ( 0 .. $n - 1 ) { $suffix[$i] = $i + 1 if $chars->[$i] eq $last }
    for my $ch ( reverse @rule ) {
        my ( @gap, @run );
        for ( my $i = $n - 1 ; $i >= 0 ; --$i ) {
            $gap[$i] = $nonword->[$i]
              && defined( $gap[ $i + 1 ] ) ? $gap[ $i + 1 ] : $suffix[$i];
            if ( $chars->[$i] eq $ch ) {
                $run[$i] =
                  defined( $run[ $i + 1 ] ) ? $run[ $i + 1 ] : $gap[ $i + 1 ];
            }
        }
        @suffix = @run;
    }
    for my $a (@$starts) { return ( $a, $suffix[$a] ) if defined $suffix[$a] }
    return;
}

# Index word-only rules by up to 16 distinct word-character runs. Mojo
# permits repetitions and nonword gaps, so a true match must have this
# collapsed prefix. Punctuation-bearing rules retain a first-character
# index and the exact general matcher. Neither index decides a match.

sub _legacy_add {
    my ( $engine, $rule ) = @_;
    return if exists $engine->{legacy}{$rule};
    $engine->{legacy}{$rule} = 1;
    my $first = substr( $rule, 0, 1 );
    my $key   = "P$first";
    if ( $rule =~ /\A[A-Z0-9_]+\z/ ) {
        my $prefix = $rule;
        $prefix =~ s/(.)\1+/$1/g;
        $key = 'W' . substr( $prefix, 0, 16 );
        $engine->{legacy_first}{$first} = 1;
        my $gate = substr( $prefix, 0, 3 );
        $engine->{legacy_gate}{$gate}{ length($key) - 1 } = 1;
        $engine->{legacy_gate_lengths}{ length($gate) } = 1;
    }
    else {
        $engine->{legacy_punctuation}{$first} = 1;
    }
    push @{ $engine->{legacy_start}{$key} }, $rule;
}

# Negative-only ASCII gate. A word-only legacy match necessarily contains
# its indexed prefix (up to 16 runs) in the projected text.
# Punctuation rules require a boundary followed by their first literal.
# A positive gate never decides a match. Non-ASCII keeps the original path.

sub _legacy_possible_ascii {
    my ( $engine, $text ) = @_;
    if ( %{ $engine->{legacy_punctuation} } ) {
        while ( $text =~ /\b(?=(.))/gs ) {
            return 1 if $engine->{legacy_punctuation}{$1};
        }
    }
    return 0 unless %{ $engine->{legacy_gate_lengths} };
    my $projection = $text;
    $projection =~ tr/A-Z0-9_//cd;
    $projection =~ tr/A-Z0-9_//s;
    my $n    = length($projection);
    my $gate = $engine->{legacy_gate};
    for my $len ( keys %{ $engine->{legacy_gate_lengths} } ) {
        for ( my $i = 0 ; $i + $len <= $n ; ++$i ) {
            my $lengths = $gate->{ substr( $projection, $i, $len ) } or next;
            for my $full ( keys %$lengths ) {
                next if $i + $full > $n;
                return 1
                  if exists $engine->{legacy_start}
                  { 'W' . substr( $projection, $i, $full ) };
            }
        }
    }
    return 0;
}

sub _legacy_evidence {
    my ( $engine, $original, $shared ) = @_;
    return []
      unless %{ $engine->{legacy} } && defined($original) && length($original);

    # Match the original mojo scalar (octets or characters). Uppercase
    # expansions are mapped back to original offsets for evidence display.
    my $text = defined($shared) ? $shared : uc $original;
    return []
      if $original !~ /[^\x00-\x7f]/
      && !_legacy_possible_ascii( $engine, $text );
    my @chars   = split //, $text;
    my @nonword = (0) x @chars;
    while ( $text =~ /\W/g ) { $nonword[ $-[0] ] = 1 }
    my ( %starts, @word_starts, $projection, $last );
    $projection = '';
    my $prev = 1;    # before beginning is nonword

    for my $i ( 0 .. $#chars ) {
        my $ch = $chars[$i];
        if ( !$nonword[$i] && ( !defined($last) || $ch ne $last ) ) {
            $projection .= $ch;
            $last = $ch;
        }
        if ( $prev != $nonword[$i] ) {
            my $p = "P$ch";
            push @{ $starts{$p} }, $i if exists $engine->{legacy_start}{$p};
            if ( !$nonword[$i] && $engine->{legacy_first}{$ch} ) {
                push @word_starts, [ $i, length($projection) - 1 ];
            }
        }
        $prev = $nonword[$i];
    }
    for my $start (@word_starts) {
        my ( $i, $offset ) = @$start;
        my $left = length($projection) - $offset;
        $left = 16 if $left > 16;
        for my $len ( 1 .. $left ) {
            my $p = 'W' . substr( $projection, $offset, $len );
            push @{ $starts{$p} }, $i if exists $engine->{legacy_start}{$p};
        }
    }
    my @map;
    if ( length($text) != length($original) ) {
        my $i = 0;
        for my $ch ( split //, $original ) {
            push @map, ($i) x length( uc $ch );
            ++$i;
        }
    }
    my @out;
    for my $first ( keys %starts ) {
        for my $rule ( @{ $engine->{legacy_start}{$first} } ) {
            my ( $a, $b ) = _legacy_match( $rule, $text, \@chars, \@nonword,
                $starts{$first} );
            next unless defined $a;
            my $capture = substr( $text, $a, $b - $a );
            if (@map) { ( $a, $b ) = ( $map[$a], $map[ $b - 1 ] + 1 ) }
            my $fragment = substr( $original, $a, $b - $a );
            my $m        = {
                rule     => $rule,
                kind     => 'legacy',
                start    => $a,
                end      => $b,
                fragment => $fragment
            };

            # Preserve the exact mojo capture for uppercase expansions.
            $m->{capture} = $capture if $capture ne uc $fragment;
            push @out, $m;
        }
    }
    return [ sort { $a->{rule} cmp $b->{rule} } @out ];
}

sub _rule_mode {
    my ($rule)  = @_;
    my $primary = exists $active->{gate}{exact}{$rule};
    my $legacy  = exists $active->{legacy}{$rule};
    my $mode =
      $primary
      ? ( BadWords::Engine::approximate_rule($rule) ? 'normalized' : 'exact' )
      : '';
    return $legacy ? ( $primary ? "$mode+legacy" : 'legacy' ) : $mode;
}

sub _active_rule {
    exists $active->{gate}{exact}{ $_[0] } || exists $active->{legacy}{ $_[0] };
}

sub _valid_source_rule {
    my ( $word, $legacy ) = @_;

    # Same literal token grammar as DXHash's legacy parser; existing
    # source/line/physical-rule limits continue to apply.
    return $legacy
      ? ( $word =~ /\A[^\x00-\x20\x7f]+\z/ )
      : BadWords::Engine::valid_rule($word);
}

# Source validation does not alter the accepted rule grammar. Warn during
# the initial scan only; verification and edit reparsing must not duplicate it.

sub _source_rule {
    my ( $word, $legacy, $name, $report ) = @_;
    return uc($word) if _valid_source_rule( $word, $legacy );
    if ($report) {
        DXDebug::dbg( "BadWords: Rule '"
              . _log_field($word)
              . "' not recognised, ignored (source: "
              . _log_field($name)
              . ")" );
    }
    return undef;
}

sub evidence {
    my ($s) = @_;
    return [] unless $generation;
    if ( !defined($s) || !length($s) ) {
        _trace_check( $s, [], undef ) if DXDebug::isdbg('badword');
        return [];
    }
    my $r = eval {
        my $primary = $active->matches_chars( _chars($s) );
        @$primary ? $primary : _legacy_evidence( $active, $s );
    };
    unless ( defined $r ) { ++$match_errors; return [] }
    if     ( DXDebug::isdbg('badword') ) {
        my @out = map { $_->{capture} // uc $_->{fragment} } @$r;
        _trace_check( $s, \@out, $r );
    }
    return $r;
}

# The optional scalar reference defers only the native check trace. It
# receives evidence already computed by the matcher; the return API is unchanged.

sub check {
    my ( $s, $deferred, $evidence_out ) = @_;
    my @out;
    my $matches;
    $$deferred     = undef if $deferred;
    $$evidence_out = undef if $evidence_out;
    ++$checks;
    if ($generation) {
        if ( !defined($s) || !length($s) ) {
            ++$clean_checks;
            _trace_check( $s, \@out, undef )
              if !$deferred && DXDebug::isdbg('badword');
            return @out;
        }
        my $ok = eval {
            my $c = _chars($s);
            my $shared;
            if (
                $active->check_chars(
                    $c,
                    ( %{ $active->{legacy} } && $s !~ /[^\x00-\x7f]/ )
                    ? \$shared
                    : undef
                )
              )
            {
                $matches = eval { $active->matches_chars($c) };
                @out     = $matches ? map { uc $_->{fragment} } @$matches : ();
                unless (@out) { ++$match_errors; @out = ('BADWORD_MATCH') }
            }
            elsif ( %{ $active->{legacy} } ) {
                $matches = _legacy_evidence( $active, $s, $shared );
                @out     = map { $_->{capture} // uc $_->{fragment} } @$matches;
            }
            1;
        };
        ++$match_errors unless $ok;
        if (@out) {
            ++$matched_checks;
            if ( $matches && @$matches ) {
                for my $m (@$matches) {
                    my $kind =
                        $m->{kind} eq 'exact'  ? 0
                      : $m->{kind} eq 'legacy' ? 2
                      :                          1;
                    if    ( $kind == 2 ) { ++$legacy_matches }
                    elsif ($kind)        { ++$normalized_matches }
                    else                 { ++$exact_matches }
                    my $rule = $m->{rule};
                    if ( exists $rule_stats{$rule} ) {
                        ++$rule_stats{$rule}[$kind];
                    }
                    elsif ( keys(%rule_stats) < RULE_STATS_LIMIT ) {
                        $rule_stats{$rule} = [ 0, 0, 0 ];
                        ++$rule_stats{$rule}[$kind];
                    }
                    else { ++$untracked_rule_hits }
                }
            }
            else { ++$unattributed_checks }
        }
        elsif ( !$ok ) { ++$failed_checks }
        else           { ++$clean_checks }
    }
    else { ++$inactive_checks }
    $$evidence_out = $matches if $evidence_out;
    if ($deferred) { $$deferred = $matches }
    else {
        _trace_check( $s, \@out, $matches )
          if $generation && DXDebug::isdbg('badword');
    }
    return @out;
}

# Called only by the spot handler after its existing disposition is known.
# isdbg sets the native debug category: do not call it before deferral.

sub trace_checked {
    return unless $generation && DXDebug::isdbg('badword');
    my ( $s, $out, $matches ) = @_;
    _trace_check( $s, $out || [], $matches );
}

# Trace-only suppression for rejected spots (never a verdict cache).
# Fixed ring, at most 512 identities; 60 seconds from first trace, no refresh.
# If a key is too long, log it normally rather than truncate or merge it.

my %rejected_trace;
my @rejected_slots;
my $rejected_pos = 0;

sub first_spot_rejection {
    my $key = join '', map {
        defined($_)
          ? ( utf8::is_utf8($_) ? 'u' : 'b' ) . length($_) . ':' . $_
          : 'n;'
    } ( $generation, @_ );
    return 1 if length($key) > 2048;
    my $now  = _now();
    my $prev = $rejected_trace{$key};
    return 0 if defined($prev) && $now - $prev < 60;

    # An expired identity stays in its existing slot, avoiding stale slots.
    if ( defined $prev ) {
        $rejected_trace{$key} = $now;
        return 1;
    }
    my $old = $rejected_slots[$rejected_pos];
    delete $rejected_trace{$old} if defined $old;
    $rejected_slots[$rejected_pos] = $key;
    $rejected_pos                  = ( $rejected_pos + 1 ) % 512;
    $rejected_trace{$key}          = $now;
    return 1;
}

# Reversible single-line log fields. Pass octets to the existing native
# logger (which itself escapes non-ASCII bytes); no additional log records.

sub _log_field {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s =~ s/([\\'])/\\$1/g;
    $s =~ s/([\x00-\x1f\x7f])/sprintf('\\x%02X',ord($1))/eg;
    if ( utf8::is_utf8($s) ) {
        $s =~ s/([\x{80}-\x{9f}\x{2028}\x{2029}])/sprintf('\\x{%X}',ord($1))/eg;
        utf8::encode($s);
    }
    return $s;
}

sub drop_trace {
    my ( $pcno, $text, $out, $matches ) = @_;
    my $fragments = join ', ', @$out;
    my $msg =
        "PCPROT: Badwords: '"
      . _log_field($fragments)
      . "', dropped, "
      . sprintf( 'PC%02d', $pcno )
      . ", comment: '"
      . _log_field($text) . "'";

    # The historic return API contains fragments, not necessarily rule IDs.
    # Add rule identities only when different, using the existing evidence.

    if ( $matches && @$matches ) {
        my $rules = join ', ', map { $_->{rule} } @$matches;
        $msg .= ", rules: '$rules'" if $rules ne $fragments;
    }
    return $msg;
}

sub list_regex {
    my ($full) = @_;
    return
      map { $full ? "$_ = " . ( _rule_mode($_) ) : $_ }
      @{ $active->{ordered} || [] };
}

# Sorted unique rules; use this order for paginated display.
sub page {
    my ( $full, $page ) = @_;
    $page = 1 unless defined $page && $page =~ /\A[1-9][0-9]{0,3}\z/;
    my $rows  = $active->{ordered} || [];
    my $n     = @$rows;
    my $start = 100 * ( $page - 1 );
    my $end   = $start + 99;
    $end = $n - 1 if $end >= $n;
    my @out =
      ( "page: $page / " . ( int( ( $n + 99 ) / 100 ) || 1 ), "total: $n" );

    if ( $start <= $end ) {
        push @out,
          map { $full ? "$_ = " . ( _rule_mode($_) ) : $_ }
          @$rows[ $start .. $end ];
    }
    return @out;
}

# Console presentation of the active generation, not the source files.
# The native DXCommandmode pager consumes the returned lines. Explicit
# numbered pages retain the historical selection of 100 rules per page.

sub display_list {
    my ( $full, $query, $page ) = @_;
    $query //= '';
    my $needle   = uc $query;
    my $rows     = $active->{ordered} || [];
    my @selected = grep { index( $_, $needle ) >= 0 } @$rows;
    my @out =
      length($needle)
      ? ('Search: literal substring (case-insensitive)')
      : (
        'BADWORD - active rules',
        '',
        sprintf(
            'Filter: %s; generation: %d',
            $generation ? 'ACTIVE' : 'INACTIVE', $generation
        ),
        sprintf( 'Entries: %d of %d', scalar @selected, scalar @$rows )
      );
    if ( defined $page ) {
        my $n     = @selected;
        my $pages = int( ( $n + 99 ) / 100 ) || 1;
        push @out, "Rule page: $page / $pages (100 rules per page)";
        my $start = 100 * ( $page - 1 );
        my $end   = $start + 99;
        $end      = $n - 1 if $end >= $n;
        @selected = $start <= $end ? @selected[ $start .. $end ] : ();
    }
    return ( @out, 'No matching entries.' ) unless @selected;
    my $width = 4;
    for (@selected) { $width = length($_) if length($_) > $width; }
    if ( $width > 54 ) {

        # Legacy tokens may be longer than the old primary-rule limit.
        # Use a vertical layout rather than dropping or truncating them.
        for my $rule (@selected) {
            my $mode  = $full ? '  Matching mode: ' . _rule_mode($rule) : undef;
            my $label = 'Rule: ';
            while ( length($rule) > 76 - length($label) ) {
                push @out, $label . substr( $rule, 0, 76 - length($label), '' );
                $label = '      ';
            }
            push @out, $label . $rule;
            push @out, $mode if defined $mode;
        }
        return @out;
    }
    if ($full) {
        push @out, sprintf( "%-${width}s  %s", 'Rule', 'Matching mode' ),
          ( '-' x $width ) . '  ' . ( '-' x 17 );
        push @out,
          map { sprintf( "%-${width}s  %s", $_, _rule_mode($_) ) } @selected;
    }
    else {
        my $columns = int( 78 / ( $width + 2 ) );
        $columns = 1 if $columns < 1;
        push @out,
          join( '  ', ( sprintf( "%-${width}s", 'Rule' ) ) x $columns ),
          join( '  ', ( '-' x $width ) x $columns );
        while (@selected) {
            push @out,
              join( '  ',
                map { sprintf( "%-${width}s", $_ ) }
                  splice( @selected, 0, $columns ) );
        }
    }
    return @out;
}

# Preserve the text-matching diagnostic, including rule identity, kind,
# original offsets and fragment. Escape controls for a single-line console.

sub display_evidence {
    my ($text)  = @_;
    my $matches = evidence($text);
    my @out     = ( 'BadWords text matching diagnostic', '' );
    return ( @out, 'No matching rule' ) unless @$matches;
    push @out, sprintf( 'Matching rules: %d', scalar @$matches ),
      sprintf( '%-32s  %-10s  %s', 'Rule', 'Kind', 'Offsets' ),
      join( '  ', '-' x 32, '-' x 10, '-' x 16 );
    for my $m (@$matches) {
        my $rule = $m->{rule};
        if ( length($rule) > 32 ) {
            while ( length($rule) > 76 ) {
                push @out, substr( $rule, 0, 76, '' );
            }
            push @out, $rule;
            $rule = '';
        }
        push @out,
          sprintf( '%-32s  %-10s  %s..%s',
            $rule, $m->{kind}, $m->{start}, $m->{end} );
        my $fragment = $m->{fragment};
        $fragment =~ s/([^\x20-\x7e])/sprintf('\\x{%X}',ord($1))/eg;
        my $prefix = '  Fragment: ';
        while ( length($fragment) > 76 - length($prefix) ) {
            push @out,
              $prefix . substr( $fragment, 0, 76 - length($prefix), '' );
            $prefix = ' ' x length($prefix);
        }
        push @out, $prefix . $fragment;
    }
    return @out;
}

sub stats_lines {
    my ($page) = @_;
    $page = 1 unless defined $page && $page =~ /\A[1-9][0-9]{0,3}\z/;
    my @rules = sort {
        ( $rule_stats{$b}[0] + $rule_stats{$b}[1] + $rule_stats{$b}[2] )
          <=> ( $rule_stats{$a}[0] + $rule_stats{$a}[1] + $rule_stats{$a}[2] )
          || $a cmp $b
    } keys %rule_stats;
    my $n     = @rules;
    my $pages = int( ( $n + 99 ) / 100 ) || 1;
    my $start = 100 * ( $page - 1 );
    my $end   = $start + 99;
    $end = $n - 1 if $end >= $n;
    my @out = (
        'BadWords matching statistics (since process start)',
"page: $page / $pages; matched rules: $n; untracked rule hits: $untracked_rule_hits",
        sprintf(
            '%-24s  %8s  %10s  %8s  %8s  %s',
            'Rule', 'Exact', 'Normalized', 'Legacy', 'Total', 'Active'
        ),
        join( '  ', '-' x 24, '-' x 8, '-' x 10, ( '-' x 8 ) x 2, '-' x 6 )
    );
    for my $i ( $start <= $end ? ( $start .. $end ) : () ) {
        my $r = $rules[$i];
        my ( $e, $n, $l ) = @{ $rule_stats{$r} };
        if ( length($r) > 24 ) {
            while ( length($r) > 76 ) { push @out, substr( $r, 0, 76, '' ) }
            push @out, $r;
            $r = '';
        }
        push @out,
          sprintf(
            '%-24s  %8d  %10d  %8d  %8d  %s',
            $r, $e, $n, $l,
            $e + $n + $l,
            _active_rule( $rules[$i] ) ? 'YES' : 'NO'
          );
    }
    return @out;
}

sub status_lines {
    return (
        "BadWords $VERSION: $status",
        "generation: $generation",
        "active_rules: $rules_count",
        "primary_rules: " . scalar( keys %{ $active->{gate}{exact} } ),
        "legacy_rules: " . scalar( keys %{ $active->{legacy} } ),
        "sources: $source_count",
        "ignored_rules: $ignored_rules",
        "filter: " . ( $generation ? 'ACTIVE' : 'INACTIVE' ),
        "phase: " . ( $job ? $job->{phase} : $retired ? 'RETIRING' : 'IDLE' ),
        "last_result: $last_result",
        "detail: $detail",
        "pending_rules: " . ( $job ? $job->{count} : 0 ),
        "mode: SINGLE_PROCESS",
        "invalid_utf8: $invalid_utf8",
        "latin1_fallbacks: $invalid_utf8",
        "match_errors: $match_errors",
        "checks: $checks",
        "clean_checks: $clean_checks",
        "matched_checks: $matched_checks",
        "inactive_checks: $inactive_checks",
        "failed_checks: $failed_checks",
        "exact_matches: $exact_matches",
        "normalized_matches: $normalized_matches",
        "legacy_matches: $legacy_matches",
        "unattributed_checks: $unattributed_checks",
        "untracked_rule_hits: $untracked_rule_hits",
        "jobs_queued: $jobs_queued",
        (
            map { "jobs_" . lc($_) . ": $job_stats{$_}" }
              qw(COMPLETED REJECTED FAILED CANCELLED UNCERTAIN)
        ),
        "source_read_slices: $source_read_slices",
        "slow_source_reads: $slow_source_reads",
        "slow_source_read_threshold_us: " . SLOW_READ_US,
        (
            $source_read_slices
            ? (
                sprintf( "max_read_slice_us: %.1f", $max_read_us ),
                "max_read_source: " . _log_field($max_read_source),
                "max_read_offset: $max_read_offset",
                "max_read_file_bytes: $max_read_file_bytes",
                "max_read_scan: $max_read_scan",
                "max_read_job: $max_read_job"
              )
            : ()
        ),
        sprintf( 'last_slice_us: %.1f',  $last_slice_us ),
        sprintf( 'max_slice_us: %.1f',   $max_slice_us ),
        sprintf( 'max_request_us: %.1f', $max_request_us ),
        map { sprintf( "phase_max_%s_us: %.1f", $_, $phase_max_us->{$_} ) }
          sort keys %$phase_max_us
    );
}

# Human-readable console presentation only. Keep status_lines() as the
# stable raw interface for startup, scripts and existing internal callers.
# Limit the new output to 76 ASCII columns, including escaped diagnostics.

sub _status_display_row {
    my ( $label, $value ) = @_;
    $value = '' unless defined $value;
    $value =~
      s/([^\x20-\x7e])/sprintf(ord($1)<=255?'\\x%02X':'\\x{%X}',ord($1))/eg;
    my $prefix = sprintf( '  %-26s ', "$label:" );
    my $width  = 76 - length($prefix);
    return sprintf( '%s%16s', $prefix, $value ) if length($value) <= 16;
    my @out;
    while ( length($value) > $width ) {
        my $cut = rindex( $value, ' ', $width );
        $cut = $width if $cut <= 0;
        my $part = substr( $value, 0, $cut, '' );
        $part =~ s/ +$//;
        push @out, $prefix . $part;
        $value =~ s/^ +//;
        $prefix = ' ' x length($prefix);
    }
    push @out, $prefix . $value;
    return @out;
}

sub status_display_lines {
    my ( $title, @raw ) = status_lines();
    my %v       = map { split /: /, $_, 2 } @raw;
    my @out     = ($title);
    my $section = sub {
        my ( $heading, @fields ) = @_;
        push @out, '', $heading;
        for my $field (@fields) {
            my ( $key, $label, $unit ) = @$field;
            next unless exists $v{$key};
            push @out,
              _status_display_row( $label,
                $v{$key} . ( $unit ? " $unit" : '' ) );
        }
    };
    $section->(
        'Engine status',
        [ 'generation',    'Generation' ],
        [ 'active_rules',  'Active rules' ],
        [ 'primary_rules', 'Primary rules' ],
        [ 'legacy_rules',  'Legacy rules' ],
        [ 'sources',       'Sources' ],
        [ 'ignored_rules', 'Ignored rule entries' ],
        [ 'filter',        'Filter' ],
        [ 'phase',         'Phase' ],
        [ 'mode',          'Execution' ],
        [ 'last_result',   'Last result' ],
        [ 'detail',        'Detail' ]
    );
    $section->(
        'Matching statistics (since process start)',
        [ 'checks',              'Checks' ],
        [ 'clean_checks',        'Clean checks' ],
        [ 'matched_checks',      'Matched checks' ],
        [ 'exact_matches',       'Exact matches' ],
        [ 'normalized_matches',  'Normalized matches' ],
        [ 'legacy_matches',      'Legacy matches' ],
        [ 'inactive_checks',     'Inactive checks' ],
        [ 'failed_checks',       'Failed checks' ],
        [ 'unattributed_checks', 'Unattributed checks' ],
        [ 'untracked_rule_hits', 'Untracked rule hits' ],
        [ 'latin1_fallbacks',    'Latin-1 fallbacks' ],
        [ 'invalid_utf8',        'Invalid UTF-8 (alias)' ],
        [ 'match_errors',        'Match errors' ]
    );
    $section->(
        'Job statistics (since process start)',
        [ 'jobs_queued',    'Queued' ],
        [ 'jobs_completed', 'Completed' ],
        [ 'jobs_rejected',  'Rejected' ],
        [ 'jobs_failed',    'Failed' ],
        [ 'jobs_cancelled', 'Cancelled' ],
        [ 'jobs_uncertain', 'Uncertain' ],
        [ 'pending_rules',  'Pending rules' ]
    );
    $section->(
        'Source read performance',
        [ 'source_read_slices',            'Read slices' ],
        [ 'slow_source_reads',             'Slow reads' ],
        [ 'slow_source_read_threshold_us', 'Slow threshold', 'us' ],
        [ 'max_read_slice_us',             'Maximum read',   'us' ],
        [ 'max_read_source',               'Source' ],
        [ 'max_read_offset',               'Offset',    'bytes' ],
        [ 'max_read_file_bytes',           'File size', 'bytes' ],
        [ 'max_read_scan',                 'Scan' ],
        [ 'max_read_job',                  'Job' ]
    );
    push @out, '  No source reads recorded.'
      unless exists $v{max_read_slice_us};
    $section->(
        'Execution performance (microseconds)',
        [ 'last_slice_us',  'Last slice',      'us' ],
        [ 'max_slice_us',   'Maximum slice',   'us' ],
        [ 'max_request_us', 'Maximum request', 'us' ]
    );
    my @phases =
      map { my ($phase) = /\Aphase_max_(.+)_us\z/; [ $_, $phase, 'us' ] }
      sort grep { /\Aphase_max_.+_us\z/ } keys %v;
    $section->( 'Maximum phase execution times (microseconds)', @phases );
    push @out, '  No phase timings recorded.' unless @phases;
    return @out;
}

# Offline preflight source handling. Use the existing data parsers, but do NOT
# call their repair/persistence paths. Reject malformed source records; ignore
# well-formed tokens unsupported by the engine. Source symlinks are refused.

sub _read_file {
    my ( $path, $budget ) = @_;
    sysopen( my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
      or die "open $path: $!";
    binmode $fh;
    my @st = stat($fh);
    die "not regular: $path" unless @st && -f $fh;
    die "source byte limit: $path" if $st[7] > $$budget;
    my $s = '';
    while (1) {
        my $n = sysread( $fh, my $buf, 16384 );
        die "read $path: $!" unless defined $n;
        last                 unless $n;
        $$budget -= $n;
        die 'aggregate source byte limit' if $$budget < 0;
        $s .= $buf;
    }
    close $fh or die "close $path: $!";
    die "HTML/XML source: $path"
      if $s =~
      /<(?:!DOCTYPE\s+html\b|\?xml\b|html\b|head\b|body\b|title\b|\/html\s*>)/i;
    return ( $s, \@st );
}

sub _parse_text {
    my ( $raw, $legacy ) = @_;

    # DXHash's word tokenizer rejects punctuation. Reuse its literal
    # tokenizer, preserving the existing primary inline-comment grammar.
    $raw =~ s/[ \t]+#[^\r\n]*//g unless $legacy;
    return DXHash::_badlist_text( $raw, 'legacy' );
}

sub _parse_source {
    my ( $name, $s, $report ) = @_;
    my $legacy = $name =~ /\Abadw_regex(?:\.|\z)/;
    my $hash =
      !$legacy
      && ( $name eq 'badword'
        || $s =~ /\A(?:\xEF\xBB\xBF)?\s*(?:bless\s*\(|\{)/
        || $s =~
/^\s*(?:[A-Za-z0-9_\/-]+|'[^'\n]*'|"[^"\n]*")\s*=>\s*(?:[0-9]+|['"][0-9]+['"])\s*,?\s*$/m
      );
    my ( $obj, $clean, $removed );
    if ($hash) {
        die "invalid historical hash envelope: $name"
          unless $s =~ /\A(?:\xEF\xBB\xBF)?\s*(?:bless\s*\(\s*)?\{/
          && $s =~ /\}\s*(?:,\s*['"]DXHash['"]\s*\))?\s*;?\s*\z/;
        ( $obj, $clean, $removed ) =
          DXHash::_badlist_hash( $s, 'badword', 'legacy' );
    }
    else { ( $obj, $clean, $removed ) = _parse_text( $s, $legacy ) }
    die "invalid records in $name: $removed" if $removed;
    my @words = $hash ? keys %$obj : @$obj;
    my @accepted;
    for my $word (@words) {
        my $rule = _source_rule( $word, $legacy, $name, $report );
        push @accepted, $rule if defined $rule;
    }
    return ( \@accepted, $hash, $legacy );
}

sub _snapshot {
    my ( $dir, $data ) = @_;
    opendir my $dh, $dir or die "opendir $dir: $!";
    my @names;
    while ( defined( my $n = readdir $dh ) ) {
        next
          unless $n =~ /\A(?:badword|badw_regex)(?:\..*)?\z/
          && !DXHash::_inactive_source($n);
        push @names, $n;
        die 'too many sources' if @names > $MAX_FILES;
    }
    closedir $dh or die "closedir $dir: $!";
    my @primary = grep { /\Abadword(?:\.|\z)/ } @names;
    my $budget  = $MAX_SOURCE_BYTES;
    my %files;
    for my $n ( sort @names ) {
        my ( $raw, $st ) = _read_file( "$dir/$n", \$budget );
        my ( $words, $hash, $legacy ) = _parse_source( $n, $raw, 1 );
        $files{$n} = {
            raw    => $raw,
            st     => $st,
            words  => $words,
            hash   => $hash,
            legacy => $legacy
        };
    }

    # Same default selection as the old load, but read-only; never copy a
    # default or repair a source silently. Treat it as a virtual source.

    if ( !exists $files{'badword.new'} && defined $data ) {
        my $p = -f "$data/badword.new" ? "$data/badword.new" : !@primary
          && -f "$data/badword.new.issue" ? "$data/badword.new.issue" : undef;
        if ( defined $p ) {
            my ( $raw, $st ) = _read_file( $p, \$budget );
            my ( $words, $hash, $legacy ) =
              _parse_source( 'badword.new', $raw, 1 );
            $files{'badword.new'} = {
                raw     => $raw,
                st      => $st,
                words   => $words,
                hash    => $hash,
                legacy  => $legacy,
                virtual => 1
            };
        }
    }
    return \%files;
}

sub _union {
    my ($files) = @_;
    my %all;
    for my $f ( values %$files ) {
        for ( @{ $f->{words} } ) {
            $all{$_} = 1;
            die 'rule limit exceeded' if keys(%all) > $MAX_RULES;
        }
    }
    return [ sort keys %all ];
}

# Batch edits: one physical file per operation, so a rename is atomic.
# Refuse cross-file deletes or legacy edits. Do not silently flatten sources.

sub _edit_plan {
    my ( $files, $op, $words ) = @_;
    return undef if $op eq 'load' || $op eq 'empty';
    my %want = map { uc($_) => 1 } @$words;
    my %where;
    for my $n ( keys %$files ) {
        for ( @{ $files->{$n}{words} } ) { push @{ $where{$_} }, $n }
    }
    my $global = $op eq 'add_global';
    $op = 'add' if $global;
    my $name = $global ? 'badword.global' : 'badword.new';
    if ( $op eq 'add' ) {
        for ( sort keys %want ) {

            # Explicit GLOBAL targets that layer only; ordinary ADD keeps
            # its original duplicate check across all sources.
            return { rejected => "already defined: $_" }
              if $where{$_}
              && ( !$global || grep { $_ eq $name } @{ $where{$_} } );
        }
    }
    elsif ( $op eq 'remove' ) {
        my %targets;
        for ( sort keys %want ) {
            return { rejected => "not defined: $_" } unless $where{$_};
            $targets{$_} = 1 for @{ $where{$_} };
        }
        return { rejected =>
              'batch spans multiple sources; edit externally then reload' }
          unless keys(%targets) == 1;
        ($name) = keys %targets;
        return { rejected => 'legacy source is read-only' }
          if $files->{$name}{legacy};
    }
    else { die 'unknown operation' }
    my $f = $files->{$name} ||= { raw => '', words => [], virtual => 1 };
    return { rejected =>
          'virtual default cannot be edited; create local source explicitly' }
      if $f->{virtual} && $f->{st};
    my $before = $f->{raw};
    my $after;
    if ( $f->{hash} ) {
        my ( $h, undef, $removed ) =
          DXHash::_badlist_hash( $before, 'badword', 'legacy' );
        die 'invalid hash source' if $removed;
        if ( $op eq 'remove' ) {
            delete $h->{$_} for grep { $want{ uc $_ } } keys %$h;
        }
        else { $h->{$_} = time for keys %want }
        $after =
          Data::Dumper->new( [ bless( { name => 'badword', %$h }, 'DXHash' ) ] )
          ->Indent(1)
          ->Terse(1)
          ->Quotekeys(0)
          ->Sortkeys(1)
          ->Dump;
    }
    elsif ( $op eq 'add' ) {
        $after = $before;
        $after .= "\n" if length($after) && $after !~ /\n\z/;
        $after .= join( '', map { "$_\n" } sort keys %want );
    }
    else {
        $after = '';
        for my $line ( split /(?<=\n)/, $before ) {
            if ( $line =~ /^\s*(?:#|$)/ ) { $after .= $line; next }
            my $body = $line;
            $body =~ s/\r?\n\z//;
            my $comment = '';
            $comment = $1 if $body =~ s/(\s+#.*)\z//;
            my @t    = split ' ', $body;
            my @keep = grep { !$want{ uc $_ } } @t;
            $after .= @keep == @t ? $line : join( ' ', @keep ) . $comment . "\n"
              if @keep || length($comment) || @keep == @t;
        }
    }
    my ($new) = _parse_source( $name, $after );
    my %new = map { $_ => 1 } @$new;
    for ( keys %want ) {
        die 'edit verification failed' if $op eq 'add' ? !$new{$_} : $new{$_};
    }
    $f->{words} = $new;
    if ( $f->{virtual} ) {
        my $physical = grep { !$_->{virtual} } values %$files;
        die 'too many sources for new file' if $physical >= $MAX_FILES;
    }
    return {
        name   => $name,
        before => $before,
        after  => $after,
        exists => !$f->{virtual},
        st     => $f->{st}
    };
}
sub _retire { my ($e) = @_; $retired = { engine => $e, phase => 0 } }

sub _reclaim {
    my $r    = $retired;
    my $e    = $r->{engine};
    my $left = $CHUNK;
    while ( $left > 0 ) {
        if ( $e->{ordered} && @{ $e->{ordered} } ) {
            pop @{ $e->{ordered} };
            --$left;
            next;
        }
        my ($lk) = each %{ $e->{legacy} };
        if ( defined $lk ) { delete $e->{legacy}{$lk}; --$left; next }
        my ($k) = each %{ $e->{legacy_start} };
        if ( defined $k ) {
            my $g = $e->{legacy_start}{$k};
            pop @$g;
            delete $e->{legacy_start}{$k} unless @$g;
            --$left;
            next;
        }
        my ($gk) = each %{ $e->{legacy_gate} };
        if ( defined $gk ) { delete $e->{legacy_gate}{$gk}; --$left; next }
        my ($pk) = each %{ $e->{legacy_punctuation} };
        if ( defined $pk ) {
            delete $e->{legacy_punctuation}{$pk};
            --$left;
            next;
        }

        # Reset the iterator for a bucket skipped by each() after a pop.
        if (   keys %{ $e->{legacy} }
            || keys %{ $e->{legacy_start} }
            || keys %{ $e->{legacy_gate} }
            || keys %{ $e->{legacy_punctuation} } )
        {
            next;
        }
        if ( $r->{phase} == 0 ) {
            unless ( defined $r->{key} ) {
                my ($k) = each %{ $e->{groups} };
                unless ( defined $k ) { $r->{phase} = 1; next }
                $r->{key} = $k;
            }
            my $g = $e->{groups}{ $r->{key} };
            if     (@$g) { pop @$g;                          --$left }
            unless (@$g) { delete $e->{groups}{ $r->{key} }; delete $r->{key} }
            next;
        }
        if ( $r->{phase} <= 2 ) {
            my $h = $r->{phase} == 1 ? $e->{gate}{exact} : $e->{prefix_lengths};
            my ($k) = each %$h;
            unless ( defined $k ) { ++$r->{phase}; next }
            delete $h->{$k};
            --$left;
            next;
        }
        if ( $r->{phase} == 3 ) {
            my $groups = $e->{compound}{groups};
            unless ( defined $r->{ckey} ) {
                my ($k) = each %$groups;
                unless ( defined $k ) { $r->{phase} = 4; next }
                $r->{ckey} = $k;
            }
            my $g = $groups->{ $r->{ckey} };
            if     (@$g) { pop @$g;                        --$left }
            unless (@$g) { delete $groups->{ $r->{ckey} }; delete $r->{ckey} }
            next;
        }
        if ( $r->{phase} <= 5 ) {
            my $h =
                $r->{phase} == 4
              ? $e->{compound}{prefix_lengths}
              : $e->{compound}{exact_start};
            my ($k) = each %$h;
            unless ( defined $k ) { ++$r->{phase}; next }
            delete $h->{$k};
            --$left;
            next;
        }
        undef $retired;
        last;
    }
}

# No child processes, threads, IPC, or blocking waits. Regular-file I/O is
# synchronous at the OS boundary; incremental scheduling cannot bound it.

our $READ_CHUNK   = 4096;
our $LINE_MAX     = 4096;
our $PARSE_LINES  = 16;
our $SCAN_ENTRIES = 64;
$phase_max_us = {};

sub _start_scan {
    my ( $j, $verify ) = @_;
    $j->{scan} = {
        verify  => $verify,
        files   => {},
        names   => [],
        budget  => $MAX_SOURCE_BYTES,
        primary => 0,
        ignored => 0
    };
    $j->{phase} = 'SCAN_OPEN';
}

sub _scan_step {
    my ($j)   = @_;
    my $s     = $j->{scan};
    my $dir   = $j->{dir};
    my $phase = $j->{phase};
    if ( $phase eq 'SCAN_OPEN' ) {
        opendir my $dh, $dir or die "opendir $dir: $!";
        $s->{dh}    = $dh;
        $j->{phase} = 'SCAN_NAMES';
        return;
    }
    if ( $phase eq 'SCAN_NAMES' ) {
        for ( 1 .. $SCAN_ENTRIES ) {
            my $n = readdir $s->{dh};
            unless ( defined $n ) {
                closedir( delete $s->{dh} ) or die "closedir: $!";
                $j->{phase} = 'SCAN_DEFAULT';
                return;
            }
            next
              unless $n =~ /\A(?:badword|badw_regex)(?:\..*)?\z/
              && !DXHash::_inactive_source($n);
            push @{ $s->{names} }, [ $n, "$dir/$n", 0 ];
            die 'too many sources' if @{ $s->{names} } > $MAX_FILES;
            ++$s->{primary}        if $n =~ /\Abadword(?:\.|\z)/;
        }
        return;
    }
    if ( $phase eq 'SCAN_DEFAULT' ) {
        if ( !grep { $_->[0] eq 'badword.new' } @{ $s->{names} } ) {
            my $data = $j->{data};
            if ( defined $data ) {
                my $p =
                  -f "$data/badword.new" ? "$data/badword.new"
                  : !$s->{primary} && -f "$data/badword.new.issue"
                  ? "$data/badword.new.issue"
                  : undef;
                push @{ $s->{names} }, [ 'badword.new', $p, 1 ] if defined $p;
            }
        }
        $j->{phase} = 'SOURCE_OPEN';
        return;
    }
    if ( $phase eq 'SOURCE_OPEN' ) {
        my $entry = shift @{ $s->{names} };
        unless ($entry) {
            $j->{phase} = $s->{verify} ? 'VERIFY' : 'PLAN';
            return;
        }
        my ( $n, $path, $virtual ) = @$entry;
        sysopen( my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK )
          or die "open $path: $!";
        binmode $fh;
        my @st = stat($fh);
        die "not regular: $path" unless @st && -f $fh;
        die "source byte limit: $path" if $st[7] > $s->{budget};
        $s->{current} = {
            name    => $n,
            path    => $path,
            virtual => $virtual,
            fh      => $fh,
            st      => \@st,
            raw     => '',
            words   => []
        };
        $j->{phase} = 'SOURCE_READ';
        return;
    }
    my $c = $s->{current};
    if ( $phase eq 'SOURCE_READ' ) {
        my $n = sysread( $c->{fh}, my $buf, $READ_CHUNK );
        if ( !defined $n ) {
            return if $!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK};
            die "read $c->{path}: $!";
        }
        if ($n) {
            $s->{budget} -= $n;
            die 'aggregate source byte limit' if $s->{budget} < 0;
            $c->{raw} .= $buf;
            return;
        }
        my @st = stat( $c->{fh} );
        close( delete $c->{fh} ) or die 'close source failed';
        die 'source changed while reading'
          unless @st
          && join( ':', @st[ 0, 1, 7, 9, 10 ] ) eq
          join( ':', @{ $c->{st} }[ 0, 1, 7, 9, 10 ] )
          && length( $c->{raw} ) == $st[7];
        $j->{phase} = 'SOURCE_PARSE_INIT';
        return;
    }
    if ( $phase eq 'SOURCE_PARSE_INIT' ) {
        my ( $name, $raw ) = @$c{qw(name raw)};
        my $legacy = $name =~ /\Abadw_regex(?:\.|\z)/;

        # Inspect bounded header/footer regions. Do not run a multiline
        # classification regex across a potentially hostile 2 MiB file.
        my $head = substr( $raw, 0, $LINE_MAX );
        my $hash =
          !$legacy
          && ( $name eq 'badword'
            || $head =~ /\A(?:\xEF\xBB\xBF)?\s*(?:bless\s*\(|\{)/ );
        $c->{hash}   = $hash;
        $c->{legacy} = $legacy;
        $c->{pos}    = 0;
        $c->{end}    = length($raw);
        if ($hash) {
            die "invalid or oversized historical hash header: $name"
              unless $head =~ /\A(?:\xEF\xBB\xBF)?\s*(?:bless\s*\(\s*)?\{/;
            $c->{pos} = $+[0];
            my $offset =
              length($raw) > $LINE_MAX ? length($raw) - $LINE_MAX : 0;
            my $tail = substr( $raw, $offset );
            die "invalid or oversized historical hash footer: $name"
              unless $tail =~ /\}\s*(?:,\s*['"]DXHash['"]\s*\))?\s*;?\s*\z/;
            $c->{end} = $offset + $-[0];
            die "invalid hash envelope: $name" if $c->{end} < $c->{pos};
        }
        $j->{phase} = 'SOURCE_PARSE';
        return;
    }
    if ( $phase eq 'SOURCE_PARSE' ) {
        my $deadline = _now() + 0.0005;   # cooperative target, not a hard bound
        for ( 1 .. $PARSE_LINES ) {
            if ( $c->{pos} >= $c->{end} ) {
                my $name = delete $c->{name};
                delete @$c{qw(pos end path)};
                $s->{files}{$name} = $c;
                delete $s->{current};
                $j->{phase} = 'SOURCE_OPEN';
                return;
            }
            my $remaining = $c->{end} - $c->{pos};
            my $piece     = substr( $c->{raw}, $c->{pos},
                $remaining > $LINE_MAX ? $LINE_MAX : $remaining );
            my $end = index( $piece, "\n" );
            die "source line exceeds $LINE_MAX bytes"
              if $end < 0 && $remaining > $LINE_MAX;
            my $len   = $end < 0 ? length($piece) : $end + 1;
            my $line  = substr( $piece, 0, $len );
            my $first = $c->{pos} == 0;
            $c->{pos} += $len;
            die "HTML/XML source: $c->{name}"
              if $line =~
/<(?:!DOCTYPE\s+html\b|\?xml\b|html\b|head\b|body\b|title\b|\/html\s*>)/i;
            die 'unexpected BOM' if !$first && $line =~ /\A\xEF\xBB\xBF/;
            my ( $obj, undef, $removed ) =
              $c->{hash}
              ? DXHash::_badlist_hash( "{\n$line\n}", 'badword', 'legacy' )
              : _parse_text( $line, $c->{legacy} );
            die "invalid records in $c->{name}: $removed" if $removed;
            my @w = $c->{hash} ? keys %$obj : @$obj;

       # All physical entries still count towards the existing limit,
       # including unsupported entries. Verification emits no duplicate warning.
            $s->{entries} += @w;
            die 'physical rule limit exceeded'
              if $s->{entries} > $MAX_RULES * 4;
            for my $word (@w) {
                my $rule = _source_rule( $word, $c->{legacy}, $c->{name},
                    !$s->{verify} );
                if ( defined $rule ) {
                    push @{ $c->{words} }, $rule;
                }
                else {
                    ++$s->{ignored};
                }
            }
            last if _now() >= $deadline;
        }
        return;
    }
    die "invalid scan state $phase";
}

sub _fail {
    my ( $why, $outcome ) = @_;
    my $j = $job or return;

    # No disk commit is performed before the complete new engine is ready.
    # A failed directory sync after rename leaves on-disk state uncertain.
    $last_result = $j->{renamed} ? 'UNCERTAIN' : ( $outcome // 'FAILED' );
    ++$job_stats{$last_result};

    # Do not mask an earlier uncertain disk commit with a rejected or
    # cancelled operation. A successful activation clears that warning.
    $status =
      ( $j->{previous_status} eq 'UNCERTAIN' || $last_result eq 'UNCERTAIN' )
      ? 'UNCERTAIN'
      : ( $last_result eq 'FAILED' ? 'FAILED'
        : $generation ? 'READY'
        :               'UNINITIALIZED' );
    $detail = $why
      . ( $j->{renamed} ? '; disk may have changed; reload explicitly' : '' );

    # Cleanup is also synchronous at the OS boundary.
    eval {
        close $j->{scan}{current}{fh}
          if $j->{scan} && $j->{scan}{current} && $j->{scan}{current}{fh};
    };
    eval { closedir $j->{scan}{dh} if $j->{scan} && $j->{scan}{dh}; };
    eval { close $j->{out}         if $j->{out}; };
    eval { unlink $j->{tmp}        if defined $j->{tmp} && !$j->{renamed}; };
    eval { close $j->{dirfh}       if $j->{dirfh}; };
    _retire( $j->{engine} );
    undef $job;

    # Expected cancellation is not a data/audit failure.
    if ( $last_result eq 'CANCELLED' ) {
        DXDebug::dbg(
"BadWords: job $j->{id} ($j->{op}) CANCELLED; active generation $generation unchanged"
        );
    }
    elsif ( $last_result eq 'REJECTED' ) {
        DXDebug::dbg(
"BadWords: job $j->{id} ($j->{op}) REJECTED; phase $j->{phase}: $detail; active generation $generation unchanged"
        );
    }
    else {
        my $msg =
"BadWords: job $j->{id} ($j->{op}) $last_result; phase $j->{phase}: $detail; active generation $generation unchanged";
        DXDebug::dbg($msg);
        DXHash::_badlist_log($msg);
    }
}

sub _activate {
    my ($j) = @_;
    my $old = $active;
    $active = $j->{engine};
    ++$generation;
    $source_count = $j->{sources};
    $rules_count  = $j->{count};
    ++$job_stats{COMPLETED};
    $ignored_rules = $j->{ignored};
    $status        = 'READY';
    $last_result   = 'COMPLETED';
    $detail        = "job $j->{id} completed";
    $detail .= "; $ignored_rules unsupported rule entries ignored"
      if $ignored_rules;
    undef $job;
    _retire($old);
    my ( $legacy_entries, $legacy_files ) = ( 0, 0 );

    for my $f ( values %{ $j->{files} } ) {
        if ( $f->{legacy} ) {
            ++$legacy_files;
            $legacy_entries += @{ $f->{words} };
        }
    }
    DXDebug::dbg(
"BadWords: loaded $rules_count unique entries from $source_count files (job $j->{id}, $j->{op}, generation $generation)"
    );
    DXDebug::dbg(
"BadWords: loaded $legacy_entries legacy entries from $legacy_files candidate files (independent mojo-compatible literal matcher)"
    );
    if ( $j->{plan} ) {
        DXDebug::dbg( "BadWords: persisted $j->{plan}{name} ($j->{op}: "
              . join( ', ', @{ $j->{words} } )
              . ")" );
    }
}

sub _tick_inner {
    if ($retired) { _reclaim(); return }
    return unless $job;
    my $j = $job;
    my $p = $j->{phase};
    if ( $j->{cancel_requested} ) { _fail( 'cancelled', 'CANCELLED' ); return }
    die 'reload timeout (between callbacks)' if _now() > $j->{deadline};
    if ( $p =~ /\A(?:SCAN_|SOURCE_)/ ) { _scan_step($j); return }
    if ( $p eq 'PLAN' ) {
        $j->{ignored} = $j->{scan}{ignored};
        $j->{files}   = delete $j->{scan}{files};
        delete $j->{scan};

        # The edit plan is a monolithic CPU phase and is timed separately.
        $j->{plan} = _edit_plan( $j->{files}, $j->{op}, $j->{words} );
        if ( $j->{plan} && exists $j->{plan}{rejected} ) {
            _fail( $j->{plan}{rejected}, 'REJECTED' );
            return;
        }
        $j->{sources}     = keys %{ $j->{files} };
        $j->{union_names} = [ keys %{ $j->{files} } ];
        $j->{union_pos}   = 0;
        $j->{union}       = {};
        $j->{phase}       = 'UNION';
        return;
    }
    if ( $p eq 'UNION' ) {
        for ( 1 .. $CHUNK ) {
            my $name = $j->{union_names}[0];
            unless ( defined $name ) { $j->{phase} = 'ORDER'; return }
            my $words = $j->{files}{$name}{words};
            if ( $j->{union_pos} >= @$words ) {
                shift @{ $j->{union_names} };
                $j->{union_pos} = 0;
                next;
            }
            my $w = $words->[ $j->{union_pos}++ ];
            $j->{union}{$w} |= $j->{files}{$name}{legacy} ? 2 : 1;
            die 'rule limit exceeded' if keys( %{ $j->{union} } ) > $MAX_RULES;
        }
        return;
    }
    if ( $p eq 'ORDER' ) {
        $j->{ordered} = [ sort keys %{ $j->{union} } ];
        unless ( @{ $j->{ordered} }
            || $j->{op} eq 'empty'
            || $j->{op} eq 'remove' )
        {
            _fail(
                'empty generation refused; use load/badwords empty to confirm',
                'REJECTED'
            );
            return;
        }
        $j->{phase} = 'BUILD';
        return;
    }
    if ( $p eq 'BUILD' ) {
        my $end = $j->{count} + $CHUNK;
        $end = @{ $j->{ordered} } if $end > @{ $j->{ordered} };
        if ( $end > $j->{count} ) {
            my @b       = @{ $j->{ordered} }[ $j->{count} .. $end - 1 ];
            my @primary = grep { $j->{union}{$_} & 1 } @b;
            $j->{engine}->append_chunk( \@primary ) if @primary;
            for my $w (@b) {
                _legacy_add( $j->{engine}, $w ) if $j->{union}{$w} & 2;
            }
            push @{ $j->{engine}{ordered} }, @b;
            $j->{count} = $end;

            # As in the original add_regex, log individual rules only when
            # requested. Describe the actual policy, not a fictional regex.
            for my $w (@b) {
                DXDebug::dbg(
                    "$w = "
                      . (
                        ( $j->{union}{$w} & 1 )
                        ? ( BadWords::Engine::approximate_rule($w)
                            ? 'normalized'
                            : 'exact' )
                        : ''
                      )
                      . ( ( $j->{union}{$w} & 2 ) ? ' legacy' : '' )
                ) if DXDebug::isdbg('badword');
            }
            return;
        }
        delete $j->{union};
        _start_scan( $j, 1 );
        return;
    }
    if ( $p eq 'VERIFY' ) {
        my $now   = $j->{scan}{files};
        my $files = $j->{files};
        my $plan  = $j->{plan};
        for my $name ( keys %$now ) {
            die 'source set changed during preparation'
              unless exists $files->{$name};
        }
        for my $name ( keys %$files ) {
            next
              if $plan
              && $name eq $plan->{name}
              && !$plan->{exists}
              && !exists $now->{$name};
            die 'source set changed during preparation'
              unless exists $now->{$name};
            my $before =
                $plan && $name eq $plan->{name}
              ? $plan->{before}
              : $files->{$name}{raw};
            die "source changed: $name"
              unless $now->{$name}{raw} eq $before
              && join( ':', @{ $now->{$name}{st} }[ 0, 1 ] ) eq
              join( ':', @{ $files->{$name}{st} }[ 0, 1 ] );
        }
        delete $j->{scan};
        if ($plan) { $j->{phase} = 'WRITE_OPEN' }
        else       { _activate($j) }
        return;
    }
    if ( $p eq 'WRITE_OPEN' ) {
        my ( $fh, $tmp ) =
          tempfile( '.badword-lab-XXXXXX', DIR => $j->{dir}, UNLINK => 0 );
        $j->{out} = $fh;
        $j->{tmp} = $tmp;
        binmode $fh;
        my $plan = $j->{plan};
        my $mode = $plan->{exists} ? ( $plan->{st}[2] & 0777 ) : 0600;
        chmod $mode, $tmp or die "chmod: $!";
        if ( $plan->{exists} ) {
            chown $plan->{st}[4], $plan->{st}[5], $tmp or die "chown: $!";
        }
        $j->{write_pos} = 0;
        $j->{phase}     = 'WRITE';
        return;
    }
    if ( $p eq 'WRITE' ) {
        my $data = $j->{plan}{after};
        my $left = length($data) - $j->{write_pos};
        if ( !$left ) { $j->{phase} = 'SYNC_FILE'; return }
        my $n =
          syswrite( $j->{out}, $data, $left > $READ_CHUNK ? $READ_CHUNK : $left,
            $j->{write_pos} );
        if ( !defined $n ) {
            return if $!{EINTR} || $!{EAGAIN};
            die "write: $!";
        }
        die 'zero write' unless $n;
        $j->{write_pos} += $n;
        return;
    }
    if ( $p eq 'SYNC_FILE' ) {
        $j->{out}->sync or die "sync: $!";
        $j->{phase} = 'CLOSE_FILE';
        return;
    }
    if ( $p eq 'CLOSE_FILE' ) {
        close( delete $j->{out} ) or die "close: $!";
        $j->{phase} = 'COMMIT';
        return;
    }
    if ( $p eq 'COMMIT' ) {

        # A concurrent external writer is unsupported; verify metadata again
        # immediately before rename. No cross-process locking guarantee.

        my $plan = $j->{plan};
        my $path = "$j->{dir}/$plan->{name}";
        if ( $plan->{exists} ) {
            my @st = lstat($path);
            die 'source changed before rename'
              unless @st
              && join( ':', @st[ 0, 1, 7, 9, 10 ] ) eq
              join( ':', @{ $plan->{st} }[ 0, 1, 7, 9, 10 ] );
        }
        else { die 'source appeared before rename' if -e $path || -l $path }
        rename( $j->{tmp}, $path ) or die "rename: $!";
        $j->{renamed} = 1;
        $j->{phase}   = 'SYNC_DIR_OPEN';
        return;
    }
    if ( $p eq 'SYNC_DIR_OPEN' ) {
        sysopen( my $fh, $j->{dir}, O_RDONLY ) or die "open directory: $!";
        $j->{dirfh} = $fh;
        $j->{phase} = 'SYNC_DIR';
        return;
    }
    if ( $p eq 'SYNC_DIR' ) {
        $j->{dirfh}->sync or die "directory sync: $!";
        $j->{phase} = 'SYNC_DIR_CLOSE';
        return;
    }
    if ( $p eq 'SYNC_DIR_CLOSE' ) {
        close( delete $j->{dirfh} ) or die "directory close: $!";
        _activate($j);
        return;
    }
    die "unknown phase $p";
}

sub _tick {
    my $p = $job ? $job->{phase} : $retired ? 'RETIRING' : 'IDLE';

    # Identify the source before the callback changes state. The measured
    # slice includes EOF fstat/close, not just sysread or device latency.

    my $reading = $p eq 'SOURCE_READ' && !$job->{cancel_requested};
    my ( $name, $offset, $size, $scan, $id );
    if ($reading) {
        my $c = $job->{scan}{current};
        ( $name, $offset, $size, $scan, $id ) = (
            $c->{name},  length( $c->{raw} ),
            $c->{st}[7], $job->{scan}{verify} ? 'VERIFY' : 'INITIAL',
            $job->{id}
        );
    }
    my $start = _now();
    my $ok    = eval { _tick_inner(); 1 };
    _fail( $@ || 'callback failure' ) unless $ok;
    $last_slice_us = ( _now() - $start ) * 1e6;
    $max_slice_us  = $last_slice_us if $last_slice_us > $max_slice_us;
    if ($reading) {
        ++$source_read_slices;
        ++$slow_source_reads if $last_slice_us >= SLOW_READ_US;
        if ( $source_read_slices == 1 || $last_slice_us > $max_read_us ) {
            $max_read_us = $last_slice_us;
            (
                $max_read_source, $max_read_offset, $max_read_file_bytes,
                $max_read_scan,   $max_read_job
            ) = ( $name, $offset, $size, $scan, $id );
        }
    }
    $phase_max_us->{$p} = $last_slice_us
      if $last_slice_us > ( $phase_max_us->{$p} // 0 );
    if ( !$job && !$retired && defined $timer ) {
        Mojo::IOLoop->remove($timer);
        undef $timer;
    }
}

sub _request {
    my ( $op, @words ) = @_;
    my $request_start = _now();
    return 'BadWords: busy; use show/badword status' if $job || $retired;
    return 'BadWords: missing local_data'
      unless defined $main::local_data && length $main::local_data;
    return 'BadWords: empty batch'
      if $op =~ /^(?:add|add_global|remove)$/ && !@words;
    return 'BadWords: batch limit 64' if @words > 64;
    for (@words) {
        return
'BadWords: invalid rule (3..32 ASCII; letters/digits, supported compound separators . , ; : _ / + -)'
          unless BadWords::Engine::valid_rule($_);
        $_ = uc $_;
    }
    my %seen;
    @words = grep { !$seen{$_}++ } @words;
    return 'BadWords: load a valid generation before editing'
      if !$generation && $op =~ /^(?:add|add_global|remove)$/;
    my $ok = eval {
        $timer = Mojo::IOLoop->recurring( $INTERVAL => \&_tick );
        defined $timer;
    };
    return 'BadWords: cannot schedule reload' unless $ok;
    $job = {
        id              => ++$next_id,
        op              => $op,
        words           => \@words,
        dir             => $main::local_data,
        data            => $main::data,
        engine          => BadWords::Engine->empty,
        count           => 0,
        deadline        => _now() + $TIMEOUT,
        previous_status => $status
    };
    ++$jobs_queued;
    _start_scan( $job, 0 );
    $status = 'RUNNING';
    $detail = "job $next_id $op queued";
    my $us = ( _now() - $request_start ) * 1e6;
    $max_request_us = $us if $us > $max_request_us;
    return "BadWords: job $next_id queued ($op); show/badword status";
}

# Only at cluster startup, before the event loop starts. Use the same
# validated staged reader, without timers or waits between slices. Preserve
# the historic possibility of an intentionally empty initial dictionary.

sub init {
    die 'BadWords::init is for startup only'
      if $generation || $job || $retired || Mojo::IOLoop->is_running;
    my $r = _request('empty');
    unless ($job) {
        $status      = 'FAILED';
        $last_result = 'FAILED';
        $detail      = $r;
        return status_lines();
    }
    Mojo::IOLoop->remove($timer);
    undef $timer;
    _tick() while $job || $retired;
    return status_lines();
}

sub load {
    my $r = _request('load');
    if ( !$job && !$generation ) {
        $status      = 'FAILED';
        $last_result = 'FAILED';
        $detail      = $r;
    }
    return $r;
}
sub load_empty { return _request('empty') }

sub add_word {
    my @words  = @_;
    my $global = @words && defined( $words[0] ) && lc( $words[0] ) eq 'global';
    shift @words if $global;
    return 'BadWords: global must be the first argument'
      if grep { defined($_) && lc($_) eq 'global' } @words;
    return _request( $global ? 'add_global' : 'add', @words );
}
sub remove_word { return _request( 'remove', @_ ) }

sub cancel {
    return 'BadWords: no pending reload' unless $job;
    return 'BadWords: commit already performed; wait for outcome'
      if $job->{renamed};
    $job->{cancel_requested} = 1;
    return 'BadWords: cancellation queued; active generation unchanged';
}
1;
