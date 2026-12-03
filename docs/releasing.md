# Branches and releases

For contributors and maintainers. Engine owners only need
[operations.md](operations.md#updates): every Engine deploys from `stable`.

## The three branches

| Branch | What it is | How it changes |
|---|---|---|
| `development` | Where work lands | Pull requests from feature branches |
| `main` | The last release; the default branch | A pull request from `development`, once per release |
| `stable` | What every Engine deploys (the README's Deploy button) | `main` pushed to it, after the release is merged |

`main` takes changes only through a pull request with CI green. `stable`
cannot be force-pushed or deleted.

## Day to day

1. Turn on the pre-push scrub once per clone: `sh scripts/dev/setup-hooks.sh`.
   See "Contributing, and keeping your data out of the repo" in the
   [README](../README.md).
2. Branch from `development`, and open your pull request **into
   `development`** (not `main`, which GitHub offers by default).
3. CI runs on the pull request: the engine build and tests, the Python
   suite, gitleaks, and a check that no `.env`, key or scrub-list file is in
   the new commits.

## Cutting a release

1. On a branch from `development`, set the version in `VERSION`, in the
   README's "Status" line, and in `engine/package.json` and its lock file
   with `cd engine && npm version <version> --no-git-tag-version`
   (`scripts/kbe/tests/test_version.py` keeps them equal).
2. Add a `## <version> - <date>` entry at the top of `CHANGELOG.md`. The
   Engine's **Updates** screen shows owners every entry newer than the
   version they run, so write it for them: what changed for them, and an
   **Updating:** line when an update needs more than the usual steps. No
   people, clients or internal ticket names.
3. Merge that into `development`, then open a pull request from
   `development` into `main` titled `Release <version>`, and merge it once CI
   is green. Use a pull request, not a direct push: claude.ai syncs the
   plugin marketplace when a pull request is merged on the default branch,
   and may not on a direct push.
4. Publish to Engines:

   ```
   git fetch origin
   git push origin origin/main:stable
   ```

   That is a fast-forward. If git refuses it, `stable` has a commit `main`
   lacks: stop and find out why before going further.
5. Optional: tag it (`git tag v<version> origin/main && git push origin
   v<version>`).

## Getting the new plugin into Claude

After the release pull request is merged, claude.ai picks up the new plugin
version on its own sync. To force it at once: in Claude, **Plugins > Add >
Manage marketplaces**, then the marketplace's **⋯** menu, **Check for
updates**.

## The scrub, briefly

The pre-push hook (`.githooks/pre-push`, code in `scripts/dev/`) blocks a
push whose new commits carry text matching your private pattern list, or
add an `.env`, `*.pem`, `*.key` or `.scrub-patterns.local` file. It runs
gitleaks too when it is installed. Its report names the file, the line and
the pattern number, never the matched text. Check any range by hand with:

```
PYTHONPATH=scripts python3 -m dev.scrub range origin/development..HEAD
```

CI runs the same check without a private list, so it catches secret files a
skipped hook let through. It cannot catch your private names: only your own
hook can, which is why turning it on matters.
