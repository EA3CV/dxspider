# Queue a BadWords reload; return before scheduled stages run.
my ($self,$line)=@_;
return (1,$self->msg('e5')) if $self->priv < 9 || $self->remotecmd;
$line //= '';
$line =~ s/^\s+|\s+$//g;
return (1,BadWords::cancel()) if lc($line) eq 'cancel';
return (1,BadWords::load_empty()) if lc($line) eq 'empty';
return (1,'Usage: load/badwords [cancel|empty]') if length $line;
return (1,BadWords::load());
