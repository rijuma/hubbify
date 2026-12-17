---
"hubbify": patch
---

`just firewall` has the server check both rule blocks with
`iptables-restore --test` and `ip6tables-restore --test` before writing them;
a rejected block leaves the rules files untouched and ufw not reloaded.
