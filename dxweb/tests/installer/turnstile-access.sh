#!/usr/bin/env bash
# Isolated permission regression; real Linux credentials, mocked systemctl.
set -eu
cd "$(dirname "$0")/../../.."
[ "$(id -u)" = 0 ] || { echo "Root required for UID/GID tests"; exit 1; }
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
rm "$P"; ln -s /etc/passwd "$P"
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
