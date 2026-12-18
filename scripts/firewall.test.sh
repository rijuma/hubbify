#!/usr/bin/env bash
# Checks the firewall recipe against stand-ins for curl and for a server reached over ssh.
# Run from the repo root: bash scripts/firewall.test.sh
# shellcheck disable=SC2016
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/repo/servers/myvps" "$work/bin" "$work/ufw"
cp -r "$repo_root/justfile" "$repo_root/scripts" "$work/repo/"
env_file="$work/repo/servers/myvps/server.env"
export CALL_LOG="$work/calls.log" UFW_STUB_DIR="$work/ufw" STUB_INPUTS="$work"

# Stands for ssh to a server: runs the remote command here, with /etc/ufw/ pointing at
# $UFW_STUB_DIR, so the remote snippets really edit the rules files.
cat >"$work/bin/ssh" <<'SH'
#!/usr/bin/env bash
shift
command=$*
exec bash -c "${command//\/etc\/ufw\//$UFW_STUB_DIR/}"
SH
cat >"$work/bin/sudo" <<'SH'
#!/usr/bin/env bash
echo "sudo $*" >>"$CALL_LOG"
# Switch: SUDO_STUB_PASSWORD=1 stands for a sudo that would ask for a password.
if [ "$1" = -n ]; then
  [ "${SUDO_STUB_PASSWORD:-0}" != 1 ] || { echo "sudo: a password is required" >&2; exit 1; }
  shift
fi
exec "$@"
SH
# Switch: UFW_STUB_INACTIVE=1 reports ufw as inactive.
cat >"$work/bin/ufw" <<'SH'
#!/usr/bin/env bash
echo "ufw $*" >>"$CALL_LOG"
[ "$1" != status ] || { [ "${UFW_STUB_INACTIVE:-0}" = 1 ] && echo "Status: inactive" || echo "Status: active"; }
SH
# Switch: RESTORE_STUB_FAIL=<command> makes that restore command reject its input.
# Each keeps the last input it was given in $STUB_INPUTS/<command>.input.
cat >"$work/bin/iptables-restore" <<'SH'
#!/usr/bin/env bash
name=${0##*/}
echo "$name $*" >>"$CALL_LOG"
cat >"$STUB_INPUTS/$name.input"
[ "${RESTORE_STUB_FAIL:-}" != "$name" ] || { echo "$name: line 5 failed" >&2; exit 1; }
SH
cp "$work/bin/iptables-restore" "$work/bin/ip6tables-restore"
for command in iptables ip6tables; do
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$CALL_LOG"\n' "$command" >"$work/bin/$command"
done
# Switch: IP_STUB_GLOBAL holds the server's `ip -6 -o addr show scope global` output.
cat >"$work/bin/ip" <<'SH'
#!/usr/bin/env bash
echo "ip $*" >>"$CALL_LOG"
[ -z "${IP_STUB_GLOBAL:-}" ] || echo "$IP_STUB_GLOBAL"
SH
# Switch: DOCKER_STUB_IPV6 is what the proxy network reports for EnableIPv6.
cat >"$work/bin/docker" <<'SH'
#!/usr/bin/env bash
echo "docker $*" >>"$CALL_LOG"
echo "${DOCKER_STUB_IPV6:-true}"
SH
# Serves canned Cloudflare lists; switch: CURL_STUB_BAD=1 serves a page instead.
cat >"$work/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >>"$CALL_LOG"
if [ "${CURL_STUB_BAD:-0}" = 1 ]; then echo "<html>rate limited</html>"; exit 0; fi
case "$*" in
  *ips-v4) printf '173.245.48.0/20\n103.21.244.0/22\n' ;;
  *ips-v6) printf '2400:cb00::/32\n' ;;
esac
SH
chmod +x "$work"/bin/*
export PATH="$work/bin:$PATH"

check() {
  local description=$1
  shift
  if "$@" >"$work/output" 2>&1; then echo "ok   $description"; else
    echo "FAIL $description"
    cat "$work/output"
    exit 1
  fi
}
refuses() {
  local description=$1
  shift
  if "$@" >"$work/output" 2>&1; then
    echo "FAIL $description"
    cat "$work/output"
    exit 1
  fi
  echo "ok   $description"
}
# Looks at what the previous check or refusal printed.
said() {
  local description=$1 pattern
  shift
  for pattern in "$@"; do
    grep -q -- "$pattern" "$work/output" || {
      echo "FAIL $description"
      cat "$work/output"
      exit 1
    }
  done
  echo "ok   $description"
}

firewall() {
  : >"$CALL_LOG"
  (cd "$work/repo" && just firewall myvps)
}
rules_unchanged() { cmp "$work/ufw/after.rules" "$work/base.rules" && cmp "$work/ufw/after6.rules" "$work/base.rules"; }
called() { grep -q -- "$1" "$CALL_LOG"; }
first_call() { grep -n -m 1 -- "$1" "$CALL_LOG" | cut -d: -f1; }

printf '# ufw after rules\n*filter\n:ufw-after-input - [0:0]\nCOMMIT\n' >"$work/base.rules"
cp "$work/base.rules" "$work/ufw/after.rules"
cp "$work/base.rules" "$work/ufw/after6.rules"

printf 'CLOUDFLARE_ONLY=yes\n' >"$env_file"
refuses "CLOUDFLARE_ONLY other than empty or true is refused" firewall
said "and the value is named" "CLOUDFLARE_ONLY must be empty or true (got 'yes')"

printf 'CLOUDFLARE_ONLY=true\nALLOW_INTERFACES=eth0;reboot\n' >"$env_file"
refuses "a bad ALLOW_INTERFACES is refused" firewall
said "and the value is named" "ALLOW_INTERFACES must be empty or a comma-separated list"
check "and the server is not reached" test ! -s "$CALL_LOG"

printf 'CLOUDFLARE_ONLY=true\nALLOW_INTERFACES=tailscale0,wg0\n' >"$env_file"
export SUDO_STUB_PASSWORD=1
refuses "a server whose sudo asks for a password is refused" firewall
said "and the requirement is named" "needs passwordless sudo"
check "and no rules file changes" rules_unchanged
unset SUDO_STUB_PASSWORD

export CURL_STUB_BAD=1
refuses "an unexpected Cloudflare list is refused" firewall
said "and named" "Unexpected Cloudflare ips-v4 list"
check "and no rules file changes" rules_unchanged
unset CURL_STUB_BAD

export UFW_STUB_INACTIVE=1
refuses "an inactive ufw is refused" firewall
said "and the fix is named" "ufw is not active on myvps"
check "and no rules file changes" rules_unchanged
unset UFW_STUB_INACTIVE

export IP_STUB_GLOBAL="2: eth0    inet6 2001:db8::1/64 scope global" DOCKER_STUB_IPV6=false
refuses "a global IPv6 address without an IPv6 proxy network is refused" firewall
said "with the guidance" "has a global IPv6 address" "network rm proxy" "just remote-up myvps" "just firewall myvps"
check "and no rules file changes" rules_unchanged
unset IP_STUB_GLOBAL DOCKER_STUB_IPV6

export RESTORE_STUB_FAIL=iptables-restore
refuses "a block iptables-restore rejects is refused" firewall
said "and nothing was changed" "iptables-restore on myvps rejected the hubbify block; no rules file was changed"
check "and no rules file changes" rules_unchanged
refuses "and ufw is not reloaded" called "ufw reload"
unset RESTORE_STUB_FAIL

export RESTORE_STUB_FAIL=ip6tables-restore
refuses "a block ip6tables-restore rejects is refused" firewall
check "and no rules file changes, the v4 one included" rules_unchanged
unset RESTORE_STUB_FAIL

cat >"$work/expected-v4" <<'RULES'
# BEGIN hubbify
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
-A DOCKER-USER -i tailscale0 -j RETURN
-A DOCKER-USER -i wg0 -j RETURN
-A DOCKER-USER -s 173.245.48.0/20 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -s 173.245.48.0/20 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -s 173.245.48.0/20 -p udp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -s 103.21.244.0/22 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -s 103.21.244.0/22 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -s 103.21.244.0/22 -p udp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -m conntrack --ctstate DNAT -j DROP
COMMIT
# END hubbify
RULES
sed -e 's/173.245.48.0\/20/2400:cb00::\/32/' -e '/103.21.244.0/d' "$work/expected-v4" >"$work/expected-v6"
cat "$work/base.rules" "$work/expected-v4" >"$work/expected-after.rules"
cat "$work/base.rules" "$work/expected-v6" >"$work/expected-after6.rules"

check "CLOUDFLARE_ONLY=true applies the rules" firewall
check "after.rules keeps its rules and gains the v4 block" cmp "$work/ufw/after.rules" "$work/expected-after.rules"
check "after6.rules keeps its rules and gains the v6 block" cmp "$work/ufw/after6.rules" "$work/expected-after6.rules"
check "iptables-restore --test validated the v4 block" cmp "$work/iptables-restore.input" "$work/expected-v4"
check "ip6tables-restore --test validated the v6 block" cmp "$work/ip6tables-restore.input" "$work/expected-v6"
check "both validations run before the first write" test "$(first_call 'ip6tables-restore --test')" -lt "$(first_call 'sudo cp ')"
check "and ufw is reloaded" called "ufw reload"
check "the Cloudflare fetch has a time limit" called "curl .*--max-time"

check "a second run succeeds" firewall
check "and leaves after.rules as it was" cmp "$work/ufw/after.rules" "$work/expected-after.rules"
check "and leaves after6.rules as it was" cmp "$work/ufw/after6.rules" "$work/expected-after6.rules"

cp "$work/ufw/after.rules" "$work/applied.rules"
printf '# BEGIN hubbify\n-A DOCKER-USER -j RETURN\n' >>"$work/ufw/after.rules"
cp "$work/ufw/after.rules" "$work/unterminated.rules"
refuses "a rules file with an unterminated block is refused" firewall
said "and the file is named" "after.rules has an unterminated or repeated hubbify block"
check "and the file is left as it was" cmp "$work/ufw/after.rules" "$work/unterminated.rules"
cp "$work/applied.rules" "$work/ufw/after.rules"

printf 'CLOUDFLARE_ONLY=true\nALLOW_INTERFACES=tailscale0\n' >"$env_file"
cp "$work/ufw/after6.rules" "$work/applied6.rules"
printf '# BEGIN hubbify\n' >>"$work/ufw/after6.rules"
refuses "an unterminated block in after6.rules is refused" firewall
check "and after.rules is not written either" cmp "$work/ufw/after.rules" "$work/applied.rules"
refuses "and ufw is not reloaded" called "ufw reload"
cp "$work/applied6.rules" "$work/ufw/after6.rules"

printf 'ACME_EMAIL=ops@example.com\n' >"$env_file"
check "clearing CLOUDFLARE_ONLY lifts the rules" firewall
check "and removes both blocks" rules_unchanged
check "and flushes the live v4 DOCKER-USER chain" called "^iptables -F DOCKER-USER"
check "and the v6 one" called "^ip6tables -F DOCKER-USER"
check "and reloads ufw" called "ufw reload"

check "lifting the rules again succeeds" firewall
check "and leaves the rules files alone" rules_unchanged
refuses "and does not reload ufw" called "ufw reload"
