"""Doctor's local TCP check, with no listener, device or account access."""

import sys
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from freefall import cli, datadir


@pytest.fixture
def doctor(monkeypatch, capsys):
    cfg = SimpleNamespace(
        provider="ollama:example",
        decider="local",
        stt="off",
        data_dir="unused",
        key_envs={},
        api_key_source=lambda _: None,
        api_key=lambda _: None,
    )
    displays = SimpleNamespace(list_displays=lambda: [], cursor_position=lambda: (0, 0))
    monkeypatch.setitem(sys.modules, "freefall.capture.displays", displays)
    monkeypatch.setattr(cli, "_config_from_args", lambda _: cfg)
    monkeypatch.setattr(cli, "_perm_checks", lambda: [])
    monkeypatch.setattr(cli.app_status, "check", lambda: ([], [], False))
    monkeypatch.setattr(cli.app_status, "mac_version", lambda: None)
    monkeypatch.setattr(cli, "_host_app", lambda: "fixture")
    monkeypatch.setattr(cli, "app_selection", lambda: (None, None))
    monkeypatch.setattr(cli, "agent_accounts_check", lambda: [])
    monkeypatch.setattr(cli, "doctor_notes", lambda _: [])
    monkeypatch.setattr(datadir, "report", lambda _: [])
    for name in ("pointer_check", "voice_check", "chatgpt_plan_check"):
        monkeypatch.setattr(cli, name, lambda _: ("off", None))

    def run(*args, platform="linux", open_port=True, columns=200, error=None):
        monkeypatch.setenv("COLUMNS", str(columns))
        monkeypatch.setattr(cli, "sys", SimpleNamespace(platform=platform, stdout=sys.stdout, stderr=sys.stderr))
        tcp = Mock(return_value=open_port, side_effect=error)
        ping = AsyncMock(return_value=(True, "fixture reply"))
        discovery = AsyncMock(return_value=[("ollama", "reachable at fixture (1 models)")])
        monkeypatch.setattr(cli, "_port_open", tcp)
        monkeypatch.setattr(cli, "_ping", ping)
        monkeypatch.setattr(cli, "_local_servers", discovery)
        assert cli.main(["doctor", *args]) == 0
        if "--ping" in args:
            ping.assert_awaited_once()
            assert ping.await_args.args[0] == "ollama:example"
        else:
            ping.assert_not_awaited()
        discovery.assert_awaited_once()
        out = capsys.readouterr()
        assert not out.err
        return tcp, " ".join(out.out.split())

    return run


@pytest.mark.parametrize("platform", ["linux", "win32", "darwin"])
def test_a_listener_on_the_default_port_does_not_identify_a_running_brain(doctor, platform):
    tcp, text = doctor(platform=platform)
    tcp.assert_called_once_with("127.0.0.1", 8765)
    assert "Brain on 127.0.0.1:8765: running" not in text
    assert "TCP port open" in text and "not been identified" in text
    assert "freefall doctor --port" in text


@pytest.mark.parametrize(("platform", "client"), [("linux", "freefall-linux"), ("win32", "freefall-windows")])
@pytest.mark.parametrize("port", [1, 8799, 65535])
@pytest.mark.parametrize("open_port", [True, False])
def test_check_just_the_chosen_port_and_show_the_matching_client(doctor, platform, client, port, open_port):
    tcp, text = doctor("--port", str(port), platform=platform, open_port=open_port, columns=40)
    tcp.assert_called_once_with("127.0.0.1", port)
    assert f"Brain on 127.0.0.1:{port}:" in text
    assert f"{client} --fake --brain ws://127.0.0.1:{port}/v1/session" in text
    assert "127.0.0.1:8765" not in text and "Freefall.app starts" not in text
    if open_port:
        assert "TCP port open" in text and "not been identified" in text
        assert "All good" not in text and "cannot verify a Freefall brain" in text
    else:
        assert f"freefall serve --port {port}" in text
        assert "All good" not in text and "Check the address" in text
        assert (f"freefall-brain.cmd --port {port}" in text) is (platform == "win32")


def test_a_default_brain_that_is_off_is_still_optional_for_the_cli(doctor):
    tcp, text = doctor(platform="darwin", open_port=False)
    tcp.assert_called_once_with("127.0.0.1", 8765)
    assert "not running" in text and "freefall serve" in text and "Freefall.app starts" in text
    assert "All good" in text and "--fake --brain" not in text


def test_a_failed_check_does_not_report_a_closed_or_open_port(doctor):
    tcp, text = doctor("--port=8799", error=OSError("private-host-detail"))
    tcp.assert_called_once_with("127.0.0.1", 8799)
    assert "TCP check unavailable" in text
    assert "private-host-detail" not in text and "All good" not in text and "TCP port open" not in text


def test_the_full_report_and_explicit_ping_still_run_for_a_selected_port(doctor):
    tcp, text = doctor("--port", "8799", "--ping", "--ping-spec", "ollama:example")
    tcp.assert_called_once_with("127.0.0.1", 8799)
    assert "Configured: provider=ollama:example" in text and "fixture reply" in text
    assert "All good" not in text and "cannot verify a Freefall brain" in text


@pytest.mark.parametrize("value", ["", "-1", "0", "65536", "1.2", "host:1234", "1" * 5000])
def test_invalid_ports_do_not_start_doctor(monkeypatch, capsys, value):
    check = Mock(side_effect=AssertionError("parsed an invalid port"))
    monkeypatch.setattr(cli, "_port_open", check)
    monkeypatch.setattr(cli, "_config_from_args", check)
    with pytest.raises(SystemExit) as exc:
        cli.main(["doctor", "--port", value])
    check.assert_not_called()
    assert exc.value.code == 2
    assert "1 to 65535" in capsys.readouterr().err
