---
"hubbify": patch
---

The proxy is built with the current `caddy:2.11.9-builder` image (Go 1.27.5),
and the socket proxy moves from `v0.5.0` to `tecnativa/docker-socket-proxy:3.4`
(HAProxy 3.4.9), since upstream no longer publishes version tags. Both stay
pinned by digest. Run `just upgrade <name>` or `just remote-up <name>` to roll
them out to a server.
