"""scripts/backup.sh, run for real against stub ssh/rsync commands."""

from __future__ import annotations

import os
import shutil
import sqlite3
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

import pytest

if TYPE_CHECKING:
    from collections.abc import Callable

    type _RunBackup = Callable[..., _Run]

_SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"

# Logs the remote command. Fails it when it contains $FAIL_SSH.
_SSH = """#!/bin/bash
cmd="${@: -1}"
echo "$cmd" >> "$STUB_LOG/ssh"
if [ -n "${FAIL_SSH:-}" ] && [[ "$cmd" == *"$FAIL_SSH"* ]]; then exit 1; fi
exit 0
"""

# Logs its arguments, creates the destination and copies in a real database.
_RSYNC = """#!/bin/bash
echo "$*" >> "$STUB_LOG/rsync"
dest="${@: -1}"
case "$*" in *--version*) exit 0 ;; esac
case "$dest" in
  */data/) mkdir -p "$dest"; cp "$STUB_LOG/logger.db" "$dest/logger.db" ;;
  */) mkdir -p "$dest"; echo x > "$dest/file" ;;
  *) echo x > "$dest"; [[ "$dest" == *logger.db ]] && cp "$STUB_LOG/logger.db" "$dest" ;;
esac
if [ -n "${RSYNC_RC:-}" ] && [[ "$dest" == */signalk/ ]]; then exit "$RSYNC_RC"; fi
exit 0
"""

_MAIL = """import os, sys
with open(os.environ["STUB_LOG"] + "/mail", "w") as f:
    f.write(sys.argv[sys.argv.index("--status") + 1] + "\\n")
    f.write(open(sys.argv[sys.argv.index("--report") + 1]).read())
"""


@dataclass
class _Run:
    returncode: int
    output: str
    status: str
    report: str
    ssh: list[str]
    rsync: list[str]


@pytest.fixture
def run_backup(tmp_path: Path) -> _RunBackup:
    def _run(**env: str) -> _Run:
        bin_dir, scripts, log = (tmp_path / n for n in ("bin", "scripts", "log"))
        for d in (bin_dir, scripts, log):
            d.mkdir()
        for name, body in (("ssh", _SSH), ("rsync", _RSYNC)):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        shutil.copy(_SCRIPTS / "backup.sh", scripts)
        (scripts / "backup_report_mail.py").write_text(_MAIL)
        (tmp_path / "smtp.env").write_text("SMTP_HOST=x\n")
        with sqlite3.connect(log / "logger.db") as db:
            db.execute("CREATE TABLE races (id INTEGER)")
        proc = subprocess.run(
            ["bash", str(scripts / "backup.sh")],
            env={
                **os.environ,
                "PATH": f"{bin_dir}:{Path(sys.executable).parent}:{os.environ['PATH']}",
                "PI": "backup@pi.example",
                "REPORT_TO": "crew@example.com",
                "BACKUP_DEST": str(tmp_path / "snaps"),
                "SMTP_CACHE": str(tmp_path / "smtp.env"),
                "MIN_SNAPSHOT_BYTES": "1",
                "STUB_LOG": str(log),
                **env,
            },
            capture_output=True,
            text=True,
            timeout=60,
        )
        status, _, report = (log / "mail").read_text().partition("\n")
        return _Run(
            proc.returncode,
            proc.stdout + proc.stderr,
            status,
            report,
            (log / "ssh").read_text().splitlines(),
            (log / "rsync").read_text().splitlines(),
        )

    return _run


def test_clean_run_reports_ok(run_backup: _RunBackup) -> None:
    run = run_backup()
    assert run.returncode == 0, run.output
    assert run.status == "ok"


def test_signalk_is_read_with_sudo(run_backup: _RunBackup) -> None:
    """Signal K writes its login files 0600, so the backup user can't read them."""
    (line,) = [c for c in run_backup().rsync if c.endswith("/signalk/")]
    assert "--rsync-path=sudo rsync" in line


def test_influx_backup_is_staged_on_disk(run_backup: _RunBackup) -> None:
    """/tmp is a 4 GB tmpfs on the Pi (#885)."""
    run = run_backup()
    assert not [c for c in run.ssh + run.rsync if "/tmp/influx-backup" in c]
    assert [c for c in run.ssh if "influx backup" in c and "/var/tmp/helmlog-backup/influx" in c]


def test_influx_stage_is_removed_after_failure(run_backup: _RunBackup) -> None:
    run = run_backup(FAIL_SSH="influx backup")
    assert run.status == "failed"
    after = run.ssh[next(i for i, c in enumerate(run.ssh) if "influx backup" in c) + 1 :]
    assert [c for c in after if "rm -rf" in c and "/influx" in c]


def test_missing_sqlite3_is_a_named_warning(run_backup: _RunBackup) -> None:
    run = run_backup(FAIL_SSH="sqlite3")
    assert run.returncode == 0
    assert run.status == "warning"
    assert "sqlite3 is not installed" in run.report
    assert "with 1 warning" in run.output


def test_skipped_files_are_a_warning(run_backup: _RunBackup) -> None:
    assert run_backup(RSYNC_RC="23").status == "warning"


def test_files_changing_mid_copy_are_not_a_warning(run_backup: _RunBackup) -> None:
    """rc 24 is normal while the boat is logging; nightly noise hides real warnings."""
    run = run_backup(RSYNC_RC="24")
    assert run.status == "ok"
    assert "changed during the copy" in run.report


@pytest.mark.parametrize(
    ("status", "label"),
    [("ok", "backup OK]"), ("warning", "OK WITH WARNINGS]"), ("failed", "FAILED]")],
)
def test_mail_subject_shows_status(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, status: str, label: str
) -> None:
    import importlib.util

    spec = importlib.util.spec_from_file_location("mailer", _SCRIPTS / "backup_report_mail.py")
    assert spec is not None and spec.loader is not None
    mailer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mailer)
    (tmp_path / "r.md").write_text("report")
    (tmp_path / "c.env").write_text("SMTP_HOST=x\nSMTP_PORT=25\nSMTP_FROM=a@example.com\n")
    sent = []
    monkeypatch.setattr(mailer, "_send", lambda _creds, msg: sent.append(msg["Subject"]))
    argv = ["m", "--status", status, "--to", "b@example.com"]
    argv += ["--report", str(tmp_path / "r.md"), "--creds", str(tmp_path / "c.env")]
    monkeypatch.setattr(sys, "argv", argv)
    assert mailer.main() == 0
    assert label in sent[0]
