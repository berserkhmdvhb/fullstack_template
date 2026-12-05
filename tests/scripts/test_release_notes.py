"""release_notes.py: the release's notes from its CHANGELOG.md block. Offline."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

from scripts.release.release_notes import EXIT_REFUSED, NotesError, notes

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "release" / "release_notes.py"
KW: dict[str, Any] = {
    "repo": "o/r",
    "tag": "v1.2.3",
    "image_tag": "1.2.3-prod-abc",
    "prerelease": False,
}


def _one(body: str, version: str = "1.2.3") -> str:
    log = f"## [Unreleased]\n\n## [{version}] — 2026-01-01\n\n{body}\n\n## [0.1.0] — d\n\n- old\n"
    return notes(log, version, **KW)


def test_the_real_changelog_block_is_extracted() -> None:
    out = notes((ROOT / "CHANGELOG.md").read_text(encoding="utf-8"), "4.2.0", **KW)
    assert "### Upgrading" in out
    assert "### Changed" in out
    assert "## [4.1" not in out
    assert out.endswith("attached to this release.\n")


def test_a_pre_release_names_its_channel() -> None:
    log = "## [1.2.3-rc.1] — 2026-01-01\n\n- x\n\n## [1.2.2] - d\n\n- y\n"
    out = notes(log, "1.2.3-rc.1", repo="o/r", tag="v1.2.3-rc.1", image_tag="i", prerelease=True)
    assert out.startswith("**Tag:** `v1.2.3-rc.1` · **Channel:** pre-release\n")
    assert "- y" not in out
    assert _one("- x").splitlines()[0].endswith("final release")


def test_the_version_heading_must_match_exactly() -> None:
    with pytest.raises(NotesError, match=r"no \[1\.2\] section"):
        notes("## [1.2.3] - d\n\n- x\n", "1.2", **KW)


@pytest.mark.parametrize(
    ("src", "want"),
    [
        ("[a](#x)", "[a](https://github.com/o/r/blob/v1.2.3/CHANGELOG.md#x)"),
        ("[a](./wiki/x.md#y)", "[a](https://github.com/o/r/blob/v1.2.3/wiki/x.md#y)"),
        ("[a](wiki/x.md)", "[a](https://github.com/o/r/blob/v1.2.3/wiki/x.md)"),
        ("[a](https://e.com/p)", "[a](https://e.com/p)"),
        ("[a](mailto:b@c.d)", "[a](mailto:b@c.d)"),
        ("`[a](#x)`", "`[a](#x)`"),
        ("[a](http-api.md)", "[a](https://github.com/o/r/blob/v1.2.3/http-api.md)"),
        ("[a](ftp://e.com/p)", "[a](ftp://e.com/p)"),
        ("![i](docs/a.png)", "![i](https://github.com/o/r/raw/v1.2.3/docs/a.png)"),
        ("![i](https://e.com/a.png)", "![i](https://e.com/a.png)"),
        (
            "[`[4.2.0]` list](#420)",
            "[`[4.2.0]` list](https://github.com/o/r/blob/v1.2.3/CHANGELOG.md#420)",
        ),
        ("[a `b` c](wiki/x.md)", "[a `b` c](https://github.com/o/r/blob/v1.2.3/wiki/x.md)"),
    ],
)
def test_link_rewrites(src: str, want: str) -> None:
    assert want in _one(f"- {src}")


def test_reference_definitions_are_rewritten() -> None:
    out = _one("- [a][x]\n\n[x]: wiki/x.md#y\n[z]: https://e.com/p\n[h]: #top")
    assert "[x]: https://github.com/o/r/blob/v1.2.3/wiki/x.md#y\n" in out
    assert "[z]: https://e.com/p\n" in out
    assert "[h]: https://github.com/o/r/blob/v1.2.3/CHANGELOG.md#top\n" in out
    assert "```\n[x]: wiki/x.md\n```" in _one("```\n[x]: wiki/x.md\n```")


def test_a_blank_line_separates_the_tag_and_image_tag_lines() -> None:
    assert _one("- x").startswith(
        "**Tag:** `v1.2.3` · **Channel:** final release\n\n**Image tag:**"
    )


def test_fenced_code_is_untouched() -> None:
    assert "[a](#x)\n```" in _one("```\n[a](#x)\n```")


@pytest.mark.parametrize(
    "log", ["## [1.0.0] - d\n\n- x\n", "## [1.2.3] - d\n\n\n\n## [1.0.0] - d\n\n- x\n"]
)
def test_a_missing_or_empty_block_raises(log: str) -> None:
    with pytest.raises(NotesError):
        notes(log, "1.2.3", **KW)


def test_the_cli_exits_2_on_a_refusal(tmp_path: Path) -> None:
    f = tmp_path / "c.md"
    f.write_text("## [1.0.0] - d\n\n- x\n")
    done = subprocess.run(
        [sys.executable, str(SCRIPT), "--version", "1.2.3", "--repo", "o/r", "--tag", "v1.2.3",
         "--image-tag", "i", str(f)],
        capture_output=True, text=True, check=False,
    )  # fmt: skip
    assert done.returncode == EXIT_REFUSED
    assert "no [1.2.3] section" in done.stderr
    assert done.stdout == ""
