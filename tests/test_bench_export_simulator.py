"""Current simulator reports carry their provenance without the raw trace."""

import json

import pytest

from scripts import bench_export as export


def report(case, row, **options):
    no_model = options.get("launch") or options.get("replay")
    label = dict(kind="simulator", not_a_real_model_run=True, measures="private label")
    if no_model:
        label.update(model="none", stub_delay_ms=None)
    else:
        label.update(model="stub", planner="fake:scripted", stub_delay_ms=480, stub_decider_ms=177, stub_stt_ms=0)
    return dict(**label, args=dict(runs=1, seed=19, **options), results={case: [row]})


def launch():
    return report("launch", dict(run=1, listening_ms=20, session_ms=22.2, ready_ms=23), launch=True)


def test_launch_reports_the_time_to_the_first_frame_without_faking_an_action():
    result = export.summary(launch())["summary"]
    assert result == dict(
        format="launch",
        reproduction="aggregate_only",
        clock="ready_ms",
        simulator=True,
        attempted=1,
        passed=1,
        failed=0,
        timed_successes=1,
        median_ms=23,
    )
    with pytest.raises(ValueError):
        export.summary(launch(), True)


def test_launch_timeout_counts_as_failure_without_inventing_a_clock():
    data = launch()
    data["args"]["runs"] = 2
    data["results"]["launch"].append({"run": 2})
    result = export.summary(data)["summary"]
    assert result["attempted"] == 2 and result["passed"] == result["failed"] == 1
    assert result["timed_successes"] == 1 and result["median_ms"] == 23
    data["results"]["launch"][0] = {"run": 1}
    result = export.summary(data)["summary"]
    assert result["failed"] == 2 and result["timed_successes"] == 0 and result["median_ms"] is None
    data["results"]["launch"][1]["listening_ms"] = 15
    with pytest.raises(ValueError):
        export.summary(data)


@pytest.mark.parametrize(
    "patch",
    [
        {"ready_ms": None},
        {"session_ms": 24},
        {"listening_ms": -1},
        {"session_ms": True},
        {"ready_ms": float("inf")},
        {"run": 2},
        {"note": "private"},
    ],
)
def test_reject_malformed_launch_rows(patch):
    data = launch()
    data["results"]["launch"][0].update(patch)
    with pytest.raises(ValueError):
        export.summary(data)


def test_loop_uses_first_action_and_never_exports_traces_or_notes(tmp_path):
    data = report(
        "loop-open",
        dict(
            run=1,
            ok=True,
            action_ms=160,
            answer_full_ms=None,
            answer_streamed=False,
            same_card=True,
            note="private note",
            capture_ms=[1],
            encode_ms=[3],
            loop={"steps": [{"step_ms": 980, "text": "private steps"}]},
            model_calls={"requests": ["private calls"]},
        ),
        loop=True,
    )
    source, dest = tmp_path / "input", tmp_path / "output"
    source.write_text(json.dumps(data))
    export.export(source, dest)
    out = dest.read_text()
    assert "private" not in out and "fake:scripted" not in out and "steps" not in out
    summary = json.loads(out)["summary"]
    assert summary["simulator"] and summary["clock"] == "action_ms" and summary["median_ms"] == 160
    assert summary["attempted"] == summary["passed"] == 1
    data["results"]["loop-open"][0]["ok"] = False
    assert export.summary(data, True)["summary"]["failed_fixture_runs"] == [["loop-open", 1]]


def test_recognize_labelled_endpoint_and_new_answer_fields():
    endpoint = report("talk", dict(endpoint_ms=-30, cut_off=False, no_end=False), replay=True)
    result = export.summary(endpoint)["summary"]
    assert result["clock"] == "endpoint_ms" and result["simulator"] and result["median_ms"] == -30
    answer = report(
        "answer-long",
        dict(run=1, ok=True, answer_ms=5, answer_full_ms=450, answer_streamed=True, same_card=True, note="private"),
    )
    result = export.summary(answer)["summary"]
    assert result["passed"] == 1 and result["timed_successes"] == 0 and result["median_ms"] is None


@pytest.mark.parametrize(
    "patch",
    [
        {"not_a_real_model_run": False},
        {"not_a_real_model_run": 1},
        {"kind": "hosted"},
        {"model": "real"},
        {"planner": "private"},
        {"unknown": "private"},
        {"stub_delay_ms": -1},
        {"stub_decider_ms": True},
        {"stub_stt_ms": float("inf")},
    ],
)
def test_reject_mixed_or_unrecognized_simulator_metadata(patch):
    data = report("search", dict(run=1, ok=True, action_ms=10))
    data.update(patch)
    with pytest.raises(ValueError):
        export.summary(data)


def test_report_modes_do_not_mix():
    for opts in ({"launch": 1}, {"launch": False}, {"replay": True}, {"loop": True}):
        data = launch()
        data["args"].update(opts)
        with pytest.raises(ValueError):
            export.summary(data)
    data = report("search", dict(run=1, ok=True, action_ms=10))
    del data["stub_decider_ms"]
    with pytest.raises(ValueError):
        export.summary(data)
    with pytest.raises(ValueError):
        export.summary(report("search", dict(run=1, ok=True, loop={}), loop=True))


def test_old_reports_keep_their_summary_and_new_labels_prevent_a_digest_match():
    row = {"run": 1, "ok": True, "action_ms": 100}
    labelled = report("search", row)
    legacy = {k: labelled[k] for k in ("args", "results")}
    old = export.summary(legacy)
    assert "simulator" not in old["summary"]
    assert old["summary_sha256"] != export.summary(labelled)["summary_sha256"]
    assert export.summary(legacy) == old


def test_extra_traces_are_allowed_only_for_their_known_scenarios():
    for case, extra in (("search", {"loop": {}}), ("loop-open", {"guard_tripped": True})):
        with pytest.raises(ValueError):
            export.summary(report(case, dict(run=1, ok=True, **extra)))
    with pytest.raises(ValueError):
        export.summary(report("private-scenario", dict(run=1, ok=True)), True)
    a = launch()
    a["args"]["runs"] = 2
    a["results"]["launch"] *= 2
    with pytest.raises(ValueError):
        export.summary(a)
