---
"hubbify": patch
---

Recipes that read a server's 1Password vault now ask for the sign-in
themselves when run from a terminal without a session, instead of stopping
with a hint. `just server-edit` asks once for its check, push and deploy.
