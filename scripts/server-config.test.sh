#!/usr/bin/env bash
# Checks the shared server config recipes against a stand-in for the 1Password CLI.
# Run from the repo root: bash scripts/server-config.test.sh
# shellcheck disable=SC2016
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Two checkouts stand for two people; the vault directory stands for 1Password.
for checkout in ana ben; do
  mkdir -p "$work/$checkout/servers"
  cp -r "$repo_root/justfile" "$repo_root/scripts" "$work/$checkout/"
  cp -r "$repo_root/servers/_template" "$work/$checkout/servers/"
done
export OP_STUB_VAULTS="$work/vaults" OP_STUB_SIGNIN_LOG="$work/signin.log"
mkdir -p "$OP_STUB_VAULTS/team" "$work/bin"
cat >"$work/bin/op" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = signin ]; then
  echo signin >>"$OP_STUB_SIGNIN_LOG"
  echo "export OP_STUB_SIGNED_IN=1"
  exit 0
fi
[ "${OP_STUB_SIGNED_IN:-1}" = 1 ] || { echo "[ERROR] You are not currently signed in." >&2; exit 1; }
[ "$1" != whoami ] || exit 0
kind=$1 action=$2; shift 2
positional=()
while [ $# -gt 0 ]; do
  case "$1" in
    --vault) vault=$2; shift 2 ;;
    --title) title=$2; shift 2 ;;
    --out-file) out=$2; shift 2 ;;
    --force) shift ;;
    *) positional+=("$1"); shift ;;
  esac
done
case "$kind $action" in
  "vault get") [ -d "$OP_STUB_VAULTS/${positional[0]}" ] ;;
  "document get") cp "$OP_STUB_VAULTS/$vault/${positional[0]}" "$out" ;;
  "document create") [ ! -e "$OP_STUB_VAULTS/$vault/$title" ] && cp "${positional[0]}" "$OP_STUB_VAULTS/$vault/$title" ;;
  "document edit") [ -e "$OP_STUB_VAULTS/$vault/${positional[0]}" ] && cp "${positional[1]}" "$OP_STUB_VAULTS/$vault/${positional[0]}" ;;
  "document delete") rm "$OP_STUB_VAULTS/$vault/${positional[0]}" ;;
  *) echo "op stub: unsupported: $kind $action" >&2; exit 2 ;;
esac
SH
chmod +x "$work/bin/op"
# Stands for the server's Docker daemon: logs each call, answers the version check.
export DOCKER_STUB_LOG="$work/docker.log"
cat >"$work/bin/docker" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$DOCKER_STUB_LOG"
[[ " $* " != *" version "* ]] || echo 27.0.0
SH
# Stands for a person editing server.env: appends what EDIT_LINE holds, if anything.
cat >"$work/bin/edit-stub" <<'SH'
#!/usr/bin/env bash
[ -z "${EDIT_LINE:-}" ] || echo "$EDIT_LINE" >>"$1"
SH
chmod +x "$work/bin/docker" "$work/bin/edit-stub"
export PATH="$work/bin:$PATH" EDITOR=edit-stub
unset VISUAL

ana() { (cd "$work/ana" && just "$@"); }
ben() { (cd "$work/ben" && just "$@"); }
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
vault="$OP_STUB_VAULTS/team"

ana server-create myvps >/dev/null
check "a new server.env is readable only by its owner" test "$(stat -c %a "$work/ana/servers/myvps/server.env")" = 600
echo "SERVER_NAME=myvps" >"$work/ana/servers/myvps/server.env"
check "a server without a source file needs no shared copy" ana _server-config myvps
refuses "push needs a source the first time" ana server-push myvps

refuses "a source that is not op://<vault> is rejected" ana server-push myvps https://example.com
check "and is not kept" test ! -e "$work/ana/servers/myvps/source"

check "the first push publishes server.env" ana server-push myvps op://team
check "the document is named after the server" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
check "no Caddyfile document without a Caddyfile" test ! -e "$vault/myvps Caddyfile"
check "the check passes when local and shared match" ana _server-config myvps

check "a second checkout is created from the shared copy" ben server-create myvps op://team
check "it receives server.env" cmp "$work/ana/servers/myvps/server.env" "$work/ben/servers/myvps/server.env"

echo "CLOUDFLARE_ONLY=true" >>"$work/ben/servers/myvps/server.env"
refuses "the check stops on an unpublished local change" ben _server-config myvps
said "and names the file and both ways out" \
  "servers/myvps/server.env" "just server-pull myvps" "just server-push myvps"
check "push publishes the change" ben server-push myvps
refuses "the other checkout is now stopped as stale" ana _server-config myvps
check "pull brings it up to date" ana server-pull myvps
check "after the pull the check passes" ana _server-config myvps

mkdir -p "$work/ana/servers/myvps/caddy"
echo "example.com { respond ok }" >"$work/ana/servers/myvps/caddy/Caddyfile"
check "a new Caddyfile is published" ana server-push myvps
check "pull delivers the Caddyfile" bash -c 'cd "$0/ben" && just server-pull myvps && cmp servers/myvps/caddy/Caddyfile "$0/ana/servers/myvps/caddy/Caddyfile"' "$work"
rm "$work/ana/servers/myvps/caddy/Caddyfile"
check "removing the Caddyfile and pushing removes the document" bash -c 'cd "$0/ana" && just server-push myvps && test ! -e "$1/myvps Caddyfile"' "$work" "$vault"
check "pull then removes it from the other checkout" bash -c 'cd "$0/ben" && just server-pull myvps && test ! -e servers/myvps/caddy/Caddyfile' "$work"

check "edit without a change succeeds" ana server-edit myvps
said "and says nothing changed" "No change"
check "and deploys nothing" test ! -e "$DOCKER_STUB_LOG"
check "edit with a change publishes it" env EDIT_LINE=ACME_EMAIL=ops@example.com bash -c 'cd "$0/ana" && just server-edit myvps' "$work"
check "the vault holds the edited file" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
check "and the proxy is redeployed with it" grep -q "compose --env-file servers/myvps/server.env" "$DOCKER_STUB_LOG"
rm "$DOCKER_STUB_LOG"
refuses "edit stops when the local copy is stale" env EDIT_LINE=X=1 bash -c 'cd "$0/ben" && just server-edit myvps' "$work"
said "and names both ways out" "just server-pull myvps" "just server-push myvps"
check "and neither edits nor deploys" bash -c '! grep -q X=1 "$0/ben/servers/myvps/server.env" && test ! -e "$1"' "$work" "$DOCKER_STUB_LOG"
check "pull brings the edit to the other checkout" ben server-pull myvps

export OP_STUB_SIGNED_IN=0
refuses "the check stops when not signed in" ana _server-config myvps
said "and says how to sign in" "op signin"
refuses "creating from a shared copy fails when not signed in" ana server-create other op://team
check "and leaves no half-made folder" test ! -e "$work/ana/servers/other"
check "and never asks to sign in without a terminal" test ! -e "$OP_STUB_SIGNIN_LOG"
on_a_terminal() { script -qec "$1" /dev/null; }
echo "ACME_EMAIL=ana@example.com" >>"$work/ana/servers/myvps/server.env"
check "on a terminal a recipe signs in by itself" on_a_terminal "cd '$work/ana' && just server-push myvps"
check "and publishes" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
rm "$OP_STUB_SIGNIN_LOG"
check "edit signs in on a terminal" on_a_terminal "cd '$work/ana' && EDIT_LINE=X=2 just server-edit myvps"
check "and only once for its check, push and deploy" test "$(wc -l <"$OP_STUB_SIGNIN_LOG")" = 1
rm "$DOCKER_STUB_LOG"
export OP_STUB_SIGNED_IN=1
check "pull keeps the other checkout current" ben server-pull myvps

refuses "creating from a vault with no copy of that server fails" ana server-create nothere op://team
check "and leaves no half-made folder either" test ! -e "$work/ana/servers/nothere"

echo "All checks passed."
