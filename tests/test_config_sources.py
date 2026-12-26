"""A config diagnosis should show what to edit without probing the machine."""

import os
from pathlib import Path

import pytest

from freefall import cli, config


@pytest.fixture
def files(tmp_path, monkeypatch):
    for name in os.environ.copy():
        if name.startswith("FREEFALL_"):
            monkeypatch.delenv(name)
    monkeypatch.chdir(tmp_path)
    user = tmp_path / "user-file-private.toml"
    monkeypatch.setattr(config, "CONFIG_PATHS", [user, config.CWD_CONFIG])
    return user


def report(capsys, *extra, status=0):
    assert cli.main(["doctor", "--config-sources", *extra]) == status
    capture = capsys.readouterr()
    return capture.out + capture.err


def test_find_the_override_even_when_the_values_match(files, monkeypatch, capsys):
    files.write_text('provider = "ollama:private-model"\n')
    initial = report(capsys)
    assert "provider: user config" in initial
    monkeypatch.setenv("FREEFALL_PROVIDER", "ollama:private-model")
    overridden = report(capsys)
    assert "provider: FREEFALL_PROVIDER (overrides user config)" in overridden
    files.write_text('provider = "ollama:another-model"\n')
    assert config.load_config().provider == "ollama:private-model"
    assert report(capsys) == overridden
    assert "private-model" not in initial + overridden


def test_distinguish_a_missing_file_from_an_unused_setting(files, capsys):
    absent = report(capsys)
    assert "user config: absent" in absent
    assert "provider: built-in default" in absent
    files.write_text('planner = "a-custom-name"\n[brain]\nprovider = "unused"\n')
    present = report(capsys)
    assert "user config: loaded" in present
    assert "provider: built-in default" in present
    assert "top level" in present
    assert "a-custom-name" not in present and "unused" not in present


def test_report_only_the_actual_files_and_accepted_settings(files, capsys):
    files.write_text('provider = "ollama:first"\nstt_language = "fr"\n')
    config.CWD_CONFIG.write_text('provider = "openai:ignored"\nstt-language = "de"\n')
    default = report(capsys)
    assert "provider: user config" in default
    assert "stt_language: ./freefall.toml (overrides user config)" in default
    assert "ignoring provider" in default
    explicit = report(capsys, "--config", str(config.CWD_CONFIG))
    assert "provider: --config" in explicit
    assert "user config: loaded" not in explicit and "ignoring" not in explicit
    assert "stt_language: --config" in explicit


def test_local_policy_changes_only_the_default_jobs(files, capsys):
    files.write_text('provider = "ollama:local"\n')
    text = report(capsys)
    assert "decider: local planner policy" in text
    assert "stt: local planner policy" in text
    files.write_text('provider = "ollama:local"\ndecider = "local"\nstt = "off"\n')
    text = report(capsys)
    assert "decider: user config" in text
    assert "stt: user config" in text
    assert "local planner policy" not in text


def test_trace_the_whole_chain_for_voice(files, monkeypatch, capsys):
    files.write_text('stt = "off"\nstt-language = "de"\n')
    monkeypatch.setenv("FREEFALL_STT_LANGUAGE", "en")
    monkeypatch.setenv("FREEFALL_LIVE_PROVIDER", "gemini-live:example")
    text = report(capsys, "--stt-language", "fr", "--stt", "whisper-local")
    assert "stt_language: --stt-language (overrides FREEFALL_STT_LANGUAGE, user config)" in text
    assert "stt: --stt (overrides user config)" in text
    assert "live_provider: FREEFALL_LIVE_PROVIDER" in text


def test_no_probes_no_paths_or_values(files, capsys, monkeypatch):
    def fail(*args, **kwargs):
        pytest.fail("unexpected system check")

    for name in ("_perm_checks", "_port_open", "_local_servers", "app_selection", "agent_accounts_check", "_ping"):
        monkeypatch.setattr(cli, name, fail)
    monkeypatch.setattr(config.Config, "api_key", fail)
    files.write_text(
        'provider = "ollama:private-id"\n[keys]\nollama = "PRIVATE_VAR"\n'
        '[base_urls]\nollama = "http://127.0.0.1:19661/private-endpoint"\n'
    )
    monkeypatch.setenv("PRIVATE_VAR", "private-value")
    text = report(capsys, "--config", str(files))
    assert "provider: --config" in text and "this terminal" in text
    assert not any(s in text.lower() for s in ("private", "19661", str(files).lower()))


@pytest.mark.parametrize("flags", [("--ping",), ("--ping-spec", "ollama:private"), ("--stt-language", "private")])
def test_reject_ambiguous_or_invalid_arguments_without_values(files, capsys, flags):
    text = report(capsys, *flags, status=2)
    assert "error" in text and "private" not in text


@pytest.mark.parametrize("data", [None, 'fps = "private-value"', 'provider = "unterminated'])
def test_config_errors_do_not_include_private_values_or_paths(files, data, capsys):
    if data:
        files.write_text(data)
    text = report(capsys, "--config", str(files), status=2)
    assert "error" in text and "private" not in text and str(Path.cwd()) not in text


@pytest.mark.parametrize("vendor", ["ollama", "lmstudio", "openai-compatible", "vllm"])
def test_selected_planner_url_follows_its_own_vendor(files, capsys, monkeypatch, vendor):
    files.write_text(f'provider = "{vendor}:private-id"\n[base-urls]\n{vendor} = "http://localhost:18180/private"\n')
    env = f"FREEFALL_{vendor.upper().replace('-', '_')}_BASE_URL"
    monkeypatch.setenv("FREEFALL_GEMINI_BASE_URL", "http://localhost:18888")
    monkeypatch.setenv(env, "")
    assert "planner base URL: user config" in report(capsys)
    monkeypatch.setenv(env, "http://127.0.0.1:18181/private")
    text = report(capsys)
    assert f"planner base URL: {env} (overrides user config)" in text
    assert "private" not in text and "18181" not in text and "GEMINI" not in text
    assert config.load_config().base_url(vendor) == "http://127.0.0.1:18181/private"


def test_environment_can_change_the_selected_server(files, monkeypatch, capsys):
    files.write_text('provider = "ollama:demo"\n[base_urls]\nollama = "http://127.0.0.1:8080"\n')
    monkeypatch.setenv("FREEFALL_PROVIDER", "lmstudio:demo")
    config.CWD_CONFIG.write_text('[base_urls]\nlmstudio = "http://127.0.0.1:9000"')
    assert "planner base URL: built-in default" in report(capsys)
    monkeypatch.setenv("FREEFALL_PROVIDER", "private-server:example")
    text = report(capsys)
    assert "planner base URL" not in text and "private" not in text


def test_explicit_file_hint_does_not_point_at_an_unused_file(files, capsys):
    files.write_text("")
    assert "top level of the --config file" in report(capsys, "--config", str(files))


def test_observing_a_load_does_not_change_it_or_record_values(files, monkeypatch):
    from freefall.config_sources import ConfigSources

    files.write_text('provider = "ollama:private"\n')
    monkeypatch.setenv("FREEFALL_POINTER", "off")
    sources = ConfigSources()
    before = config.load_config(app_provider="lmstudio:private")
    traced = config.load_config(app_provider="lmstudio:private", sources=sources)
    assert before.public_dict() == traced.public_dict()
    assert "sources" not in traced.public_dict()
    assert "private" not in str(vars(sources))
    assert "provider: --app-provider (overrides user config)" in sources.report()
    assert "pointer: FREEFALL_POINTER\n" in sources.report()


def test_doctor_explains_why_a_valid_planner_edit_has_no_effect(files, monkeypatch):
    files.write_text('provider = "ollama:first"\n')
    assert not any("FREEFALL_PROVIDER" in note for note in cli.doctor_notes(config.load_config()))
    monkeypatch.setenv("FREEFALL_PROVIDER", "ollama:first")
    files.write_text('provider = "ollama:second"\n')
    cfg = config.load_config()
    assert cfg.provider == "ollama:first"
    notes = cli.doctor_notes(cfg)
    assert any("FREEFALL_PROVIDER" in n and "--config-sources" in n for n in notes)
    monkeypatch.delenv("FREEFALL_PROVIDER")
    assert config.load_config().provider == "ollama:second"


def test_offline_report_keeps_warnings_without_echoing_a_provider_or_effort(files, capsys):
    files.write_text('provider = "ollama:private-model"\nreasoning_effort = "private-effort"\n')
    text = report(capsys)
    assert "warning" in text and "reasoning_effort" in text
    assert "private" not in text
    config.load_config()
    assert "private-effort" in capsys.readouterr().err
