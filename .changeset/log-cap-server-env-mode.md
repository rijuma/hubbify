---
"hubbify": patch
---

Both proxy containers now cap their logs at three 10 MB json-file logs, so a
busy server no longer fills its disk with them. Run `just remote-up <name>` to
apply it to a server. `just server-create` now makes a new `server.env`
readable only by its owner, as `just server-pull` already did.
