#!/usr/bin/env bash
# Isolated permission regression; real Linux credentials, mocked systemctl.
set -eu
cd "$(dirname "$0")/../../.."
[ "$(id -u)" = 0 ] || { echo "Root required for UID/GID tests"; exit 1; }
[ "${DXWEB_TEST_DISPOSABLE:-}" = 1 ] || {
  echo "Run only in a disposable container, with DXWEB_TEST_DISPOSABLE=1"; exit 1; }
unset PERL5LIB PERL5OPT PERLLIB DXWEB_TURNSTILE_CONFIG
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
T=$(mktemp -d /tmp/dxturn.XXXXXX)
trap 'rm -rf "$T"' EXIT
chmod 755 "$T"
mkdir "$T/bin"
cat > "$T/bin/systemctl" <<'SH'
#!/bin/sh
case "$2" in
--property=LoadState) echo loaded;;
--property=DynamicUser) echo no;;
--property=User) if [ "${MIXED:-}" != "" ] && [ "$4" = dxweb-admin.service ]; then echo daemon; else echo nobody; fi;;
--property=Group) if [ "${MIXED:-}" = conflict ] && [ "$4" = dxweb-admin.service ]; then echo daemon; else echo nogroup; fi;;
*) exit 1;;
esac
SH
chmod +x "$T/bin/systemctl"
export PATH="$T/bin:$PATH"
P="$T/config/turnstile.json"
run() { perl dxweb/tools/turnstile-config.pl --path "$P" "$@"; }
readuser() { setpriv --reuid=nobody --regid=nogroup --clear-groups perl -I dxweb/lib -MDXWeb::TurnstileConfig -e 'my $d=DXWeb::TurnstileConfig::read_config($ARGV[0]); print !$d ? "absent" : $d->{broken} ? "broken" : $d->{enabled} ? "enabled" : "disabled"' "$P"; }
[ "$(readuser)" = absent ]
mkdir -m 700 "$T/config"
printf '{"enabled":true,"site_key":"testsite1","secret_key":"testsecret1","version":1}\n' > "$P"
chmod 600 "$P"
[ "$(readuser)" = broken ]
run --repair-access
[ "$(readuser)" = enabled ]
[ "$(stat -c '%U:%G %a' "$P")" = 'root:nogroup 640' ]
[ "$(stat -c '%U:%G %a' "$T/config")" = 'root:nogroup 750' ]
! setpriv --reuid=nobody --regid=nogroup --clear-groups test -w "$P"
! setpriv --reuid=nobody --regid=nogroup --clear-groups test -w "$T/config"
! setpriv --reuid=daemon --regid=daemon --clear-groups test -r "$P"
printf 'testsite2\ntestsecret2\n' | run --configure
[ "$(readuser)" = enabled ]
grep -q testsecret2 "$P"
run --disable
[ "$(readuser)" = disabled ]
run --enable
[ "$(readuser)" = enabled ]
run --check-access
chmod 644 "$P"
[ "$(readuser)" = broken ]
chmod 640 "$P"
chmod 700 "$T/config"
[ "$(readuser)" = broken ]
chmod 750 "$T/config"
printf 'not json' > "$P"
[ "$(readuser)" = broken ]
rm "$P"; echo decoy > "$T/decoy"; ln -s "$T/decoy" "$P"
[ "$(readuser)" = broken ]
rm "$P"
printf 'testsite1\ntestsecret1\n' | run --configure
[ "$(readuser)" = disabled ]
MIXED=shared run --repair-access
[ "$(setpriv --reuid=daemon --regid=nogroup --clear-groups perl -I dxweb/lib -MDXWeb::TurnstileConfig -e 'my $d=DXWeb::TurnstileConfig::read_config($ARGV[0]); print $d && !$d->{broken} ? "OK" : "BAD"' "$P")" = OK ]
if MIXED=conflict run --repair-access; then echo 'FAIL: incompatible group accepted'; exit 1; fi
[ "$(readuser)" = disabled ]
if setpriv --reuid=nobody --regid=nogroup --clear-groups perl dxweb/tools/turnstile-config.pl --path "$P" --enable; then echo 'FAIL: unprivileged writer accepted'; exit 1; fi
printf '{"enabled":"bogus"}' > "$P"
[ "$(readuser)" = broken ]
echo 'PASS: all permission and state assertions'

# --- dxweb-manager.pl ----------------------------------------------------------
# A rewritten temporary copy of the manager: every system path points inside $T,
# systemctl/ss/nginx/journalctl are mocks and the HTTP probe is faked.
M="$T/m"; ETC="$M/etc"; SD="$ETC/systemd/system"; NX="$ETC/nginx"; TREE="$M/tree"
mkdir -p "$SD" "$NX/sites-available" "$NX/sites-enabled" "$M/bin" "$M/state" "$M/lock" \
  "$M/backups" "$TREE/dxweb" "$TREE/dxweb-admin" "$TREE/perl"
echo 1.0 > "$TREE/dxweb/VERSION"; echo 1.0 > "$TREE/dxweb-admin/VERSION"
printf 'use strict;\n1;\n' > "$TREE/dxweb/start.pl"
printf 'use strict;\nuse warnings;\n1;\n' > "$TREE/dxweb/app.pl"
printf 'use strict;\n1;\n' > "$TREE/dxweb-admin/admin.pl"

cat > "$M/bin/systemctl" <<'SH'
#!/bin/sh
U="$FAKE/etc/systemd/system"; S="$FAKE/state"
[ "$1" = --no-block ] && shift
case "$1" in
show) p=${2#--property=}; s=$4
  case "$p" in
  LoadState) [ -f "$U/$s" ] && echo loaded || echo not-found;;
  ActiveState) [ -f "$S/$s.active" ] && echo active || echo inactive;;
  UnitFileState) [ -f "$S/$s.enabled" ] && echo enabled || echo disabled;;
  MainPID) [ -f "$S/$s.active" ] && echo 1234 || echo 0;;
  ControlPID) echo 0;;
  DropInPaths) for f in "$U/$s.d"/*.conf; do [ -f "$f" ] && printf '%s ' "$f"; done; echo;;
  *) echo;;
  esac;;
list-jobs) ;;
is-active) [ -f "$S/$3.active" ];;
is-enabled) [ -f "$S/$3.enabled" ];;
start|restart) echo "$1 $2" >> "$S/log"; : > "$S/$2.active";;
stop) echo "$1 $2" >> "$S/log"; rm -f "$S/$2.active";;
enable) echo "$1 $2" >> "$S/log"; : > "$S/$2.enabled";;
disable) echo "$1 $2" >> "$S/log"; rm -f "$S/$2.enabled";;
daemon-reload|reload|reset-failed) echo "$*" >> "$S/log";;
*) exit 1;;
esac
SH
for c in ss nginx journalctl ip; do printf '#!/bin/sh\nexit 0\n' > "$M/bin/$c"; done
printf '#!/bin/sh\nexit 1\n' > "$M/bin/badsetpriv"
chmod 755 "$M/bin"/*
chmod -R a+rX "$M"

copy_manager() { # output, setpriv path
  sed -e "s|/etc/systemd/system|$SD|g" -e "s|/etc/nginx|$NX|g" \
    -e "s|/etc/dxweb|$ETC/dxweb|g" -e "s|/run/lock|$M/lock|g" \
    -e "s|/run/systemd|$M/run/systemd|g" -e "s|/var/backups|$M/var-backups|g" \
    -e "s#\(\(/usr/local\|/usr\)\?/lib/systemd/system\)#$M\1#g" \
    -e "s|'/usr/bin/setpriv'|'$2'|g" \
    -e 's|^sub direct_http_get {$|sub direct_http_get { return { success => 1, status => 200, content => qq({"running":"$ENV{FAKE_W}","version":"$ENV{FAKE_A}","admin":{"running":"$ENV{FAKE_A}"},"dxweb":{"running":"$ENV{FAKE_W}"}}) };|' \
    dxweb/dxweb-manager.pl > "$1"
  chmod 644 "$1"
  # Fail closed: no system path may remain, and the HTTP probe must be faked.
  if grep -nE "(['\"=({ ^])/(etc|run|var|lib|usr/lib|usr/local)/" "$1"; then
    echo 'FAIL: unredirected system path in the manager copy'; exit 1
  fi
  grep -q 'sub direct_http_get { return' "$1" || { echo 'FAIL: HTTP probe not faked'; exit 1; }
}
copy_manager "$M/manager.pl" /usr/bin/setpriv
copy_manager "$M/no-setpriv.pl" "$M/absent"
copy_manager "$M/bad-setpriv.pl" "$M/bin/badsetpriv"

export FAKE="$M"
ID=(--user nobody --group nogroup)
WEB=dxweb.service; ADM=dxweb-admin.service
TL=Environment=DXWEB_TRUST_LOOPBACK_PROXY
NGINX=(--mode nginx --hostname localhost)
DIRECT=(--mode direct --web-port 7380 --admin-port 7381)
fail() { echo "FAIL: $*"; [ ! -f "$M/out" ] || cat "$M/out"; exit 1; }
clean_env() { CLEAN=(env -i "PATH=$M/bin:$PATH" "FAKE=$M" "FAKE_W=$1" "FAKE_A=$2"); }
clean_env 1.0 1.0
[ "$("${CLEAN[@]}" sh -c 'command -v systemctl')" = "$M/bin/systemctl" ] || { echo 'FAIL: systemctl is not the mock'; exit 1; }
mgr_as() { local s=$1; shift; "${CLEAN[@]}" perl "$s" --root "$TREE" --backup-dir "$M/backups" "$@"; }
mgr() { mgr_as "$M/manager.pl" "$@" > "$M/out" 2>&1 || fail "manager $*"; }
apply() { mgr --action install --apply "$@"; }
says() { grep -q -- "$1" "$M/out" || fail "output lacks: $1"; }
has() { grep -qx -- "$2" "$SD/$1" || fail "$1 lacks $2"; }
lacks() { if grep -q -- "$2" "$SD/$1"; then fail "$1 contains $2"; fi; }
mkdir -p "$M/run/systemd" "$M/usr/lib/systemd/system"
snapshot() { # metadata, link targets and content hashes of everything a plan could touch
  local roots=("$ETC" "$TREE" "$M/state" "$M/backups" "$M/run" "$M/usr" "$M/lock")
  { find "${roots[@]}" -printf '%p %y %m %U:%G %s %T@ %l\n'
    find "${roots[@]}" -type f -exec sha256sum {} +; } | sort
}
readonly_plan() { # expected result (ok|refused), script, arguments
  local want=$1 script=$2 before rc=ok; shift 2
  before=$(snapshot)
  mgr_as "$script" --action plan "$@" > "$M/out" 2>&1 || rc=refused
  [ "$rc" = "$want" ] || fail "plan $* was $rc, expected $want"
  [ "$before" = "$(snapshot)" ] || fail "plan $* modified something"
}
reset_units() { rm -rf "${SD:?}"/* "${NX:?}"/sites-available/* "${NX:?}"/sites-enabled/* "${M:?}"/state/* "${M:?}"/backups/* \
  "${M:?}"/run/systemd/* "${M:?}"/usr/lib/systemd/system/*; }
drop() { mkdir -p "$1"; printf '[Service]\n%b\n' "$3" > "$1/$2"; } # directory, name, body
dropin() { mkdir -p "$SD/$1.d"; printf '[Service]\n%s\n' "$2" > "$SD/$1.d/trust.conf"; }

# New independent installations.
readonly_plan ok "$M/manager.pl" "${ID[@]}"; says 'PREFLIGHT OK'
apply --components dxweb "${ID[@]}"
has $WEB "$TL=0"; has $WEB Environment=DXS_HOST=127.0.0.1; [ ! -e "$SD/$ADM" ] || fail 'Admin installed implicitly'
cp "$SD/$WEB" "$M/web.before"
apply --components admin "${ID[@]}"
has $ADM "$TL=0"; lacks $ADM DXS_HOST; cmp -s "$M/web.before" "$SD/$WEB" || fail 'DXWeb unit changed'
readonly_plan ok "$M/manager.pl"; says 'NO CONFIG CHANGES'

# direct -> Nginx -> direct, preserving a proxy list.
sed -i '/^\[Service\]$/a Environment=DXWEB_TRUSTED_PROXIES=192.0.2.10' "$SD/$WEB"
readonly_plan ok "$M/manager.pl" "${NGINX[@]}"; says 'keeps DXWEB_TRUSTED_PROXIES=192.0.2.10'
apply "${NGINX[@]}"
has $WEB "$TL=1"; has $ADM "$TL=1"; has $WEB Environment=DXWEB_TRUSTED_PROXIES=192.0.2.10
cp "$SD/$WEB" "$M/web.nginx"; cp "$SD/$ADM" "$M/adm.nginx"
readonly_plan refused "$M/manager.pl" "${DIRECT[@]}"; says 'Conflicting Nginx DXWeb site'
[ -L "$NX/sites-enabled/dxweb-installer.conf" ] && [ -f "$NX/sites-available/dxweb-installer.conf" ] || fail 'Nginx site altered'
rm -f "$NX/sites-enabled/dxweb-installer.conf"; rm -rf "${M:?}"/backups/*
apply "${DIRECT[@]}"
has $WEB "$TL=0"; has $ADM "$TL=0"; has $WEB Environment=DXWEB_TRUSTED_PROXIES=192.0.2.10

# Recovery restores the previous units, identity included.
transaction=("$M"/backups/*)
mgr --action rollback --backup "${transaction[0]}" --apply
cmp -s "$M/web.nginx" "$SD/$WEB" || fail 'rollback DXWeb'
cmp -s "$M/adm.nginx" "$SD/$ADM" || fail 'rollback Admin'
[ -f "$M/state/$WEB.active" ] && [ -f "$M/state/$ADM.active" ] || fail 'rollback service state'

# Drop-in conflicts, both directions; the drop-in is never touched.
reset_units; apply "${ID[@]}"
dropin $WEB "$TL=0"
readonly_plan refused "$M/manager.pl" "${NGINX[@]}"; says 'Trust conflict'
has $WEB.d/trust.conf "$TL=0"
rm -rf "$SD/$WEB.d"; apply "${NGINX[@]}"
readonly_plan refused "$M/manager.pl" "${DIRECT[@]}"; says 'Conflicting Nginx DXWeb site'
rm -f "$NX/sites-enabled/dxweb-installer.conf"
dropin $ADM 'Environment="DXWEB_TRUST_LOOPBACK_PROXY=1" OTHER=1'
readonly_plan refused "$M/manager.pl" "${DIRECT[@]}"; says 'Trust conflict'
has $ADM.d/trust.conf 'Environment="DXWEB_TRUST_LOOPBACK_PROXY=1" OTHER=1'

# A new installation is checked too: nothing is installed yet to keep.
reset_units
dropin $WEB "$TL=1"
readonly_plan refused "$M/manager.pl" "${ID[@]}" "${DIRECT[@]}"; says 'Trust conflict'
rm -rf "$SD/$WEB.d"; dropin $ADM "$TL=0"
readonly_plan refused "$M/manager.pl" "${ID[@]}" "${NGINX[@]}"; says 'Trust conflict'
rm -rf "$SD/$ADM.d"
readonly_plan ok "$M/manager.pl" "${ID[@]}" "${DIRECT[@]}"

# Upgrade of an earlier installation: stopped, disabled, no trust variables.
legacy_unit() { # service, script, folder, listener environment
  printf '[Unit]\nDescription=old\nAfter=network.target\n\n[Service]\nType=simple\nUser=nobody\nGroup=nogroup\nWorkingDirectory=%s\nEnvironment=DXS_HOST=%s\n%b\nEnvironment=MOJO_REVERSE_PROXY=0\nEnvironment=FOO=bar\nExecStart=/usr/bin/perl %s\n\n[Install]\nWantedBy=multi-user.target\n' \
    "$TREE/$3" "${DXSH:-127.0.0.1}" "$4" "$TREE/$3/$2" > "$SD/$1"
}
reset_units
legacy_unit $WEB start.pl dxweb 'Environment=HTTP_PORT=7380'
DXSH=192.0.2.5 legacy_unit $ADM admin.pl dxweb-admin 'Environment=DXWEB_PORT=7381'
apply
says 'which DXWeb Admin ignores'
for s in $WEB $ADM; do
  has $s User=nobody; has $s Group=nogroup; has $s Environment=FOO=bar; lacks $s DXWEB_TRUST
  [ ! -e "$M/state/$s.active" ] && [ ! -e "$M/state/$s.enabled" ] || fail "$s was started or enabled"
done
has $ADM Environment=DXS_HOST=192.0.2.5
readonly_plan ok "$M/manager.pl"; says 'NO CONFIG CHANGES'
apply "${NGINX[@]}"
has $WEB "$TL=1"; has $ADM "$TL=1"; has $ADM Environment=DXS_HOST=192.0.2.5

# Effective drop-in precedence (Nginx requires trust 1).
reset_units; apply "${ID[@]}"
VENDOR="$M/usr/lib/systemd/system"; RUNTIME="$M/run/systemd/system"
drop "$VENDOR/$ADM.d" 50-t.conf "$TL=0"
readonly_plan refused "$M/manager.pl" "${NGINX[@]}"; says 'Trust conflict'
drop "$SD/dxweb-.service.d" 50-t.conf "$TL=1"       # /etc prefix beats vendor unit
readonly_plan ok "$M/manager.pl" "${NGINX[@]}"
rm -rf "$SD/dxweb-.service.d"; mkdir -p "$SD/$ADM.d"; ln -s /dev/null "$SD/$ADM.d/50-t.conf"
readonly_plan ok "$M/manager.pl" "${NGINX[@]}"       # masked
rm -rf "$SD/$ADM.d" "$VENDOR/$ADM.d"
drop "$RUNTIME/$WEB.d" 20-b.conf "$TL=0"; drop "$SD/$WEB.d" 10-a.conf "$TL=1"
readonly_plan refused "$M/manager.pl" "${NGINX[@]}"; says '20-b.conf'  # later name wins
drop "$RUNTIME/$WEB.d" 05-b.conf "$TL=0"; rm "$RUNTIME/$WEB.d/20-b.conf"
readonly_plan ok "$M/manager.pl" "${NGINX[@]}"

# Unrecognized formats are refused; readable ones are understood.
reset_units; apply "${ID[@]}"
for body in 'Environment="DXWEB_TRUST_LOOPBACK_PROXY=0"' \
  'Environment=OTHER=1 \\\n  "DXWEB_TRUST_LOOPBACK_PROXY=0"' \
  "Environment=DXWEB_TRUST_LOOPBACK_PROXY='0'" \
  'Environment=\\x44XWEB_TRUST_LOOPBACK_PROXY=0' \
  'Environment=' 'Environment="UNTERMINATED=1'; do
  drop "$SD/$WEB.d" x.conf "$body"
  readonly_plan refused "$M/manager.pl" "${NGINX[@]}"
done
rm -rf "$SD/$WEB.d"
printf 'DXWEB_TRUST_LOOPBACK_PROXY=0\n' > "$ETC/web.env"
sed -i "/^\[Service\]\$/a EnvironmentFile=$ETC/web.env" "$SD/$WEB"
readonly_plan refused "$M/manager.pl" "${NGINX[@]}"; says "Trust conflict in $ETC/web.env"
rm "$ETC/web.env"
sed -i '/^EnvironmentFile=/d; /^\[Service\]$/a Environment="DXWEB_TRUST_LOOPBACK_PROXY=0"' "$SD/$WEB"
readonly_plan refused "$M/manager.pl"; says 'Unrecognized format'

# Custom unit settings survive regeneration byte for byte.
reset_units; apply "${ID[@]}"
cat > "$M/custom" <<'UNIT'
Environment="GREETING=two words" SECOND=2
  Environment = SPACED=1
ExecStartPre=/usr/bin/true \
  --continued
  Nice = 5
# service note
UNIT
sed -i "/^\[Service\]\$/r $M/custom" "$SD/$WEB"
printf '# unit note\nDocumentation=https://example.invalid/dxweb\n' > "$M/unit-extra"
sed -i "/^After=network.target\$/r $M/unit-extra" "$SD/$WEB"
printf '# install note\nAlias=dxweb-old.service\n' >> "$SD/$WEB"
sed -i '1i # lead note' "$SD/$WEB"
apply "${NGINX[@]}"
cat "$M/custom" "$M/unit-extra" > "$M/expected"
printf '# install note\nAlias=dxweb-old.service\n# lead note\n' >> "$M/expected"
while IFS= read -r line; do
  [ "$(grep -cxF -- "$line" "$SD/$WEB")" = 1 ] || fail "custom line lost or duplicated: $line"
done < "$M/expected"
[ "$(sed -n 1p "$SD/$WEB")" = '# lead note' ] || fail 'leading comment moved'
has $WEB WantedBy=multi-user.target
readonly_plan ok "$M/manager.pl" "${NGINX[@]}"; says 'NO CONFIG CHANGES'

# The plan never passes code-loading variables from the unit to Perl.
reset_units; apply "${ID[@]}"
mkdir "$M/evil"; echo 'die "application code was executed\n";' > "$M/evil/Evil.pm"; chmod -R a+rX "$M/evil"
sed -i "/^\[Service\]\$/a Environment=PERL5LIB=$M/evil\nEnvironment=PERL5OPT=-MEvil\nEnvironment=LD_PRELOAD=$M/evil/none.so" "$SD/$WEB"
readonly_plan ok "$M/manager.pl"; says 'PREFLIGHT OK'
if grep -qE 'executed|LD_PRELOAD|ld\.so' "$M/out"; then fail 'unit environment reached the preflight'; fi

# The plan looks modules up without running application code.
reset_units
printf 'use strict;\nBEGIN { die "application code was executed" }\n1;\n' > "$TREE/dxweb/app.pl"
readonly_plan ok "$M/manager.pl" "${ID[@]}"
printf 'use strict;\nuse No::Such::Module;\n1;\n' > "$TREE/dxweb/app.pl"
readonly_plan refused "$M/manager.pl" "${ID[@]}"; says 'Missing Perl modules.*No::Such::Module'
printf 'use strict;\n1;\n' > "$TREE/dxweb/app.pl"

# setpriv problems have their own messages.
readonly_plan refused "$M/no-setpriv.pl" "${ID[@]}"; says 'Required tool missing'
readonly_plan refused "$M/bad-setpriv.pl" "${ID[@]}"; says 'Cannot switch to service identity'

# Direct HTTPS: certificate and key readability is checked by the plan.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost -keyout "$M/key.pem" -out "$M/cert.pem" 2>/dev/null
chmod 644 "$M/cert.pem"; chmod 600 "$M/key.pem"
TLS=(--scheme https --hostname localhost --cert "$M/cert.pem" --key "$M/key.pem")
readonly_plan refused "$M/manager.pl" "${ID[@]}" "${TLS[@]}"; says 'TLS file not readable'
chmod 644 "$M/key.pem"
readonly_plan ok "$M/manager.pl" "${ID[@]}" "${TLS[@]}"

# A plan without root says what it skipped.
"${CLEAN[@]}" setpriv --reuid=nobody --regid=nogroup --clear-groups \
  perl "$M/manager.pl" --root "$TREE" --action plan "${ID[@]}" > "$M/out" 2>&1 || fail 'non-root plan'
says 'PREFLIGHT SKIPPED'

# The real applications are mandatory for a definitive validation: a missing
# dependency is a failure, never a skip. The plan must accept them without running
# them; an apply then runs perl -c on them as the service account.
perl -MMojolicious -MIO::Pty -e 1 2>/dev/null \
  || { echo 'FAIL: the real applications need Mojolicious and IO::Pty in the test image'; exit 1; }
mkdir -p "$M/real"
cp -a dxweb dxweb-admin perl "$M/real/"
chmod -R a+rX "$M/real"
TREE="$M/real"
clean_env "$(tr -d '[:space:]' < "$TREE/dxweb/VERSION")" "$(tr -d '[:space:]' < "$TREE/dxweb-admin/VERSION")"
reset_units
readonly_plan ok "$M/manager.pl" "${ID[@]}"; says 'PREFLIGHT OK'
apply "${ID[@]}"; says 'HEALTH OK'
[ -f "$SD/$WEB" ] && [ -f "$SD/$ADM" ] || fail 'real units not installed'
readonly_plan ok "$M/manager.pl"; says 'NO CONFIG CHANGES'
apply "${NGINX[@]}"; has $WEB "$TL=1"; has $ADM "$TL=1"
echo 'PASS: all manager assertions (including the real applications)'
