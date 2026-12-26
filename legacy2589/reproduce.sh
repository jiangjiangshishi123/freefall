#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
test -x "$py"
out=$(mktemp -d)
echo "Reproduction folder $out"
cat > "$out/versions.txt" <<'END_versions_txt'
base 67d375713405aab12cea4bc5eadab121d822af71
head 5ac065fc93dec61e47fe2446fd1c858b73bbc0ca
main a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
combined e38e2fd22b741a1b92a0de07d2cad706f41478b8
END_versions_txt
cat > "$out/build.sh" <<'END_build_sh'
#!/bin/sh
set -eu
out=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    case "$label" in
        base|main) filter=typingStillWorksWithTheMicrophoneOff ;;
        head|combined) filter=theChatGPTPlanAndCloudTranscriptionHaveSeparateRequirements ;;
    esac
    result=0
    (cd "$out/$label" && app/scripts/test.sh --jobs 2 --filter "$filter") > "$out/$label-original.log" 2>&1 || result=$?
    printf '%s native exit %s  ' "$label" "$result"
    tail -1 "$out/$label-original.log"
    test "$result" = 0
done
END_build_sh
cat > "$out/typecheck.sh" <<'END_typecheck_sh'
#!/bin/sh
set -eu
out=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    root="$out/$label/app/.build/out/Products/Debug"
    testfile="$out/head/app/Tests/FreefallAppTests/InputReadinessAppTests.swift"
    frameworks="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer/Library/Frameworks"
    rc=0
    xcrun swiftc -swift-version 5 -j1 -typecheck -plugin-path "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing" -target arm64-apple-macos14.0 -F "$frameworks" -I "$root" "$testfile" > "$out/$label-typecheck.log" 2>&1 || rc=$?
    printf '%s test file, typecheck exit %s\n' "$label" "$rc"
    case "$label" in
        head|combined) test "$rc" = 0 ;;
        base|main) grep -q "has no member 'cloudTranscriptionHint'" "$out/$label-typecheck.log"; test "$rc" = 1 ;;
    esac
done
END_typecheck_sh
cat > "$out/compile-probe.sh" <<'END_compile_probe_sh'
#!/bin/sh
set -eu
out=$(cd "$(dirname "$0")" && pwd)
label=$1
root="$out/$label/app/.build/out"
modules="$root/Products/Debug"
obj=$(find "$root/Intermediates.noindex/Freefall.build/Debug" -type d -name 'FreefallApp-*-testable-t.build' | head -1)/Objects-normal/arm64
test -e "$obj/main.o"
xcrun swiftc -swift-version 5 -j1 -parse-as-library -target arm64-apple-macos14.0 -I "$modules" \
    -L "$modules" -lFreefallCore -lFreefallClient "$obj"/*.o \
    -framework AppKit -framework Carbon -framework Security -framework SwiftUI \
    -framework ScreenCaptureKit -framework AVFoundation -framework Speech -framework ApplicationServices \
    "$out/CloudProbe.swift" -o "$out/probe-$label"
END_compile_probe_sh
cat > "$out/run-probe.sh" <<'END_run_probe_sh'
#!/bin/sh
set -e
out=$(cd "$(dirname "$0")" && pwd)
label=$1
case "$label" in
    base) name='BASE   /   67d37571' ;;
    head) name='PR #2589   /   5ac065fc' ;;
    main) name='CURRENT MAIN   /   a85dec96' ;;
    combined) name='MAIN + PR #2589   /   local tree e38e2fd2' ;;
esac
mkdir -p "$out/isolated-home" "$out/$label-frames"
if [ -n "$RECORD" ]; then
    set -- "SNAP_FRAMES=$out/$label-frames"
else
    set --
fi
env -i PATH=/usr/bin:/bin HOME="$out/isolated-home" CFFIXED_USER_HOME="$out/isolated-home" \
    FREEFALL_KEYCHAIN_SERVICE=ai.freefall.offline-2589 \
    SNAP_NAME="$label" SNAP_LABEL="$name" "$@" "$out/probe-$label"
END_run_probe_sh
cat > "$out/verify_config.py" <<'END_verify_config_py'
"""Offline only. Run with HOME pointing at an empty directory and an empty key environment."""
import asyncio
import os
from pathlib import Path
from freefall import cli, config
from freefall.audio import stt, local_speech
from freefall.server.session import voice_stays_local
from freefall.server import session as sessions
from unittest.mock import patch

root=Path.cwd().resolve()
for mod in (cli,config,stt,local_speech,sessions):
    assert Path(mod.__file__).resolve().is_relative_to(root / 'src')
empty = root.parent/'blank.toml'
assert empty.read_bytes() == b''
default = 'openai:gpt-4o-mini-transcribe'

async def check():
    cases = [
        ('chatgpt:default', None, [], 'off'),
        ('chatgpt:default', None, ['OPENAI_API_KEY'], default),
        ('chatgpt:default', 'off', ['OPENAI_API_KEY'], 'off'),
        ('chatgpt:default', 'whisper-local', [], 'whisper-local'),
        ('chatgpt:default', 'whisper:small', [], 'whisper:small'),
        ('chatgpt:default', 'gemini:gemini-3.5-flash-lite', ['GEMINI_API_KEY'], 'gemini:gemini-3.5-flash-lite'),
        ('chatgpt:default', 'gemini:gemini-3.5-flash-lite', ['OPENAI_API_KEY'], 'off'),
        ('deepseek:deepseek-flash', None, ['DEEPSEEK_API_KEY'], 'deepseek:asr'),
        # The upstream Gemini fallback landed after the PR's original base.
        ('gemini:gemini-3.1-flash-lite', None, ['GEMINI_API_KEY'],
         'off' if root.name in {'base','head'} else 'gemini:gemini-3.5-flash-lite'),
    ]
    names = set().union(*(set(keys) for _, _, keys, _ in cases))
    for provider, choice, enabled, want in cases:
        for name in names:
            os.environ.pop(name, None)
        for name in enabled:
            os.environ[name] = 'synthetic-local-flag'
        os.environ['FREEFALL_APP_KEYS'] = ','.join(enabled)
        cfg = config.load_config(path=empty, overrides={'stt':choice}, app_provider=provider)
        assert cfg.provider == provider
        assert cfg.stt == (choice or default)
        notes=cli.serve_notes(cfg)
        assert cfg.stt == want, (provider,choice,cfg.stt,want)
        assert all('synthetic-local-flag' not in n for n in notes)
        local=voice_stays_local(cfg)
        assert local == (choice in ('whisper-local','whisper:small'))
        # Session.create on older revisions starts a provider warm-up.
        # Suppress it in this process. Capture only STT fields in memory.
        messages = []
        async def emit(kind, **payload):
            if kind == 'session.created':
                messages.append((payload['stt'],payload['voice_local']))
        session = sessions.Session(cfg)
        session.emit = emit
        try:
            with patch.object(sessions,'WARM_VENDORS',frozenset()):
                await session.create({'mode':'dry-run','modes':['dry-run']})
            assert messages == [(want,local)]
            if provider == 'chatgpt:default' and choice is None and not enabled:
                pcm = bytes(64)
                with patch.object(local_speech,'downloaded',return_value=None):
                    try:
                        await session.transcribe(pcm)
                    except stt.SpeechOff:
                        pass
                    else:
                        raise AssertionError('Expected a disabled speech backend')
                def fixture_transcriber(spec, cfg):
                    if spec == 'off':
                        return stt.make_stt(spec,cfg)
                    assert spec == 'whisper:small'
                    return stt.FakeSTT('fallback')
                with patch.object(local_speech,'downloaded',return_value='whisper:small'), \
                     patch.object(sessions,'make_stt',fixture_transcriber), patch.object(sessions,'log'):
                    assert await session.transcribe(pcm) == 'fallback'
        finally:
            session.tasks.close()
        blocked = 'not invoked'
        if want == 'off':
            try:
                await stt.make_stt(cfg.stt,cfg).transcribe(b'\0' * 64,24000)
            except stt.SpeechOff:
                blocked = 'SpeechOff'
            else:
                raise AssertionError('Disabled backend accepted audio')
        print(f"{provider} | requested={choice or 'default'} | fixture={','.join(enabled) or 'no key'} | selected={cfg.stt} | local={local} | backend={blocked}")
    print("Session.transcribe: no fallback -> SpeechOff, simulated installed fallback -> transcript")
    print(f"{len(cases)} offline route and session checks passed")
asyncio.run(check())
END_verify_config_py
cat > "$out/verify-trees.py" <<'END_verify_trees_py'
from pathlib import Path
import hashlib, subprocess, sys
root = Path(__file__).resolve().parent
repo = Path(sys.argv[1]).resolve()
for line in (root/'versions.txt').read_text().splitlines():
    label,tree=line.split()
    entries=subprocess.check_output(['git','-C',str(repo),'ls-tree','-z','-r',tree,'--','app','src','protocol','pyproject.toml']).split(b'\0')
    files=0
    for entry in filter(None,entries):
        meta,name=entry.split(b'\t',1)
        mode,kind,blob_id=meta.split()
        assert kind == b'blob'
        path=root/label/name.decode('utf-8')
        raw=path.read_bytes() if not path.is_symlink() else str(path.readlink()).encode('utf-8')
        assert hashlib.sha1(b'blob '+str(len(raw)).encode()+b'\0'+raw).hexdigest()==blob_id.decode(), name
        files+=1
    print(f'{label:8} {tree} {files} tracked files verified')
END_verify_trees_py
cat > "$out/CloudProbe.swift" <<'END_CloudProbe_swift'
import AppKit
import Foundation
import SwiftUI
import FreefallClient
@testable import FreefallCore
@testable import FreefallApp

// Standalone. Link the executable against SwiftPM's testable app objects.
@main
struct CloudProbe {
    struct Scenario {
        let id: String
        let title: String
        let owned: Bool
        let hasKey: Bool
        let reported: String?
        init(_ id: String, _ title: String, _ reported: String?, owned: Bool = true, key: Bool = false) {
            self.id = id; self.title = title; self.owned = owned; self.hasKey = key; self.reported = reported
        }
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let label = env["SNAP_NAME"]!
        let variant = env["SNAP_LABEL"]!
        KeychainStore.service = "ai.freefall.offline-2589-\(UUID().uuidString)"
        let folder = env["SNAP_FRAMES"].map { URL(fileURLWithPath:$0) }
        let scenarios = [
            Scenario("startup","Connecting · local service starts",nil),
            Scenario("no-key","Cloud off · no transcription key","off"),
            Scenario("external","Cloud off · separate service","off",owned:false),
            Scenario("explicit","Cloud off · key already saved","off",key:true),
            Scenario("working","Cloud on · working configuration","openai:gpt-4o-mini-transcribe",key:true),
            Scenario("idle","Before starting the service",nil)
        ]
        let rect = CGRect(x:0,y:0,width:690,height:545)
        let window = NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:.aqua)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView:AnyView(EmptyView()))
        window.contentView = host
        var issues:[String] = []
        var checks = 0
        func check(_ ok:Bool, _ note:String) {
            checks += 1
            if !ok { issues.append(note) }
        }
        var frame = 0
        for scenario in scenarios {
            let suite = "ai.freefall.pr2589.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName:suite)!
            defer { defaults.removePersistentDomain(forName:suite) }
            defaults.set(ChatGPTPlan.providerName,forKey:"provider")
            defaults.set("default",forKey:"model")
            let app = AppState(store:defaults)
            app.autoStartBrain = scenario.owned
            app.brainIsRunning = { scenario.owned }
            app.readPermissions = { .init(screenRecording:true,accessibility:true,microphone:.allowed) }
            var recorded:[InputReadiness.Status] = []
            app.recordReadiness = { recorded.append($0) }
            var keyChecks = 0
            app.keyIsSaved = { _ in keyChecks += 1; return scenario.hasKey }
            app.chatgptSignIn = .chatgpt
            app.consent = Disclosure.Consent(accepted:Set(app.recipients(includeLive:false)).union(["OpenAI"]))
            if let spec = scenario.reported {
                let client = ClientSession(config:SessionConfig())
                app.session = client
                app.wire(client)
                client.events.connected(SessionCreated(session:"fixture",stt:spec,voice_local:false))
                check(app.status == .connected,"\(scenario.id) rejected synthetic session")
            } else {
                app.status = scenario.id == "startup" ? .connecting : .off
            }
            keyChecks = 0
            let note = SpeechRecognitionSection(state:app).note
            let noteLookups = keyChecks
            OBAccessibilityLog.entries = []
            OBAccessibilityLog.recording = true
            let cloud = OnboardingView(state:app).cloudRow
            let measure = NSHostingView(rootView:cloud.environment(\.accessibilityEnabled,true))
            measure.frame=CGRect(x:0,y:0,width:612,height:118)
            measure.layoutSubtreeIfNeeded()
            let tags = OBAccessibilityLog.entries.map(\.label)
            OBAccessibilityLog.recording = false
            let selected = tags.contains("Cloud speech to text: selected")
            let active = tags.contains("Cloud speech to text: in use")
            let typed = app.checkReadiness(for:.typed) == nil
            guard let status = recorded.last else { fatalError("Missing status") }
            let problems = status.problems.joined(separator:",")
            let problemText = problems.isEmpty ? "[]" : "[\(problems)]"
            check(status.modelKey == "not-needed","\(scenario.id) planner was blocked")
            check(typed,"\(scenario.id) typed preflight blocked")
            check(problems == (scenario.reported == "off" ? "cloud-speech-off" : "")," \(scenario.id) readiness flag")
            check(scenario.id == "working" ? active : selected,"\(scenario.id) cloud row status")
            switch scenario.id {
            case "startup":
                check(note == "Checking cloud transcription settings…","startup note")
                check(noteLookups == 0,"startup requested key lookup")
            case "no-key": check(note.contains("Cloud speech is off") && note.contains("OpenAI API"),"missing key note")
            case "external": check(note.contains("connected brain") && !note.contains("OpenAI API"),"external note")
            case "explicit": check(note.contains("Cloud speech is off") && !note.contains("OpenAI API"),"off does not imply no key")
            case "working": check(note.contains("Your voice goes to a cloud service"),"working cloud changed")
            default: check(note.contains("Default cloud transcription needs an OpenAI API key"),"idle hint")
            }
            let tag = selected ? "Selected" : active ? "In use" : "unknown"
            print("CASE \(scenario.id) | row=\(tag) | problems=\(problemText) | model-key=\(status.modelKey) | typed=\(typed) | lookups=\(noteLookups)")
            print("NOTE \(scenario.id) | \(note)")
            guard let folder, scenario.id != "idle" else { continue }
            let accent = (label == "main" || label == "base") ? Color(red:0.69,green:0.22,blue:0.06) : Color(red:0,green:0.41,blue:0.29)
            let phase = scenarios.firstIndex(where: { $0.id == scenario.id })! + 1
            let page = VStack(alignment:.leading,spacing:10) {
                Text(variant).font(.system(size:16,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                Text(scenario.title).font(.system(size:24,weight:.semibold))
                Text("ChatGPT plan  ·  \(phase)/5  ·  stt = \(scenario.reported ?? "pending")")
                    .font(.system(size:15,weight:.regular,design:.monospaced)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.secondary)
                Text("Onboarding   /   Cloud row").font(.system(size:16,weight:.medium,design:.monospaced)).foregroundStyle(accent)
                cloud.frame(width:610).frame(maxWidth:.infinity).frame(height:94).background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                Text("Settings → Voice   /   speech recognition note").font(.system(size:16,weight:.medium,design:.monospaced)).foregroundStyle(accent)
                Text(note).font(.system(size:17)).lineSpacing(3).padding(.horizontal,15).frame(maxWidth:.infinity,alignment:.leading).frame(height:91)
                    .background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                Text("Readiness   /   captured in memory").font(.system(size:16,weight:.medium,design:.monospaced)).foregroundStyle(accent)
                Text("problems  \(problemText)\nmodel key  \(status.modelKey)    ·    typed preflight  \(typed ? "allowed" : "blocked")")
                    .font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(5).padding(.horizontal,15)
                    .frame(maxWidth:.infinity,alignment:.leading).frame(height:74).background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                Text("macOS 26.7.3  /  M5  /  synthetic session, no microphone")
                    .font(.system(size:14,weight:.regular,design:.monospaced)).foregroundStyle(.secondary)
            }.padding(23).frame(width:690,height:545,alignment:.topLeading)
                .background(Color(red:0.95,green:0.96,blue:0.975)).environment(\.colorScheme,.light)
            host.rootView = AnyView(page)
            host.frame = rect
            let clock = ContinuousClock()
            let start = clock.now
            for tick in 0..<9 {
                host.layoutSubtreeIfNeeded()
                let bitmap = host.bitmapImageRepForCachingDisplay(in:rect)!
                host.cacheDisplay(in:rect,to:bitmap)
                try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(String(format:"%03d.png",frame)))
                frame += 1
                try await clock.sleep(until:start.advanced(by:.milliseconds((tick+1)*1000/3)))
            }
        }
        for issue in issues { print("FAIL \(issue)") }
        print("RESULT \(label): \(checks - issues.count)/\(checks) checks passed, \(issues.count) failed")
        if !issues.isEmpty { exit(1) }
    }
}
END_CloudProbe_swift
base=$(awk '$1=="base" {print $2}' "$out/versions.txt")
head=$(awk '$1=="head" {print $2}' "$out/versions.txt")
main=$(awk '$1=="main" {print $2}' "$out/versions.txt")
combined=$(awk '$1=="combined" {print $2}' "$out/versions.txt")
test "$(git merge-base "$main" "$head")" = "$base"
test "$(git merge-tree --write-tree "$main" "$head")" = "$combined"
mkdir -p "$out/isolated-home"
: > "$out/blank.toml"
while read -r label tree; do
    mkdir -p "$out/$label"
    git archive "$tree" app src protocol pyproject.toml | tar -xf - -C "$out/$label"
done < "$out/versions.txt"
cd "$out"
"$py" verify-trees.py "$repo"
for label in base head main combined; do
    (cd "$label"; env -i PATH=/usr/bin:/bin HOME="$out/isolated-home" PYTHONPATH="$PWD/src" PYTHONDONTWRITEBYTECODE=1 "$py" "$out/verify_config.py") > "$label-routes.log" 2>&1
    head -3 "$label-routes.log"
    tail -1 "$label-routes.log"
    sh build.sh "$label"
    (cd "$label" && app/scripts/test.sh --jobs 2 --skip-build --filter FreefallAppTests) > "$label-app.log" 2>&1
    tail -1 "$label-app.log"
    (cd "$label" && app/scripts/test.sh --jobs 2 --skip-build --filter OnDeviceSpeechTests) > "$label-fallback.log" 2>&1
    tail -1 "$label-fallback.log"
    sh typecheck.sh "$label"
    if test -s "$label-typecheck.log"; then grep -m1 "has no member 'cloudTranscriptionHint'" "$label-typecheck.log" || true; fi
    sh compile-probe.sh "$label"
    result=0
    sh run-probe.sh "$label" > "$label-behavior.log" 2>&1 || result=$?
    grep -E '^CASE no-key|^NOTE no-key|^RESULT ' "$label-behavior.log"
    case "$label" in
        base|main) test "$result" = 1 ;;
        head|combined) test "$result" = 0 ;;
    esac
done
"$py" verify-trees.py "$repo"
