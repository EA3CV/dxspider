my ($self,$line)=@_;
return (1,$self->msg('e5')) if $self->remotecmd || $self->priv < 6;
$line //= '';
$line =~ s/^\s+|\s+$//g;
return (1,BadWords::status_display_lines()) if lc($line) eq 'status';
return (1,BadWords::status_lines()) if $line =~ /\Astatus\s+raw\z/i;
if ($line =~ /\Astats(?:\s+([1-9][0-9]{0,3}))?\z/i) {return (1,BadWords::stats_lines($1))}
if (!length($line)) {return (1,BadWords::status_lines(),BadWords::page(0,1))}
if ($line =~ /\A(full|list)(?:\s+([1-9][0-9]{0,3}))?\z/i) {return (1,BadWords::page(lc($1) eq 'full',$2))}
my $r=BadWords::evidence($line);
return (1,'No matching rule') unless @$r;
return (1,map { "$_->{rule} [$_->{kind}] $_->{start}..$_->{end}: $_->{fragment}" } @$r);
