---
"hubbify": minor
---

`just remote-up <name>` now stamps the proxy `hubbify.server=<name>` and builds
it with `servers/<name>/caddy/` from the folder name it is given, so a wrong
`SERVER_NAME` in `server.env` can no longer mislabel a server or ship another
server's Caddyfile. `server.env` no longer has a `SERVER_NAME` key; a leftover
line is ignored. `just remote-logs` needs neither `server.env` nor the shared
copy check, and `just ssh` and `just cleanup` reject an invalid server name.
