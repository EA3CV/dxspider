#
# a class for setting 'bad' (or good) things
#
# This is really a general purpose list handling 
# thingy for determining good or bad objects like
# callsigns. It is for storing things "For Ever".
#
# Things entered into the list are always upper
# cased.
# 
# The files that are created live in /spider/local_data (was data)
# 
# Dunno why I didn't do this earlier but heyho..
#
# Copyright (c) 2001 Dirk Koopman G1TLH
#
#
#

package DXHash;

use DXVars;
use DXUtil;
use DXDebug;

use strict;
use File::Basename qw(basename);
use File::Temp qw(tempfile);
use Data::Dumper;
use File::Copy qw(copy);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use Hash::Util::FieldHash qw(fieldhash);
# Only actual source records live in a managed list's public hash. Keep the
# historical base-call matching index as private, non-record metadata. The
# field hash is tied to object lifetime and is never serialized by put().
fieldhash my %family_index;

sub new
{
	my ($pkg, $name) = @_;

    # Keep unrelated DXHash consumers on the historical path.
    unless (_is_multifile_list($name)) {
        localdata_mv($name);
        my $s = readfilestr($main::local_data, $name);
        my $self = undef;
        $self = eval $s if $s;
        dbg("error in reading $name in DXHash $@") if $@;
        $self = bless({name=>$name}, $pkg) unless defined $self;
        bless($self,$pkg) if ref($self) eq 'HASH';
        return $self;
    }
    my $self = bless {name => $name}, $pkg;
    $family_index{$self} = {};
    return $self unless defined($main::local_data) && length($main::local_data);
    my $migrated = eval { localdata_mv($name); 1 };
    _badlist_log("migration failed for $name: $@") unless $migrated;
    my @paths;
    my $ok = eval { @paths = _list_files($name); 1 };
    _badlist_log("enumeration failed for $name: $@") unless $ok;
    # If migration failed, read the original without trying to rewrite it.
    push @paths, "$main::data/$name" if !$migrated && defined($main::data)
        && -f "$main::data/$name" && !-e "$main::local_data/$name";
    my %merged;
    for my $path (@paths) {
        my $obj;
        my $loaded = eval { $obj = _list_read($path, !$migrated && defined($main::data) && $path eq "$main::data/$name", 1); 1 };
        unless ($loaded) { _badlist_log("source skipped $path: $@"); next; }
        _list_merge_stamp(\%merged, $_, $obj->{$_}) for grep { $_ ne 'name' } keys %$obj;
    }
    _list_publish_merged($self,\%merged);
    return $self;
}

sub put
{
	my $self = shift;
	writefilestr($main::local_data, $self->{name}, undef, $self);
}

sub add
{
	my $self = shift;
	my $n = uc shift;
	my $t = shift || $main::systime;
	$self->{$n} = $t;

	# Managed badlists index existing family matches without inserting a
	# second record. Unrelated DXHash consumers retain their original path.
	my $nn = basecall($n);
	if (exists($family_index{$self})) {
	    $family_index{$self}{$nn}=1 if defined($nn) && length($nn) && $n ne $nn;
	    return;
	}
	$self->{$nn} = $t if defined($nn) && length($nn) && !exists($self->{$nn}) && $n ne $nn;
}

sub del
{
	my $self = shift;
	my $n = uc shift;
	my $exact = shift;
	delete $self->{$n};
	if (exists($family_index{$self})) {
	    unless ($exact) {
	        my $nn = basecall($n);
	        my @ssid = (0..99);
	        delete $self->{"$nn-$_"} for @ssid;
	    }
	    _list_rebuild_family_index($self);
	    return;
	}
	return if $exact;
	my $nn = basecall($n);
	my @ssid = (0..99);
	delete $self->{"$nn-$_"} for @ssid;
}


sub in
{
	my $self = shift;
	my $n = uc shift;
	my $exact = shift;
	
	return 1 if exists($self->{$n});
	my $index=$family_index{$self};
	return 1 if $index && exists($index->{$n});
	return 0 if $exact;
	my $m = basecall($n);
	return defined($m) && length($m) && (exists($self->{$m}) || (defined($index) && exists($index->{$m})));
}

# File-backed lists with layered sources. Keep other DXHash lists unchanged.
sub _is_multifile_list { return $_[0] =~ /\A(?:badnode|baddx|badspotter)\z/; }
sub _inactive_source { return $_[0] =~ /(?:\.(?:bak|backup|old|disabled|orig|save)(?:\.|$)|\.badlist-backup-|~$)/i; }

# Timestamp metadata only: 0 and 1 are historical unknown-date sentinels.
# Keep a truthy 1 in the effective hash, as add() historically substitutes
# the current time for false values. A known date beats an unknown date;
# for duplicate records keep the newest recorded date (copyhash convention).
sub _list_merge_stamp
{
    my ($map,$key,$stamp) = @_;
    $stamp = 1 unless defined($stamp) && $stamp > 1;
    $map->{$key} = $stamp if !exists($map->{$key}) || $stamp > $map->{$key};
}

# Optional metadata in a comment; older text readers still see just the key.
sub _list_text_record
{
    my ($key,$stamp) = @_;
    return "$key # dxhash-added: $stamp\n" if defined($stamp) && $stamp > 1;
    return "$key\n";
}

sub _list_files
{
    my $name = shift;
    my $dir = $main::local_data;
    # DXProt constructs these objects while modules are being loaded.
    # A standalone perl -c may load DXProt before cluster.pl sets local_data.
    # Match the original DXHash behavior in that uninitialized context:
    # do not enumerate files or abort the module load.
    return () unless defined($dir) && length($dir);
    opendir(my $dh, $dir) or die "$name: cannot open $dir: $!";
    my @names = sort grep { /^\Q$name\E(?:\.[^\/]+)?$/ && !_inactive_source($_) && -f "$dir/$_" } readdir($dh);
    closedir($dh);
    return map { "$dir/$_" } @names;
}

sub _list_read
{
    my ($path, $readonly, $startup) = @_;
    my ($name) = basename($path) =~ /^([^.]+)/;
    my ($obj) = _badlist_source($path, 'call', $readonly, !$startup);
    return {name => $name, %$obj};
}

# Read commands without performing recovery writes. Repairs discovered here
# are staged with the requested edits; startup/reload keep their own path.
sub _list_snapshot
{
    my ($path) = @_;
    my @st = lstat($path);
    die "cannot stat $path: $!" unless @st;
    my %info;
    my ($obj,$clean,$removed) = _badlist_source($path,'call',1,0,\%info);
    die "cannot repair symlink $path" if $clean ne $info{raw} && -l $path;
    my ($name) = basename($path) =~ /^([^.]+)/;
    return ({ name=>$name, %$obj }, { %info, clean=>$clean, removed=>$removed, stat=>\@st });
}

sub _list_raw
{
    my ($path) = @_;
    open my $fh,'<',$path or die "open $path: $!";
    binmode($fh) or die "binmode $path: $!";
    my $raw='';
    while (1) {
        my $n=read($fh,my $buf,65536);
        die "read $path: $!" unless defined $n;
        last unless $n;
        $raw.=$buf;
    }
    close($fh) or die "close $path: $!";
    return $raw;
}

# Verify original identity, metadata and bytes, or absence of a new source.
# This detects drift but is not a lock against independent external writers.
sub _list_check
{
    my ($path,$snapshot) = @_;
    if (!$snapshot) {
        die "source appeared before write $path" if -e $path || -l $path;
        return;
    }
    die "cannot modify symlink $path" if -l $path;
    die "not a regular source $path" unless -f $path;
    my @st=lstat($path);
    die "source changed before write $path" unless @st;
    for my $i (0,1,2,4,5,7,9,10) {
        die "source metadata changed before write $path" if $st[$i] != $snapshot->{stat}[$i];
    }
    die "source contents changed before write $path" unless _list_raw($path) eq $snapshot->{raw};
}

# Preserve untouched lines byte-for-byte; in a changed line remove only
# selected tokens, retaining other tokens and the inline comment.
sub _list_edit_text
{
    my ($raw,$before,$after) = @_;
    my %deleted=map { uc($_)=>1 } grep { $_ ne 'name' && !exists $after->{$_} } keys %$before;
    my @added=sort grep { $_ ne 'name' && !exists $before->{$_} } keys %$after;
    my @lines;
    for my $line (split /(?<=\n)/,$raw) {
        if ($line =~ /^\s*(?:#|$)/) { push @lines,$line; next; }
        my $body=$line;
        my $eol=($body =~ s/(\r?\n)\z//) ? $1 : '';
        my $comment=($body =~ s/([ \t]+#.*)\z//) ? $1 : '';
        my @tokens=grep { length } split /[ \t]+/,$body;
        if (!grep { $deleted{uc $_} } @tokens) { push @lines,$line; next; }
        # Preserve whitespace and spelling of retained tokens. If every
        # token was removed, keep its comment as a standalone comment.
        $body =~ s/([^ \t]+)/$deleted{uc $1} ? '' : $1/ge;
        my $stamp_comment = $comment =~ /\A[ \t]+# dxhash-added: [0-9]{1,18}[ \t]*\z/;
        if ($body =~ /\S/) {
            # A marker on a multi-token line did not describe any one key.
            # Keep it standalone rather than attaching it to a survivor.
            if ($stamp_comment && @tokens > 1) { push @lines,$body."\n",$comment.$eol; }
            else { push @lines,$body.$comment.$eol; }
        }
        elsif (length $comment && !$stamp_comment) { push @lines,$comment.$eol; }
    }
    my $out=join('',@lines);
    $out.="\n" if @added && length($out) && $out !~ /\n\z/;
    $out.=join('',map { _list_text_record($_,$after->{$_}) } @added);
    return $out;
}

sub _list_stage
{
    my ($path,$raw,$snapshot,$template) = @_;
    my ($fh,$tmp)=tempfile($template || '.badlist-edit-XXXXXX',DIR=>dirname($path),UNLINK=>0);
    my $ok=eval {
        binmode($fh) or die "binmode $tmp: $!";
        print {$fh} $raw or die "write $tmp: $!";
        close($fh) or die "close $tmp: $!";
        if ($snapshot) {
            my @st=@{$snapshot->{stat}};
            my @ts=stat($tmp);
            die "cannot stat $tmp" unless @ts;
            if ($ts[4] != $st[4] || $ts[5] != $st[5]) {
                chown($st[4],$st[5],$tmp) or die "chown $tmp: $!";
            }
            chmod($st[2] & 07777,$tmp) or die "chmod $tmp: $!";
        }
        1;
    };
    unless ($ok) { my $err=$@; close($fh) if fileno($fh); unlink($tmp); die $err; }
    return $tmp;
}

sub _list_replace
{
    my ($tmp,$path)=@_;
    rename($tmp,$path) or die "rename $tmp to $path: $!";
}

sub _list_publish
{
    my ($self,$paths,$data)=@_;
    my %merged;
    for my $path (@$paths) {
        _list_merge_stamp(\%merged, $_, $data->{$path}{$_}) for grep { $_ ne 'name' } keys %{$data->{$path}};
    }
    _list_publish_merged($self,\%merged);
}

# Publish source records and the private matching index from one snapshot.
# Iteration order and canonical key assignment are the same as the previous
# add() loop; only the redundant materialized base records are removed.
sub _list_publish_merged
{
    my ($self,$merged) = @_;
    my %records=(name=>$self->{name});
    for my $key (sort keys %$merged) {
        $records{uc($key)}=$merged->{$key} || $main::systime;
    }
    %$self=%records;
    _list_rebuild_family_index($self);
}

sub _list_rebuild_family_index
{
    my ($self)=@_;
    my %index;
    for my $key (grep { $_ ne 'name' } keys %$self) {
        my $base=basecall($key);
        $index{$base}=1 if defined($base) && length($base) && $key ne $base;
    }
    $family_index{$self}=\%index;
}

sub _list_is_explicit
{
    my ($self,$key)=@_;
    return exists($self->{uc($key)});
}

# Stage all replacement files and rollback copies before touching any source.
# On a normal write/rename failure, undo every completed rename in reverse.
# Multiple renames cannot be crash-atomic; independent writers are not locked.
sub _list_commit
{
    my ($self,$edits,$snapshots)=@_;
    my (%stage,%backup,%repair_backup,@done,%retain,%installed);
    my @paths=sort keys %$edits;
    my $ok=eval {
        _list_check($_,$snapshots->{$_}) for @paths;
        for my $path (@paths) {
            my $old=$snapshots->{$path};
            $stage{$path}=_list_stage($path,$edits->{$path},$old);
            $backup{$path}=_list_stage($path,$old->{raw},$old) if $old;
            if ($old && $old->{raw} ne $old->{clean}) {
                my $dir="$main::local_data/badlist-backups";
                make_path($dir,{mode=>0700}) unless -d $dir;
                my $base=basename($path).'.'.time."-$$-XXXXXX";
                $repair_backup{$path}=_list_stage("$dir/backup",$old->{raw},undef,$base);
            }
        }
        _list_check($_,$snapshots->{$_}) for @paths;
        for my $path (@paths) {
            _list_check($path,$snapshots->{$path});
            _list_replace($stage{$path},$path);
            push @done,$path;
            my @st=lstat($path);
            die "cannot stat installed source $path" unless @st;
            $installed{$path}={raw=>$edits->{$path},stat=>\@st};
        }
        1;
    };
    my $err=$@;
    if (!$ok) {
        my @errors;
        for my $path (reverse @done) {
            my $restored=eval {
                die "cannot verify installed source $path" unless $installed{$path};
                _list_check($path,$installed{$path});
                if ($snapshots->{$path}) { _list_replace($backup{$path},$path); }
                else { unlink($path) or die "unlink $path: $!"; }
                1;
            };
            unless ($restored) {
                push @errors,$@;
                $retain{$path}=1;
                push @errors,"rollback copy retained at $backup{$path}" if $backup{$path};
            }
        }
        if (@errors) {
            # A second I/O failure makes rollback impossible. Report it,
            # retain recovery copies, and try to reflect actual disk state.
            my $reloaded=eval {
                my @actual=_list_files($self->{name});
                my %actual=map { $_=>_list_read($_,1,1) } @actual;
                _list_publish($self,\@actual,\%actual);
                1;
            };
            push @errors,"live state could not be refreshed: $@" unless $reloaded;
            $err.="; rollback incomplete: ".join('; ',@errors);
            _badlist_log($err);
        }
    }
    if ($ok) {
        for my $path (sort keys %repair_backup) {
            my $old=$snapshots->{$path};
            _badlist_log("repaired $path format=$old->{kind} removed=$old->{removed} backup=$repair_backup{$path}");
            _badlist_prune("$main::local_data/badlist-backups",basename($path));
        }
    }
    # Recovery backups are retained on success or if rollback was incomplete.
    my @discard_repair= $ok || %retain ? () : values %repair_backup;
    for my $tmp (values %stage, @discard_repair, map { $retain{$_} ? () : $backup{$_} } keys %backup) {
        _badlist_log("cannot remove staging file $tmp: $!") if -e $tmp && !unlink($tmp);
    }
    die $err unless $ok;
}

sub _list_command
{
    my ($self, $op, $priv, $noline, $dxchan, $line) = @_;
    my $name = $self->{name};
    die "$name: local_data not initialized" unless defined($main::local_data) && length($main::local_data);
    return (1, $dxchan->msg('e5')) unless $dxchan->priv >= $priv;
    my @calls = map { uc $_ } grep { length } split /\s+/, $line;
    # GLOBAL is a reserved destination selector for SET only.
    my $global = $op eq 'set' && @calls && $calls[0] eq 'GLOBAL';
    shift @calls if $global;
    return (1, $noline) unless @calls;
    return (1, "Usage: set/$name [global] <call> ...")
        if $op eq 'set' && grep { $_ eq 'GLOBAL' } @calls;
    my $local = "$main::local_data/$name." . ($global ? 'global' : 'local');
    return (1, $global ? "Operation failed: invalid global list entry" : "Operation failed: invalid list entry")
        if $op eq 'set' && grep { !_badlist_token($_, 'call') } @calls;
    if ($global) {
        return (1, "Operation failed: not a writable regular source $local")
            if -l $local || (-e $local && !-f $local);
    }
    my @paths = _list_files($name);
    my (%data,%snapshots);
    for my $path (@paths) {
        ($data{$path},$snapshots{$path}) = _list_snapshot($path);
    }
    my %before = map { $_ => { %{$data{$_}} } } @paths;
    my @out;
    my @removed;
    my @added;
    my %changed;
    for my $call (@calls) {
        my @found = grep { exists $data{$_}{$call} } @paths;
        if ($op eq 'set') {
            # A global request must persist the entry in that source even
            # if it is already present in another layer. Never move or
            # remove the other entry. Ordinary SET retains its union check.
            if ($global ? exists($data{$local}) && exists($data{$local}{$call}) : @found) {
                push @out, $dxchan->msg('hasha', $call, $name); next;
            }
            if (!exists $data{$local}) { $data{$local} = { name => $name }; push @paths, $local; }
            $data{$local}{$call} = $main::systime || time;
            $changed{$local} = 1;
            push @added,[scalar(@out),$call,$self->in($call,1) && !_list_is_explicit($self,$call)];
            push @out, undef;
        } else {
            push @removed, [scalar(@out),$call,scalar(@found)];
            if (!@found) { push @out, undef; next; }
            for my $path (@found) { delete $data{$path}{$call}; $changed{$path} = 1; }
            push @out, undef;
        }
    }
    my %edits=map { $_=>$snapshots{$_}{clean} }
        grep { $snapshots{$_}{raw} ne $snapshots{$_}{clean} } keys %snapshots;
    for my $path (sort keys %changed) {
        my $old=$snapshots{$path};
        my $raw=$old ? $old->{clean} : '';
        if ($path =~ /\.[^\/]+$/) {
            $edits{$path}=_list_edit_text($raw,$before{$path} || {},$data{$path});
        } else {
            my $d=Data::Dumper->new([$data{$path}]);
            $d->Indent(1); $d->Terse(1); $d->Quotekeys(0); $d->Sortkeys(1);
            $edits{$path}=$d->Dumpxs;
        }
    }
    _list_commit($self,\%edits,\%snapshots);
    _list_publish($self,\@paths,\%data);
    # Report the committed final state, not just the requested source edit.
    # A match computed from other records is not a second stored record.
    for my $result (@added) {
        my ($i,$call,$was_derived)=@$result;
        if (!$self->in($call,1) || !_list_is_explicit($self,$call)) {
            $out[$i]="$call: stored entry not present in the published inventory of $name";
        } elsif ($was_derived) {
            $out[$i]="$call added as a stored entry in $name (previously matched by existing rules)";
        } else {
            $out[$i]=$dxchan->msg('hashb',$call,$name);
        }
    }
    for my $result (@removed) {
        my ($i,$call,$found)=@$result;
        if (_list_is_explicit($self,$call)) {
            $out[$i]="$call remains a stored entry in $name; source records still present";
        } else {
            $out[$i]=$dxchan->msg($found ? 'hashc' : 'hashd',$call,$name);
            # Removing a record is not a change to the matching policy.
            $out[$i].=' (existing matching rules still apply)' if $self->in($call);
        }
    }
    return (1,@out);
}

# this is really just a general shortcut for all commands to
# set and unset values 
sub set
{
	my ($self, $priv, $noline, $dxchan, $line) = @_;
	return $self->_list_command('set', $priv, $noline, $dxchan, $line) if _is_multifile_list($self->{name});
	return (1, $dxchan->msg('e5')) unless $dxchan->priv >= $priv;
	my @f = split /\s+/, $line;
	return (1, $noline) unless @f;
	my $f;
	my @out;
	
	foreach $f (@f) {

		if ($self->in($f, 1)) {
			push @out, $dxchan->msg('hasha',uc $f, $self->{name});
			next;
		}
		$self->add($f, $main::systime);
		push @out, $dxchan->msg('hashb', uc $f, $self->{name});
	}
	$self->put;
	return (1, @out);
}

# this is really just a general shortcut for all commands to
# set and unset values 
sub unset
{
	my ($self, $priv, $noline, $dxchan, $line) = @_;
	return $self->_list_command('unset', $priv, $noline, $dxchan, $line) if _is_multifile_list($self->{name});
	return (1, $dxchan->msg('e5')) unless $dxchan->priv >= $priv;
	my @f = split /\s+/, $line;
	return (1, $noline) unless @f;
	my $f;
	my @out;
	
	foreach $f (@f) {

		unless ($self->in($f, 1)) {
			push @out, $dxchan->msg('hashd', uc $f, $self->{name});
			next;
		}
		$self->del($f, 1);
		push @out, $dxchan->msg('hashc', uc $f, $self->{name});
	}
	$self->put;
	return (1, @out);
}

sub show
{
	my ($self, $priv, $dxchan) = @_;
	return (1, $dxchan->msg('e5')) unless $dxchan->priv >= $priv;
	
	my @out;
	for (sort keys %{$self}) {
		next if $_ eq 'name';
		my $date = _is_multifile_list($self->{name}) && (!defined($self->{$_}) || $self->{$_} <= 1)
		    ? 'Unknown' : cldatetime($self->{$_});
		push @out, $dxchan->msg('hashe', $_, $date);
	}
	return (1, @out);
}


# Administrative inventory: show actual stored records only. The heading
# deliberately does not claim that this is an effective matching diagnostic.
sub show_entries
{
    my ($self, $priv, $dxchan, $query) = @_;
    return (1, $dxchan->msg('e5')) unless $dxchan->priv >= $priv;
    $query //= '';
    $query =~ s/^\s+|\s+$//g;
    my $needle = uc $query;
    my @stored = sort grep { $_ ne 'name' } keys %$self;
    my $search = length $needle;
    my @rows = grep { index(uc($_), $needle) == 0 } @stored;
    my $name = uc $self->{name};
    my @out = $search ? ('Search: stored callsign prefix (case-insensitive)')
        : ("$name - stored entries", '',
           sprintf('Entries: %d of %d', scalar @rows, scalar @stored));
    if (@rows) {
        push @out, _list_display_rows($self,\@rows);
    } else {
        push @out, 'No matching entries.';
    }
    push @out, '' if $search;
    return (1, @out);
}

sub _list_display_rows
{
    my ($self,$rows)=@_;
    my @out;
    # Display unknown historical dates honestly. Use two pairs where possible.
    my $width = 8;
    for (@$rows) { $width = length($_) if length($_) > $width; }
    $width = 53 if $width > 53;
    my $date_width = 17;
    my $fmt = "%-${width}s  %-${date_width}s";
    my $header = sprintf($fmt, 'Callsign', 'Timestamp (UTC)');
    my $rule = ('-' x $width) . '  ' . ('-' x $date_width);
    my $columns = 2 * length($header) + 3 <= 76 ? 2 : 1;
    push @out, join('   ', ($header) x $columns), join('   ', ($rule) x $columns);
    my @line;
    for my $key (@$rows) {
        my $call=$key;
        my $date = _is_multifile_list($self->{name}) && (!defined($self->{$key}) || $self->{$key} <= 1)
            ? 'Unknown' : cldatetime($self->{$key});
        if (length($call) > $width) {
            push @out, join('   ', @line) if @line;
            @line = ();
            while (length($call) > $width) { push @out, substr($call, 0, $width, ''); }
        }
        push @line, sprintf($fmt, $call, $date);
        if (@line == $columns) { push @out, join('   ', @line); @line = (); }
    }
    push @out, join('   ', @line) if @line;
    return @out;
}


# Shared data-only bad-list recovery. Each consumer validates the exact
# sources it will load, after any migration. Never evaluate list contents.
sub _badlist_log {
    my ($msg) = @_;
    my $ok = defined(&DXLog::LogDbg) && eval { DXLog::LogDbg('audit', "DXHash badlist: $msg"); 1 };
    unless ($ok) {
        eval { DXDebug::dbg("DXHash badlist: $msg"); 1 } or eval { warn "DXHash badlist: $msg\n"; 1 };
    }
}
# Keep only the most recent copies in badlist-backups for one list; older ones
# are removed when a new copy is made. Failures here never affect the repair.
my $badlist_backups_keep = 20;
sub _badlist_prune {
    my ($dir,$name) = @_;
    my $removed = eval {
        opendir(my $dh,$dir) or die "opendir $dir: $!";
        my @f = map { $_->[0] } sort { $b->[1] <=> $a->[1] || $b->[0] cmp $a->[0] }
                map { [$_,(lstat "$dir/$_")[9]] }
                grep { /^\Q$name\E\.\d+-/ && -f "$dir/$_" && !-l "$dir/$_" } readdir($dh);
        closedir($dh);
        my $n = 0;
        for my $f (@f[$badlist_backups_keep .. $#f]) { $n++ if unlink("$dir/$f"); }
        $n;
    };
    _badlist_log("removed $removed old backup(s) of $name in $dir") if $removed;
    return;
}
sub _badlist_write {
    my ($path,$src,$out,$removed,$kind) = @_;
    return if $src eq $out;
    my $backup_dir = "$main::local_data/badlist-backups";
    make_path($backup_dir, { mode => 0700 }) unless -d $backup_dir;
    my $bak = "$backup_dir/" . basename($path) . "." . time . "-$$";
    my $seq = 0;
    $bak .= "." . ++$seq while -e $bak;
    # Copy the exact bytes inspected, and refuse to overwrite a concurrently changed source.
    my $current = readfilestr($path);
    $current = '' if !defined($current) && -z $path;
    die "source changed during repair $path" unless defined($current) && $current eq $src;
    copy($path,$bak) or die "backup $path -> $bak: $!";
    _badlist_prune($backup_dir,basename($path));
    my ($fh,$tmp) = tempfile('.badlist-check-XXXXXX',DIR=>dirname($path),UNLINK=>0);
    my @st = stat($path);
    my $mode = $st[2] & 07777;
    my $ok = eval {
        my @ts = stat($tmp);
        if ($ts[4] != $st[4] || $ts[5] != $st[5]) { chown($st[4],$st[5],$tmp) or die "chown $tmp: $!"; }
        chmod($mode,$tmp) or die "chmod $tmp: $!";
        print {$fh} $out or die "write $tmp: $!";
        close($fh) or die "close $tmp: $!";
        my $current=readfilestr($path);
        $current='' if !defined($current) && -z $path;
        die "source changed during repair $path" unless defined($current) && $current eq $src;
        rename($tmp,$path) or die "rename $tmp: $!";
        1;
    };
    if (!$ok) { my $err=$@; close($fh) if fileno($fh); unlink($tmp); die $err; }
    _badlist_log("repaired $path format=$kind removed=$removed backup=$bak");
}
# Parse the native Data::Dumper format without executing it. Recovery is
# deliberately limited to complete literal key/value records, never guessing
# timestamps or interpreting arbitrary Perl expressions.
sub _badlist_hash {
    my ($src,$name,$type) = @_;
    my %clean;
    my ($removed,$changed,$named) = (0,0,0);
    my $body = $src;
    $changed++ if $body =~ s/\A\xEF\xBB\xBF//;
    my $blessed = $body =~ /\A\s*bless\s*\(/;
    $changed++ unless $body =~ s/\A\s*(?:bless\s*\(\s*)?\{//;
    if ($blessed) { $changed++ unless $body =~ s/\}\s*,\s*['"]DXHash['"]\s*\)\s*;?\s*\z//; }
    else { $changed++ unless $body =~ s/\}\s*;?\s*\z//; }
    # Missing commas between physical rows are repairable.
    $changed++ if $body =~ /[^,\s]\s*\n\s*[^\s#]/;
    # Data::Dumper emits one record per line. Also accept compact literal
    # records; a comma inside an invalid quoted key is not a separator.
    for my $line (split /\n/, $body) {
        next if $line =~ /^\s*(?:#.*)?$/;
        my @records;
        my $start=0; my $quote='';
        for (my $i=0; $i<length($line); ++$i) {
            my $c=substr($line,$i,1);
            if ($quote) { $quote='' if $c eq $quote; }
            elsif ($c eq "'" || $c eq '"') { $quote=$c; }
            elsif ($c eq ',') { push @records,substr($line,$start,$i-$start); $start=$i+1; }
            elsif ($c eq '#') { $line=substr($line,0,$i); last; }
        }
        push @records,substr($line,$start);
        $changed++ if grep { /^\s*$/ } @records[0..$#records-1];
        for my $row (@records) {
            next if $row =~ /^\s*$/;
            if ($row =~ /^\s*(?:'([^']*)'|"([^"\\]*)"|([A-Za-z0-9_\/-]+))\s*=>\s*(?:'([^']*)'|"([^"\\]*)"|([0-9]+))\s*$/) {
                my $key = defined($1) ? $1 : defined($2) ? $2 : $3;
                my $val = defined($4) ? $4 : defined($5) ? $5 : $6;
                if ($key eq 'name') { $named++; $changed++ if $val ne $name || $named > 1; next; }
                if (_badlist_token($key,$type) && $val =~ /\A[0-9]+\z/ && length($val) <= 18) {
                    $changed++ if exists $clean{$key};
                    $changed++ if $row =~ /=>\s*0[0-9]+\s*$/ || $row =~ /^\s*0[0-9]+\s*=>/;
                    # Unquoted digit-leading mixed keys, slash and hyphen
                    # are not native Perl barewords; reserialize them.
                    $changed++ if $row =~ /^\s*[0-9A-Za-z_\/-]+\s*=>/ && $key !~ /\A(?:[A-Za-z_][A-Za-z0-9_]*|[0-9]+)\z/;
                    $clean{$key} = $val;
                    next;
                }
            }
            $removed++;
        }
    }
    $changed++ unless $named == 1;
    my $out = $src;
    if ($changed || $removed) {
        $out = Data::Dumper->new([bless({name=>$name,%clean}, 'DXHash')])->Indent(1)->Terse(1)->Quotekeys(0)->Sortkeys(1)->Dump;
    }
    return (\%clean,$out,$removed);
}
sub _badlist_token {
    my ($token,$type) = @_;
    return $token =~ /\A[A-Za-z0-9_\/-]+\z/ if $type eq 'call';
    return $token =~ /\A[A-Za-z0-9_]+\z/ if $type eq 'word';
    # Legacy badw_regex words are literal tokens, including punctuation.
    return $token =~ /\A[^\x00-\x20\x7f]+\z/ if $type eq 'legacy';
    return 0;
}
sub _badlist_text {
    my ($src,$type,$stamps) = @_;
    my (@tokens,@keep); my $removed=0;
    my $first=1;
    for my $line (split /(?<=\n)/,$src) {
        my $v=$line;
        my $bom=$first && ($v =~ s/\A\xEF\xBB\xBF//);
        $first=0;
        $v =~ s/\r?\n\z//;
        if ($v =~ /^\s*(?:#|$)/) { push @keep,($bom ? "$v\n" : $line); next; }
        my $comment='';
        if ($type ne 'legacy' && $v =~ s/(\s+#.*)\z//) { $comment=$1; }
        $v =~ s/\A[ \t]+|[ \t]+\z//g;
        my @parts=split /[ \t]+/, $v;
        my @good;
        for my $token (@parts) {
            my $valid = $type eq 'ip' ? eval { DXCIDR::valid_spec($token) } : _badlist_token($token,$type);
            if ($valid) { push @good,$token; push @tokens,$token; }
            else { ++$removed; }
        }
        # Only the three timestamped callsign lists request this map.
        # Single-token records may carry a strictly formatted date comment.
        if ($stamps && @good) {
            my $stamp = (@parts == 1 && @good == 1 &&
                $comment =~ /\A[ \t]+# dxhash-added: ([0-9]{1,18})[ \t]*\z/) ? $1 : 1;
            _list_merge_stamp($stamps, uc($_), $stamp) for @good;
        }
        if ($type eq 'ip') {
            if (!$bom && @good == 1 && @parts == 1 && $line eq $good[0]."\n") { push @keep,$line; next; }
            if (@good) { push @keep, map { "$_\n" } @good; $comment =~ s/^\s+//; push @keep, "$comment\n" if length $comment; }
            elsif (length $comment) { $comment =~ s/^\s+//; push @keep,"$comment\n"; }
            next;
        }
        if (!$bom && @good == @parts) { push @keep,$line; }
        elsif (@good) {
            if ($stamps && @parts > 1 && @good == 1 && $comment =~ /\A[ \t]+# dxhash-added: [0-9]{1,18}[ \t]*\z/) {
                push @keep, $good[0]."\n",$comment."\n";
            } else { push @keep, join(' ',@good).$comment."\n"; }
        }
        elsif (length $comment) { $comment =~ s/^\s+//; push @keep,"$comment\n"; }
    }
    return (\@tokens,join('',@keep),$removed);
}
# A complete native list is a closed envelope: bless( { ... }, 'DXHash' ) or { ... }. Empty, garbage and truncated
# files do not have it. Read-only check used by manual loads.
sub _badlist_envelope_ok {
    my ($src) = @_;
    my $b = $src; $b =~ s/\A\xEF\xBB\xBF//;
    return $b =~ /\A\s*bless\s*\(\s*\{.*\}\s*,\s*['"]DXHash['"]\s*\)\s*;?\s*\z/s if $b =~ /\A\s*bless\s*\(/;
    return $b =~ /\A\s*\{.*\}\s*;?\s*\z/s;
}
sub _badlist_source {
    my ($path,$type,$readonly,$strict_write,$info) = @_;
    die "not a regular source $path" unless -f $path;
    open(my $fh,'<',$path) or die "open $path: $!";
    binmode($fh);
    my $src='';
    while (1) { my $n=read($fh,my $buf,65536); die "read $path: $!" unless defined $n; last unless $n; $src.=$buf; }
    close($fh) or die "close $path: $!";
    die "HTML/XML document rejected: $path"
        if $src =~ /<(?:!DOCTYPE\s+html\b|\?xml\b|html\b|head\b|body\b|title\b|\/html\s*>)/i;
    my ($name) = basename($path) =~ /^([^.]+)/;
    my ($obj,$out,$removed,$kind);
    my $dated = $type eq 'call' && _is_multifile_list($name);
    if (($type eq 'call' || $type eq 'word') && (basename($path) eq $name || $src =~ /\A(?:\xEF\xBB\xBF)?\s*(?:bless\s*\(|\{)/ || $src =~ /^\s*(?:[A-Za-z0-9_\/-]+|'[^'\n]*'|"[^"\n]*")\s*=>\s*(?:[0-9]+|['"][0-9]+['"])\s*,?\s*$/m)) {
        ($obj,$out,$removed)=_badlist_hash($src,$name,$type);
        $kind='hash';
        if (basename($path) ne $name) {
            $out=join('',map { $dated ? _list_text_record($_,$obj->{$_}) : "$_\n" } sort keys %$obj);
            $kind='hash-to-text';
        }
    } else {
        my ($tokens,%stamps);
        ($tokens,$out,$removed)=_badlist_text($src,$type,$dated ? \%stamps : undef);
        $obj=$dated ? \%stamps : ($type eq 'call' || $type eq 'word') ? {map { uc($_)=>($main::systime || time) } @$tokens} : $tokens;
        $kind=$type;
    }
    # Manual load (strict): never replace the active table, nor rewrite the file, with content that is not a complete
    # and valid list. Startup and read-only callers do not pass strict_write and keep the historical recovery.
    if ($strict_write) {
        die "invalid list format (incomplete or missing envelope): $path\n" if $kind =~ /\Ahash/ && !_badlist_envelope_ok($src);
        die "invalid list format ($removed invalid records): $path\n" if $removed;
    }
    if ($src ne $out && !$readonly && !-l $path) {
        my $ok=eval { _badlist_write($path,$src,$out,$removed,$kind); 1 };
        unless ($ok) { my $err=$@; die $err if $strict_write; _badlist_log("repair not persisted $path; using recovered records in memory: $err"); }
    }
    if ($src ne $out && -l $path) { die "cannot repair symlink $path" if $strict_write; _badlist_log("source is a symlink; using recovered records without rewriting $path"); }
    if ($info) { $info->{raw}=$src; $info->{kind}=$kind; }
    return ($obj,$out,$removed);
}
1;
