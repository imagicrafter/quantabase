#!/bin/sh
# Turn on the Quantabase pre-push scrub for this clone. Safe to run again.
#   sh scripts/dev/setup-hooks.sh
set -eu
root=$(git rev-parse --show-toplevel)
cd "$root"

chmod +x .githooks/pre-push
git config core.hooksPath .githooks
echo "ok: pre-push hook on (git config core.hooksPath .githooks)"

if command -v python3 >/dev/null 2>&1; then
  echo "ok: python3 found"
else
  echo "MISSING: python3. The hook blocks every push until it is installed."
fi

if command -v gitleaks >/dev/null 2>&1; then
  echo "ok: gitleaks found (secrets are checked)"
else
  echo "advice: install gitleaks so secrets are checked too (brew install gitleaks)"
fi

if [ -n "${QB_SCRUB_PATTERNS:-}" ]; then
  echo "ok: private list from \$QB_SCRUB_PATTERNS"
elif [ -f .scrub-patterns.local ]; then
  echo "ok: private list at .scrub-patterns.local"
else
  echo "advice: no private list yet. Put the names you must never publish (clients,"
  echo "        people, your domains) in .scrub-patterns.local, one regex per line."
fi

if ! git check-ignore -q .scrub-patterns.local; then
  echo "WARNING: .scrub-patterns.local is not git-ignored here. Do not create it."
  exit 1
fi
