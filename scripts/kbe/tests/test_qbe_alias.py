"""`qbe` is the command name; `qbe` stays as an alias for one release."""

from __future__ import annotations

import runpy
import sys

import pytest

from kbe import cli


def _run(module: str, monkeypatch, argv: list[str]) -> int:
    monkeypatch.setattr(sys, "argv", argv)
    with pytest.raises(SystemExit) as stopped:
        runpy.run_module(module, run_name="__main__")
    return int(stopped.value.code or 0)


def test_the_parser_is_named_qbe():
    assert cli.build_parser().prog == "qbe"


def test_version_output_says_qbe(capsys):
    with pytest.raises(SystemExit):
        cli.main(["--version"])
    assert capsys.readouterr().out.startswith("qbe ")


def test_python_dash_m_qbe_runs(monkeypatch, capsys):
    assert _run("qbe", monkeypatch, ["qbe", "--version"]) == 0
    assert capsys.readouterr().out.startswith("qbe ")


def test_python_dash_m_kbe_still_runs_and_names_the_new_command(monkeypatch, capsys):
    assert _run("kbe", monkeypatch, ["kbe", "--version"]) == 0
    captured = capsys.readouterr()
    assert captured.out.startswith("qbe ")
    assert "qbe" in captured.err and "renamed" in captured.err
