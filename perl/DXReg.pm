#
# DXReg.pm - DXSpider Registration subsystem
#
# Description:
#   Native DXSpider registration management for user requests,
#   acceptance/rejection, password handling, registration removal,
#   historical persistence and optional email/Telegram notifications.
#
# Data:
#   /spider/local_data/registration.json
#
# Templates:
#   /spider/local_data/reg_templates/
#
# Configuration:
#   /spider/local/DXVars.pm
#
# Version : 1.7
# Date    : 16-Sep-2026
#

# Copyright (c) 2026 Dirk Koopman G1TLH
#
package DXReg;

use strict;
use warnings;

use DXDebug;
use DXLog ();
use DXUtil;
use DXUser;
use DXChannel;

use Fcntl qw(:flock O_RDONLY O_WRONLY O_CREAT O_NOFOLLOW O_NONBLOCK O_DIRECTORY);
use File::Temp qw(tempfile);
use File::Basename qw(dirname);
use IO::Handle ();
use JSON::PP ();
use Encode qw(encode);
use MIME::Base64 qw(encode_base64);

our $VERSION = '1.9';


my @requests;
my %by_id;
my %by_call;

my $next_id = 1;
my $ready   = 0;
my $telegram_ua;


# ------------------------------------------------------------
# init
#
# Called from cluster.pl after DXProt->init() and before
# scripts/startup.
#
# When registration is enabled:
#
#   $reqreg    = 1
#   $passwdreq = 0
#
# ------------------------------------------------------------

sub init
{
    # Replay before reading history, even if registration was disabled since
    # the last start. A failed replay must not expose an inconsistent node.
    $ready = 0;
    _recover_history_outbox();
    return 1 unless $main::reg_enable;

    $main::reqreg    = 1;
    $main::passwdreq = 0;

    my ($ok, $err) = _load();

    unless ($ok) {
        DXLog::LogDbg('err', "DXReg: $err");
        $ready = 0;
        return;
    }

    $ready = 1;

    DXLog::LogDbg(
        'registration',
        sprintf(
            'DXReg v%s initialised: reqreg=1 passwdreq=0, %d request(s)',
            $VERSION,
            scalar @requests
        )
    );

    return 1;
}


sub ready
{
    return $ready;
}


# Registration messages remain on this node and are not copied to SMTP.
sub _local_registration_notice
{
    my ($to, $subject, $lines) = @_;
    my $ok = eval {
        require DXMsg;
        DXMsg::store_local_registration(uc($to // ''), $subject, $lines);
        1;
    };
    DXLog::LogDbg('err', "DXReg: local SP notification failed: $@") unless $ok;
    return $ok;
}

sub _flush_local_sp
{
    my ($r) = @_;
    return 1 unless ref($r) eq 'HASH' && $r->{sp_pending};
    my $kind = $r->{sp_pending};
    return 0 unless $kind =~ /\A(?:REQUEST|ACCEPTED|REJECTED)\z/;
    my $id = int($r->{id});
    my $to = $kind eq 'REQUEST' ? uc($main::myalias // '') : uc($r->{call} // '');
    my $subject = $kind eq 'REQUEST' ? "REGISTER #$id" : "REGISTRATION $kind #$id";
    my @body = $kind eq 'REQUEST' ? (
        "Call: $r->{call}", "Email: $r->{email}",
        "Language: $r->{language}",
        'SSIDs: ' . join(',', @{ $r->{requested_ssids} || [] }),
        "Review with show/register $id"
    ) : $kind eq 'ACCEPTED' ? (
        "Your registration request #$id has been accepted.",
        'Please contact your SYSOP for login credentials if needed.',
        (defined($r->{note}) && length($r->{note}) ? "Note: $r->{note}" : ())
    ) : (
        "Your registration request #$id has been rejected.",
        (defined $r->{note} ? "Note: $r->{note}" : ())
    );
    my $ok = eval {
        require DXMsg;
        DXMsg::store_local_registration($to, $subject, \@body)
            unless DXMsg::local_registration_exists($to, $subject);
        1;
    };
    unless ($ok) {
        DXLog::LogDbg('err', "DXReg: local SP delivery pending for #$id ($kind): $@");
        return 0;
    }
    delete $r->{sp_pending};
    my ($saved, $err) = _save();
    unless ($saved) {
        $r->{sp_pending} = $kind;
        DXLog::LogDbg('err', "DXReg: local SP ACK save failed for #$id: $err");
        return 0;
    }
    return 1;
}

sub _flush_pending_local_sp
{
    _flush_local_sp($_) for grep { $_->{sp_pending} } @requests;
}

# ------------------------------------------------------------
# create_request
# ------------------------------------------------------------

sub create_request
{
    my (%arg) = @_;

    return (0, 'registration subsystem is not available')
        unless $ready;

    my $call = uc($arg{call} // '');
    $call =~ s/^\s+//;
    $call =~ s/\s+$//;

    return (0, 'callsign is required')
        unless length $call;

    my ($valid_call, $call_err) = _validate_call($call);
    return (0, $call_err) unless $valid_call;

    my $email = $arg{email} // '';
    $email =~ s/^\s+//;
    $email =~ s/\s+$//;

    return (0, 'email address is required')
        unless length $email;

    return (0, 'invalid email address')
        unless _validate_email($email);

    my $name = $arg{name} // '';
    return (0, 'invalid name') if ref $name;
    $name =~ s/^\s+//;
    $name =~ s/\s+$//;
    return (0, 'name is too long') if length($name) > 80;

    return (0, 'invalid locator') if ref($arg{locator});
    my $locator = uc($arg{locator} // '');
    $locator =~ s/^\s+|\s+$//g;
    return (0, 'invalid locator') if length($locator) && !is_qra($locator);

    my $comment = $arg{comment} // '';
    return (0, 'invalid comment') if ref $comment;
    $comment =~ s/\r\n?/\n/g;
    $comment =~ s/^\s+//;
    $comment =~ s/\s+$//;
    return (0, 'comment is too long') if length($comment) > 500;

    my $language = uc($arg{language} // '');
    $language =~ s/^\s+//;
    $language =~ s/\s+$//;

    $language = 'EN' unless length $language;

    return (0, 'language must be a two-letter code')
        unless $language =~ /^[A-Z]{2}$/;

    my @ssids = @{ $arg{ssids} || [] };

    my ($valid_ssids, $ssid_err, $clean_ssids)
        = _validate_ssids(@ssids);

    return (0, $ssid_err)
        unless $valid_ssids;

    my $source = uc($arg{source} // 'USER');
    $source = 'USER' unless $source eq 'SYSOP';

    my $ip;
    $ip = "$arg{ip}"
        if defined $arg{ip} && length $arg{ip};

    # One simultaneous PENDING request per CALL.
    if (my $ids = $by_call{$call}) {
        for my $id (@$ids) {
            my $r = $by_id{$id};
            next unless $r;

            if (($r->{status} // '') eq 'PENDING') {
                return (
                    0,
                    sprintf(
                        'a registration request for %s is already pending (#%d)',
                        $call,
                        $id
                    )
                );
            }
        }
    }

    my $id = int($next_id++);

    my $request = {
        id              => $id,
        call            => $call,
        email           => $email,
        locator         => $locator,
        name            => $name,
        comment         => $comment,
        language        => $language,
        requested_ssids => [ map { int($_) } @$clean_ssids ],
        accepted_ssids  => undef,
        status          => 'PENDING',
        source          => $source,
        ip              => $ip,
        created_at      => int(time),
        processed_at    => undef,
        processed_by    => undef,
        note            => undef,
    };

    push @requests, $request;
    _index_request($request);

    $request->{sp_pending} = 'REQUEST';
    my ($saved, $save_err) = _save();

    unless ($saved) {
        delete $request->{sp_pending};
        pop @requests;
        _rebuild_indexes();
        --$next_id if $next_id > 1;

        DXLog::LogDbg(
            'err',
            "DXReg: cannot save request for $call: $save_err"
        );

        return (
            0,
            "unable to save registration request: $save_err"
        );
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration request #%d %s created (%s)',
            $request->{id},
            $call,
            $source
        )
    );

    _flush_local_sp($request);
    _queue_admin_request_notifications($request);

    return (1, $request);
}




# ------------------------------------------------------------
# resolve_pending_request
#
# Resolve either a numeric request ID or a callsign to the one
# currently PENDING request.
#
# This provides the common ID|CALL behaviour used by
# accept/register and reject/register.
# ------------------------------------------------------------

sub resolve_pending_request
{
    my ($target) = @_;

    return (0, 'request ID or callsign is required')
        unless defined $target && length $target;

    $target =~ s/^\s+//;
    $target =~ s/\s+$//;

    if ($target =~ /^\d+$/) {
        my $r = get_request(int($target));

        return (0, "registration request #$target not found")
            unless $r;

        return (
            0,
            sprintf(
                'registration request #%d %s is not pending (%s)',
                $r->{id},
                $r->{call},
                $r->{status} // 'UNKNOWN'
            )
        ) unless ($r->{status} // '') eq 'PENDING';

        return (1, $r);
    }

    my $call = uc($target);

    my ($valid, $err) = _validate_call($call);
    return (0, $err) unless $valid;

    my @history = get_history($call);

    return (0, "no registration history for $call")
        unless @history;

    my @pending = grep {
        ($_->{status} // '') eq 'PENDING'
    } @history;

    return (0, "no pending registration request for $call")
        unless @pending;

    return (
        0,
        "more than one pending registration request for $call"
    ) if @pending > 1;

    return (1, $pending[0]);
}

# ------------------------------------------------------------
# accept_request
#
# Accepts a PENDING request and applies registration to DXUser.
#
# Rules:
#   - CALL and CALL-SSID are independent DXUser records.
#   - Current registered SSIDs are preserved.
#   - Newly requested SSIDs are added.
#   - Missing SSIDs in a new request never mean "unregister".
#   - If the basecall already has a password, reuse it.
#   - Otherwise generate a new password.
#   - The same password is then synchronized across the basecall
#     and every accepted/current SSID.
#
# Arguments:
#   request ID
#   SYSOP callsign
#   optional note
#
# Returns:
#   (1, {
#       request         => $request,
#       password        => $password,
#       password_source => 'existing' | 'generated',
#       calls           => \@calls,
#   })
#
# or:
#   (0, $error)
#
# The password is returned to the SYSOP command but is never
# stored in registration.json or written to DXDebug.
# ------------------------------------------------------------

sub accept_request
{
    my ($id, $sysop, $note) = @_;

    return (0, 'registration subsystem is not available')
        unless $ready;

    return (0, 'request id is required')
        unless defined $id && "$id" =~ /^\d+$/;

    $id = int($id);

    my $request = $by_id{$id};

    return (0, "registration request #$id not found")
        unless $request;

    return (
        0,
        sprintf(
            'registration request #%d %s is not pending (%s)',
            $id,
            $request->{call},
            $request->{status} // 'UNKNOWN'
        )
    ) unless ($request->{status} // '') eq 'PENDING';

    $sysop = uc($sysop // '');
    $sysop =~ s/^\s+//;
    $sysop =~ s/\s+$//;

    return (0, 'SYSOP callsign is required')
        unless length $sysop;

    return (0, 'SYSOP note must be a single line') if defined($note) && $note =~ /[\r\n\0]/;

    if (defined $note) {
        $note =~ s/^\s+//;
        $note =~ s/\s+$//;
        $note = undef unless length $note;
    }

    my $base = _base_call($request->{call});

    my ($call_ok, $call_err) = _validate_call($base);
    return (0, $call_err) unless $call_ok;

    my @requested = @{ $request->{requested_ssids} || [] };

    my ($ssid_ok, $ssid_err, $clean_requested)
        = _validate_ssids(@requested);

    return (0, $ssid_err) unless $ssid_ok;

    # The effective set is additive:
    # existing registered SSIDs UNION newly requested SSIDs.
    my @current = _current_registered_ssids($base);

    my %effective = map { int($_) => 1 } (@current, @$clean_requested);
    my @accepted  = sort { $a <=> $b } keys %effective;

    # Reuse the basecall password if one exists.
    # A new password is generated only if the basecall has no password.
    my $base_user = DXUser::get_current($base);

    my ($password, $password_source);

    if (
        $base_user
        && defined $base_user->passwd
        && length $base_user->passwd
    ) {
        $password        = $base_user->passwd;
        $password_source = 'existing';
    } else {
        my ($pw_ok, $pw_or_err) = _generate_password();

        return (0, $pw_or_err) unless $pw_ok;

        $password        = $pw_or_err;
        $password_source = 'generated';
    }

    # A request does not prove who sent it. With an existing password its
    # owner keeps the contact data and nothing secret is sent to the request.
    my $existing = $password_source eq 'existing';

    # nor may a new password replace the one which an SSID already has
    unless ($existing) {
        for my $call ($base, map { "$base-$_" } 1 .. 99) {
            my $ref = DXUser::get_current($call) or next;
            next unless defined $ref->passwd && length $ref->passwd;
            return (0, "$call already has a password but $base has none: set the password of $base first");
        }
    }

    my @calls = (
        $base,
        map { "$base-$_" } @accepted
    );

    # Only the base call and SSIDs explicitly requested in this approval
    # receive profile updates. Already-registered SSIDs remain registered
    # and retain their existing profile.
    my %update_profile = map { $_ => 1 }
        ($base, map { "$base-$_" } @$clean_requested);

    # The password is the initial credential of the base callsign and of the
    # SSIDs of this request. A record which already has a password keeps it,
    # and a registered SSID which is not in the request is not touched: after
    # the first assignment every callsign has its own credentials.
    my %in_request = %update_profile;
    my $assigned = 0;

    # Stage detached copies; neither cache nor session objects change yet.
    my @changes;
    my @revoke;
    my %old_request = %$request;
    my $dx_ok = eval {
        for my $call (@calls) {
            my $live = DXUser::get_current($call);
            my $ref = $live ? bless({%$live}, 'DXUser') : DXUser->alloc($call);
            my $old_passwd = $ref->passwd // '';

            # Keep the profile of pre-existing, unrequested SSIDs intact.
            if ($existing) {
                # existing records are not changed by an unverified request;
                # a new SSID takes its data from the base callsign
                unless ($live) {
                    for my $field (qw(name lang email wantemail qra lat long)) {
                        my $value = $base_user->{$field};
                        $ref->{$field} = ref($value) eq 'ARRAY' ? [ @$value ] : $value
                            if defined $value;
                    }
                    $ref->homenode($main::mycall)
                        if length($main::mycall // '');
                }
            } elsif ($update_profile{$call}) {
                my $name = $request->{name} // '';
                $name =~ s/[{}]//g;
                $ref->name($name) if length $name;

                my $language = lc($request->{language} || 'EN');
                $ref->lang($language);

                # an address already on record is not replaced here
                my $old = $ref->{email};
                my $has_email = ref($old) eq 'ARRAY'
                    ? scalar(grep { length($_ // '') } @$old)
                    : length($old // '');
                if (!$has_email && length($request->{email} // '')) {
                    $ref->email([ $request->{email} ]);
                    $ref->wantemail(1);
                }

                if (length($request->{locator} // '')) {
                    die 'invalid locator type' if ref($request->{locator});
                    my $qra = uc($request->{locator});
                    die "invalid locator $qra" unless is_qra($qra);
                    $ref->qra($qra);

                    # DXBearing::qratoll assumes six characters. A four-
                    # character locator must not produce bogus coordinates.
                    if (length($qra) == 6) {
                        require DXBearing;
                        my ($lat, $long) = DXBearing::qratoll($qra);
                        $ref->lat($lat);
                        $ref->long($long);
                    }
                }

                $ref->homenode($main::mycall)
                    if length($main::mycall // '');
            }
            $ref->registered(1);
            if ($in_request{$call} && !length $old_passwd) {
                $ref->passwd($password);
                $assigned++;
                # a live session had no password: it must log in again
                push @revoke, $call if $live;
            }
            push @changes, [$call, $live, $ref];
        }
        1;
    };
    return (0, 'unable to stage registration records') unless $dx_ok;

    $request->{status}         = 'ACCEPTED';
    $request->{accepted_ssids} = [ map { int($_) } @accepted ];
    $request->{processed_at}   = int(time);
    $request->{processed_by}   = $sysop;
    $request->{note}           = $note;

    $request->{sp_pending} = 'ACCEPTED';
    my $status = _commit_registration_family(\@changes);
    unless ($status eq 'ok') {
        %$request = %old_request;
        return _registration_failure($status, 'acceptance');
    }

    # Only integrated sessions with effectively changed credentials are revoked.
    # A direct web registration request can also be its own origin.
    my @disconnect_failed;
    for my $call (@revoke) {
        unless (eval { _revoke_registration_session($call, $sysop); 1 }) {
            push @disconnect_failed, $call;
            DXLog::LogDbg('err', "DXReg: credential revocation failed for $call after committed acceptance");
        }
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration request #%d %s accepted by %s; initial password assigned to %d of %d DXUser record(s), existing credentials kept',
            $id,
            $request->{call},
            $sysop,
            $assigned,
            scalar @calls
        )
    );

    _flush_local_sp($request);
    # an existing password never travels to the address given in a request
    my $mail_password = !$existing ? $password
        : uc($request->{language} // '') eq 'ES' ? "(tu contrase\x{f1}a actual; no se env\x{ed}a por correo)"
        : '(your current password; it is not sent by e-mail)';
    _queue_user_accept_email($request, $mail_password);

    return (
        1,
        {
            request         => $request,
            password        => $password,
            password_source => $password_source,
            calls           => \@calls,
            disconnect_failed => \@disconnect_failed,
        }
    );
}


# ------------------------------------------------------------
# remove_registration
#
# Remove registration from a base callsign and every existing
# CALL-SSID (1..99):
#
#   registered = 0
#   passwd      = removed
#
# DXUser records themselves are preserved.
#
# Any affected connected sessions are disconnected only after
# the new DXUser state and administrative history have been
# persisted, forcing a fresh login with the new state.
#
# A REMOVED historical entry is appended to registration.json.
# ------------------------------------------------------------

sub remove_registration
{
    my ($target, $sysop, $note, $source_ip) = @_;

    return (0, 'registration subsystem is not available')
        unless $ready;

    return (0, 'callsign is required')
        unless defined $target && length $target;

    my $base = _base_call($target);

    my ($call_ok, $call_err) = _validate_call($base);
    return (0, $call_err) unless $call_ok;

    my $protected = _protected_family($base);
    return (0, $protected) if $protected;

    $sysop = uc($sysop // '');
    $sysop =~ s/^\s+//;
    $sysop =~ s/\s+$//;

    return (0, 'SYSOP callsign is required')
        unless length $sysop;

    if (defined $note) {
        $note =~ s/^\s+//;
        $note =~ s/\s+$//;
        $note = undef unless length $note;
    }

    my @affected;
    my @affected_ssids;

    my $base_user = DXUser::get_current($base);
    push @affected, $base if $base_user;

    for my $ssid (1 .. 99) {
        my $call = "$base-$ssid";
        my $ref  = DXUser::get_current($call);

        next unless $ref;

        push @affected, $call;
        push @affected_ssids, $ssid;
    }

    return (0, "no DXUser records found for $base")
        unless @affected;

    my @changes;
    for my $call (@affected) {
        my $live = DXUser::get_current($call) or return (0, 'registration record disappeared');
        my $ref = bless {%$live}, 'DXUser';
        $ref->registered(0);
        $ref->unset_passwd();
        push @changes, [$call, $live, $ref];
    }

    # Preserve the most recent useful metadata when available.
    my @history = sort {
        ($b->{id} || 0) <=> ($a->{id} || 0)
    } get_history($base);

    my $previous = $history[0];

    my $now = int(time);

    my $record = {
        id              => int($next_id++),
        call            => $base,
        email           => $previous ? ($previous->{email} // '') : '',
        language        => $previous ? ($previous->{language} // 'EN') : 'EN',
        requested_ssids => [],
        accepted_ssids  => undef,
        affected_ssids  => [ map { int($_) } @affected_ssids ],
        status          => 'REMOVED',
        source          => 'SYSOP',
        ip              => defined $source_ip && length $source_ip ? "$source_ip" : undef,
        created_at      => $now,
        processed_at    => $now,
        processed_by    => $sysop,
        note            => $note,
    };

    push @requests, $record;
    _index_request($record);

    my $status = _commit_registration_family(\@changes);
    unless ($status eq 'ok') {
        pop @requests;
        --$next_id if $next_id > 1;
        _rebuild_indexes();
        return _registration_failure($status, 'removal');
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: %s removed by %s; %d DXUser record(s) updated',
            $base,
            $sysop,
            scalar @affected
        )
    );

    # Disconnect after persistence. A failure here must not roll back
    # the registration removal; it is logged prominently instead.
    my @disconnected;
    my @disconnect_failed;

    for my $call (@affected) {
        my $chan = DXChannel::get($call);
        next unless $chan;

        my $ok = eval {
            $chan->disconnect() unless _revoke_registration_session($call, $sysop);
            1;
        };

        if ($ok) {
            push @disconnected, $call;

            DXLog::LogDbg(
                'registration',
                "registration: disconnected $call after registration removal"
            );
        } else {
            my $err = 'disconnect failed';

            push @disconnect_failed, $call;

            DXLog::LogDbg(
                'err',
                "DXReg: failed to disconnect $call after registration removal: $err"
            );
        }
    }

    return (
        1,
        {
            record            => $record,
            affected_calls    => \@affected,
            disconnected      => \@disconnected,
            disconnect_failed => \@disconnect_failed,
        }
    );
}

# ------------------------------------------------------------
# delete_user_family
#
# Permanently delete the DXUser base callsign and every existing
# BASE-SSID (1..99).  Registration history is never deleted.
#
# The operation refuses to run while any affected callsign has a
# live DXChannel.  A DELETED historical entry is appended only for
# a completed operation.  If history persistence fails, the original stored records are restored
# with checked compensation; an uncertain result disables registration.
# ------------------------------------------------------------

sub delete_user_family
{
    my ($target, $sysop, $note, $source_ip) = @_;

    return (0, 'registration subsystem is not available')
        unless $ready;

    return (0, 'callsign is required')
        unless defined $target && length $target;

    my $base = _base_call($target);

    my ($call_ok, $call_err) = _validate_call($base);
    return (0, $call_err) unless $call_ok;

    my $protected = _protected_family($base);
    return (0, $protected) if $protected;

    $sysop = uc($sysop // '');
    $sysop =~ s/^\s+//;
    $sysop =~ s/\s+$//;

    return (0, 'SYSOP callsign is required')
        unless length $sysop;

    if (defined $note) {
        $note =~ s/^\s+//;
        $note =~ s/\s+$//;
        $note = undef unless length $note;
    }

    my @affected;
    my @affected_ssids;

    push @affected, $base if DXUser::get_current($base);

    for my $ssid (1 .. 99) {
        my $call = "$base-$ssid";
        next unless DXUser::get_current($call);
        push @affected, $call;
        push @affected_ssids, $ssid;
    }

    return (0, "no DXUser records found for $base")
        unless @affected;

    my @online = grep { DXChannel::get($_) } @affected;
    return (
        0,
        'cannot delete connected DXUser record(s): ' . join(', ', @online)
    ) if @online;

    my @changes;
    for my $call (@affected) {
        my $live = DXUser::get_current($call) or return (0, 'registration record disappeared');
        push @changes, [$call, $live, undef];
    }

    my @history = sort {
        ($b->{id} || 0) <=> ($a->{id} || 0)
    } get_history($base);
    my $previous = $history[0];
    my $now = int(time);

    my $record = {
        id              => int($next_id++),
        call            => $base,
        email           => $previous ? ($previous->{email} // '') : '',
        language        => $previous ? ($previous->{language} // 'EN') : 'EN',
        requested_ssids => [],
        accepted_ssids  => undef,
        affected_ssids  => [ map { int($_) } @affected_ssids ],
        affected_calls  => [ @affected ],
        status          => 'DELETED',
        source          => 'SYSOP',
        ip              => defined $source_ip && length $source_ip ? "$source_ip" : undef,
        created_at      => $now,
        processed_at    => $now,
        processed_by    => $sysop,
        note            => $note,
    };

    push @requests, $record;
    _index_request($record);

    my $status = _commit_registration_family(\@changes);
    unless ($status eq 'ok') {
        pop @requests;
        --$next_id if $next_id > 1;
        _rebuild_indexes();
        return _registration_failure($status, 'deletion');
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: %s and %d DXUser record(s) deleted by %s',
            $base,
            scalar(@affected),
            $sysop
        )
    );

    return (
        1,
        {
            record         => $record,
            affected_calls => \@affected,
        }
    );
}


# ------------------------------------------------------------
# reject_request
#
# Rejects a PENDING request.
#
# Arguments:
#   request ID
#   SYSOP callsign
#   optional note
# ------------------------------------------------------------

sub reject_request
{
    my ($id, $sysop, $note) = @_;

    return (0, 'registration subsystem is not available')
        unless $ready;

    return (0, 'request id is required')
        unless defined $id && "$id" =~ /^\d+$/;

    $id = int($id);

    my $request = $by_id{$id};

    return (0, "registration request #$id not found")
        unless $request;

    return (
        0,
        sprintf(
            'registration request #%d %s is not pending (%s)',
            $id,
            $request->{call},
            $request->{status} // 'UNKNOWN'
        )
    ) unless ($request->{status} // '') eq 'PENDING';

    $sysop = uc($sysop // '');
    $sysop =~ s/^\s+//;
    $sysop =~ s/\s+$//;

    return (0, 'SYSOP callsign is required')
        unless length $sysop;

    if (defined $note) {
        $note =~ s/^\s+//;
        $note =~ s/\s+$//;
        $note = undef unless length $note;
    }

    # Keep previous state so a failed save can be rolled back.
    my %old = (
        status       => $request->{status},
        processed_at => $request->{processed_at},
        processed_by => $request->{processed_by},
        note          => $request->{note},
        sp_pending    => $request->{sp_pending},
    );

    $request->{status}       = 'REJECTED';
    $request->{processed_at} = int(time);
    $request->{processed_by} = $sysop;
    $request->{note}         = $note;

    $request->{sp_pending} = 'REJECTED';
    my ($saved, $save_err) = _save();

    unless ($saved) {
        $request->{status}       = $old{status};
        $request->{processed_at} = $old{processed_at};
        $request->{processed_by} = $old{processed_by};
        $request->{note}         = $old{note};
        $request->{sp_pending}   = $old{sp_pending};

        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: cannot reject request #%d %s: %s',
                $id,
                $request->{call},
                $save_err
            )
        );

        return (
            0,
            "unable to save rejected registration request: $save_err"
        );
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration request #%d %s rejected by %s',
            $id,
            $request->{call},
            $sysop
        )
    );

    _flush_local_sp($request);
    _queue_user_reject_email($request);

    return (1, $request);
}


# ------------------------------------------------------------
# get_request
# ------------------------------------------------------------

sub get_request
{
    my ($id) = @_;

    return undef
        unless defined $id && "$id" =~ /^\d+$/;

    return $by_id{int($id)};
}


# ------------------------------------------------------------
# get_history
# ------------------------------------------------------------

sub get_history
{
    my ($call) = @_;

    $call = uc($call // '');

    return () unless length $call;

    my $ids = $by_call{$call} || [];

    return map { $by_id{$_} } @$ids;
}


# ------------------------------------------------------------
# list_history / search_history
# ------------------------------------------------------------

sub list_history
{
    return sort {
        ($b->{created_at} || 0) <=> ($a->{created_at} || 0)
            || ($b->{id} || 0) <=> ($a->{id} || 0)
    } grep { ($_->{status} // '') ne 'PENDING' } @requests;
}

sub search_history
{
    my ($term) = @_;
    $term = uc($term // '');
    $term =~ s/^\s+//;
    $term =~ s/\s+$//;
    return () unless length $term;
    if ($term =~ /^\d+$/) {
        my $r = get_request($term);
        return $r ? ($r) : ();
    }
    my $base = _base_call($term);
    return sort {
        ($b->{created_at} || 0) <=> ($a->{created_at} || 0)
            || ($b->{id} || 0) <=> ($a->{id} || 0)
    } grep { _base_call($_->{call}) eq $base } @requests;
}


# ------------------------------------------------------------
# list_pending
# ------------------------------------------------------------

sub list_pending
{
    return grep {
        ($_->{status} // '') eq 'PENDING'
    } @requests;
}


# ============================================================
# PRIVATE FUNCTIONS
# ============================================================

sub _load
{
    my $file = _data_file();

    @requests = ();
    %by_id    = ();
    %by_call  = ();
    $next_id  = 1;

    return (1, undef) unless -e $file || -l $file;

    sysopen my $fh, $file, O_RDONLY|O_NOFOLLOW|O_NONBLOCK
        or return (0, "cannot open registration history");
    my @st = stat($fh);
    return (0, 'unsafe registration history') unless @st && -f $fh && $st[3] == 1;
    binmode $fh, ':raw';

    local $/;
    my $raw = <$fh>;

    close $fh
        or return (0, "cannot close $file: $!");

    return (1, undef)
        unless defined $raw && $raw =~ /\S/;

    my $data;

    my $decoded = eval { $data = JSON::PP->new->utf8(1)->decode($raw); 1 };
    if (!$decoded) {
        # The legacy writer emitted raw Perl strings, which could contain
        # single-byte Latin-1 characters. Preserve the old byte semantics
        # only for such files; every subsequent save emits ASCII JSON.
        $decoded = eval { $data = JSON::PP->new->decode($raw); 1 };
    }
    return (0, 'invalid registration history JSON (contents omitted)') unless $decoded;

    return (0, "invalid JSON structure in $file")
        unless ref($data) eq 'HASH';

    return (0, "unsupported registration file version")
        unless defined $data->{version}
        && $data->{version} == 1;

    return (0, "invalid requests array in $file")
        unless ref($data->{requests}) eq 'ARRAY';

    @requests = @{ $data->{requests} };

    my %seen_id;

    for my $r (@requests) {
        return (0, "invalid request entry in $file")
            unless ref($r) eq 'HASH';

        return (0, "request without numeric id in $file")
            unless defined $r->{id}
            && "$r->{id}" =~ /^\d+$/
            && $r->{id} > 0;

        $r->{id} = int($r->{id});

        return (0, "duplicate request id $r->{id} in $file")
            if $seen_id{$r->{id}}++;

        return (0, "request #$r->{id} without callsign in $file")
            unless defined $r->{call}
            && length $r->{call};

        $r->{call} = uc($r->{call});

        if (ref($r->{requested_ssids}) eq 'ARRAY') {
            $r->{requested_ssids}
                = [ map { int($_) } @{ $r->{requested_ssids} } ];
        } else {
            $r->{requested_ssids} = [];
        }

        if (ref($r->{accepted_ssids}) eq 'ARRAY') {
            $r->{accepted_ssids}
                = [ map { int($_) } @{ $r->{accepted_ssids} } ];
        }

        if (ref($r->{affected_ssids}) eq 'ARRAY') {
            $r->{affected_ssids}
                = [ map { int($_) } @{ $r->{affected_ssids} } ];
        }

        $r->{created_at} = int($r->{created_at})
            if defined $r->{created_at}
            && "$r->{created_at}" =~ /^\d+$/;

        $r->{processed_at} = int($r->{processed_at})
            if defined $r->{processed_at}
            && "$r->{processed_at}" =~ /^\d+$/;
    }

    if (
        defined $data->{next_id}
        && "$data->{next_id}" =~ /^\d+$/
        && $data->{next_id} > 0
    ) {
        $next_id = int($data->{next_id});
    } else {
        for my $r (@requests) {
            $next_id = $r->{id} + 1
                if $r->{id} >= $next_id;
        }
    }

    for my $r (@requests) {
        $next_id = $r->{id} + 1
            if $r->{id} >= $next_id;
    }

    _rebuild_indexes();

    return (1, undef);
}


# Build the same registration history as before, but serialize safely to
# ASCII to avoid leaking contents on encoding errors or Unicode IO ambiguity.
sub _history_payload
{
    # Build a clean structure so numeric values are encoded as JSON numbers.
    my @out_requests;

    for my $r (@requests) {
        my %copy = %$r;

        $copy{id} = int($r->{id});

        $copy{requested_ssids} = [
            map { int($_) } @{ $r->{requested_ssids} || [] }
        ];

        if (ref($r->{accepted_ssids}) eq 'ARRAY') {
            $copy{accepted_ssids} = [
                map { int($_) } @{ $r->{accepted_ssids} }
            ];
        } else {
            $copy{accepted_ssids} = undef;
        }

        if (ref($r->{affected_ssids}) eq 'ARRAY') {
            $copy{affected_ssids} = [
                map { int($_) } @{ $r->{affected_ssids} }
            ];
        }

        $copy{created_at} = int($r->{created_at})
            if defined $r->{created_at};

        $copy{processed_at} = int($r->{processed_at})
            if defined $r->{processed_at};

        push @out_requests, \%copy;
    }

    my $data = {
        version  => 1,
        next_id  => int($next_id),
        requests => \@out_requests,
    };

    return JSON::PP->new->canonical(1)->pretty(1)->ascii(1)->encode($data);
}

# Return (durably saved, generic error, rename already published).
# Unique staging on the target filesystem, no link following, fsync data
# and directory. No temporary filename can overwrite a pre-existing object.
sub _publish_history
{
    my ($raw) = @_;
    my $file = _data_file();
    my $lock = "$file.lock";
    my $dir = dirname($file);
    my ($lfh,$dfh,$fh,$tmp,$published);
    my $ok = eval {
        die "invalid history payload" unless defined $raw && length $raw && !utf8::is_utf8($raw);
        sysopen($lfh, $lock, O_WRONLY|O_CREAT|O_NOFOLLOW|O_NONBLOCK, 0600) or die 'lock open';
        my @ls = stat($lfh);
        die 'unsafe lock' unless @ls && -f $lfh && $ls[3]==1;
        flock($lfh, LOCK_EX|LOCK_NB) or die 'lock failed';
        if (-e $file || -l $file) {
            my @s = lstat($file);
            die 'unsafe destination' unless @s && -f _ && !-l _ && $s[3]==1;
        }
        sysopen($dfh,$dir,O_RDONLY|O_DIRECTORY|O_NOFOLLOW) or die 'directory open';
        ($fh,$tmp) = tempfile('registration.json.new-XXXXXX',DIR=>$dir,UNLINK=>0);
        binmode($fh, ':raw') or die 'raw mode';
        print {$fh} $raw or die 'history write';
        $fh->flush or die 'history flush';
        $fh->sync or die 'history sync';
        close($fh) or die 'history close'; undef $fh;
        rename($tmp,$file) or die 'history rename';
        $published = 1; undef $tmp;
        $dfh->sync or die 'directory sync';
        1;
    };
    close $fh if $fh;
    unlink $tmp if defined $tmp;
    close $dfh if $dfh;
    close $lfh if $lfh;
    return ($ok ? 1 : 0, $ok ? undef : 'registration history publication failed', $published ? 1 : 0);
}

sub _recover_history_outbox
{
    my $payload;
    my $read = eval { $payload = DXUser::registration_outbox_pending(); 1 };
    die "DXReg: cannot read recovery intent; stop and reconcile\n" unless $read;
    return 1 unless defined $payload;
    utf8::downgrade($payload,1) or die "DXReg: invalid recovery encoding\n";
    my $valid = eval {
        die "invalid history encoding" if $payload =~ /[^\x00-\x7f]/;
        my $data = JSON::PP->new->utf8(1)->decode($payload);
        die 'invalid history' unless ref($data) eq 'HASH' && ($data->{version}//0)==1 && ref($data->{requests}) eq 'ARRAY';
        1;
    };
    die "DXReg: invalid recovery intent; stop and reconcile\n" unless $valid;
    my ($ok) = _publish_history($payload);
    die "DXReg: history recovery failed; stop and reconcile\n" unless $ok && DXUser::registration_outbox_clear();
    DXLog::LogDbg('registration','DXReg: committed registration history recovered');
    return 1;
}

sub _save
{
    my $pending;
    my $read = eval { $pending = DXUser::registration_outbox_pending(); 1 };
    return (0,'registration recovery required') unless $read && !defined($pending);
    my $raw = eval { _history_payload() };
    return (0,'cannot encode registration history') unless defined $raw;
    my ($ok,$err,$published) = _publish_history($raw);
    # Non-family writes have no database mutation to compensate. Once rename
    # succeeded the visible file is the new state; report durability warning.
    if (!$ok && $published) {
        DXLog::LogDbg('err','DXReg: history published but directory sync failed');
        return (1,undef);
    }
    return ($ok,$err);
}

sub _commit_registration_family
{
    my ($changes) = @_;
    my $status = DXUser::registration_batch($changes, sub {
        my ($payload) = @_;
        $payload = _history_payload() unless defined $payload;
        my ($ok,$err,$published) = _publish_history($payload);
        # Non-SQLite cannot replay an intent. Once the file was published,
        # don't compensate the DB into a contradictory state.
        if (!$ok && $published && !DXUser::registration_outbox_supported()) {
            DXLog::LogDbg('err','DXReg: history published but directory sync failed');
            return (1,1);
        }
        return ($ok,$published);
    }, sub { _history_payload() });
    if ($status eq 'ok_pending') {
        # Family commit succeeded; callers must perform normal revocation.
        # Other registration operations are refused until restart/replay.
        $ready = 0;
        DXLog::LogDbg('err','DXReg: family committed; registration disabled pending history recovery on restart');
        return 'ok';
    }
    return $status;
}


sub _rebuild_indexes
{
    %by_id   = ();
    %by_call = ();

    for my $r (@requests) {
        _index_request($r);
    }

    return;
}


sub _index_request
{
    my ($r) = @_;

    $by_id{$r->{id}} = $r;
    push @{ $by_call{$r->{call}} }, $r->{id};

    return;
}




# ------------------------------------------------------------
# _next_tick
#
# Defer notification startup until the current DXSpider command
# stack has completely returned to the Mojo event loop.
# ------------------------------------------------------------

sub _next_tick
{
    my ($cb) = @_;

    require Mojo::IOLoop;

    Mojo::IOLoop->next_tick(sub {
        eval { $cb->() };

        if ($@) {
            my $err = $@;
            $err =~ s/\s+$//;

            DXLog::LogDbg(
                'err',
                "DXReg: deferred notification setup failed: $err"
            );
        }
    });

    return;
}


# ------------------------------------------------------------
# Notification helpers


sub _queue_admin_request_notifications
{
    my ($request) = @_;

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: admin notifications deferred for request #%d %s',
            $request->{id},
            $request->{call}
        )
    );

    _next_tick(sub {
        _queue_admin_request_notifications_now($request);
    });

    return;
}


sub _queue_user_accept_email
{
    my ($request, $password) = @_;

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: user acceptance notification deferred for request #%d %s',
            $request->{id},
            $request->{call}
        )
    );

    _next_tick(sub {
        _queue_user_accept_email_now($request, $password);
    });

    return;
}


sub _queue_user_reject_email
{
    my ($request) = @_;

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: user rejection notification deferred for request #%d %s',
            $request->{id},
            $request->{call}
        )
    );

    _next_tick(sub {
        _queue_user_reject_email_now($request);
    });

    return;
}



#
# CRITICAL RULE:
#   Notification transport must NEVER block the DXSpider main loop.
#
# Telegram uses the asynchronous Mojo::UserAgent callback API.
# SMTP is blocking, so it is executed in Mojo::IOLoop::Subprocess.
#
# Request/accept/reject is already persisted before these functions
# are called. Notification failure never changes the operation result.
# ------------------------------------------------------------

sub _queue_admin_request_notifications_now
{
    my ($request) = @_;

    if ($main::reg_email_enable) {
        my ($ok, $subject, $body_or_err) = _load_mail_template(
            'mail_admin_request',
            $request,
            undef,
        );

        if (!$ok) {
            DXLog::LogDbg(
                'err',
                sprintf(
                    'DXReg: admin email template failed for request #%d %s: %s',
                    $request->{id},
                    $request->{call},
                    $body_or_err
                )
            );
        } elsif (!defined $main::reg_email_admin || !length $main::reg_email_admin) {
            DXLog::LogDbg(
                'err',
                sprintf(
                    'DXReg: admin email not queued for request #%d %s: destination is not configured',
                    $request->{id},
                    $request->{call}
                )
            );
        } else {
            _queue_email(
                kind       => 'admin',
                request_id => $request->{id},
                call       => $request->{call},
                to         => $main::reg_email_admin,
                subject    => $subject,
                body       => $body_or_err,
            );
        }
    }

    if ($main::reg_telegram_enable) {
        my ($ok, $text_or_err) = _load_text_template(
            'telegram_admin_request',
            $request,
            undef,
            1,      # HTML-escape dynamic variables
        );

        if (!$ok) {
            DXLog::LogDbg(
                'err',
                sprintf(
                    'DXReg: Telegram template failed for request #%d %s: %s',
                    $request->{id},
                    $request->{call},
                    $text_or_err
                )
            );
        } else {
            _queue_telegram(
                request_id => $request->{id},
                call       => $request->{call},
                text       => $text_or_err,
            );
        }
    }

    return;
}


sub _queue_user_accept_email_now
{
    my ($request, $password) = @_;

    return unless $main::reg_email_enable;

    my ($ok, $subject, $body_or_err) = _load_mail_template(
        'mail_user_accept',
        $request,
        $password,
    );

    if (!$ok) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: acceptance email template failed for request #%d %s: %s',
                $request->{id},
                $request->{call},
                $body_or_err
            )
        );
        return;
    }

    _queue_email(
        kind       => 'user acceptance',
        request_id => $request->{id},
        call       => $request->{call},
        to         => $request->{email},
        subject    => $subject,
        body       => $body_or_err,
    );

    return;
}


sub _queue_user_reject_email_now
{
    my ($request) = @_;

    return unless $main::reg_email_enable;

    my ($ok, $subject, $body_or_err) = _load_mail_template(
        'mail_user_reject',
        $request,
        undef,
    );

    if (!$ok) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: rejection email template failed for request #%d %s: %s',
                $request->{id},
                $request->{call},
                $body_or_err
            )
        );
        return;
    }

    _queue_email(
        kind       => 'user rejection',
        request_id => $request->{id},
        call       => $request->{call},
        to         => $request->{email},
        subject    => $subject,
        body       => $body_or_err,
    );

    return;
}


# ------------------------------------------------------------
# _queue_email
#
# Net::SMTP and Net::SMTP::SSL are blocking APIs. They run only
# inside a Mojo subprocess. The parent callback records success
# or failure and never contains/logs the password or message body.
# ------------------------------------------------------------

sub _queue_email
{
    my (%arg) = @_;

    my $kind = $arg{kind} || 'email';
    my $id   = $arg{request_id};
    my $call = $arg{call} || '-';
    my $to   = $arg{to};

    unless (defined $to && length $to) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: %s email not queued for request #%d %s: destination is empty',
                $kind,
                $id,
                $call
            )
        );
        return;
    }

    my %smtp = (
        host => $main::reg_email_smtp,
        port => $main::reg_email_port || 465,
        user => $main::reg_email_user,
        pass => $main::reg_email_pass,
        from => $main::reg_email_from,
    );

    unless (defined $smtp{host} && length $smtp{host}) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: %s email not queued for request #%d %s: SMTP host is not configured',
                $kind,
                $id,
                $call
            )
        );
        return;
    }

    unless (defined $smtp{from} && length $smtp{from}) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: %s email not queued for request #%d %s: SMTP from address is not configured',
                $kind,
                $id,
                $call
            )
        );
        return;
    }

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: %s email queued for request #%d %s to %s',
            $kind,
            $id,
            $call,
            $to
        )
    );

    require Mojo::IOLoop;

    Mojo::IOLoop->subprocess(
        sub {
            my ($subprocess) = @_;

            return _smtp_send_blocking(
                smtp    => \%smtp,
                to      => $to,
                subject => $arg{subject},
                body    => $arg{body},
            );
        },
        sub {
            my ($subprocess, $err, @result) = @_;

            if ($err) {
                $err =~ s/\s+$//;

                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: %s email failed for request #%d %s to %s: %s',
                        $kind,
                        $id,
                        $call,
                        $to,
                        $err
                    )
                );
                return;
            }

            my ($ok, $send_err) = @result;

            if ($ok) {
                DXLog::LogDbg(
                    'registration',
                    sprintf(
                        'registration: %s email sent for request #%d %s to %s',
                        $kind,
                        $id,
                        $call,
                        $to
                    )
                );
            } else {
                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: %s email failed for request #%d %s to %s: %s',
                        $kind,
                        $id,
                        $call,
                        $to,
                        $send_err || 'unknown SMTP error'
                    )
                );
            }
        }
    );

    return;
}


# ------------------------------------------------------------
# _smtp_send_blocking
#
# CHILD PROCESS ONLY.
# Never call this directly from request/accept/reject.
# ------------------------------------------------------------

sub _smtp_send_blocking
{
    my (%arg) = @_;

    my $cfg     = $arg{smtp};
    my $to      = $arg{to};
    my $subject = $arg{subject} // '';
    my $body    = $arg{body}    // '';

    my $smtp;
    my $stage = 'initialisation';

    # Net::SMTP timeouts do not necessarily protect every operation.
    # This alarm is inside the subprocess only, never in the DXSpider
    # main process. It guarantees the worker cannot remain stuck forever.
    local $SIG{ALRM} = sub {
        die "SMTP hard timeout during $stage\n";
    };

    alarm 30;

    my ($ok, $err);

    eval {
        $stage = 'connection';

        if ($cfg->{port} == 465) {
            require Net::SMTP::SSL;

            $smtp = Net::SMTP::SSL->new(
                $cfg->{host},
                Port    => $cfg->{port},
                Hello   => 'localhost',
                Timeout => 15,
                Debug   => 0,
            );

            die 'SMTP SSL connection failed' unless $smtp;
        } else {
            require Net::SMTP;

            $smtp = Net::SMTP->new(
                $cfg->{host},
                Port    => $cfg->{port},
                Hello   => 'localhost',
                Timeout => 15,
                Debug   => 0,
            );

            die 'SMTP connection failed' unless $smtp;

            $stage = 'STARTTLS';
            die 'SMTP STARTTLS failed' unless $smtp->starttls;
        }

        if (defined $cfg->{user} && length $cfg->{user}) {
            require Authen::SASL;

            $stage = 'AUTH';

            my $sasl = Authen::SASL->new(
                mechanism => 'PLAIN LOGIN',
                callback  => {
                    user => $cfg->{user},
                    pass => defined $cfg->{pass} ? $cfg->{pass} : '',
                },
            );

            my $auth_ok = $smtp->auth($sasl);
            die 'SMTP authentication failed' unless $auth_ok;
        }

        $stage = 'MAIL FROM';
        die 'SMTP MAIL FROM failed'
            unless $smtp->mail($cfg->{from});

        $stage = 'RCPT TO';
        die "SMTP RCPT TO failed for $to"
            unless $smtp->to($to);

        $stage = 'MIME encoding';

        # Templates are decoded as Perl Unicode strings. Never pass those
        # character strings directly to Net::SMTP sockets. Encode the body
        # to UTF-8 bytes and then MIME Base64 so SMTP receives ASCII only.
        my $subject_header = _mime_header_utf8($subject);
        my $body_b64 = encode_base64(
            encode('UTF-8', $body),
            "\r\n"
        );

        $stage = 'DATA';
        die 'SMTP DATA command failed'
            unless $smtp->data();

        $stage = 'message headers';
        $smtp->datasend("From: $cfg->{from}\r\n");
        $smtp->datasend("To: $to\r\n");
        $smtp->datasend("Subject: $subject_header\r\n");
        $smtp->datasend("MIME-Version: 1.0\r\n");
        $smtp->datasend("Content-Type: text/plain; charset=UTF-8\r\n");
        $smtp->datasend("Content-Transfer-Encoding: base64\r\n");
        $smtp->datasend("\r\n");

        $stage = 'message body';
        $smtp->datasend($body_b64);

        $stage = 'DATA end';
        die 'SMTP DATA end failed'
            unless $smtp->dataend();

        # The message is already accepted after dataend().
        # Do not let QUIT delay completion of the notification worker.
        $stage = 'QUIT';
        eval {
            local $SIG{ALRM} = sub { die "SMTP QUIT timeout\n" };
            alarm 2;
            $smtp->quit();
            alarm 0;
        };

        $ok = 1;
    };

    $err = $@;

    alarm 0;

    unless ($ok) {
        $err ||= "unknown SMTP error during $stage";
        $err =~ s/\s+$//;

        # Best effort cleanup only; never wait here.
        eval {
            local $SIG{ALRM} = sub { die "cleanup timeout\n" };
            alarm 1;
            $smtp->close() if $smtp;
            alarm 0;
        };

        return (0, $err);
    }

    return (1, undef);
}


# ------------------------------------------------------------
# _mime_header_utf8
#
# Encode non-ASCII mail subjects using RFC 2047 encoded-word syntax.
# ASCII-only subjects are returned unchanged.
# ------------------------------------------------------------

sub _mime_header_utf8
{
    my ($value) = @_;

    $value = '' unless defined $value;

    return $value
        unless $value =~ /[^\x00-\x7f]/;

    return '=?UTF-8?B?'
        . encode_base64(encode('UTF-8', $value), '')
        . '?=';
}


# ------------------------------------------------------------
# _queue_telegram
#
# Native non-blocking Mojo::UserAgent request.
# HTML mode is enabled so templates can use <b>...</b>.
# Dynamic template variables are HTML-escaped before substitution.
# ------------------------------------------------------------

sub _queue_telegram
{
    my (%arg) = @_;

    my $id   = $arg{request_id};
    my $call = $arg{call} || '-';

    unless (
        defined $main::reg_telegram_token
        && length $main::reg_telegram_token
    ) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: Telegram not queued for request #%d %s: token is not configured',
                $id,
                $call
            )
        );
        return;
    }

    unless (
        defined $main::reg_telegram_chatid
        && length $main::reg_telegram_chatid
    ) {
        DXLog::LogDbg(
            'err',
            sprintf(
                'DXReg: Telegram not queued for request #%d %s: chat ID is not configured',
                $id,
                $call
            )
        );
        return;
    }

    require Mojo::UserAgent;

    # Keep one UA alive for the lifetime of DXReg. A lexical UA created
    # only inside this sub would be destroyed as soon as the function
    # returns, cancelling its still-running asynchronous transaction.
    unless ($telegram_ua) {
        $telegram_ua = Mojo::UserAgent->new;
        $telegram_ua->connect_timeout(10);
        $telegram_ua->request_timeout(20);
    }

    my $url =
        'https://api.telegram.org/bot'
        . $main::reg_telegram_token
        . '/sendMessage';

    DXLog::LogDbg(
        'registration',
        sprintf(
            'registration: Telegram queued for request #%d %s',
            $id,
            $call
        )
    );

    $telegram_ua->post(
        $url => form => {
            chat_id    => $main::reg_telegram_chatid,
            text       => $arg{text},
            parse_mode => 'HTML',
        } => sub {
            my ($ua, $tx) = @_;

            # Do not call ->result until transport errors have been checked,
            # because ->result may throw for failed/incomplete transactions.
            if (my $txerr = $tx->error) {
                my $message = ref($txerr) eq 'HASH'
                    ? ($txerr->{message} // 'unknown transport error')
                    : "$txerr";

                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: Telegram failed for request #%d %s: %s',
                        $id,
                        $call,
                        $message
                    )
                );
                return;
            }

            my $res = eval { $tx->result };

            if ($@ || !$res) {
                my $err = $@ || 'no HTTP response';
                $err =~ s/\s+$//;

                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: Telegram failed for request #%d %s: %s',
                        $id,
                        $call,
                        $err
                    )
                );
                return;
            }

            unless ($res->is_success) {
                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: Telegram failed for request #%d %s: HTTP %s %s',
                        $id,
                        $call,
                        $res->code // '-',
                        $res->message // '-'
                    )
                );
                return;
            }

            my $payload = eval { $res->json };

            if (
                ref($payload) eq 'HASH'
                && exists $payload->{ok}
                && !$payload->{ok}
            ) {
                my $description =
                    $payload->{description}
                    || 'API returned ok=false';

                DXLog::LogDbg(
                    'err',
                    sprintf(
                        'DXReg: Telegram failed for request #%d %s: %s',
                        $id,
                        $call,
                        $description
                    )
                );
                return;
            }

            DXLog::LogDbg(
                'registration',
                sprintf(
                    'registration: Telegram sent for request #%d %s',
                    $id,
                    $call
                )
            );
        }
    );

    return;
}


# ------------------------------------------------------------
# Templates
#
# Mail template format:
#
#   Subject: Some subject using $CALL
#
#   Body text...
#
# Telegram templates contain only the message body and may use
# basic Telegram HTML markup such as <b>...</b>.
# ------------------------------------------------------------

sub _load_mail_template
{
    my ($name, $request, $password) = @_;

    my ($ok, $raw_or_err) = _read_template(
        $name,
        $request->{language}
    );

    return (0, undef, $raw_or_err) unless $ok;

    my $raw = $raw_or_err;

    my ($subject, $body);

    if ($raw =~ /\ASubject:\s*(.*?)\r?\n(?:\r?\n)?(.*)\z/s) {
        $subject = $1;
        $body    = $2;
    } else {
        return (
            0,
            undef,
            "mail template $name does not start with 'Subject:'"
        );
    }

    $subject = _render_template($subject, $request, $password, 0);
    $body    = _render_template($body,    $request, $password, 0);

    return (1, $subject, $body);
}


sub _load_text_template
{
    my ($name, $request, $password, $html_escape) = @_;

    my ($ok, $raw_or_err) = _read_template(
        $name,
        $request->{language}
    );

    return (0, $raw_or_err) unless $ok;

    return (
        1,
        _render_template(
            $raw_or_err,
            $request,
            $password,
            $html_escape
        )
    );
}


sub _read_template
{
    my ($name, $language) = @_;

    $language = uc($language // 'EN');

    return (0, 'invalid template name')
        unless defined $name && $name =~ /^[A-Za-z0-9_]+$/;

    return (0, 'invalid template language')
        unless $language =~ /^[A-Z]{2}$/;

    my $dir = $main::reg_template_dir
        || "$main::local_data/reg_templates";

    my $file = "$dir/$name.$language";

    if (!-e $file && $language ne 'EN') {
        $file = "$dir/$name.EN";
    }

    return (0, "template not found: $file")
        unless -e $file;

    open my $fh, '<:encoding(UTF-8)', $file
        or return (0, "cannot open template $file: $!");

    local $/;
    my $raw = <$fh>;

    close $fh
        or return (0, "cannot close template $file: $!");

    return (0, "template is empty: $file")
        unless defined $raw && length $raw;

    return (1, $raw);
}


sub _render_template
{
    my ($text, $request, $password, $html_escape) = @_;

    my $requested = @{ $request->{requested_ssids} || [] }
        ? join(',', @{ $request->{requested_ssids} })
        : '-';

    my $accepted = ref($request->{accepted_ssids}) eq 'ARRAY'
        && @{ $request->{accepted_ssids} }
        ? join(',', @{ $request->{accepted_ssids} })
        : '-';

    my %vars = (
        CALL            => $request->{call}         // '',
        EMAIL           => $request->{email}        // '',
        NAME            => $request->{name}         // '',
        COMMENT         => $request->{comment}      // '',
        LANGUAGE        => $request->{language}     // '',
        REQUEST_ID      => $request->{id}           // '',
        REQUESTED_SSIDS => $requested,
        ACCEPTED_SSIDS  => $accepted,
        SSID_LIST       => $accepted ne '-' ? $accepted : $requested,
        SOURCE          => $request->{source}       // '',
        IP              => $request->{ip}           // '',
        NOTE            => $request->{note}         // '',
        NODE            => $main::mycall            // '',
        PASSWORD        => defined $password ? $password : '',
    );

    if ($html_escape) {
        for my $key (keys %vars) {
            $vars{$key} = _html_escape($vars{$key});
        }
    }

    $text =~ s/\$([A-Z_]+)/exists $vars{$1} ? $vars{$1} : "\$$1"/ge;

    return $text;
}


sub _html_escape
{
    my ($value) = @_;

    $value = '' unless defined $value;

    $value =~ s/&/&amp;/g;
    $value =~ s/</&lt;/g;
    $value =~ s/>/&gt;/g;

    return $value;
}


# ------------------------------------------------------------
# _base_call
# ------------------------------------------------------------

sub _base_call
{
    my ($call) = @_;

    $call = uc($call // '');
    $call =~ s/-\d+$//;

    return $call;
}


# ------------------------------------------------------------
# _protected_family
#
# Removal and deletion act on BASE and BASE-1 .. BASE-99, so a family
# which holds the node callsign or the SYSOP alias is refused as a whole.
# Returns the reason, or an empty string.
# ------------------------------------------------------------

sub _protected_family
{
    my ($base) = @_;

    for my $own ($main::mycall, $main::myalias) {
        next unless defined $own && length $own;
        return "refusing to remove $base: the family includes the node or SYSOP callsign " . uc($own)
            if $base eq _base_call($own);
    }

    return '';
}


# ------------------------------------------------------------
# _current_registered_ssids
#
# Keep this deliberately bounded to the SSID namespace BASE-1 .. BASE-99.
# DXUser::get_all_calls() does return calls, but scanning the whole user
# database is unnecessary here.
# ------------------------------------------------------------

sub _current_registered_ssids
{
    my ($base) = @_;

    my @ssids;

    for my $ssid (1 .. 99) {
        my $ref = DXUser::get_current("$base-$ssid");

        next unless $ref;
        next unless $ref->registered;

        push @ssids, $ssid;
    }

    return @ssids;
}


# ------------------------------------------------------------
# _generate_password
#
# Cryptographically strong bytes are read from /dev/urandom.
# Ambiguous characters are deliberately excluded.
#
# Automatic generation only; this does not impose a password
# length rule on passwords manually selected by a user.
# ------------------------------------------------------------

sub _generate_password
{
    my $length = $main::reg_password_length || 10;

    return (0, 'invalid reg_password_length')
        unless $length =~ /^\d+$/ && $length >= 1 && $length <= 128;

    my $alphabet
        = 'ABCDEFGHJKLMNPQRSTUVWXYZ'
        . 'abcdefghijkmnopqrstuvwxyz'
        . '23456789'
        . '.-=';

    my $alen  = length($alphabet);
    my $limit = 256 - (256 % $alen);
    my $pass  = '';

    open my $fh, '<:raw', '/dev/urandom'
        or return (0, "cannot open /dev/urandom: $!");

    while (length($pass) < $length) {
        my $buf = '';
        my $need = ($length - length($pass)) * 2;
        $need = 16 if $need < 16;

        my $n = sysread($fh, $buf, $need);

        unless (defined $n && $n > 0) {
            my $err = $!;
            close $fh;
            return (0, "cannot read /dev/urandom: $err");
        }

        for my $byte (unpack('C*', $buf)) {
            next if $byte >= $limit;

            $pass .= substr($alphabet, $byte % $alen, 1);

            last if length($pass) >= $length;
        }
    }

    close $fh
        or return (0, "cannot close /dev/urandom: $!");

    return (1, $pass);
}


# ------------------------------------------------------------
# Never expose driver errors or credential-bearing record data in diagnostics.
sub _registration_failure
{
    my ($status, $operation) = @_;
    if ($status eq 'uncertain') {
        $ready = 0;
        DXLog::LogDbg('err', "DXReg: $operation storage outcome uncertain; registration disabled; manual reconciliation required");
        return (0, 'registration storage outcome uncertain; stop and reconcile before reuse');
    }
    DXLog::LogDbg('err', "DXReg: $operation failed ($status)");
    return (0, $status eq 'history_failed' ? 'registration history save failed; database restored' : 'registration database update failed');
}

sub _revoke_registration_session
{
    my ($call, $sysop) = @_;
    return 0 unless defined &Web::revoke_password_session;
    return Web::revoke_password_session($call, DXChannel::get($sysop));
}


sub _validate_call
{
    my ($call) = @_;

    return (0, 'invalid callsign')
        unless is_callsign($call);

    if ($call =~ /-(\d+)$/) {
        my $ssid = $1;

        return (0, 'SSID 0 is not valid for registration')
            if $ssid eq '0';

        return (
            0,
            'SSIDs with leading zeroes are not valid for registration'
        ) if length($ssid) > 1
            && $ssid =~ /^0/;

        return (0, 'SSID must be between 1 and 99')
            if $ssid < 1 || $ssid > 99;
    }

    return (1, undef);
}


sub _validate_email
{
    my ($email) = @_;

    return (
        $email =~ /^[^\s\@]+\@[^\s\@]+\.[^\s\@]+$/
    ) ? 1 : 0;
}


sub _validate_ssids
{
    my @ssids = @_;

    my %seen;
    my @clean;

    for my $ssid (@ssids) {
        return (0, 'SSID is undefined', undef)
            unless defined $ssid;

        my $raw = "$ssid";

        return (0, "invalid SSID '$raw'", undef)
            unless $raw =~ /^\d+$/;

        return (
            0,
            "SSID '$raw' must not contain leading zeroes",
            undef
        ) if length($raw) > 1
            && $raw =~ /^0/;

        my $n = int($raw);

        return (
            0,
            'SSID 0 is not valid for registration',
            undef
        ) if $n == 0;

        return (
            0,
            "SSID '$raw' must be between 1 and 99",
            undef
        ) if $n < 1 || $n > 99;

        next if $seen{$n}++;

        push @clean, int($n);
    }

    @clean = sort { $a <=> $b } @clean;

    return (1, undef, \@clean);
}


sub _data_file
{
    return "$main::local_data/registration.json";
}


my @fields = qw(email language name locator ssids comment);
my @questions = (
    'Email address:', 'Language [EN]:', 'Name (optional):',
    'Locator (optional):', 'Requested SSIDs (e.g. 1-3,5,8-10; optional):',
    'Comment (optional):'
);
sub sp_register_start {
    my ($self) = @_;
    return (1, 'Registration only available from a local session')
        if $self->remotecmd || $self->inscript;
    return (1, 'Registration already in progress') if $self->{regsp};
    $self->{regsp} = { index => 0, call => uc($self->call) };
    $self->func('DXReg::sp_register_step');
    $self->state('regsp');
    return (1, "Registration for " . $self->call,
        'Type /ABORT at any point to cancel.', $questions[0]);
}
sub _sp_register_finish {
    my ($self) = @_;
    delete $self->{regsp};
    $self->func(undef);
    $self->state('prompt');
}
sub sp_register_step {
    my ($self, $line) = @_;
    my $r = $self->{regsp};
    unless ($r) { _sp_register_finish($self); return ('Registration cancelled'); }
    $line //= '';
    $line =~ s/^\s+|\s+$//g;
    if (uc($line) eq '/ABORT' || uc($line) eq '/QUIT') {
        _sp_register_finish($self); return ('Registration cancelled');
    }
    my $i = $r->{index};
    if ($i < @fields) {
        my $field = $fields[$i];
        return ('Email address is required:', $questions[$i])
            if $field eq 'email' && $line eq '';
        return ('Invalid email address:', $questions[$i])
            if $field eq 'email' && $line !~ /^[^\s\@]+\@[^\s\@]+\.[^\s\@]+$/;
        return ('Language must be two letters:', $questions[$i])
            if $field eq 'language' && $line ne '' && $line !~ /^[a-z]{2}$/i;
        return ('Name too long:', $questions[$i])
            if $field eq 'name' && length($line) > 80;
        return ('Comment too long:', $questions[$i])
            if $field eq 'comment' && length($line) > 500;
        return ('Invalid locator:', $questions[$i])
            if $field eq 'locator' && $line ne '' && !is_qra(uc($line));
        if ($field eq 'ssids') {
            my @v;
            my %seen;
            for my $token ($line eq '' ? () : split(/,/, $line, -1)) {
                $token =~ s/^\s+|\s+$//g;
                return ('Invalid SSIDs (use 1..99, ranges such as 1-3, comma-separated):', $questions[$i])
                    unless $token =~ /\A([1-9][0-9]?)(?:\s*-\s*([1-9][0-9]?))?\z/;
                my ($first, $last) = ($1, defined($2) ? $2 : $1);
                return ('Invalid SSID range (1..99, ascending):', $questions[$i])
                    if $first > $last || $last > 99;
                for my $n ($first .. $last) {
                    push @v, $n unless $seen{$n}++;
                }
            }
            @v = sort { $a <=> $b } @v;
            $r->{ssids} = \@v;
        } else { $r->{$field} = $line; }
        $r->{index}++;
        return ($questions[$r->{index}]) if $r->{index} < @fields;
        return ("Call: $r->{call}", "Email: $r->{email}",
            'Language: ' . ($r->{language} || 'EN'),
            'Name: ' . ($r->{name} || '-'),
            'Locator: ' . ($r->{locator} || '-'),
            'SSIDs: ' . join(',', @{$r->{ssids} || []}),
            'Comment: ' . ($r->{comment} || '-'),
            'Submit registration request? [Y/N]:');
    }
    return ('Confirm with Y or N:') unless $line =~ /^(?:Y|N)$/i;
    if (uc($line) eq 'N') { _sp_register_finish($self); return ('Registration cancelled'); }
    my $ip;
    if ($self->conn) {
        $ip = $self->conn->{peerhost} || $self->conn->{ip} || $self->conn->{addr};
    }
    my ($ok, $result);
    my $done = eval {
        ($ok, $result) = DXReg::create_request(
            call => $r->{call}, email => $r->{email},
            language => ($r->{language} || 'EN'),
            name => $r->{name}, locator => $r->{locator},
            ssids => ($r->{ssids} || []), comment => $r->{comment},
            source => 'USER', ip => $ip);
        1;
    };
    my $err = $@;
    # Always leave the session, whether the request was stored or not
    _sp_register_finish($self);
    unless ($done) {
        $err =~ s/\s+$//;
        dbg("DXReg: registration request for $r->{call} failed: $err");
        return 'Registration failed: internal error';
    }
    return ($ok ? "Registration request #$result->{id} submitted (PENDING)" : "Registration failed: $result");
}
1;

__END__
