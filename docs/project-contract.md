# Project contract

What a docker-compose project must do to be hosted behind the hubbify proxy.
New projects should start from
[hubbify-template](https://github.com/rijuma/hubbify-template), which honors
this contract out of the box.

## The rules

1. **Join the proxy network** — only the web-facing service joins the external
   `proxy` network, in addition to the project's default network. Everything
   else (databases, workers) stays on the default network only.

2. **Declare exactly two labels** on the web-facing service, with the local
   `.localhost` domain in the base `compose.yml`:

   ```yaml
   labels:
     caddy: myapp.localhost
     caddy.reverse_proxy: "{{upstreams 3000}}"
   ```

   `caddy` is the domain; the number in `{{upstreams N}}` is the container
   port the app listens on. Each remote environment's overlay
   (`envs/<env>/compose.yml`) overrides only the domain label (compose merges
   labels by key):

   ```yaml
   labels:
     caddy: myapp.com
   ```

   A bare `docker compose up` therefore always serves `.localhost` — no env
   vars, no flags — while deploys always pass base + env overlay, so the real
   domain cannot be forgotten. The local domain must be the baseline: if the
   real domain were the default, a local run would attempt real ACME
   challenges.

3. **Four flat extras, and no other `caddy.*` labels.** An environment
   that needs a guard at the proxy may add these, in the overlay of the env
   they apply to (or in the base when every env needs them):

   ```yaml
   labels:
     caddy: staging.myapp.com
     caddy.basic_auth.<user>: ${STAGING_AUTH_HASH:?}
     caddy.header.X-Robots-Tag: noindex
     caddy.respond: /private-path 404
     caddy.import: tailnet_only
   ```

   - `caddy.basic_auth.<user>` — the value is a `caddy hash-password` hash.
     Keep it out of git: read it from the env's secrets through compose
     interpolation, as above. Written inline, every `$` of the hash is `$$`.
   - `caddy.header.<Name>` — one response header per label.
   - `caddy.respond` — a path matcher and a status, to refuse one path.
   - `caddy.import: tailnet_only` — only devices in the server's Tailscale
     network reach the site; anyone else's connection is dropped. A site
     without it is served as usual. See
     [Tailnet-only sites](#tailnet-only-sites). `tailnet_only` is the only
     snippet a project may import.

   They travel with the project's deploy, so the proxy needs no rebuild.
   Anything else (redirects, several matchers, nested blocks) goes into the
   hosting server's `servers/<name>/caddy/Caddyfile` in hubbify, written as
   plain Caddyfile — never as label trees. A block for the project's domain
   there is merged with the site its labels generate, and only that server
   serves it. The same config for the project's local domain goes in
   `servers/local/caddy/Caddyfile`, which `just up` appends to the local
   base.

4. **Do not publish ports.** The proxy reaches the app over the `proxy`
   network; only the proxy binds 80/443 on the host.

5. **Deploy by environment, verify the server stamp.** A project's deploy
   targets live in `envs/<env>/` folders: a `server.conf` declaring
   `DOCKER_CONTEXT` (the docker SSH context) and `SERVER_NAME` marks the env
   as remote; a folder without one is local. Hubbify stamps every server's
   proxy with a `hubbify.server: <name>` label (from the server's
   `servers/<name>/` folder name), and project deploys must abort unless the
   context's stamp matches the env's `SERVER_NAME`. This makes
   deploying-to-the-wrong-server fail closed: unknown env names error out,
   the context is repo-declared data rather than a CLI argument, and a
   context pointing at the wrong machine is caught before `up`. An env whose
   `server.conf` sets `PROTECTED=true` also asks you to type its name before
   a manual deploy; CI skips the prompt, since GitHub environment protection
   is the gate there.

6. **Reach siblings by project-unique names.** Docker gives every container
   its service name as an alias on every network it joins, so on the shared
   `proxy` network a generic name like `web` or `api` resolves to other
   projects' containers too. A service on `proxy` that calls a sibling (e.g. a
   gateway proxying to the app) must use a project-unique network alias on the
   project's default network, such as `myapp-api`:

   ```yaml
   services:
     api:
       networks:
         default:
           aliases:
             - myapp-api
   ```

## Tailnet-only sites

For a staging site or an internal tool. The site opts in; the others on the
server do not change.

1. The server is in the tailnet and lets it in: `ALLOW_INTERFACES=tailscale0`
   in its `server.env`, applied with `just firewall <name>` (needed when it
   has `CLOUDFLARE_ONLY=true`).
2. The env's overlay adds `caddy.import: tailnet_only`.
3. The domain's DNS records are **DNS only** and point to the server's
   Tailscale address (`tailscale ip -4` on it). The certificate is a normal
   one, because DNS-01 needs no public access.

The proxy enforces the label by the address that opened the connection, so a
record left pointing at Cloudflare or at the public address gives an error,
never access. Webhooks from outside services cannot arrive. Locally the label
does nothing. The proxy must be running a hubbify version that has the
snippet before the project deploys.

## Trust model

This contract holds only for trusted deployers. Labels are a trusted
channel: the proxy acts on whatever labels a container carries, and nothing
checks who set them. Anyone who can deploy to a server (start a container
with labels on it) can therefore:

- claim any domain, including one another project serves;
- read the proxy's environment through the allowed labels, since
  `caddy.respond` and `caddy.header.<Name>` expand Caddy placeholders such as
  `{env.CLOUDFLARE_API_TOKEN}`;
- read every container's environment with `docker inspect`, through the
  Docker access their deploy key grants;
- point `caddy.reverse_proxy` at the socket proxy and read (never write) the
  Docker API;
- take over the server: a deploy key's Docker access over SSH is
  root-equivalent on the host, since it can bind-mount the host filesystem
  and start privileged containers.

Handing out a deploy key hands out the server. The read-only socket proxy
limits only what a label can do through Caddy, not what a deployer can do
with their own Docker access.

The shared `proxy` network has limits of its own. Containers on it reach
each other directly, bypassing Caddy, so a `caddy.basic_auth` guard at the
proxy does not protect a service from its neighbours, a neighbour can send
any `CF-Connecting-IP` value, and generic service names resolve across
projects (rule 6).

Hosting an untrusted third party needs an operator-owned deploy with a
per-project ingress network, which hubbify does not provide.

## Deploy flow

What `just deploy <env>` in a hubbify-template project does with these rules.
Every check fails closed, before anything reaches the server:

```mermaid
flowchart TD
    start["just deploy env"] --> known{"envs/env/ exists?"}
    known -->|"no"| abort1["abort: unknown env"]
    known -->|"yes"| conf{"has server.conf?"}
    conf -->|"no"| abort2["abort: local env, use just up"]
    conf -->|"yes"| envfile{"envs/env/.env<br/>present and not empty?"}
    envfile -->|"no"| abort6["abort: write the env's values first"]
    envfile -->|"yes"| prot{"PROTECTED=true<br/>outside CI?"}
    prot -->|"yes"| typed{"env name typed?"}
    typed -->|"no"| abort3["abort"]
    typed -->|"yes"| merge
    prot -->|"no"| merge["merge infra/compose.yml<br/>+ envs/env/compose.yml"]
    merge --> domain{"domain still<br/>.localhost?"}
    domain -->|"yes"| abort4["abort: overlay must set the real domain"]
    domain -->|"no"| stamp{"proxy on DOCKER_CONTEXT stamped<br/>hubbify.server=SERVER_NAME?"}
    stamp -->|"no"| abort5["abort: wrong server"]
    stamp -->|"yes"| up["compose up -d --build --wait<br/>over the SSH context"]
    up --> healthy{"services running<br/>and healthy?"}
    healthy -->|"no"| fail["deploy fails"]
    healthy -->|"yes"| caddy["proxy reads the labels,<br/>routes the domain, issues the certificate"]
```

## Visitor IP

Remote traffic arrives through Cloudflare, which sets `CF-Connecting-IP` to
the visitor's address; the proxy passes the header through, so projects read
the visitor IP from `CF-Connecting-IP` with no extra labels. Trust it only on
servers where `just firewall` has completed with `CLOUDFLARE_ONLY=true`: there
the firewall lets only Cloudflare reach the origin, and Cloudflare always
overwrites the header. The flag alone proves nothing: if `just firewall`
refused, the origin is not Cloudflare-only. On a host with a global IPv6
address this requires the `proxy` network to have IPv6 enabled, since
otherwise `just firewall` refuses to apply. On other servers anyone who finds
the origin IP can send the header with any value, so per-IP rate limits and
logs keyed on it can be fooled. On every server, a neighbour on the `proxy`
network can also send it directly (see [Trust model](#trust-model)).

## Full example

The project layout:

```
infra/compose.yml        # invariants: web service, proxy network, .localhost labels
envs/
  local/compose.yml      # dev delta: local db, mounts, watch (no server.conf → local)
  prod/
    server.conf          # DOCKER_CONTEXT=, SERVER_NAME=, PROTECTED=true
    compose.yml          # real domain, hardening, db if self-hosted
    .env                 # secrets (gitignored; CI writes it from the ENV_FILE secret)
```

`infra/compose.yml` — the shared truth, local-safe:

```yaml
services:
  web:
    build: .
    environment:
      - PORT=3000
    networks:
      - default
      - proxy
    labels:
      caddy: myapp.localhost
      caddy.reverse_proxy: "{{upstreams 3000}}"

networks:
  proxy:
    external: true
```

`envs/prod/compose.yml` — the env delta (real domain, production hardening):

```yaml
services:
  web:
    restart: unless-stopped
    mem_limit: 512m
    labels:
      caddy: myapp.com
```

Services that differ per environment (a local postgres vs a managed
database) are declared in the env overlays that need them, not in the base:
an overlay can override and add, but not remove, so the base holds only what
is true everywhere. (`!reset null` exists as an escape hatch for one-off
removals.)
