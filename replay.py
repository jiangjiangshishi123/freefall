"""Reproduce the Freefall Now row comparison with a trusted local checkout and full Xcode."""

import argparse
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

if not __debug__:
    raise SystemExit("Assertions required.")
cli = argparse.ArgumentParser()
cli.add_argument("repository", type=Path, help="Local Freefall clone with v0.4.0 and the reviewed revision")
cli.add_argument("revision", help="The PR revision, or HEAD when checked out")
options = cli.parse_args()
repo = options.repository.resolve()
kit = Path(__file__).resolve().parent
base_tree = "f5729c998ab13b54760684a442f1f35adc27de1c"
issue_tree = "d3371f598748e4dd18a27b9dd8b6f669bed7b675"
row_test = "app/Tests/FreefallAppTests/NowActionLabelTests.swift"
source = "app/Sources/FreefallApp/PopoverView.swift"
one = "nowDistinguishesPlannedDispatchedAndFailedActions"
filters = [
    "--filter",
    "FreefallAppTests\\.(aRestartedBrainStartsANewRecordForTheSameTaskID|stepsAndClocksIgnoreStaleRecordsFromHistory|olderHistoryFilesStillLoad|taskHistoryRetainsOnlyNewestFinishedRunsWithoutDroppingPendingRuns|anUnfinishedRecordOfAnEarlierSessionCountsTowardTheHistoryLimit|historyFileKeepsTypedTextOnlyAsItsLength|aTitleThatOnlyMentionsATypedValueStaysAsAsked|aRefusedTypeNeverKeepsItsTextHoweverItIsWritten|aRefusedStepStaysRefusedInHistoryAfterARestart|resavingHistoryKeepsRedactedStepsAndTheirMetadata|kindedRedactedMarkersStayStable|alreadyRedactedTypingStepsStayIntactBesideALiveTypedValue|markerLookalikesWithMismatchedTextOrNonASCIIDigitsAreLive|notesAndInstantTitlesScrubLiveValuesThatLookLikeMarkersOrEndInSpace|notesScrubALiveValueInsideAMarker|notesScrubOnlyOriginalTextLongestFirst|notesScrubCanonicalEquivalentsAndPreserveSurroundingScalars|historyRedactsAcceptedAndRejectedTypingLines|bulletAndBacktickTypingLinesScrubNotesStepsAndTitle|callStyleTypingLinesScrubNotesStepsAndTitle|rejectedTypingPayloadsUnescapeQuotesAndEscapes|escapedTypedValuesAreScrubbedFromOtherStepsNotesAndCopyLog|doubleQuotedEscapedBackslashesScrubApostrophesAcrossHistoryAndCopyLog|singleQuotedEscapedBackslashesScrubDoubleQuotesInTypedValue|copyLogScrubsBulletAndCallStyleTypedValues|rejectedNonTypingLinesStayUnchanged|instantTitleRedactsOnceAMatchingStepArrives|repeatedTypedTextScrubsInLinearTime|aRefusedBulletOrCallTypingLineKeepsItsReason|theCurrentTaskIsNeverAStaleActiveRecordOfAnEarlierSession|popoverSuppliesItsOwnSurfaceOverLightAndDarkDesktops|popoverTextContrastAcrossMacAppearances|commandBoxGrowsToFitThenScrollsWithinTheScreenAndShrinks|nowDistinguishesPlannedDispatchedAndFailedActions)\\(",
    "--filter",
    "FreefallAppTests\\.FirstTaskAppTests/",
]
git_env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
git_env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")


def git(*cmd):
    return subprocess.check_output(["git", "-C", repo, *cmd], env=git_env, timeout=90)


assert git("rev-parse", "--verify", "--end-of-options", options.revision + "^{tree}").decode().strip() == issue_tree
assert git("rev-parse", base_tree + "^{tree}").decode().strip() == base_tree
assert git("diff", "--name-only", base_tree, issue_tree).decode().splitlines() == [source, row_test]
rule = """(version 1)
(allow default)
(deny network*)
(deny file-read* file-write* (subpath "/Users") (subpath "/Library/Keychains"))
(deny process-exec (literal "/usr/bin/security") (literal "/usr/bin/open") (literal "/usr/bin/say")
    (literal "/usr/bin/osascript"))
(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc")
    (global-name "com.apple.security.agent") (global-name "com.apple.tccd")
    (global-name "com.apple.tccd.system") (global-name "com.apple.audio.coreaudiod"))"""
frameworks = (
    "AppKit SwiftUI Carbon Security ScreenCaptureKit AVFoundation Speech ApplicationServices "
    "CoreAudio AudioToolbox ServiceManagement"
).split()


def checked(command, directory, env, expected=(0,)):
    result = subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", rule, *command],
        cwd=directory,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=1800,
        text=True,
    )
    if result.returncode not in expected:
        print(result.stdout[-1600:])
        raise SystemExit(result.returncode or 1)
    return result.stdout


def run(app, stage, work):
    current = work / stage
    current.mkdir()
    subprocess.run(["/usr/bin/tar", "-xf", "-"], cwd=current, check=True, input=git("archive", app, "app"))
    if stage == "before":
        (current / row_test).write_bytes(git("show", issue_tree + ":" + row_test))
    frames = current / "frames"
    frames.mkdir()
    home = current / "home"
    home.mkdir()
    environment = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "TMPDIR": str(home) + "/",
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
        "FREEFALL_KEYCHAIN_SERVICE": "ai.freefall.tests.offline-40",
        "SWIFTPM_MODULECACHE_OVERRIDE": str(work / "swift-modules"),
        "CLANG_MODULE_CACHE_PATH": str(work / "clang-modules"),
        "SWIFT_MODULECACHE_PATH": str(work / "swift-modules"),
    }
    scratch = current / "build"
    shutil.copyfile(kit / "Demo.swift", current / "Demo.swift")
    # The enclosing macOS sandbox already covers SwiftPM and all test processes.
    cmd = [
        "/usr/bin/swift",
        "test",
        "--package-path",
        "app",
        "--scratch-path",
        scratch,
        "--disable-sandbox",
        "--disable-automatic-resolution",
        "--jobs",
        "4",
        "--no-parallel",
    ]
    filter_args = ["--filter", one] if stage == "before" else filters
    output = checked(cmd + filter_args, current, environment, (1,) if stage == "before" else (0,))
    if stage == "before":
        assert all(
            t in output
            for t in (
                "planned.label →",
                "sent.label →",
                "refused.label →",
                "failed.label →",
                "unconfirmed.label →",
                "with 23 issues",
            )
        )
    else:
        assert one + "() passed" in output and "Test run with 40 tests" in output
    for line in output.splitlines():
        if re.search(
            r"(?:planned|sent|refused|failed|unconfirmed)\.label →|^.[ ]Test run with|^✔ Test nowDistinguishes", line
        ):
            print(line, flush=True)
    debug = (scratch / "debug").resolve()
    (obj,) = list((debug / "ExecutableModules").glob("FreefallApp-*-testable.o"))
    compiler = [
        "/usr/bin/xcrun",
        "swiftc",
        "-swift-version",
        "5",
        "-parse-as-library",
        "-target",
        "arm64-apple-macos14.0",
        "-Onone",
        "-j",
        "1",
        "-I",
        debug,
        *[k for fw in frameworks for k in ("-framework", fw)],
        "-o",
        current / "Demo",
        current / "Demo.swift",
        obj,
        debug / "FreefallCore.o",
        debug / "FreefallClient.o",
    ]
    checked(compiler, current, environment)
    result = checked([current / "Demo"], current, dict(environment, TICKS="10", BUILD=stage, FRAMES=str(frames)))
    assert result.count("Ask focus=true") == 11
    print(result, end="", flush=True)
    assert len(list(frames.glob("*.pixels"))) == 110
    return frames


with tempfile.TemporaryDirectory(prefix="freefall-now-", dir="/private/tmp") as folder:
    workspace = Path(folder)
    original = run(base_tree, "before", workspace)
    updated = run(issue_tree, "after", workspace)
    for index in range(110):
        filename = f"{index:03d}.pixels"
        assert (original / filename).read_bytes() == (updated / filename).read_bytes()
    print("Pixel-identical native rows 110/110")
