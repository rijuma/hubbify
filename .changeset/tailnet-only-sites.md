---
"hubbify": minor
---

A project can make a site private to the server's tailnet with one label,
`caddy.import: tailnet_only`: the proxy drops connections from any other
address. Sites without the label are served as before.
