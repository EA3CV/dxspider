my ($self,$line)=@_;
return (1,$self->msg('e5')) if $self->remotecmd || $self->priv < 6;
return (1,BadWords::add_word(split ' ',($line // '')));
