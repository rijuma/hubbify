---
"hubbify": patch
---

`just firewall` writes both rules files and reloads ufw in one SSH call, so a
dropped connection cannot leave IPv4 and IPv6 rules out of step. It stops with
a clear reason when the server's sudo would ask for a password, and the
Cloudflare fetch gives up after 30 seconds instead of hanging.
