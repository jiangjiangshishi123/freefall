"""Make a small, deterministic local summary of one explicitly chosen benchmark file.

No provider strings, file names, event text, command lines, notes, media or
exception messages are copied. The output still requires human review.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import statistics
import tempfile
from collections import Counter, defaultdict
from pathlib import Path

from freefall.bench_live import RunResult

if __package__:
    from .bench_click_timing import click_timing, speed_click_timing
else:
    from bench_click_timing import click_timing, speed_click_timing

TIMES = ("action_ms", "feedback_ms", "pointer_ms", "answer_ms", "done_ms", "endpoint_ms")
SPEED_FIELDS = set(TIMES) | {
    "run",
    "ok",
    "acted",
    "state",
    "planner_turns",
    "model_frames",
    "planner_frames",
    "decider_frames",
    "replans_skipped",
}
SCENARIOS = {"click", "find", "search", "answer", "scroll"}
LOOP_SCENARIOS = {"loop-search", "loop-open", "loop-menu", "loop-fail", "loop-split", "loop-vary", "loop-cycle"}
CARD_FIELDS = {"note", "answer_full_ms", "answer_streamed", "same_card"}
LOOP_FIELDS = {"capture_ms", "encode_ms", "loop", "model_calls"}
LAUNCH_CLOCKS = ("listening_ms", "session_ms", "ready_ms")
STATUSES = {"passed", "miss", "empty", "invalid", "unsupported", "provider_error", "timeout", "diverged", "incomplete"}


def encoded(obj):
    return (json.dumps(obj, sort_keys=True, allow_nan=False, indent=2) + "\n").encode()


def unique(pairs):
    result = {}
    for k, v in pairs:
        if k in result:
            raise ValueError("duplicate key")
        result[k] = v
    return result


def finite(text):
    value = float(text)
    require(math.isfinite(value))
    return value


def require(test):
    if not test:
        raise ValueError("unrecognized or inconsistent benchmark data")


def simulator_label(data, *, no_model):
    """Recognize bench_speed's whole label. Never copy its prose or provider fields."""
    fields = set(data) - {"args", "machine", "date", "results"}
    if not fields:
        return False  # earlier reports had no label
    common = {"kind", "not_a_real_model_run", "model", "stub_delay_ms", "measures"}
    require(common <= fields and data["kind"] == "simulator" and data["not_a_real_model_run"] is True)
    require(isinstance(data["measures"], str))
    if no_model:
        require(fields == common and data["model"] == "none" and data["stub_delay_ms"] is None)
    else:
        require(fields == common | {"planner", "stub_decider_ms", "stub_stt_ms"} and data["model"] == "stub")
        planner = data["args"].get("planner", "fake")
        require((planner, data["planner"]) in (("fake", "fake:scripted"), ("codex-stub", "codex-stub")))
        for key in ("stub_delay_ms", "stub_decider_ms", "stub_stt_ms"):
            require(type(data[key]) in (int, float) and 0 <= data[key] < 1e9)
    return True


def summary(data, fixture_ids=False):
    counts = Counter()
    samples = []
    failures = []
    seen = set()
    withheld = 0
    simulator = False

    def add(key, passed, ms, tag=None, *, timed=True):
        require(key not in seen and type(passed) is bool)
        seen.add(key)
        counts["passed" if passed else "failed"] += 1
        if ms is not None:
            require(type(ms) in (float, int) and math.isfinite(ms) and abs(ms) < 1e9)
            if passed and timed:
                samples.append(ms)
        if tag and fixture_ids and not passed:
            failures.append(tag)

    if "results" in data:
        require(isinstance(data.get("args"), dict) and isinstance(data["results"], dict))
        endpoint, launch, loop = flags = [data["args"].get(k, False) for k in ("replay", "launch", "loop")]
        require(all(type(v) is bool for v in flags) and sum(flags) <= 1)
        simulator = simulator_label(data, no_model=endpoint or launch)
        require(not fixture_ids or not (endpoint or launch))
        kind, clock = ("endpoint", "endpoint_ms") if endpoint else ("speed", "action_ms")
        if launch:
            require(simulator and set(data["results"]) == {"launch"})
            kind, clock = "launch", "ready_ms"
        planned = data["args"]["runs"]
        require(type(planned) is int and planned > 0)
        for case, runs in data["results"].items():
            require(isinstance(runs, list) and len(runs) == planned)
            if launch:
                # A startup that never reached the listener has just a run
                # number. Keep that failure in the denominator, without a clock.
                for row in runs:
                    require(set(row) in ({"run"}, {"run", *LAUNCH_CLOCKS}))
                    require(type(row["run"]) is int and 1 <= row["run"] <= planned)
                    if clock not in row:
                        add((case, row["run"]), False, None)
                        continue
                    times = [row[k] for k in LAUNCH_CLOCKS]
                    require(all(type(ms) in (int, float) for ms in times))
                    require(0 <= times[0] <= times[1] <= times[2] < 1e9)
                    add((case, row["run"]), True, row[clock])
                continue
            fields = SPEED_FIELDS
            if not endpoint:
                require(not loop or case in LOOP_SCENARIOS)
                require(case in SCENARIOS or (simulator and (case == "answer-long" or case in LOOP_SCENARIOS)))
                if simulator:
                    fields = fields | CARD_FIELDS
                    if case in LOOP_SCENARIOS:
                        fields |= LOOP_FIELDS
            timed = endpoint or case != "click" or speed_click_timing(runs) is None
            withheld += int(not timed)
            for index, row in enumerate(runs, 1):
                if endpoint:
                    require(set(row) == {"cut_off", "no_end", "endpoint_ms"})
                    require(type(row["cut_off"]) is bool and type(row["no_end"]) is bool)
                    require(row["no_end"] == (row[clock] is None))
                    add((case, index), not row["cut_off"] and not row["no_end"], row[clock])
                else:
                    require(set(row) <= fields and type(row["run"]) is int and 1 <= row["run"] <= planned)
                    add((case, row["run"]), row["ok"], row.get(clock), [case, row["run"]], timed=timed)
    elif "runs" in data and "summary" in data and "trials" not in data:
        require(not fixture_ids and set(data) == {"summary", "runs"})
        kind, clock = "live", "end_to_verified_ms"
        planned = {(g["mode"], g.get("client", "headless")): g["runs"] for g in data["summary"]}
        require(len(planned) == len(data["summary"]) and all(type(n) is int and n > 0 for n in planned.values()))
        for r in data["runs"]:
            require(set(r) <= RunResult.__dataclass_fields__.keys() and not r.get("guard_tripped"))
            group = r["mode"], r.get("client", "headless")
            require(type(r["run"]) is int and 1 <= r["run"] <= planned[group])
            add((*group, r["run"]), r["ok"], r.get(clock))
        require(len(seen) == sum(planned.values()))
    elif data.get("schema") == "click-v1":
        require(not fixture_ids)
        kind, clock = "click", "first_hit_ms"
        require(
            set(data)
            <= {"schema", "suite_sha256", "prompt_sha256", "runs", "seed", "warmup", "timeout_s", "summary", "trials"}
        )
        groups = defaultdict(list)
        for r in data["trials"]:
            require(r["status"] in STATUSES)
            require(
                set(r)
                <= {
                    "case_id",
                    "family",
                    "provider",
                    "repeat",
                    "scripted",
                    "intent",
                    "frame_sha256",
                    "space",
                    "first_output_ms",
                    "first_action_ms",
                    "first_click_ms",
                    "first_hit_ms",
                    "first_action",
                    "first_correct",
                    "actions",
                    "invalid",
                    "status",
                    "point_px",
                    "point_model",
                    "center_error_px",
                }
            )
            groups[r["provider"]].append(r)
        require({k: len(rows) for k, rows in groups.items()} == {k: v["trials"] for k, v in data["summary"].items()})
        for provider, trials in groups.items():
            eligible = click_timing(data, provider, trials) is None
            withheld += int(not eligible)
            for r in trials:
                timed = eligible and r.get("intent", "click") == "click" and r.get("first_correct", True) is True
                add((provider, r["case_id"], r["repeat"]), r["status"] == "passed", r.get(clock), timed=timed)
    else:
        raise ValueError("unknown report")
    require(seen)
    clean = dict(
        format=kind,
        reproduction="synthetic_fixture_ids" if fixture_ids else "aggregate_only",
        clock=clock,
        attempted=len(seen),
        passed=counts["passed"],
        failed=counts["failed"],
        timed_successes=len(samples),
        median_ms=round(statistics.median(samples), 3) if samples else None,
    )
    if simulator:
        clean["simulator"] = True
    if withheld:
        clean["timing_withheld_groups"] = withheld
    if fixture_ids:
        require(data["args"].get("planner", "fake") in ("fake", "codex-stub"))
        seed = data["args"]["seed"]
        require(type(seed) is int and 0 <= seed <= 2**32 - 1)
        clean.update(seed=seed, failed_fixture_runs=sorted(failures))
    return dict(schema="benchmark-summary-v1", summary=clean, summary_sha256=hashlib.sha256(encoded(clean)).hexdigest())


def derive(source, fixture_ids=False):
    require(source.is_file() and not source.is_symlink() and source.stat().st_size <= 32 * 1024 * 1024)
    with source.open(encoding="utf-8") as src:
        data = json.load(src, object_pairs_hook=unique, parse_constant=finite, parse_float=finite)
    return summary(data, fixture_ids)


def export(source, dest, fixture_ids=False):
    payload = encoded(derive(source, fixture_ids))
    # Create a private file beside its destination. Hard-link publication
    # fails if that name already exists, without following or replacing it.
    with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
        stage = Path(scratch) / "summary.json"
        stage.write_bytes(payload)
        os.link(stage, dest)
    return hashlib.sha256(payload).hexdigest()


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("report", type=Path)
    action = p.add_mutually_exclusive_group(required=True)
    action.add_argument("--out", type=Path)
    action.add_argument("--match", metavar="SUMMARY_SHA256", help="check one candidate locally without writing")
    p.add_argument(
        "--fixture-ids", action="store_true", help="include built-in synthetic speed scenario IDs, runs and seed"
    )
    args = p.parse_args(argv)
    try:
        if args.match is not None:
            require(len(args.match) == 64 and set(args.match) <= set("0123456789abcdef"))
            matches = derive(args.report, args.fixture_ids)["summary_sha256"] == args.match
            print("Summary matches." if matches else "Different summary.")
            return int(not matches)
        digest = export(args.report, args.out, args.fixture_ids)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RecursionError, OverflowError):
        p.error("export refused: check report type, integrity and that the destination is new")
    print(f"One local JSON file created. File SHA-256 {digest}.")
    print("Paths, free text, commands and media omitted. Review counts, timing and any fixture IDs before sharing.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
