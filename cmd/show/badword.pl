# Display the active BadWords rules and administrative diagnostics.
my ($self, $line) = @_;
return (1, $self->msg('e5')) if $self->remotecmd || $self->priv < 6;
$line //= '';
$line =~ s/^\s+|\s+$//g;
return (1, BadWords::status_display_lines()) if lc($line) eq 'status';
return (1, BadWords::status_lines()) if $line =~ /\Astatus\s+raw\z/i;
return (1, BadWords::stats_lines($1)) if $line =~ /\Astats(?:\s+([1-9][0-9]{0,3}))?\z/i;
return (1, BadWords::display_list(0, '')) unless length $line;
return (1, BadWords::display_list(lc($1) eq 'full', '', $2))
    if $line =~ /\A(full|list)(?:\s+([1-9][0-9]{0,3}))?\z/i;
return (1, BadWords::display_list(0, $1)) if $line =~ /\Afind\s+(.+)\z/i;
return (1, BadWords::display_evidence($1)) if $line =~ /\Atest\s+(.+)\z/i;
# Preserve the historical bare-text matching diagnostic alongside the
# requested literal list search. Use FIND for only a literal search.
return (1, BadWords::display_list(0, $line), BadWords::display_evidence($line));
