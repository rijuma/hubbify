# hubbify — agent guide

Toolkit for hosting docker-compose projects on VPS servers behind one Caddy
reverse proxy, identical locally and remotely. Read
`docs/architecture.md` first; it reflects the final design, including parts
marked "(planned)" that are not built yet.

## Commands

Everything goes through `just` (run `just --list`). Local: `up`, `down`,
`logs`; `test` runs every `scripts/*.test.sh` and `lint` runs shellcheck on
`scripts/*.sh`. Remote recipes take a docker SSH context name, e.g.
`just remote-up myvps`. Server operations are always just recipes run from
the client, wrapping `docker --context` or one-off `ssh` commands — never
scripts installed on the server, never a server-side agent. Servers hold no
compose files or repos; the reasons (drift, credentials, no `.env` files,
disposability, CI parity) are in `docs/architecture.md` → Deploys.

## Hard rules

- **Two routing labels per project, plus four flat extras.** Routing is
  declared only as `caddy: <domain>` +
  `caddy.reverse_proxy: '{{upstreams <port>}}'`. A project may add
  `caddy.basic_auth.<user>`, `caddy.header.<Name>`, `caddy.respond` and
  `caddy.import: tailnet_only` to
  guard an environment (see `docs/project-contract.md`), and nothing else.
  Anything fancier goes in the hosting server's
  `servers/<name>/caddy/Caddyfile` (`servers/local/caddy/Caddyfile` for the
  local proxy), written as plain Caddyfile — never as `caddy.*` label trees.
- **Isolation:** only web-facing services join the external `proxy` network;
  databases/workers stay on the project default network. No project publishes
  host ports.
- **Secrets:** `CLOUDFLARE_API_TOKEN` lives in `servers/<name>/server.env`
  (gitignored) on the machine that runs the deploy — never committed, never
  stored on the server outside the proxy container's env. Project production
  envs are GitHub environment secrets in each project's own repo; hubbify
  holds no project env or deploy config, only the proxy-side site extras
  that don't fit the allowed labels, in `servers/<name>/caddy/Caddyfile`.
  A server folder may name a 1Password vault in its `source` file; its
  recipes then refuse to run while the local files differ from the shared
  copy there (`docs/architecture.md` → Shared server config).

## Conventions

- Docs in `docs/` describe the current final state, not decision history.
  When a design changes, rewrite the doc; don't append changelogs.
- Keep it simple: plain `just` recipes and small scripts. No CLI framework,
  no config generators — that's what killed v1.
- This is a pre-release greenfield project: no backward-compat or migration
  shims; design for the end state.
- After editing any `.md` file, run `pnpm exec prettier --write` on it.
- Notable changes get a changeset (`pnpm changeset`). Releases are cut by the
  Release workflow: it opens a version PR that consumes pending changesets;
  merging it updates `CHANGELOG.md` and tags `v<version>`.
