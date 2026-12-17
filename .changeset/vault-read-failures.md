---
"hubbify": patch
---

A failed 1Password call no longer reads as a missing document: after a network
hiccup, `just server-pull` could delete the local Caddyfile and
`just server-push` could create a second document with the same title. The
recipes now stop instead, and also stop when two documents in the vault share
a title. `just server-push` refuses an empty `server.env` instead of deleting
its shared copy. Folders with a `source` file now need `jq` next to `op`.
