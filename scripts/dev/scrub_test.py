"""Tests for the pre-push scrub. Every name here is made up (Acme, Northwind)."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from dev import scrub, scrub_git

PATTERNS = "# made-up private names\nacme\\s*corp\nnorthwind\n"
ZERO = "0" * 40


def _git(root: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(root), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    """A clone with one pushed commit on main, and the made-up private list."""
    remote, root = tmp_path / "remote.git", tmp_path / "work"
    subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(remote)], check=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(root)], check=True)
    _git(root, "config", "user.email", "dev@example.com")
    _git(root, "config", "user.name", "Dev")
    _git(root, "remote", "add", "origin", str(remote))
    (root / ".gitignore").write_text(".scrub-patterns.local\n")
    (root / ".scrub-patterns.local").write_text(PATTERNS)
    commit(root, "README.md", "hello\n", "first")
    _git(root, "push", "-q", "origin", "main")
    return root


@pytest.fixture(autouse=True)
def no_gitleaks(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(scrub, "gitleaks", lambda root, rev_args: True)


def commit(root: Path, path: str, text: str, msg: str) -> str:
    target = root / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text) if isinstance(text, str) else target.write_bytes(text)
    _git(root, "add", "-f", path)
    _git(root, "commit", "-q", "-m", msg)
    return _git(root, "rev-parse", "HEAD")


def push_stdin(root: Path, branch: str = "main", remote_sha: str = "") -> str:
    local = _git(root, "rev-parse", "HEAD")
    if not remote_sha:
        remote_sha = _git(root, "rev-parse", f"origin/{branch}")
    return f"refs/heads/{branch} {local} refs/heads/{branch} {remote_sha}\n"


def hook(root: Path, stdin: str, environ: dict | None = None) -> int:
    return scrub.run_hook(root, "origin", stdin, environ or {})


# --- patterns ------------------------------------------------------------


def test_load_patterns_numbers_lines_and_skips_comments() -> None:
    found = scrub.load_patterns(PATTERNS)
    assert [n for n, _ in found] == [1, 2]
    assert found[0][1].search("ACME Corp")


def test_bad_regex_names_its_number_not_its_text() -> None:
    with pytest.raises(scrub.ScrubError, match="pattern 2 is not a valid regex"):
        scrub.load_patterns("ok\nbad(\n")


def test_env_var_list_wins_and_missing_file_blocks(tmp_path: Path) -> None:
    named = tmp_path / "list.txt"
    named.write_text("x")
    assert scrub.pattern_file(tmp_path, {scrub.ENV_VAR: str(named)}) == named
    with pytest.raises(scrub.ScrubError):
        scrub.pattern_file(tmp_path, {scrub.ENV_VAR: str(tmp_path / "gone")})
    assert scrub.pattern_file(tmp_path, {}) is None


@pytest.mark.parametrize(
    "path, why",
    [
        (".env", "env file"),
        ("config/.env.local", "env file"),
        (".env.example", None),
        ("certs/server.pem", "private key file"),
        ("id.KEY", "private key file"),
        (".scrub-patterns.local", "private pattern list"),
        ("engine/src/keys.ts", None),
    ],
)
def test_forbidden_files(path: str, why: str | None) -> None:
    assert scrub.forbidden_file(path) == why


# --- the hook --------------------------------------------------------------


def test_clean_push_passes(repo: Path) -> None:
    commit(repo, "src/a.py", "x = 1\n", "add a")
    assert hook(repo, push_stdin(repo)) == 0


def test_name_in_a_file_blocks_and_report_hides_the_text(repo: Path, capsys) -> None:
    commit(repo, "src/a.py", "x = 1\n# call Acme Corp\n", "add a")
    assert hook(repo, push_stdin(repo)) == 1
    err = capsys.readouterr().err
    assert "src/a.py:2  (pattern 1)" in err
    assert "acme" not in err.lower()


def test_name_in_a_commit_message_blocks(repo: Path, capsys) -> None:
    commit(repo, "src/a.py", "x = 1\n", "fix\n\nfor Northwind")
    assert hook(repo, push_stdin(repo)) == 1
    assert "message:3  (pattern 2)" in capsys.readouterr().err


def test_name_in_the_author_or_committer_blocks(repo: Path, capsys) -> None:
    _git(repo, "config", "user.email", "me@northwind.example")
    commit(repo, "src/a.py", "x = 1\n", "plain")
    assert hook(repo, push_stdin(repo)) == 1
    err = capsys.readouterr().err
    assert "author/committer:1  (pattern 2)" in err
    assert "author/committer:2  (pattern 2)" in err
    assert "northwind" not in err.lower()


def test_name_in_the_branch_name_blocks(repo: Path, capsys) -> None:
    _git(repo, "switch", "-q", "-c", "feat/northwind-fix")
    stdin = push_stdin(repo, "feat/northwind-fix", ZERO)
    assert hook(repo, stdin) == 1
    assert "branch name  (pattern 2)" in capsys.readouterr().err


def test_name_in_a_file_name_blocks(repo: Path, capsys) -> None:
    commit(repo, "docs/northwind-notes.md", "plain\n", "notes")
    assert hook(repo, push_stdin(repo)) == 1
    assert "docs/northwind-notes.md  (pattern 2)" in capsys.readouterr().err


def test_name_added_then_removed_is_still_caught(repo: Path) -> None:
    commit(repo, "a.txt", "acme corp\n", "one")
    commit(repo, "a.txt", "clean\n", "two")
    assert hook(repo, push_stdin(repo)) == 1


def test_env_file_and_the_list_itself_block(repo: Path, capsys) -> None:
    commit(repo, ".env", "X=1\n", "oops")
    commit(repo, ".scrub-patterns.local", PATTERNS, "oops again")
    assert hook(repo, push_stdin(repo)) == 1
    err = capsys.readouterr().err
    assert ".env  (env file)" in err
    assert ".scrub-patterns.local  (private pattern list)" in err


def test_binary_file_content_is_scanned(repo: Path) -> None:
    commit(repo, "logo.bin", b"\x00\x01Northwind\x00", "add binary")
    assert hook(repo, push_stdin(repo)) == 1


def test_new_branch_checks_only_commits_the_remote_lacks(repo: Path) -> None:
    _git(repo, "switch", "-q", "-c", "feat/clean")
    assert hook(repo, push_stdin(repo, "feat/clean", ZERO)) == 0
    commit(repo, "b.txt", "northwind\n", "new work")
    assert hook(repo, push_stdin(repo, "feat/clean", ZERO)) == 1


def test_commits_already_on_the_remote_are_not_checked_again(repo: Path) -> None:
    # A commit already public on one branch (main) is not new when another
    # branch (stable) moves to it: blocking that push would protect nothing.
    commit(repo, "a.txt", "northwind\n", "already public")
    _git(repo, "push", "-q", "--no-verify", "origin", "main")
    _git(repo, "push", "-q", "--no-verify", "origin", "main~1:refs/heads/stable")
    _git(repo, "fetch", "-q", "origin")
    stable = _git(repo, "rev-parse", "origin/stable")
    tip = _git(repo, "rev-parse", "HEAD")
    assert hook(repo, f"refs/heads/main {tip} refs/heads/stable {stable}\n") == 0
    commit(repo, "b.txt", "acme corp\n", "new")
    tip = _git(repo, "rev-parse", "HEAD")
    assert hook(repo, f"refs/heads/main {tip} refs/heads/stable {stable}\n") == 1


def test_merge_commit_is_checked(repo: Path) -> None:
    _git(repo, "switch", "-q", "-c", "side")
    commit(repo, "s.txt", "acme corp\n", "side work")
    _git(repo, "switch", "-q", "main")
    commit(repo, "m.txt", "main work\n", "main work")
    _git(repo, "merge", "-q", "--no-ff", "-m", "merge", "side")
    assert hook(repo, push_stdin(repo)) == 1


def test_delete_push_passes(repo: Path) -> None:
    tip = _git(repo, "rev-parse", "HEAD")
    assert hook(repo, f"(delete) {ZERO} refs/heads/old {tip}\n") == 0


def test_no_list_runs_general_checks_only(repo: Path, capsys) -> None:
    (repo / ".scrub-patterns.local").unlink()
    commit(repo, "a.txt", "acme corp\n", "fine without a list")
    assert hook(repo, push_stdin(repo)) == 0
    assert "no private pattern list" in capsys.readouterr().err
    commit(repo, "config/.env.prod", "X=1\n", "still blocked")
    assert hook(repo, push_stdin(repo)) == 1


def test_force_push_over_unknown_remote_tip_still_checks(repo: Path) -> None:
    commit(repo, "a.txt", "northwind\n", "work")
    assert hook(repo, push_stdin(repo, remote_sha="1" * 40)) == 1


def test_gitleaks_result_counts(repo: Path, monkeypatch, capsys) -> None:
    commit(repo, "a.txt", "fine\n", "work")
    monkeypatch.setattr(scrub, "gitleaks", lambda root, rev_args: False)
    assert hook(repo, push_stdin(repo)) == 1
    monkeypatch.setattr(scrub, "gitleaks", lambda root, rev_args: None)
    assert hook(repo, push_stdin(repo)) == 0
    assert "gitleaks is not installed" in capsys.readouterr().err


# --- other entry points ----------------------------------------------------------


def test_range_mode(repo: Path) -> None:
    commit(repo, "a.txt", "northwind\n", "work")
    assert scrub.run_range(repo, "origin/main..HEAD", {}) == 1
    assert scrub.run_range(repo, "HEAD..HEAD", {}) == 0


def test_main_turns_errors_into_a_blocked_push(repo: Path, monkeypatch) -> None:
    monkeypatch.setattr("sys.stdin", __import__("io").StringIO(push_stdin(repo)))
    code = scrub.main(["--root", str(repo), "hook", "origin"], {scrub.ENV_VAR: "/nope"})
    assert code == 2


def test_parse_updates_skips_blank_lines() -> None:
    text = f"refs/heads/a {'1' * 40} refs/heads/a {ZERO}\n\n"
    (update,) = scrub_git.parse_updates(text)
    assert update.creates and not update.deletes and update.branch == "a"


def test_the_real_hook_blocks_a_real_push(repo: Path) -> None:
    hooks = Path(__file__).resolve().parents[2] / ".githooks"
    _git(repo, "config", "core.hooksPath", str(hooks))
    commit(repo, "a.txt", "northwind\n", "work")
    env = {
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
        "HOME": str(repo),
        # The temp repo has no scripts/; point the hook at this checkout's.
        "PYTHONPATH": str(hooks.parent / "scripts"),
    }
    blocked = subprocess.run(["git", "-C", str(repo), "push", "-q", "origin", "main"],
                             capture_output=True, text=True, env=env)
    assert blocked.returncode != 0
    assert "push blocked" in blocked.stderr
