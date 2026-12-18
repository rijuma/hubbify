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
export OP_STUB_VAULTS="$work/vaults" OP_STUB_SIGNIN_LOG="$work/signin.log" OP_STUB_LOG="$work/op.log"
mkdir -p "$OP_STUB_VAULTS/team" "$work/bin"
# Switches: OP_STUB_FAIL_LIST=1 fails the listing, OP_STUB_FAIL_GET=<title> fails that download,
# OP_STUB_DUPLICATE=<title> lists that title once more.
cat >"$work/bin/op" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = signin ]; then
  echo signin >>"$OP_STUB_SIGNIN_LOG"
  [ "${OP_STUB_SIGNIN_FAILS:-0}" != 1 ] || { echo "[ERROR] sign-in refused" >&2; exit 1; }
  echo "export OP_STUB_SIGNED_IN=1"
  exit 0
fi
[ "${OP_STUB_SIGNED_IN:-1}" = 1 ] || { echo "[ERROR] You are not currently signed in." >&2; exit 1; }
[ "$1" != whoami ] || exit 0
echo "$*" >>"$OP_STUB_LOG"
kind=$1 action=$2; shift 2
positional=()
while [ $# -gt 0 ]; do
  case "$1" in
    --vault) vault=$2; shift 2 ;;
    --title) title=$2; shift 2 ;;
    --out-file) out=$2; shift 2 ;;
    --format) shift 2 ;;
    --force) shift ;;
    *) positional+=("$1"); shift ;;
  esac
done
case "$kind $action" in
  "vault get") [ -d "$OP_STUB_VAULTS/${positional[0]}" ] ;;
  "document list")
    [ "${OP_STUB_FAIL_LIST:-0}" = 0 ] || { echo "[ERROR] Too many requests" >&2; exit 1; }
    { ls "$OP_STUB_VAULTS/$vault"; [ -z "${OP_STUB_DUPLICATE:-}" ] || echo "$OP_STUB_DUPLICATE"; } |
      jq -R '{title: .}' | jq -s . ;;
  "document get")
    [ "${positional[0]}" != "${OP_STUB_FAIL_GET:-}" ] || { echo "[ERROR] Connection reset" >&2; exit 1; }
    cp "$OP_STUB_VAULTS/$vault/${positional[0]}" "$out" ;;
  "document create") [ ! -e "$OP_STUB_VAULTS/$vault/$title" ] && cp "${positional[0]}" "$OP_STUB_VAULTS/$vault/$title" ;;
  "document edit") [ -e "$OP_STUB_VAULTS/$vault/${positional[0]}" ] && cp "${positional[1]}" "$OP_STUB_VAULTS/$vault/${positional[0]}" ;;
  "document delete") rm "$OP_STUB_VAULTS/$vault/${positional[0]}" ;;
  *) echo "op stub: unsupported: $kind $action" >&2; exit 2 ;;
esac
SH
chmod +x "$work/bin/op"
# Stands for the server's Docker daemon: logs each call with the SERVER_NAME it was
# started with, answers the version check.
export DOCKER_STUB_LOG="$work/docker.log"
cat >"$work/bin/docker" <<'SH'
#!/usr/bin/env bash
echo "SERVER_NAME=${SERVER_NAME-} $*" >>"$DOCKER_STUB_LOG"
[[ " $* " != *" version "* ]] || echo 27.0.0
SH
# Stands for a person editing server.env: appends what EDIT_LINE holds, if anything.
cat >"$work/bin/edit-stub" <<'SH'
#!/usr/bin/env bash
[ -z "${EDIT_LINE:-}" ] || echo "$EDIT_LINE" >>"$1"
SH
# Stands for ssh to a server: logs each call and succeeds.
export SSH_STUB_LOG="$work/ssh.log"
cat >"$work/bin/ssh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$SSH_STUB_LOG"
SH
chmod +x "$work/bin/docker" "$work/bin/edit-stub" "$work/bin/ssh"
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
echo "ACME_EMAIL=ops@example.com" >"$work/ana/servers/myvps/server.env"
check "a server without a source file needs no shared copy" ana _server-config myvps
refuses "ssh refuses the reserved name local" ana ssh local
said "and says it is reserved" "reserved"
refuses "cleanup refuses the reserved name local" ana cleanup local
said "and says it is reserved" "reserved"
check "and neither reaches ssh" test ! -e "$SSH_STUB_LOG"
refuses "push needs a source the first time" ana server-push myvps

refuses "a source that is not op://<vault> is rejected" ana server-push myvps https://example.com
check "and is not kept" test ! -e "$work/ana/servers/myvps/source"

check "the first push publishes server.env" ana server-push myvps op://team
check "the document is named after the server" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
check "no Caddyfile document without a Caddyfile" test ! -e "$vault/myvps Caddyfile"
check "the check passes when local and shared match" ana _server-config myvps

check "a second checkout is created from the shared copy" ben server-create myvps op://team
check "it receives server.env" cmp "$work/ana/servers/myvps/server.env" "$work/ben/servers/myvps/server.env"

echo "ACME_EMAIL=ben@example.com" >>"$work/ben/servers/myvps/server.env"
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
check "edit with a change publishes it" env EDIT_LINE=SERVER_NAME=stale bash -c 'cd "$0/ana" && just server-edit myvps' "$work"
check "the vault holds the edited file" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
check "and the proxy is redeployed with it" grep -q "compose --env-file servers/myvps/server.env" "$DOCKER_STUB_LOG"
check "stamped with the folder name, not server.env's SERVER_NAME" \
  grep -q "^SERVER_NAME=myvps .*compose --env-file servers/myvps/server.env" "$DOCKER_STUB_LOG"
rm "$DOCKER_STUB_LOG"
refuses "edit stops when the local copy is stale" env EDIT_LINE=X=1 bash -c 'cd "$0/ben" && just server-edit myvps' "$work"
said "and names both ways out" "just server-pull myvps" "just server-push myvps"
check "and neither edits nor deploys" bash -c '! grep -q X=1 "$0/ben/servers/myvps/server.env" && test ! -e "$1"' "$work" "$DOCKER_STUB_LOG"
check "pull brings the edit to the other checkout" ben server-pull myvps

export OP_STUB_SIGNED_IN=0
refuses "the check stops when not signed in" ana _server-config myvps </dev/null
said "and says how to sign in" "op signin"
refuses "creating from a shared copy fails when not signed in" ana server-create other op://team </dev/null
check "and leaves no half-made folder" test ! -e "$work/ana/servers/other"
check "and never asks to sign in without a terminal" test ! -e "$OP_STUB_SIGNIN_LOG"
on_a_terminal() { script -qec "$1" /dev/null; }
echo "ACME_EMAIL=ana@example.com" >>"$work/ana/servers/myvps/server.env"
check "on a terminal a recipe signs in by itself" on_a_terminal "cd '$work/ana' && just server-push myvps"
check "and publishes" cmp "$work/ana/servers/myvps/server.env" "$vault/myvps server.env"
rm "$OP_STUB_SIGNIN_LOG"
check "edit signs in on a terminal" on_a_terminal "cd '$work/ana' && EDIT_LINE=X=2 just server-edit myvps"
check "and only once for its check, push and deploy" test "$(wc -l <"$OP_STUB_SIGNIN_LOG")" = 1
rm "$DOCKER_STUB_LOG" "$OP_STUB_SIGNIN_LOG"
refuses "upgrade stops without a terminal" ana upgrade myvps </dev/null
said "and says how to sign in" "op signin"
check "before any ssh call" test ! -e "$SSH_STUB_LOG"
check "upgrade signs in on a terminal" on_a_terminal "cd '$work/ana' && just upgrade myvps"
check "and only once for its check, deploy and firewall" test "$(wc -l <"$OP_STUB_SIGNIN_LOG")" = 1
check "and the proxy is redeployed" grep -q "compose --env-file servers/myvps/server.env" "$DOCKER_STUB_LOG"
rm "$DOCKER_STUB_LOG" "$OP_STUB_SIGNIN_LOG" "$SSH_STUB_LOG"
refuses "upgrade stops when the sign-in fails" on_a_terminal "cd '$work/ana' && OP_STUB_SIGNIN_FAILS=1 just upgrade myvps"
said "and says so" "1Password sign-in failed"
check "after asking once" test "$(wc -l <"$OP_STUB_SIGNIN_LOG")" = 1
check "and before any ssh call" test ! -e "$SSH_STUB_LOG"
export OP_STUB_SIGNED_IN=1
check "pull keeps the other checkout current" ben server-pull myvps

refuses "creating from a vault with no copy of that server fails" ana server-create nothere op://team
check "and leaves no half-made folder either" test ! -e "$work/ana/servers/nothere"

echo "example.com { respond ok }" >"$work/ana/servers/myvps/caddy/Caddyfile"
check "a Caddyfile is published again" ana server-push myvps
check "and pulled into the other checkout" ben server-pull myvps
cp -r "$vault" "$work/vault-before"
export OP_STUB_FAIL_GET="myvps Caddyfile"
refuses "pull fails when a listed document cannot be downloaded" ben server-pull myvps
said "and names the document" "myvps Caddyfile"
check "and keeps the local Caddyfile" test -s "$work/ben/servers/myvps/caddy/Caddyfile"
echo "example.org { respond ok }" >"$work/ana/servers/myvps/caddy/Caddyfile"
rm -f "$OP_STUB_LOG"
refuses "push fails when a listed document cannot be downloaded" ana server-push myvps
check "and creates or changes no document" bash -c '! grep -qE "^document (create|edit|delete)" "$0" && diff -r "$1" "$2"' \
  "$OP_STUB_LOG" "$work/vault-before" "$vault"
unset OP_STUB_FAIL_GET
check "the Caddyfile change is published once the download works" ana server-push myvps
check "and pulled" ben server-pull myvps

refuses "a failing listing stops the check" env OP_STUB_FAIL_LIST=1 bash -c 'cd "$0/ana" && just _server-config myvps' "$work"
said "and says the listing failed" "Cannot list the documents"
refuses "a duplicate document title is refused" env OP_STUB_DUPLICATE="myvps server.env" bash -c 'cd "$0/ana" && just _server-config myvps' "$work"
said "and names the duplicate title and the vault" "'myvps server.env'" "vault 'team'"

cp "$vault/myvps server.env" "$work/env-before"
: >"$work/ana/servers/myvps/server.env"
refuses "pushing an empty server.env is refused" ana server-push myvps
said "and says it is empty" "empty"
check "and the vault document survives" cmp "$work/env-before" "$vault/myvps server.env"
cp "$work/env-before" "$work/ana/servers/myvps/server.env"

echo "All checks passed."
