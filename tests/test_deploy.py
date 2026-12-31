"""Tests for src/helmlog/deploy.py — deployment management."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path
from typing import TYPE_CHECKING
from unittest.mock import patch

import httpx
import pytest

from helmlog.deploy import DeployConfig, in_deploy_window
from helmlog.web import create_app

if TYPE_CHECKING:
    from collections.abc import Iterator

    from helmlog.storage import Storage


class TestDeployConfig:
    def test_defaults(self) -> None:
        with patch.dict("os.environ", {}, clear=True):
            config = DeployConfig()
        assert config.mode == "explicit"
        assert config.branch == "main"
        assert config.poll_interval == 300
        assert config.window_start is None
        assert config.window_end is None

    def test_from_env(self) -> None:
        env = {
            "DEPLOY_MODE": "evergreen",
            "DEPLOY_BRANCH": "live",
            "DEPLOY_POLL_INTERVAL": "60",
            "DEPLOY_WINDOW_START": "2",
            "DEPLOY_WINDOW_END": "6",
        }
        with patch.dict("os.environ", env, clear=True):
            config = DeployConfig()
        assert config.mode == "evergreen"
        assert config.branch == "live"
        assert config.poll_interval == 60
        assert config.window_start == 2
        assert config.window_end == 6


class TestDeployWindow:
    def test_no_window_always_true(self) -> None:
        config = DeployConfig()
        config.window_start = None
        config.window_end = None
        assert in_deploy_window(config) is True

    def test_within_window(self) -> None:
        config = DeployConfig()
        config.window_start = 0
        config.window_end = 24
        assert in_deploy_window(config) is True

    def test_outside_window(self) -> None:
        from datetime import UTC, datetime

        config = DeployConfig()
        hour = datetime.now(UTC).hour
        # Set window to an hour that is not now
        config.window_start = (hour + 2) % 24
        config.window_end = (hour + 3) % 24
        assert in_deploy_window(config) is False

    def test_wrapping_midnight(self) -> None:
        from datetime import UTC, datetime

        config = DeployConfig()
        config.window_start = 22
        config.window_end = 6
        hour = datetime.now(UTC).hour
        expected = hour >= 22 or hour < 6
        assert in_deploy_window(config) is expected


class TestUvBin:
    def test_finds_uv_in_owner_home_when_path_home_misses(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """When systemd HOME=/var/cache/helmlog has no uv, the owner home is consulted."""
        import helmlog.deploy as deploy_mod

        fake_owner_home = tmp_path / "owner"
        owner_uv = fake_owner_home / ".local" / "bin" / "uv"
        owner_uv.parent.mkdir(parents=True)
        owner_uv.write_text("#!/bin/sh\nexit 0\n")
        owner_uv.chmod(0o755)

        empty_home = tmp_path / "empty_systemd_home"
        empty_home.mkdir()

        original_iterdir = Path.iterdir

        def fake_iterdir(self: Path) -> Iterator[Path]:
            if str(self) == "/home":
                return iter([fake_owner_home])
            return original_iterdir(self)

        monkeypatch.setattr(deploy_mod.shutil, "which", lambda _: None)
        monkeypatch.setattr(deploy_mod.Path, "home", staticmethod(lambda: empty_home))
        monkeypatch.setattr(deploy_mod, "_repo_owner", lambda: "no_such_user_xyz")
        monkeypatch.setattr(Path, "iterdir", fake_iterdir)

        assert deploy_mod._uv_bin() == str(owner_uv)

    def test_does_not_raise_when_home_iter_denied(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """An unreadable /home (PermissionError on iterdir) must not crash _uv_bin."""
        import helmlog.deploy as deploy_mod

        empty_home = tmp_path / "empty"
        empty_home.mkdir()

        monkeypatch.setattr(deploy_mod.shutil, "which", lambda _: None)
        monkeypatch.setattr(deploy_mod.Path, "home", staticmethod(lambda: empty_home))
        monkeypatch.setattr(deploy_mod, "_repo_owner", lambda: "nonexistent_user_xyz")

        def boom_iterdir(self: Path) -> Iterator[Path]:
            if str(self) == "/home":
                raise PermissionError("simulated")
            return iter(())

        monkeypatch.setattr(Path, "iterdir", boom_iterdir)

        # Falls through to the "uv" sentinel instead of raising.
        assert deploy_mod._uv_bin() == "uv"


class TestRepoOwner:
    def test_returns_current_user(self) -> None:
        """_repo_owner() should return the owner of the project directory."""
        from helmlog.deploy import _repo_owner

        owner = _repo_owner()
        assert isinstance(owner, str)
        assert len(owner) > 0

    def test_git_no_optional_locks_in_read_mode(self) -> None:
        """Read-mode _git() should use --no-optional-locks."""
        from helmlog.deploy import _git

        # rev-parse is a pure read — should succeed with --no-optional-locks
        sha = _git(["rev-parse", "--short=7", "HEAD"])
        assert len(sha) == 7

    def test_git_write_mode_same_user(self) -> None:
        """Write-mode _git() should work when current user owns the repo."""
        from helmlog.deploy import _git

        # Should not use sudo when current user == repo owner
        branch = _git(["rev-parse", "--abbrev-ref", "HEAD"], write=True)
        assert branch  # non-empty


class TestGetRunningVersion:
    def test_returns_dict(self) -> None:
        from helmlog.deploy import get_running_version

        v = get_running_version()
        assert isinstance(v, dict)
        assert "sha" in v
        assert "branch" in v
        # We're in a git repo, so these should be non-empty
        assert v["sha"]
        assert v["branch"]
        assert len(v["short_sha"]) == 7


class TestCommitsBehind:
    def test_zero_when_up_to_date(self) -> None:
        from helmlog.deploy import commits_behind

        config = DeployConfig()
        config.branch = "HEAD"  # compare to self
        # This may return 0 or error gracefully
        result = commits_behind(config)
        assert isinstance(result, int)
        assert result >= 0


@pytest.mark.asyncio
async def test_deployment_log(storage: Storage) -> None:
    """Test deployment log storage methods."""
    row_id = await storage.log_deployment(
        from_sha="abc1234",
        to_sha="def5678",
        trigger="manual",
        status="success",
    )
    assert row_id > 0

    deployments = await storage.list_deployments()
    assert len(deployments) == 1
    assert deployments[0]["from_sha"] == "abc1234"
    assert deployments[0]["to_sha"] == "def5678"
    assert deployments[0]["trigger"] == "manual"
    assert deployments[0]["status"] == "success"

    last = await storage.last_deployment()
    assert last is not None
    assert last["from_sha"] == "abc1234"


@pytest.mark.asyncio
async def test_deployment_log_failed(storage: Storage) -> None:
    """Failed deployments should not appear in last_deployment()."""
    await storage.log_deployment(
        from_sha="aaa",
        to_sha="",
        trigger="evergreen",
        status="failed",
        error="uv sync failed",
    )
    last = await storage.last_deployment()
    assert last is None  # no successful deploys yet


@pytest.mark.asyncio
async def test_deployment_api_status(storage: Storage) -> None:
    """GET /api/deployment/status returns deployment info."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/status")
    assert resp.status_code == 200
    data = resp.json()
    assert "running" in data
    assert "branch" in data
    assert "mode" in data
    assert "commits_behind" in data
    assert "update_available" in data
    assert "branch_mismatch" in data


@pytest.mark.asyncio
async def test_deployment_status_branch_mismatch(storage: Storage) -> None:
    """Status shows branch_mismatch when tracked branch differs from checked-out branch."""
    await storage.set_setting("DEPLOY_BRANCH", "live")
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/status")
    assert resp.status_code == 200
    data = resp.json()
    # We're on feature/257-promotion-history, tracking "live" — should mismatch
    assert data["branch_mismatch"] is True
    assert data["update_available"] is True


@pytest.mark.asyncio
async def test_config_from_storage(storage: Storage) -> None:
    """DeployConfig.from_storage reads DB overrides."""
    await storage.set_setting("DEPLOY_MODE", "evergreen")
    await storage.set_setting("DEPLOY_BRANCH", "live")
    config = await DeployConfig.from_storage(storage)
    assert config.mode == "evergreen"
    assert config.branch == "live"


@pytest.mark.asyncio
async def test_config_api_update(storage: Storage) -> None:
    """PUT /api/deployment/config persists mode and branch."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.put(
            "/api/deployment/config",
            json={"mode": "evergreen", "branch": "live"},
        )
    assert resp.status_code == 200
    data = resp.json()
    assert "mode=evergreen" in data["changed"]
    assert "branch=live" in data["changed"]
    # Verify persisted
    config = await DeployConfig.from_storage(storage)
    assert config.mode == "evergreen"
    assert config.branch == "live"


@pytest.mark.asyncio
async def test_config_api_invalid_mode(storage: Storage) -> None:
    """PUT /api/deployment/config rejects invalid mode."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.put(
            "/api/deployment/config",
            json={"mode": "yolo"},
        )
    assert resp.status_code == 400


@pytest.mark.asyncio
async def test_branches_api(storage: Storage) -> None:
    """GET /api/deployment/branches returns a list."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/branches")
    assert resp.status_code == 200
    data = resp.json()
    assert "branches" in data
    assert isinstance(data["branches"], list)


# ------------------------------------------------------------------
# Promotion pipeline & history
# ------------------------------------------------------------------


class TestGetPipelineStatus:
    @pytest.mark.asyncio
    async def test_returns_branches_and_gaps(self) -> None:
        """get_pipeline_status returns branches dict and gaps dict."""
        from helmlog.deploy import get_pipeline_status

        result = await get_pipeline_status()
        assert "branches" in result
        assert "gaps" in result
        # main should always exist in our test repo
        assert "main" in result["branches"]
        assert "main_ahead_of_stage" in result["gaps"]
        assert "stage_ahead_of_live" in result["gaps"]

    @pytest.mark.asyncio
    async def test_branch_info_has_expected_keys(self) -> None:
        """Each branch entry should have sha, short_sha, message, timestamp."""
        from helmlog.deploy import get_pipeline_status

        result = await get_pipeline_status()
        main = result["branches"]["main"]
        if main is not None:
            assert "sha" in main
            assert "short_sha" in main
            assert "message" in main
            assert "timestamp" in main
            assert len(main["short_sha"]) == 7


class TestGetPromotionHistory:
    @pytest.mark.asyncio
    async def test_returns_list(self) -> None:
        """get_promotion_history returns a list (may be empty if no tags)."""
        from helmlog.deploy import get_promotion_history

        result = await get_promotion_history()
        assert isinstance(result, list)

    @pytest.mark.asyncio
    async def test_filter_by_tier(self) -> None:
        """Filtering by tier should only return matching entries."""
        from helmlog.deploy import get_promotion_history

        result = await get_promotion_history(tier="stage")
        for entry in result:
            assert entry["tier"] == "stage"

    @pytest.mark.asyncio
    async def test_entry_structure(self) -> None:
        """Each promotion entry should have expected keys."""
        from helmlog.deploy import get_promotion_history

        result = await get_promotion_history()
        for entry in result:
            assert "tag" in entry
            assert "tier" in entry
            assert "timestamp" in entry
            assert "sha" in entry
            assert "short_sha" in entry
            assert entry["tier"] in ("stage", "live")


class TestGetPendingChanges:
    @pytest.mark.asyncio
    async def test_returns_list_of_commits(self) -> None:
        """get_pending_changes returns a list of commit dicts."""
        from helmlog.deploy import get_pending_changes

        result = await get_pending_changes("main", "main")
        assert isinstance(result, list)
        # Same branch should have no pending changes
        assert len(result) == 0

    @pytest.mark.asyncio
    async def test_invalid_branch_returns_empty(self) -> None:
        """Non-existent branch should return empty list gracefully."""
        from helmlog.deploy import get_pending_changes

        result = await get_pending_changes("nonexistent-xyz", "main")
        assert isinstance(result, list)


@pytest.mark.asyncio
async def test_pipeline_api(storage: Storage) -> None:
    """GET /api/deployment/pipeline returns pipeline status."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/pipeline")
    assert resp.status_code == 200
    data = resp.json()
    assert "branches" in data
    assert "gaps" in data


@pytest.mark.asyncio
async def test_promotions_api(storage: Storage) -> None:
    """GET /api/deployment/promotions returns promotion list."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/promotions")
    assert resp.status_code == 200
    data = resp.json()
    assert "promotions" in data
    assert isinstance(data["promotions"], list)


@pytest.mark.asyncio
async def test_promotions_api_with_tier_filter(storage: Storage) -> None:
    """GET /api/deployment/promotions?tier=stage filters correctly."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/promotions?tier=stage")
    assert resp.status_code == 200
    data = resp.json()
    for p in data["promotions"]:
        assert p["tier"] == "stage"


@pytest.mark.asyncio
async def test_pending_api(storage: Storage) -> None:
    """GET /api/deployment/pending returns commits."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/pending?from_tier=main&to_tier=main")
    assert resp.status_code == 200
    data = resp.json()
    assert "commits" in data
    assert "count" in data
    assert data["count"] == 0  # same branch = no pending


@pytest.mark.asyncio
async def test_pending_api_invalid_tier(storage: Storage) -> None:
    """GET /api/deployment/pending rejects invalid tier names."""
    app = create_app(storage)
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test"
    ) as client:
        resp = await client.get("/api/deployment/pending?from_tier=invalid&to_tier=main")
    assert resp.status_code == 400


# ---------------------------------------------------------------------------
# execute_deploy — dependency sync (#882)
# ---------------------------------------------------------------------------


class _FakeDeploy:
    """Records commands and plays back git/uv/systemctl for execute_deploy."""

    def __init__(self, *, sync_ok: bool, deps_changed: bool, branch: str = "main") -> None:
        self.sync_ok = sync_ok
        self.deps_changed = deps_changed
        self.branch = branch
        self.head = "old"
        self.git: list[list[str]] = []
        self.commands: list[list[str]] = []

    def run_git(self, args: list[str], *, write: bool = False) -> str:
        self.git.append(args)
        if args[0] == "pull":
            self.head = "new"
        elif args[0] in ("reset", "checkout") and args[-1] == "old":
            self.head = "old"
        elif args[0] == "diff":
            return "uv.lock" if self.deps_changed else ""
        return ""

    def version(self) -> dict[str, str]:
        return {"sha": self.head, "short_sha": self.head, "branch": self.branch}

    def check_output(self, cmd: list[str], **_kw: object) -> str:
        self.commands.append(cmd)
        if "sync" in cmd and not self.sync_ok:
            raise subprocess.CalledProcessError(2, cmd, output="permission denied")
        return ""

    @property
    def restarted(self) -> bool:
        return any("systemctl" in cmd for cmd in self.commands)


async def _run_deploy(
    monkeypatch: pytest.MonkeyPatch, fake: _FakeDeploy, *, owner: str = "pi", user: str = "helmlog"
) -> dict[str, object]:
    import helmlog.deploy as deploy_mod

    monkeypatch.setenv("USER", user)
    monkeypatch.setattr(deploy_mod, "_repo_owner", lambda: owner)
    monkeypatch.setattr(deploy_mod, "_repo_dir", lambda: "/srv/helmlog")
    monkeypatch.setattr(deploy_mod, "_uv_bin", lambda: "/opt/uv")
    monkeypatch.setattr(deploy_mod, "_git", fake.run_git)
    monkeypatch.setattr(deploy_mod, "get_running_version", fake.version)
    monkeypatch.setattr(deploy_mod.subprocess, "check_output", fake.check_output)
    return await deploy_mod.execute_deploy(DeployConfig())


@pytest.mark.asyncio
async def test_deploy_syncs_as_repo_owner(monkeypatch: pytest.MonkeyPatch) -> None:
    """The service user can't write .venv, so uv runs as the owner like git does."""
    fake = _FakeDeploy(sync_ok=True, deps_changed=True)
    result = await _run_deploy(monkeypatch, fake)
    assert result["status"] == "success"
    assert fake.commands[0] == [
        *("sudo", "-n", "-u", "pi"),
        *("/opt/uv", "sync", "--frozen", "--project", "/srv/helmlog"),
    ]
    assert fake.restarted


@pytest.mark.asyncio
async def test_deploy_syncs_without_sudo_when_owner(monkeypatch: pytest.MonkeyPatch) -> None:
    fake = _FakeDeploy(sync_ok=True, deps_changed=False)
    await _run_deploy(monkeypatch, fake, owner="pi", user="pi")
    assert fake.commands[0] == ["/opt/uv", "sync", "--frozen", "--project", "/srv/helmlog"]


@pytest.mark.asyncio
async def test_failed_sync_with_new_deps_rolls_back(monkeypatch: pytest.MonkeyPatch) -> None:
    """New code without its dependencies would crash-loop: stay on the old commit."""
    fake = _FakeDeploy(sync_ok=False, deps_changed=True)
    result = await _run_deploy(monkeypatch, fake)
    assert result["status"] == "failed"
    assert "permission denied" in str(result["error"])
    assert ["reset", "--keep", "old"] in fake.git
    assert fake.head == "old"
    assert not fake.restarted


@pytest.mark.asyncio
async def test_failed_sync_rolls_back_to_previous_branch(monkeypatch: pytest.MonkeyPatch) -> None:
    fake = _FakeDeploy(sync_ok=False, deps_changed=True, branch="stage")
    await _run_deploy(monkeypatch, fake)
    assert fake.git[-2:] == [["checkout", "stage"], ["reset", "--keep", "old"]]


@pytest.mark.asyncio
async def test_failed_sync_without_dep_changes_still_deploys(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeDeploy(sync_ok=False, deps_changed=False)
    result = await _run_deploy(monkeypatch, fake)
    assert result["status"] == "success"
    assert result["to_sha"] == "new"
    assert fake.restarted


def test_uv_accepts_the_sync_options() -> None:
    """Guard against another flag uv doesn't have; mocks alone can't catch that."""
    uv = shutil.which("uv")
    if uv is None:
        pytest.skip("uv not on PATH")
    help_text = subprocess.run(
        [uv, "sync", "--help"], capture_output=True, text=True, check=True
    ).stdout
    assert "--frozen" in help_text
    assert "--project" in help_text
