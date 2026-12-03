# Contributing to Quantabase

Thank you for helping. Please read this page before your first pull request.

## 1. Keep your data out of the repository

Quantabase is built and tested next to real knowledge: mail, meetings,
documents, client names and people. This repository is public. Anything you
push can be seen, copied and indexed at once, and deleting it later does not
undo that.

- **Turn on the pre-push hook** (once per clone):

  ```
  sh scripts/dev/setup-hooks.sh
  ```

  It checks the files, commit messages, author and committer and branch
  name of every push. It
  always blocks `.env`, `*.pem`, `*.key` and `.scrub-patterns.local` files,
  and runs [gitleaks](https://github.com/gitleaks/gitleaks) for secrets when
  it is installed.
- **Give it your private names.** List them one regular expression per line
  (case-insensitive, `#` starts a comment) in `.scrub-patterns.local` at the
  repository root, or in a file named by `$QB_SCRUB_PATTERNS`. Clients,
  people, hostnames, account ids, your own domains. The file is git-ignored.
  The hook reports the file, the line and the pattern number, never the
  matched text.
- **Commit with a private email.** Your commit email is public. Use your
  GitHub noreply address (`git config user.email
  <id>+<user>@users.noreply.github.com`), and turn on GitHub's **Keep my
  email addresses private** setting, which also covers merges made on
  GitHub.
- **Use made-up data** in tests, fixtures, examples and docs: Acme,
  Northwind, Contoso, `example.com`, `alice@example.com`. Never a real
  person, client, address, meeting or document, not even "just for now".
- **Never paste real output** (logs, database rows, model replies built from
  your sources) into an issue, a pull request or a commit message.

**You are responsible for what you push.** The hook is a safety net, not a
guarantee: it knows only the patterns you give it, and
`git push --no-verify` skips it. The maintainers do not review pushes for
personal or client data and accept no responsibility for any data that
reaches this repository from your machine.

If you push something private by mistake, rotate any secret at once, then
tell the maintainers privately (the **Security** tab, **Report a
vulnerability**), not in a public issue.

## 2. Set up

```
python3 -m venv .venv && .venv/bin/pip install -r pullers/requirements.txt pytest
PYTHONPATH=scripts:. .venv/bin/python -m pytest scripts pullers -q --ignore=scripts/knowledge/access_test.py
cd engine && npm ci && npm test
```

Read [`CLAUDE.md`](CLAUDE.md) if you work with Claude Code: its rules apply
to every session here.

## 3. Branches and pull requests

- Branch from `development`. Open your pull request **into `development`**,
  not `main` (GitHub offers `main` by default).
- Keep a pull request to one change. Add or update tests with it.
- CI must be green: the engine build and tests, the Python suite, gitleaks,
  and the secret-file check.
- Releases are cut from `development` into `main` and `stable` by a
  maintainer. See [`docs/releasing.md`](docs/releasing.md).

## 4. Contributor terms

- **Inbound = outbound.** By contributing, you license your contribution
  under the same [MIT licence](LICENSE) as the rest of the code.
- **Sign off your commits** (`git commit -s`). The `Signed-off-by` line
  certifies the [Developer Certificate of Origin](https://developercertificate.org/):
  you wrote the change, or otherwise have the right to submit it under the
  project's licence.
- **The name and logos are not part of the code licence.** See
  [`TRADEMARKS.md`](TRADEMARKS.md).

## 5. Security issues

Do not open a public issue. Use GitHub's private reporting (the **Security**
tab, **Report a vulnerability**). See [`SECURITY.md`](SECURITY.md).
