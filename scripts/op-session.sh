# shellcheck shell=bash
# Sourced, not run: signs in to 1Password when there is no session and a terminal to ask on.
# The session is exported, so every command started afterwards shares it.
# A sign-in that fails (a mistyped password) stops here, so the next step does not ask again.
if ! op whoami >/dev/null 2>&1 && [ -t 0 ]; then
  op_session=$(op signin) || {
    echo "The 1Password sign-in failed; run the recipe again" >&2
    exit 1
  }
  eval "$op_session"
fi
