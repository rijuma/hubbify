---
"hubbify": patch
---

The remote proxy no longer logs the query string, headers or address of the
requests that a project failed to answer: a query string can be a login token.
Run `just remote-up <server>` to apply it.
