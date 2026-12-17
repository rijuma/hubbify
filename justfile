set shell := ["bash", "-euo", "pipefail", "-c"]

_default:
    @just --list

# Create the external network the proxy and all projects attach to
_network:
    @docker network inspect proxy >/dev/null 2>&1 || docker network create proxy

# Build and start the reverse proxy locally
up: _network
    mkdir -p servers/local/caddy
    docker compose -f proxy/compose.yml up -d --build

# Stop the reverse proxy
down:
    docker compose -f proxy/compose.yml down

# Follow proxy logs
logs:
    docker compose -f proxy/compose.yml logs -f caddy

# Trust Caddy's local CA so browsers accept https://*.localhost (WSL + Windows)
trust:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    docker compose -f proxy/compose.yml cp caddy:/data/caddy/pki/authorities/local/root.crt "$tmp/hubbify-local-ca.crt"
    sudo cp "$tmp/hubbify-local-ca.crt" /usr/local/share/ca-certificates/hubbify-local-ca.crt
    sudo update-ca-certificates
    if command -v certutil.exe >/dev/null 2>&1; then
        certutil.exe -addstore -user Root "$(wslpath -w "$tmp/hubbify-local-ca.crt")"
    else
        echo "certutil.exe not found — skipping Windows cert store (Linux store updated)."
    fi
    rm -rf "$tmp"

# Run every script test (scripts/*.test.sh), stopping at the first failure
test:
    for test in scripts/*.test.sh; do bash "$test"; done

# Lint the shell scripts with shellcheck
lint:
    shellcheck -x scripts/*.sh

# Open a shell on a server (or run a command, e.g. `just ssh myvps df -h`)
ssh server *cmd="": (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n {{quote(cmd)}} ]; then
        exec ssh -t {{server}} {{quote(cmd)}}
    else
        exec ssh {{server}}
    fi

# Free disk on a server: prune docker leftovers, old packages and logs
cleanup server: (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    echo "== Disk before =="
    ssh {{server}} "df -h /"
    ssh {{server}} "docker system prune -f"
    ssh {{server}} "sudo apt-get -yq autoremove --purge && sudo apt-get clean && sudo journalctl --vacuum-time=30d"
    echo "== Disk after =="
    ssh {{server}} "df -h /"

# Update a server: install OS updates, then rebuild + redeploy the proxy and refresh its firewall
upgrade server: (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    [ ! -f servers/{{server}}/source ] || source scripts/op-session.sh
    scripts/server-config.sh check {{server}}
    ssh {{server}} "sudo apt-get update -q && sudo DEBIAN_FRONTEND=noninteractive apt-get -yq upgrade"
    just remote-up {{server}}
    if ssh {{server}} "test -f /var/run/reboot-required"; then
        echo "Reboot required — run: just ssh {{server}} sudo reboot"
    else
        echo "No reboot required."
    fi
    just firewall {{server}}

# Restrict published ports to Cloudflare on 80/443 (and ALLOW_INTERFACES) when server.env has CLOUDFLARE_ONLY=true, else lift it
firewall server: (_server-config server)
    scripts/firewall.sh {{server}}

# Reject a server name that is not a plain folder name under servers/, or is the reserved local
_server-name server:
    @[[ {{quote(server)}} =~ ^[a-z0-9][a-z0-9-]*$ ]] \
        || { printf 'Invalid server name %s: use lowercase letters, digits and hyphens, starting with a letter or digit\n' {{quote(server)}} >&2; exit 1; }
    @[[ {{quote(server)}} != local ]] \
        || { echo 'Server name local is reserved for the local proxy (servers/local/)' >&2; exit 1; }

# Stop when a server folder with a `source` file differs from its shared copy
_server-config server: (_server-name server)
    @scripts/server-config.sh check {{server}}

# Create a server folder from the template, or from a shared copy: `just server-create myvps op://<vault>`
server-create server source="": (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    dir="{{justfile_directory()}}/servers/{{server}}"
    [ ! -e "$dir" ] || { echo "servers/{{server}} already exists"; exit 1; }
    if [ -z {{quote(source)}} ]; then
        cp -r "{{justfile_directory()}}/servers/_template" "$dir"
        chmod 600 "$dir/server.env"
        echo "Created servers/{{server}} — fill in server.env"
        exit 0
    fi
    mkdir -p "$dir/caddy"
    scripts/server-config.sh pull {{server}} {{quote(source)}} || { rm -rf "$dir"; exit 1; }
    echo {{quote(source)}} > "$dir/source"

# Replace a server folder's files with its shared copy
server-pull server: (_server-name server)
    @scripts/server-config.sh pull {{server}}

# Publish a server folder's files as its shared copy; give op://<vault> the first time
server-push server source="": (_server-name server)
    @scripts/server-config.sh push {{server}} {{quote(source)}}

# Edit a server's server.env in $EDITOR, publish it to its shared copy and apply it with remote-up
server-edit server: (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    [ ! -f servers/{{server}}/source ] || source scripts/op-session.sh
    scripts/server-config.sh check {{server}}
    env_file=servers/{{server}}/server.env
    [ -f "$env_file" ] || { echo "$env_file does not exist; create it with: just server-create {{server}}" >&2; exit 1; }
    before=$(mktemp)
    trap 'rm -f "$before"' EXIT
    cp "$env_file" "$before"
    ${VISUAL:-${EDITOR:-vi}} "$env_file"
    if cmp -s "$before" "$env_file"; then echo "No change to $env_file"; exit 0; fi
    [ ! -f servers/{{server}}/source ] || scripts/server-config.sh push {{server}}
    {{just_executable()}} remote-up {{server}}

# Remove a server folder, e.g. `just server-remove myvps`
[confirm("This deletes the server's secrets and Caddyfile. Continue? (y/N)")]
server-remove server: (_server-name server)
    #!/usr/bin/env bash
    set -euo pipefail
    rm -rf "{{justfile_directory()}}/servers/{{server}}"

# Build and start the proxy on a server, e.g. `just remote-up myvps`
remote-up server: (_server-config server)
    version=$(docker --context {{server}} version --format '{{{{.Server.Version}}'); \
        [ "${version%%.*}" -ge 27 ] \
        || { echo "hubbify needs Docker 27+ on the server; {{server}} runs Docker $version" >&2; exit 1; }
    mkdir -p servers/{{server}}/caddy
    docker --context {{server}} network inspect proxy >/dev/null 2>&1 \
        || docker --context {{server}} network create --ipv6 proxy
    SERVER_NAME={{server}} docker --context {{server}} compose --env-file servers/{{server}}/server.env -f proxy/compose.yml -f proxy/compose.remote.yml up -d --build

# Follow proxy logs on a server
remote-logs server: (_server-name server)
    docker --context {{server}} compose -p proxy logs -f caddy
