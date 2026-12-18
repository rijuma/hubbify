#!/usr/bin/env bash
# Applies CLOUDFLARE_ONLY and ALLOW_INTERFACES from a server's server.env to its ufw rules
# (docs/architecture.md, "Firewall"). Runs on the client and reaches the server only via ssh.
#
#   firewall.sh <name>
# The remote commands are built on the client on purpose:
# shellcheck disable=SC2029
set -euo pipefail

server=$1
env_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/servers/$server/server.env"

fail() {
  echo "$*" >&2
  exit 1
}

cloudflare_only=$(sed -n 's/^CLOUDFLARE_ONLY=//p' "$env_file" | tail -n 1)
case "$cloudflare_only" in
  '' | true) ;;
  *) fail "CLOUDFLARE_ONLY must be empty or true (got '$cloudflare_only')" ;;
esac
allow_interfaces=$(sed -n 's/^ALLOW_INTERFACES=//p' "$env_file" | tail -n 1)
[[ "$allow_interfaces" =~ ^([a-zA-Z0-9_.-]+(,[a-zA-Z0-9_.-]+)*)?$ ]] ||
  fail "ALLOW_INTERFACES must be empty or a comma-separated list of interface names (got '$allow_interfaces')"
strip_block='/^# BEGIN hubbify$/,/^# END hubbify$/d'
# Runs on the server before every strip_block: a BEGIN without its END would make the
# sed range delete to the end of the rules file $f.
# shellcheck disable=SC2016
check_block='begins=$(sudo grep -c "^# BEGIN hubbify$" $f || true)
    ends=$(sudo grep -c "^# END hubbify$" $f || true)
    if [ "$begins" != "$ends" ] || [ "$begins" -gt 1 ]; then
        echo "$f has an unterminated or repeated hubbify block; fix it by hand" >&2; exit 1
    fi'

# Every remote step runs sudo with no terminal to ask for a password on.
ssh "$server" "sudo -n true" ||
  fail "Cannot run sudo without a password on $server (or cannot reach it over ssh); the firewall recipe needs passwordless sudo"

# ufw reload leaves an undeclared chain alone, so the live DOCKER-USER rules are
# flushed too (while opted in, every reload already resets that chain to the block).
if [ "$cloudflare_only" != "true" ]; then
  removed=$(ssh "$server" "set -e; for rules in after.rules:iptables after6.rules:ip6tables; do
        f=/etc/ufw/\${rules%:*}
        if sudo grep -qs '^# BEGIN hubbify\$' \$f; then
            $check_block
            sudo sed -i '$strip_block' \$f; sudo \${rules#*:} -F DOCKER-USER; echo \$f
        fi
    done")
  if [ -n "$removed" ]; then
    ssh "$server" "sudo ufw reload"
  fi
  exit 0
fi

fetch_ranges() {
  local ranges
  ranges=$(curl -fsS --max-time 30 "https://www.cloudflare.com/$1")
  if [ -z "$ranges" ] || grep -qvE '^[0-9a-f.:]+/[0-9]+$' <<<"$ranges"; then
    echo "Unexpected Cloudflare $1 list" >&2
    return 1
  fi
  echo "$ranges"
}

# --ctorigdstport matches the port before DNAT rewrote it. Only DNATed (published-port)
# traffic is dropped, so the containers' own outbound connections keep working. The drop
# covers every published port, not just the proxy's: Docker forwards published ports past
# ufw, so a stray `-p` on any container would otherwise be open to the internet.
rules_block() {
  echo '# BEGIN hubbify'
  echo '*filter'
  echo ':DOCKER-USER - [0:0]'
  echo '-A DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN'
  for interface in ${allow_interfaces//,/ }; do
    echo "-A DOCKER-USER -i $interface -j RETURN"
  done
  for cidr in $1; do
    for proto_port in tcp:80 tcp:443 udp:443; do
      echo "-A DOCKER-USER -s $cidr -p ${proto_port%:*} -m conntrack --ctorigdstport ${proto_port#*:} -j RETURN"
    done
  done
  echo '-A DOCKER-USER -m conntrack --ctstate DNAT -j DROP'
  echo 'COMMIT'
  echo '# END hubbify'
}

# One ssh call for both files and the reload, so a dropped connection between two calls
# cannot leave one file new and the other old. Both new files are staged first (stdin
# carries the v4 block, then the v6 one), so a rules file that fails its check changes neither.
# shellcheck disable=SC2016
apply_blocks='set -e
    staged=$(mktemp -d)
    trap "rm -rf $staged" EXIT
    cat >$staged/blocks
    for f in /etc/ufw/after.rules /etc/ufw/after6.rules; do
        '"$check_block"'
    done
    sudo sed "'"$strip_block"'" /etc/ufw/after.rules >$staged/after.rules
    sed -n "1,/^# END hubbify\$/p" $staged/blocks >>$staged/after.rules
    sudo sed "'"$strip_block"'" /etc/ufw/after6.rules >$staged/after6.rules
    sed "1,/^# END hubbify\$/d" $staged/blocks >>$staged/after6.rules
    sudo cp $staged/after.rules /etc/ufw/after.rules
    sudo cp $staged/after6.rules /etc/ufw/after6.rules
    sudo ufw reload'

ipv4_ranges=$(fetch_ranges ips-v4)
ipv6_ranges=$(fetch_ranges ips-v6)
ssh "$server" "sudo ufw status | grep -q '^Status: active'" ||
  fail "ufw is not active on $server; enable it first"
# Without Docker's ip6tables support and an IPv6 proxy network, docker-proxy carries
# published IPv6 traffic through ufw's INPUT, so the v6 block would never see it.
# ULA (fd00::/8) addresses are not reachable from the internet and do not count.
global_ipv6=$(ssh "$server" "ip -6 -o addr show scope global" | awk '$4 !~ /^fd/ {print $4}')
if [ -n "$global_ipv6" ]; then
  proxy_ipv6=$(ssh "$server" "sudo ip6tables -t nat -nL DOCKER >/dev/null 2>&1 \
        && docker network inspect proxy --format '{{.EnableIPv6}}' 2>/dev/null || true")
  if [ "$proxy_ipv6" != "true" ]; then
    {
      echo "$server has a global IPv6 address, but Docker does not route IPv6 through"
      echo "DOCKER-USER, so the Cloudflare-only rules would not filter IPv6. That needs Docker's"
      echo "ip6tables support (on by default) and a proxy network with IPv6. To recreate the network:"
      echo "  1. docker --context $server compose -p <project> down, for the proxy (project"
      echo "     'proxy') and every project, so no container is attached to the network"
      echo "  2. docker --context $server network rm proxy"
      echo "  3. just remote-up $server, which creates the network with IPv6"
      echo "  4. redeploy the projects"
      echo "  5. just firewall $server"
    } >&2
    exit 1
  fi
fi
ipv4_block=$(rules_block "$ipv4_ranges")
ipv6_block=$(rules_block "$ipv6_ranges")
ssh "$server" "sudo iptables-restore --test" <<<"$ipv4_block" ||
  fail "iptables-restore on $server rejected the hubbify block; no rules file was changed"
ssh "$server" "sudo ip6tables-restore --test" <<<"$ipv6_block" ||
  fail "ip6tables-restore on $server rejected the hubbify block; no rules file was changed"
ssh "$server" "$apply_blocks" <<<"$ipv4_block"$'\n'"$ipv6_block"
