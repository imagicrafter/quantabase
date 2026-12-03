"""Pre-push scrub: keep private names and secret files out of the public repository.

Quantabase is built and tested next to real knowledge (meetings, mail, client
documents). This check runs on your own machine before `git push` and blocks a
push whose commits carry text that matches your private pattern list, or a file
that should never be committed.

    python -m dev.scrub hook <remote> <url>   # the pre-push hook (reads stdin)
    python -m dev.scrub range <rev-range>     # check a range by hand, or in CI

Your private list: one regular expression per line (`#` starts a comment), in
the file named by $QB_SCRUB_PATTERNS, or else `.scrub-patterns.local` at the
repository root (git-ignored). With no list only the general checks run.

The report names the file, the line and the pattern number, never the matched
text, so it is safe to paste anywhere.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Mapping, Optional, Sequence

from dev import scrub_git
from dev.scrub_git import FileChange, RefUpdate

LOCAL_LIST = ".scrub-patterns.local"
ENV_VAR = "QB_SCRUB_PATTERNS"
Pattern = tuple[int, "re.Pattern[str]"]


class ScrubError(Exception):
    """A problem that stops the check before it can say yes or no."""


@dataclass(frozen=True)
class Finding:
    where: str  # a file path, "commit <sha> message" or "branch name"
    line: int  # 0: the name itself
    rule: str  # "pattern 3", "env file", ...

    def __str__(self) -> str:
        at = f"{self.where}:{self.line}" if self.line else self.where
        return f"  {at}  ({self.rule})"


def load_patterns(text: str) -> tuple[Pattern, ...]:
    """(number, compiled) for each pattern line; `#` starts a comment line."""
    found: list[Pattern] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        number = len(found) + 1
        try:
            found.append((number, re.compile(line, re.IGNORECASE)))
        except re.error as error:
            raise ScrubError(f"pattern {number} is not a valid regex ({error})") from None
    return tuple(found)


def pattern_file(root: Path, environ: Mapping[str, str]) -> Optional[Path]:
    """The private list to use, or None. A named file that is missing is an error."""
    named = environ.get(ENV_VAR, "").strip()
    if named:
        path = Path(named).expanduser()
        if not path.is_file():
            raise ScrubError(f"${ENV_VAR} names a file that does not exist")
        return path
    local = root / LOCAL_LIST
    return local if local.is_file() else None


def forbidden_file(path: str) -> Optional[str]:
    """Why this file must never be committed, or None."""
    name = path.rsplit("/", 1)[-1]
    if name == LOCAL_LIST:
        return "private pattern list"
    if name == ".env" or (name.startswith(".env.") and name != ".env.example"):
        return "env file"
    if name.lower().endswith((".pem", ".key")):
        return "private key file"
    return None


def scan_text(where: str, lines: Iterable[tuple[int, str]], patterns: Sequence[Pattern]) -> list[Finding]:
    return [
        Finding(where, number, f"pattern {n}")
        for number, text in lines
        for n, rx in patterns
        if rx.search(text)
    ]


def scan_change(change: FileChange, patterns: Sequence[Pattern]) -> list[Finding]:
    why = forbidden_file(change.path)
    named = [Finding(change.path, 0, why)] if why else []
    return named + scan_text(change.path, [(0, change.path)], patterns) + scan_text(
        change.path, change.lines, patterns
    )


def scan_commit(root: Path, commit: str, patterns: Sequence[Pattern]) -> list[Finding]:
    found = scan_text(
        f"commit {commit[:9]} message",
        enumerate(scrub_git.message(root, commit).splitlines(), start=1),
        patterns,
    )
    # Line 1 is the author, line 2 the committer: a personal address there is
    # as public as one in the message.
    found += scan_text(f"commit {commit[:9]} author/committer", scrub_git.identities(root, commit), patterns)
    for change in scrub_git.changes(root, commit):
        found += scan_change(change, patterns)
    return found


def scan_commits(root: Path, shas: Sequence[str], patterns: Sequence[Pattern]) -> list[Finding]:
    found: list[Finding] = []
    for commit in shas:
        found += scan_commit(root, commit, patterns)
    return list(dict.fromkeys(found))  # same finding from two commits: say it once


def scan_update(root: Path, update: RefUpdate, remote: str, patterns: Sequence[Pattern]) -> list[Finding]:
    if update.deletes:
        return []
    branch = scan_text("branch name", [(0, update.branch)], patterns)
    return branch + scan_commits(root, scrub_git.commits_to_push(root, update, remote), patterns)


def gitleaks(root: Path, rev_args: Sequence[str]) -> Optional[bool]:
    """True: clean. False: gitleaks found something. None: gitleaks is not installed."""
    if not shutil.which("gitleaks"):
        return None
    done = subprocess.run(
        ["gitleaks", "detect", "--source", str(root), "--log-opts", " ".join(rev_args),
         "--redact", "--no-banner", "--verbose"],
        capture_output=True, text=True,
    )
    if done.returncode not in (0, 1):
        raise ScrubError(f"gitleaks did not run (exit {done.returncode})")
    if done.returncode == 1:
        print(done.stdout.strip(), file=sys.stderr)
    return done.returncode == 0


def _say(text: str) -> None:
    print(f"scrub: {text}", file=sys.stderr)


def _patterns(root: Path, environ: Mapping[str, str]) -> tuple[Pattern, ...]:
    path = pattern_file(root, environ)
    if path is None:
        _say("no private pattern list; only the general checks ran")
        return ()
    return load_patterns(path.read_text(encoding="utf-8"))


def _verdict(findings: Sequence[Finding], leaks_clean: Sequence[Optional[bool]]) -> int:
    if None in leaks_clean:
        _say("gitleaks is not installed, so secrets were not checked (brew install gitleaks)")
    if findings:
        _say(f"push blocked: {len(findings)} problem(s). File, line and rule:")
        print("\n".join(str(f) for f in findings), file=sys.stderr)
        _say("fix the commits (amend or rebase), then push again.")
    if False in leaks_clean:
        _say("push blocked: gitleaks found a possible secret (shown redacted above)")
    if findings or False in leaks_clean:
        return 1
    return 0


def run_hook(root: Path, remote: str, stdin_text: str, environ: Mapping[str, str]) -> int:
    patterns = _patterns(root, environ)
    findings: list[Finding] = []
    leaks: list[Optional[bool]] = []
    for update in scrub_git.parse_updates(stdin_text):
        findings += scan_update(root, update, remote, patterns)
        if not update.deletes:
            leaks.append(gitleaks(root, scrub_git.new_commit_args(update, remote)))
    return _verdict(findings, leaks)


def run_range(root: Path, rev_range: str, environ: Mapping[str, str]) -> int:
    patterns = _patterns(root, environ)
    rev_args = tuple(rev_range.split())
    findings = scan_commits(root, scrub_git.commits(root, rev_args), patterns)
    return _verdict(findings, [gitleaks(root, rev_args)])


def main(argv: Optional[Sequence[str]] = None, environ: Optional[Mapping[str, str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m dev.scrub", description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", type=Path, default=Path.cwd(), help="repository root")
    sub = parser.add_subparsers(dest="mode", required=True)
    hook = sub.add_parser("hook", help="run as the pre-push hook (reads the ref list on stdin)")
    hook.add_argument("remote")
    hook.add_argument("url", nargs="?", default="")
    check = sub.add_parser("range", help="check the commits in a revision range")
    check.add_argument("rev_range", help='for example "origin/main..HEAD"')
    args = parser.parse_args(argv)
    env = os.environ if environ is None else environ
    try:
        if args.mode == "hook":
            return run_hook(args.root, args.remote, sys.stdin.read(), env)
        return run_range(args.root, args.rev_range, env)
    except (ScrubError, scrub_git.GitError) as error:
        _say(f"push blocked: {error}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
