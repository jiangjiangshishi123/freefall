"""Exercise the accounting checks without invoking a model or running any command."""

import json
import shutil

import pytest

from scripts import bench_regressions as bench


def sample():
    return dict(
        args=dict(runs=2, scenario="click"),
        results={
            "click": [
                dict(run=1, ok=False, feedback_ms=None, action_ms=None),
                dict(run=2, ok=True, feedback_ms=6, action_ms=12),
            ]
        },
    )


def test_current_raw_reports_and_page_reconcile():
    checks = bench.published(bench.ROOT)
    assert checks and all(row["passed"] for row in checks)
    assert checks[-1]["id"] == "published-page"


@pytest.mark.parametrize(
    "run,group", [("speed-baseline", "find"), ("endpoint-baseline", "scroll+fan"), ("speed-step9-before", "click")]
)
def test_regenerating_the_page_cannot_hide_a_whole_missing_group(tmp_path, run, group):
    runs = shutil.copytree(bench.ROOT / "benchmarks", tmp_path / "benchmarks")
    path = runs / f"{run}.json"
    data = bench.read(path)
    del data["results"][group]
    path.write_text(json.dumps(data), encoding="utf-8")
    (tmp_path / "BENCHMARKS.md").write_text(bench.bench_report.render(runs), encoding="utf-8")
    failed = [row for row in bench.published(tmp_path) if not row["passed"]]
    assert [r["id"] for r in failed] == [run]
    assert group in failed[0]["reason"]


def test_failed_trial_is_valid_data_but_a_missing_trial_is_not():
    data = sample()
    assert bench.raw(data) == dict(samples=2, recorded_failures=1)
    data["results"]["click"].reverse()
    assert bench.raw(data)["recorded_failures"] == 1
    data["results"]["click"].pop()
    with pytest.raises(ValueError, match="planned count"):
        bench.raw(data)


@pytest.mark.parametrize(
    "key,value", [("run", 1), ("run", 0), ("ok", 1), ("action_ms", True), ("feedback_ms", float("nan"))]
)
def test_bad_measurement_identifies_the_trial(key, value):
    data = sample()
    data["results"]["click"][1][key] = value
    with pytest.raises(ValueError, match="click trial 2"):
        bench.raw(data)


def test_endpoint_without_speech_end_remains_visible():
    data = dict(args=dict(replay=True, runs=1), results={"voice": [dict(no_end=True, cut_off=False, endpoint_ms=None)]})
    assert bench.raw(data)["recorded_failures"] == 1
    data["results"]["voice"][0]["endpoint_ms"] = 0
    with pytest.raises(ValueError, match="missingness"):
        bench.raw(data)


def test_control_values_are_typed_and_fail_independently(tmp_path):
    path = tmp_path / "suite.json"
    expected = [dict(path=["data"], length=2), dict(path=["data", 0, "ok"], equals=True)]
    tests = [
        dict(id="a", file="observed.json", values=expected),
        dict(id="b", file="unavailable.json", values=expected),
    ]
    path.write_text(json.dumps({"checks": tests}))
    result = tmp_path / "observed.json"
    result.write_text(json.dumps(dict(data=[dict(ok=True), None])))
    assert [r["passed"] for r in bench.local_checks(path)] == [True, False]
    result.write_text(json.dumps(dict(data=[dict(ok=1), None])))
    checks = bench.local_checks(path)
    assert not checks[0]["passed"] and "assertion 2" in checks[0]["reason"]


@pytest.mark.parametrize("bad", ["../outside.json", "run.txt", "/absolute/path.json"])
def test_suite_cannot_escape_its_directory(tmp_path, bad):
    spec = tmp_path / "test.json"
    spec.write_text(json.dumps({"checks": [dict(id="a", file=bad, values=[dict(path=[], length=1)])]}))
    with pytest.raises(ValueError):
        bench.local_checks(spec)


@pytest.mark.parametrize("content", ['{"n":1,"n":2}', '{"n":NaN}', '{"n":1e1000}'])
def test_duplicate_keys_and_invalid_numeric_values_fail(tmp_path, content):
    path = tmp_path / "out.json"
    path.write_text(content)
    with pytest.raises(ValueError):
        bench.read(path)


def test_cli_reports_a_failed_extra_check(tmp_path, capsys):
    path = tmp_path / "suite.json"
    path.write_text(json.dumps({"checks": [dict(id="custom", file="absent.json", values=[dict(path=[], length=1)])]}))
    assert bench.main(["--suite", str(path)]) == 1
    data = json.loads(capsys.readouterr().out)
    assert data["passed"] + 1 == data["total"]
    assert data["checks"][-1] == dict(id="custom", passed=False, reason="report unavailable")


def speech_controls():
    cases = {}
    for name, language, end, count in [
        ("single-en", "en", 480, 1),
        ("single-zh", "zh", 480, 1),
        ("pause-zh", "zh", 1520, 1),
        ("two-zh", "zh", 1680, 2),
        ("silence", "zh", None, 0),
    ]:
        chunks = {}
        for packet in ("20", "30", "40"):
            starts = [100, 1300][:count]
            times = [1080, 2280] if count == 2 else [end + (500 if language == "en" else 600)] if count else []
            chunks[packet] = dict(
                voice=dict(
                    starts_ms=starts,
                    ends_ms=times,
                    triggered=bool(count),
                    no_end=not count,
                    count_ok=True,
                    cut_off=False if count else None,
                )
            )
        cases[name] = dict(language=language, last_voiced_ms=end, expected_utterances=count, chunks=chunks)
    return dict(
        schema="speech-endpoints-v1",
        controls=True,
        voice_policy="available",
        cases=cases,
        summary=dict(recordings=5, trials=15, voice=dict(triggered=12, count_mismatches=0, cut_off=0)),
    )


def test_release_checks_identify_the_packet_even_if_the_summary_claims_success(tmp_path, capsys):
    path = tmp_path / "voice.json"
    data = speech_controls()
    path.write_text(json.dumps(data))
    assert bench.main(["--speech-controls", str(path)]) == 0
    successes = json.loads(capsys.readouterr().out)
    assert len([c for c in successes["checks"] if c["id"].startswith("speech/")]) == 15
    data["cases"]["pause-zh"]["chunks"]["30"]["voice"]["ends_ms"] = [990, 2040]
    path.write_text(json.dumps(data))
    assert bench.main(["--speech-controls", str(path)]) == 1
    failed = [c for c in json.loads(capsys.readouterr().out)["checks"] if not c["passed"]]
    assert [c["id"] for c in failed] == ["speech/pause-zh/30"]


@pytest.mark.skipif(not (bench.ROOT / "scripts/bench_speech.py").is_file(), reason="speech producer unavailable")
def test_release_checks_read_the_installed_speech_producer():
    from freefall.audio import voice
    from scripts import bench_speech

    checks = bench.speech_checks(bench_speech.compare_endpoints(None))
    if not hasattr(voice, "make_voice_vad"):
        assert len(checks) == 1 and checks[0]["id"] == "speech/voice" and not checks[0]["passed"]
    else:
        assert len(checks) == 15
        assert [row["id"] for row in checks if not row["passed"]] == []


@pytest.mark.parametrize(
    "case,patch",
    [
        ("single-en", dict(ends_ms=[])),
        ("pause-zh", dict(ends_ms=[1120])),
        ("two-zh", dict(starts_ms=[100, 1100], ends_ms=[500, 2200])),
        ("two-zh", dict(starts_ms=[100, 1300], ends_ms=[1410, 2200])),
        ("silence", dict(triggered=True)),
        ("single-zh", dict(count_ok=1)),
        ("single-zh", dict(starts_ms=[True])),
    ],
)
def test_missing_or_inconsistent_boundaries_are_not_release_evidence(case, patch):
    d = speech_controls()
    d["cases"][case]["chunks"]["40"]["voice"].update(patch)
    assert [c["id"] for c in bench.speech_checks(d) if not c["passed"]] == [f"speech/{case}/40"]


def test_raw_detector_cannot_stand_in_for_untested_production_policy(tmp_path, capsys):
    path = tmp_path / "speech.json"
    path.write_text(json.dumps(dict(speech_controls(), voice_policy="unsupported")))
    assert bench.main(["--speech-controls", str(path)]) == 1
    row = json.loads(capsys.readouterr().out)["checks"][-1]
    assert not row["passed"] and "unavailable" in row["reason"]


@pytest.mark.parametrize("mutation", ["missing", "substitution", "label", "count", "chunk", "custom"])
def test_fixed_controls_must_match_the_test_plan(mutation):
    data = speech_controls()
    group = data["cases"]["pause-zh"]
    if mutation == "missing":
        del data["cases"]["silence"]
    if mutation == "substitution":
        group["language"] = "en"
    if mutation == "label":
        group["last_voiced_ms"] = 480
    if mutation == "count":
        group["expected_utterances"] = True
    if mutation == "chunk":
        del group["chunks"]["20"]
    if mutation == "custom":
        data["controls"] = False
    with pytest.raises(ValueError):
        bench.speech_checks(data)


def launch_sample():
    return dict(
        args=dict(launch=True, runs=2, scenario="all"),
        results={"launch": [dict(run=1, listening_ms=0, session_ms=2.5, ready_ms=3), dict(run=2)]},
    )


def test_a_launch_timeout_remains_counted_without_inventing_a_task_outcome():
    data = launch_sample()
    assert bench.raw(data) == dict(samples=2, recorded_failures=1)
    data["results"]["launch"].pop()
    with pytest.raises(ValueError, match="planned count"):
        bench.raw(data)


def test_launch_ids_are_unique_even_on_a_run_that_did_not_listen():
    data = launch_sample()
    data["results"]["launch"][1]["run"] = 1
    with pytest.raises(ValueError, match="launch trial 2: duplicate or invalid run"):
        bench.raw(data)


@pytest.mark.parametrize(
    "patch",
    [
        dict(run=0),
        dict(run=True),
        dict(listening_ms=-1),
        dict(session_ms=True),
        dict(session_ms=float("inf")),
        dict(session_ms=None),
        dict(ready_ms=1),
    ],
)
def test_launch_milestones_are_finite_and_ordered(patch):
    data = launch_sample()
    data["results"]["launch"][0].update(patch)
    with pytest.raises(ValueError, match="launch trial 1"):
        bench.raw(data)


def test_a_missing_launch_clock_is_not_a_timeout():
    data = launch_sample()
    del data["results"]["launch"][0]["ready_ms"]
    with pytest.raises(ValueError, match="launch trial 1"):
        bench.raw(data)


def loop_sample():
    def trial():
        step = dict(commands=1, frame_age_ms=None, model_ms=20, action_ms=[5], app_ms=[], verify_ms=6, step_ms=31)
        loop = dict(steps=[step], task_ms=35, idle_ms=4, cancelled_turns=0, decider_calls=1, decision_ms=[2])
        return dict(run=1, ok=True, feedback_ms=-1, action_ms=9, planner_turns=1, model_frames=2, loop=loop)

    groups = {name: [trial()] for name in ("loop-search", "loop-open", "loop-menu")}
    return dict(args=dict(loop=True, runs=1, scenario="all"), results=groups)


def test_the_default_loop_has_three_tasks_and_keeps_failures_and_named_runs():
    data = loop_sample()
    data["results"]["loop-open"][0]["ok"] = False
    assert bench.raw(data) == dict(samples=3, recorded_failures=1)
    del data["results"]["loop-menu"]
    with pytest.raises(ValueError, match="loop-menu"):
        bench.raw(data)
    data["args"]["scenario"] = "loop-split"
    data["results"] = {"loop-split": data["results"]["loop-open"]}
    assert bench.raw(data) == dict(samples=1, recorded_failures=1)


def test_a_failed_loop_can_have_no_completed_turns_or_task_clock():
    data = loop_sample()
    row = data["results"]["loop-menu"][0]
    row.update(ok=False, planner_turns=0)
    row["loop"].update(steps=[], task_ms=None, idle_ms=None)
    assert bench.raw(data) == dict(samples=3, recorded_failures=1)


def test_a_named_loop_still_checks_steps_without_the_loop_flag():
    data = loop_sample()
    data["args"].update(loop=False, scenario="loop-search")
    data["results"] = {"loop-search": data["results"]["loop-search"]}
    assert bench.raw(data) == dict(samples=1, recorded_failures=0)
    del data["results"]["loop-search"][0]["loop"]
    with pytest.raises(ValueError, match="missing loop steps"):
        bench.raw(data)


@pytest.mark.parametrize(
    "change",
    [
        lambda r: r.pop("loop"),
        lambda r: r.update(ok=1),
        lambda r: r.update(run=0),
        lambda r: r.pop("feedback_ms"),
        lambda r: r.update(answer_full_ms=True),
        lambda r: r.update(planner_turns=2),
        lambda r: r.update(capture_ms=[1, 2], encode_ms=[2]),
        lambda r: r.update(capture_ms=[1], encode_ms=[False]),
        lambda r: r["loop"].update(task_ms=True),
        lambda r: r["loop"].update(idle_ms=36),
        lambda r: r["loop"].update(idle_ms=None),
        lambda r: r["loop"].update(decision_ms=[1, 2]),
        lambda r: r["loop"]["steps"][0].update(model_ms=float("nan")),
        lambda r: r["loop"]["steps"][0].update(app_ms=[False]),
        lambda r: r["loop"]["steps"][0].update(action_ms=[2, 3]),
    ],
)
def test_loop_measurements_identify_the_trial(change):
    data = loop_sample()
    change(data["results"]["loop-open"][0])
    with pytest.raises(ValueError, match="loop-open trial 1"):
        bench.raw(data)


@pytest.mark.parametrize("flags", [dict(launch=1), dict(loop="yes"), dict(loop=True, launch=True), dict(replay=True)])
def test_ambiguous_run_kinds_are_refused(flags):
    data = launch_sample()
    data["args"].update(flags)
    with pytest.raises(ValueError):
        bench.raw(data)
