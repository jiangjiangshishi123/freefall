"""A server listing models or another model answering does not verify this planner."""

import sys
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from freefall import cli, datadir


@pytest.fixture
def report(monkeypatch, capsys):
    cfg = SimpleNamespace(
        provider="ollama:chosen",
        decider="local",
        stt="off",
        data_dir="unused",
        key_envs={},
        api_key_source=lambda _: None,
        api_key=lambda _: None,
    )
    # Keep this test independent of the developer's devices, accounts and configuration.
    displays = SimpleNamespace(list_displays=lambda: [], cursor_position=lambda: (0, 0))
    monkeypatch.setitem(sys.modules, "freefall.capture.displays", displays)
    monkeypatch.setattr(cli, "_config_from_args", lambda _: cfg)
    monkeypatch.setattr(cli.app_status, "check", lambda: ([], [], False))
    monkeypatch.setattr(cli.app_status, "mac_version", lambda: None)
    monkeypatch.setattr(cli, "_host_app", lambda: "fixture")
    monkeypatch.setattr(cli, "_port_open", lambda *_: False)
    monkeypatch.setattr(cli, "app_selection", lambda: (None, None))
    monkeypatch.setattr(cli, "agent_accounts_check", lambda: [])
    monkeypatch.setattr(cli, "doctor_notes", lambda _: [])
    monkeypatch.setattr(datadir, "report", lambda _: [])
    for check in ("pointer_check", "voice_check", "chatgpt_plan_check"):
        monkeypatch.setattr(cli, check, lambda _: ("off", None))

    def run(*args, defaults=(), outcomes=(), rc=0, vendor=None):
        if vendor:
            cfg.provider = vendor + ":chosen"
        perms = Mock(return_value=[])
        local = AsyncMock(return_value=[(name, "reachable at fixture (1 models)") for name in cli.LOCAL_SERVERS])
        automatic = Mock(return_value=list(defaults))
        ping = AsyncMock(side_effect=[(ok, "ok" if ok else "failed") for ok in outcomes])
        monkeypatch.setattr(cli, "_perm_checks", perms)
        monkeypatch.setattr(cli, "_local_servers", local)
        monkeypatch.setattr(cli, "_ping_specs", automatic)
        monkeypatch.setattr(cli, "_ping", ping)
        assert cli.main(["doctor", *args]) == rc
        output = capsys.readouterr()
        if rc:
            assert not output.out
            perms.assert_not_called()
            local.assert_not_awaited()
            automatic.assert_not_called()
            ping.assert_not_awaited()
            return output.err
        assert not output.err
        local.assert_awaited_once()
        if "--ping-spec" in args or "--ping" not in args:
            automatic.assert_not_called()
        else:
            automatic.assert_called_once()
        return [call.args[0] for call in ping.await_args_list], " ".join(output.out.split())

    return run


def test_ping_spec_alone_does_not_silently_check_something_else(report):
    err = report("--ping-spec", "ollama:private-model", rc=2)
    assert "--ping-spec requires --ping" in err and "private-model" not in err


@pytest.mark.parametrize("blank", ["", "   ", "\t"])
def test_a_blank_later_target_rejects_the_whole_request_before_any_ping(report, blank):
    err = report("--ping", "--ping-spec", "ollama:private-model", "--ping-spec", blank, rc=2)
    assert "nonblank" in err and "private-model" not in err


def test_plain_doctor_keeps_its_summary(report):
    sent, text = report()
    assert not sent and "All good" in text and "text ping" not in text


def test_server_discovery_alone_cannot_appear_as_a_text_ping(report):
    sent, text = report("--ping")
    assert not sent and "No text pings ran" in text and "All good" not in text
    assert "--ping --ping-spec VENDOR:MODEL" in text and "charges" in text


@pytest.mark.parametrize("other", ["ollama:other", "ollama:CHOSEN", "vllm:chosen", "lmstudio:chosen"])
def test_another_model_or_server_does_not_cover_the_selected_one(report, other):
    sent, text = report("--ping-spec", other, "--ping", outcomes=[True])
    assert sent == [other]
    assert "Only other model specifications" in text and "All good" not in text


def test_default_list_is_unchanged_when_the_selected_model_is_missing(report):
    targets = ["anthropic:first", "openai:second"]
    sent, text = report("--ping", defaults=targets, outcomes=[True, True])
    assert sent == targets and "no matching text ping" in text and "All good" not in text


@pytest.mark.parametrize("vendor", ["ollama", "vllm", "lmstudio", "openai-compatible"])
def test_a_matching_ping_can_still_report_success(report, vendor):
    target = f"{vendor}:chosen"
    sent, text = report("--ping", defaults=[target], outcomes=[True], vendor=vendor)
    assert sent == [target]
    assert "1 answered, 0 failed" in text and "does not verify image support" in text and "All good" in text


def test_success_and_failure_of_the_selected_model_are_both_counted_in_order(report):
    targets = ["ollama:chosen", "ollama:other", "OLLAMA:chosen"]
    args = [item for spec in targets for item in ("--ping-spec", spec)]
    sent, text = report("--ping", *args, outcomes=[False, True, True])
    assert sent == targets and "1 answered, 1 failed" in text
    assert "Check the ping results" in text and "All good" not in text


def test_failure_of_another_model_is_not_erased_by_a_successful_selected_ping(report):
    sent, text = report("--ping", defaults=["ollama:chosen", "ollama:other"], outcomes=[True, False])
    assert sent == ["ollama:chosen", "ollama:other"]
    assert "1 answered, 0 failed" in text and "Check the ping results above for ollama:other" in text
    assert "All good" not in text


@pytest.mark.parametrize("columns", [24, 40, 80])
def test_the_next_step_stays_readable_on_a_narrow_terminal(monkeypatch, report, columns):
    monkeypatch.setenv("COLUMNS", str(columns))
    sent, text = report("--ping")
    assert not sent and "Selected planner had no matching text ping" in text
    assert "--ping --ping-spec VENDOR:MODEL" in text and "All good" not in text


def test_unmatched_failure_keeps_the_original_fix_in_the_report(report):
    sent, text = report("--ping", "--ping-spec", "ollama:other", outcomes=[False])
    assert sent == ["ollama:other"]
    assert "Only other model specifications" in text and "Check the ping results" in text
    assert "No other setup problems" not in text and "All good" not in text
