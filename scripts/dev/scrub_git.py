"""Read what a push would send: the commits, their added lines and their messages.

Only git plumbing lives here; `dev.scrub` decides what is a problem.
"""

from __future__ import annotations

import re
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

MAX_SCAN_BYTES = 5 * 1024 * 1024
_HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")


class GitError(Exception):
    """A git command failed."""


@dataclass(frozen=True)
class RefUpdate:
    """One line of pre-push stdin: what a push would do to one remote ref."""

    local_ref: str
    local_sha: str
    remote_ref: str
    remote_sha: str

    @property
    def deletes(self) -> bool:
        return _is_zero(self.local_sha)

    @property
    def creates(self) -> bool:
        return _is_zero(self.remote_sha)

    @property
    def branch(self) -> str:
        return self.remote_ref.removeprefix("refs/heads/").removeprefix("refs/tags/")


@dataclass(frozen=True)
class FileChange:
    """Lines one commit adds to one file. `lines` holds (new line number, text)."""

    path: str
    lines: tuple[tuple[int, str], ...]
    binary: bool = False


def _is_zero(sha: str) -> bool:
    return bool(sha) and set(sha) == {"0"}


def parse_updates(text: str) -> tuple[RefUpdate, ...]:
    """Parse pre-push stdin: `<local ref> <local sha> <remote ref> <remote sha>` per line."""
    updates = []
    for raw in text.splitlines():
        parts = raw.split()
        if len(parts) == 4:
            updates.append(RefUpdate(*parts))
    return tuple(updates)


def git(root: Path, *args: str, check: bool = True) -> Optional[str]:
    """Run git in `root`; return stdout, or None when `check` is False and git fails."""
    done = subprocess.run(
        ["git", "-C", str(root), "-c", "core.quotepath=false", *args],
        capture_output=True,
    )
    if done.returncode != 0:
        if not check:
            return None
        detail = done.stderr.decode("utf-8", "replace").strip().splitlines()
        raise GitError(f"git {args[0]} failed: {detail[-1] if detail else 'no detail'}")
    return done.stdout.decode("utf-8", "replace")


def new_commit_args(update: RefUpdate, remote: str) -> tuple[str, ...]:
    """rev-list arguments that select the commits this update makes public.

    A commit any branch of the remote already has (as last fetched) is
    public already, so it is left out: moving `stable` to `main` checks
    nothing again.
    """
    if update.creates:
        return (update.local_sha, "--not", f"--remotes={remote}")
    return (update.local_sha, "--not", update.remote_sha, f"--remotes={remote}")


def commits(root: Path, rev_args: tuple[str, ...]) -> tuple[str, ...]:
    out = git(root, "rev-list", "--reverse", *rev_args, "--")
    return tuple(out.split()) if out else ()


def commits_to_push(root: Path, update: RefUpdate, remote: str) -> tuple[str, ...]:
    """The commits `update` sends that the remote does not have yet."""
    if update.deletes:
        return ()
    try:
        return commits(root, new_commit_args(update, remote))
    except GitError:
        # The remote tip is not here (a force push over work we never fetched):
        # fall back to everything no remote-tracking branch already has.
        return commits(root, (update.local_sha, "--not", f"--remotes={remote}"))


def message(root: Path, commit: str) -> str:
    return git(root, "log", "-1", "--format=%B", commit) or ""


def identities(root: Path, commit: str) -> tuple[tuple[int, str], ...]:
    """(1, author) and (2, committer), each as `name <email>`."""
    out = git(root, "log", "-1", "--format=%an <%ae>%n%cn <%ce>", commit) or ""
    return tuple(enumerate(out.splitlines()[:2], start=1))


def _diff_text(root: Path, commit: str) -> str:
    parents = (git(root, "rev-list", "--parents", "-n1", commit) or "").split()[1:]
    common = ("-U0", "--no-color", "--no-renames", "--no-ext-diff", "--no-textconv")
    if not parents:
        return git(root, "diff-tree", "-p", "--root", "--no-commit-id", *common, commit) or ""
    # A merge is checked against its first parent: everything it brings in.
    return git(root, "diff", *common, parents[0], commit) or ""


def _blob_lines(root: Path, commit: str, path: str) -> tuple[tuple[int, str], ...]:
    done = subprocess.run(
        ["git", "-C", str(root), "cat-file", "blob", f"{commit}:{path}"], capture_output=True
    )
    if done.returncode != 0:
        return ()
    # latin-1 never fails, so binary files are scanned too.
    text = done.stdout[:MAX_SCAN_BYTES].decode("latin-1")
    return tuple(enumerate(text.splitlines(), start=1))


def _parse_diff(text: str) -> list[tuple[str, list[tuple[int, str]], bool]]:
    files: list[tuple[str, list[tuple[int, str]], bool]] = []
    current: Optional[tuple[str, list[tuple[int, str]], bool]] = None
    number = 0
    for line in text.splitlines():
        if line.startswith("diff --git "):
            current = None
        elif line.startswith("+++ "):
            target = line[4:]
            current = None if target == "/dev/null" else (target.removeprefix("b/"), [], False)
            if current:
                files.append(current)
        elif line.startswith("Binary files ") and line.endswith(" differ"):
            target = line.split(" and ", 1)[-1].removesuffix(" differ")
            if target != "/dev/null":
                files.append((target.removeprefix("b/"), [], True))
        elif current and (hunk := _HUNK.match(line)):
            number = int(hunk.group(1))
        elif current and line.startswith("+"):
            current[1].append((number, line[1:]))
            number += 1
    return files


def changes(root: Path, commit: str) -> tuple[FileChange, ...]:
    """Every file `commit` adds or changes, with only the lines it adds."""
    found = []
    for path, lines, binary in _parse_diff(_diff_text(root, commit)):
        added = _blob_lines(root, commit, path) if binary else tuple(lines)
        found.append(FileChange(path, added, binary))
    return tuple(found)
