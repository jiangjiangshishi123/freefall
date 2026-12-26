#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
main=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=21f70ee7ef4e76c234d8fe53dda41aa3859ee3bc
base=67d375713405aab12cea4bc5eadab121d822af71
combined=3185b8f8962e1684fb614a8b6b235c47e716064d
test "$(git merge-base "$main" "$head")" = "$base"
test "$(git merge-tree --write-tree "$main" "$head")" = "$combined"
git diff --check "$main" "$combined"
git diff --stat "$main" "$combined"
root=$(mktemp -d)
echo "Account checks in $root"
for label in main combined base head; do
    case "$label" in
        base) sha=$base ;;
        head) sha=$head ;;
        main) sha=$main ;;
        combined) sha=$combined ;;
    esac
    mkdir -p "$root/trees/$label"
    git archive "$sha" app | tar -xf - -C "$root/trees/$label"
done
for label in head combined; do
    tests="$root/trees/$label/app/Tests"
    sed -n '/^@Test func aReadyAccountIsActionableBeforeOtherChecksFinish()/,/^}/p' "$tests/FreefallAppTests/OnboardingAccessibilityTests.swift" > "$root/$label-ready"
    sed -n '/^@Test func aMissingCLIReportsWhileAnotherCheckIsStillPending()/,/^}/p' "$tests/FreefallCoreTests/AgentAccountsTests.swift" > "$root/$label-pending"
done
for testname in ready pending; do
    test -s "$root/head-$testname"
    cmp "$root/head-$testname" "$root/combined-$testname"
done
cat > "$root/modules.sh" <<'END_modules_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
label=$1
trees=$2
src="$trees/$label/app/Sources"
lib="$root/$label-build"
mkdir -p "$lib"
for name in FreefallCore FreefallClient FreefallApp; do
    if [ ! -s "$lib/$name.o" ]; then
        set -- "$src/$name/"*.swift
        if [ "$name" = FreefallClient ]; then set -- "$@" "$src/FreefallClient/UI/"*.swift; fi
        if [ "$name" = FreefallApp ]; then set -- -Xfrontend -entry-point-function-name -Xfrontend FreefallApp_main "$@"
        else set -- -parse-as-library "$@"
        fi
        xcrun swiftc -swift-version 5 -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
            -module-name "$name" -I "$lib" -enable-testing -emit-module -emit-module-path "$lib/$name.swiftmodule" \
            -emit-object -o "$lib/$name.o" "$@" > "$lib/$name-compile.log" 2>&1 || { tail -n35 "$lib/$name-compile.log"; exit 1; }
    fi
    test -s "$lib/$name.swiftmodule"
    ls -lh "$lib/$name.o"
done
xcrun nm "$lib/FreefallApp.o" | grep -q ' T _FreefallApp_main$'
END_modules_sh
cat > "$root/main-runner.swift" <<'END_main_runner_swift'
import Testing
@testable import FreefallApp
@main struct RunTests {
    @MainActor static func main() async {
        HistoryStore.enabled = false
        await Testing.__swiftPMEntryPoint() as Never
    }
}
END_main_runner_swift
cat > "$root/Neutral.swift" <<'END_Neutral_swift'
import Testing
import FreefallCore
@testable import FreefallApp

// Common presentation assertions with the same public state on all four snapshots.
@MainActor @Test func mixedStatusesKeepTheReadyPlanVisible() async {
    let state = onboardingState()
    state.agentAccounts = [.codex: .signedIn, .claude: .checking, .antigravity: .signedOut]
    state.chatgptSignIn = .chatgpt
    let labels = await spoken(.agent, state).map(\.label)
    #expect(labels.contains("Use ChatGPT"))
    #expect(labels.contains("Looking for agents signed in on this Mac"))
    #expect(!labels.contains("No signed-in agent found on this Mac. Set one up below."))
    state.agentAccounts[.claude] = .timedOut
    let done = await spoken(.agent, state).map(\.label)
    #expect(done.contains("Use ChatGPT"))
    #expect(!done.contains("Looking for agents signed in on this Mac"))
}
END_Neutral_swift
cat > "$root/link.sh" <<'END_link_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
label=$1
action=$2
own="$root/$label-build"
tests="$root/trees/$label/app/Tests"
set -- "$own/FreefallApp.o" "$own/FreefallCore.o" "$own/FreefallClient.o"
case "$action" in
    tests) set -- "$@" "$root/main-runner.swift" "$root/Neutral.swift" "$tests/FreefallAppTests/OnboardingAccessibilityTests.swift" \
           "$tests/FreefallCoreTests/AgentAccountsTests.swift" "$tests/FreefallCoreTests/ChatGPTPlanTests.swift" "$tests/FreefallCoreTests/ChatGPTSignInTests.swift" ;;
    demo) set -- "$@" "$root/Demo.swift" ;;
    *) exit 2 ;;
esac
platform=$(xcrun --sdk macosx --show-sdk-platform-path)
fw="$platform/Developer/Library/Frameworks"
plugins="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -target arm64-apple-macos14.0 -module-name Probe \
  -I "$own" -F "$fw" -Xlinker -rpath -Xlinker "$fw" -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -plugin-path "$plugins" -framework AppKit -framework SwiftUI -framework Carbon -framework Security \
  -framework ScreenCaptureKit -framework AVFoundation -framework Speech -framework ApplicationServices \
  -framework CoreAudio -framework AudioToolbox -framework ServiceManagement \
  -o "$own/$action" "$@"
END_link_sh
cat > "$root/check.sh" <<'END_check_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    sh "$root/link.sh" "$label" tests > "$root/$label-tests-build.log" 2>&1 || { tail -n28 "$root/$label-tests-build.log"; exit 1; }
    home=$(mktemp -d "$root/test-home.XXXXXXXX")
    for scope in redgreen tests; do
        set -- --no-parallel
        if [ "$scope" = redgreen ]; then
            set -- "$@" --filter mixedStatusesKeepTheReadyPlanVisible
        else
            set -- "$@" --skip mixedStatusesKeepTheReadyPlanVisible
        fi
        ret=0
        env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.account-tests \
            "$root/$label-build/tests" "$@" > "$root/$label-$scope.log" 2>&1 || ret=$?
        echo "$label $scope exit $ret"
        grep -E '^✘ Test run|^✔ Test run|^✔ Test (aMissingCLIReports|aReadyAccountIsActionable|mixedStatusesKeep)|^✘ Test .+(failed after|recorded an issue)' "$root/$label-$scope.log" | tail -n10
        case "$label/$scope" in
            base/redgreen|main/redgreen) test "$ret" = 1 && grep -Fq 'Use ChatGPT' "$root/$label-$scope.log" || exit 1 ;;
            *) test "$ret" = 0 ;;
        esac
    done
done
END_check_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallCore
@testable import FreefallClient

private final class NoLoginItem: LoginItemService {
    var state: LoginItemState { .off }
    func register() throws { preconditionFailure() }
    func unregister() throws { preconditionFailure() }
}
private struct NoDevices: AudioInputListing {
    func inputDevices() -> [AudioInputDevice] { preconditionFailure() }
}

private struct SectionOnly: View {
    @ObservedObject var state: AppState
    var body: some View {
        OnboardingView(state: state).signedInSection
            .padding(16).frame(width: 572, height: 242, alignment: .topLeading)
            .background(OB.surface)
    }
}

@main struct Demo {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        func check(_ ok: Bool, _ line: Int = #line) {
            if !ok { print("Fixture check failed on line", line); exit(1) }
        }
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let path = home + "/.local/bin"
        let folder = URL(fileURLWithPath: env["FRAMES"]!)
        let ticks = Int(env["TICKS"]!)!
        let title = env["LABEL"]!
        let changed = env["RESULTS"] == "progressive"
        let clock = ContinuousClock()
        check(home == env["HOME"] && home == env["CFFIXED_USER_HOME"])
        check(home.contains("/ff-fake-home.") && env["FREEFALL_CODEX_BIN"] == path + "/codex")
        check(ChatGPTPlan.candidateDirectories(home: home).first == path)
        func preflight() {
            for cli in AgentCLI.allCases {
                let file = path + "/" + cli.binary
                check((file as NSString).resolvingSymlinksInPath == file)
                check(ChatGPTPlan.trustedExecutable(file))
                let explicit = cli.explicitVariable.flatMap { env[$0] }
                let first = AgentAccounts.find(cli, path: env["PATH"], home: home, explicit: explicit,
                                               isTrusted: { $0 == file && ChatGPTPlan.trustedExecutable($0) })
                check(first == file)
            }
        }
        preflight()
        print("Isolated home. All three trusted fixture scripts resolve first.")
        _ = NSApplication.shared
        HistoryStore.enabled = false
        KeychainStore.service = "ai.freefall.accounts.\(UUID())"
        let suite = "ai.freefall.accounts.\(UUID())"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        store.set("OpenAI", forKey:"provider")
        let state = AppState(store: store, loginItem: LaunchAtLogin(service:NoLoginItem()), microphones: NoDevices())
        state.keyIsSaved = { _ in false }
        state.savedKeyAccounts = { [] }
        state.brainKeys = { _ in [:] }
        state.brainIsRunning = { false }
        state.ensureBrain = { _, _ in preconditionFailure("No brain connection") }
        state.readPermissions = { .init(screenRecording:false, accessibility:false, microphone:.denied) }
        state.shortcutsChanged = { preconditionFailure("No shortcuts") }
        var started = 0
        var cancelled = 0
        state.findCodex = { CodexLaunch(codex:path + "/codex", env:[:], home:home) }
        state.runCodexLogin = { _, _, done in
            started += 1
            return { cancelled += 1; done(15, false) }
        }
        state.checkCodexSignIn = { [weak state] done in state?.chatgptSignIn = .signedOut; done() }
        let host = NSHostingView(rootView: SectionOnly(state:state)
            .environment(\.colorScheme,.light).environment(\.accessibilityEnabled,true))
        let window = NSWindow(contentRect:CGRect(x:0,y:0,width:572,height:242),
                              styleMask:.borderless,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:.aqua)
        window.contentView = host
        defer { window.orderOut(nil) }
        let rect = CGRect(x:0,y:0,width:620,height:460)
        let notes = NSHostingView(rootView: AnyView(EmptyView()))
        let card = NSWindow(contentRect:rect, styleMask:.borderless, backing:.buffered, defer:false)
        card.appearance = NSAppearance(named:.aqua)
        card.contentView = notes
        defer { card.orderOut(nil) }
        func button(_ name:String) -> AnyObject? {
            func match(_ item:AnyObject) -> AnyObject? {
                if item.accessibilityRole?() == .button && item.accessibilityLabel?() == name { return item }
                for child in item.accessibilityChildren?() ?? [] {
                    if let next = match(child as AnyObject) { return next }
                }
                return nil
            }
            return match(host)
        }
        func settle(_ count:Int = 3) async throws {
            for _ in 0..<count {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(18))
            }
        }
        func waitFor(_ active: () -> Bool) async throws {
            let limit = clock.now.advanced(by:.seconds(2))
            while !active() && clock.now < limit { try await settle(1) }
            check(active())
            try await settle(5)
        }
        func has(_ name:String) -> Bool { fm.fileExists(atPath:home + "/" + name) }
        func signal(_ name:String) throws {
            try Data().write(to:URL(fileURLWithPath:home + "/" + name))
        }
        func startProbe(signedIn:Bool) async throws {
            for f in ["release","held","codex-done","agy-done","codex-out","finished"] where has(f) {
                try fm.removeItem(atPath:home + "/" + f)
            }
            if !signedIn { try signal("codex-out") }
            preflight()
            state.checkAgentAccounts()
            try await waitFor { has("codex-done") && has("agy-done") && has("held") }
            if changed { try await waitFor { state.agentAccounts[.codex] != .checking } }
            check(state.agentAccounts[.claude] == .checking && !has("finished"))
            check(state.agentAccounts[.codex] == (changed ? (signedIn ? .signedIn : .signedOut) : .checking))
            check(state.chatgptSignIn == (changed ? (signedIn ? .chatgpt : .signedOut) : .unchecked))
        }
        func finishProbe() async throws {
            check(!has("finished") && state.agentAccounts[.claude] == .checking)
            try signal("release")
            try await waitFor { has("finished") && state.agentAccounts[.claude] == .signedOut }
            check(state.agentAccounts[.antigravity] == .signedOut)
        }
        func press(_ name:String) async throws {
            check(["Use ChatGPT","Sign in with ChatGPT","Cancel"].contains(name))
            check(button(name)?.accessibilityPerformPress?() == true)
            try await settle()
        }
        func snapshot(_ index:Int, _ heading:String, _ detail:String) async throws {
            let use = button("Use ChatGPT") != nil
            let signIn = button("Sign in with ChatGPT") != nil
            let cancel = button("Cancel") != nil
            let held = !has("release")
            let progress = state.agentAccounts[.claude] == .checking
            let codex = String(describing:state.agentAccounts[.codex]!)
            let plan = state.useChatGPTPlan
            let line = "Codex    \(codex)      Claude    \(held ? "held" : "finished")"
            check(held == progress)
            print("STEP \(index+1) | held=\(held) | codex=\(codex) | use=\(use) | selected=\(plan) | signIn=\(signIn) | cancel=\(cancel) | starts=\(started) | cancellations=\(cancelled)")
            let color = changed ? Color(red:0,green:0.39,blue:0.27) : Color(red:0.69,green:0.23,blue:0.06)
            let start = clock.now
            for tick in 0..<ticks {
                check(!window.isVisible && !card.isVisible && state.session == nil)
                check((state.agentAccounts[.claude] == .checking) == held)
                host.layoutSubtreeIfNeeded()
                let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
                host.cacheDisplay(in:host.bounds, to:bitmap)
                let image = NSImage(size:host.bounds.size)
                image.addRepresentation(bitmap)
                let scene = VStack(alignment:.leading,spacing:10) {
                    Text(title).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(color)
                    Text(heading).font(.system(size:25,weight:.semibold))
                    Text(detail).font(.system(size:17,weight:.medium))
                    Image(nsImage:image).frame(width:572,height:242)
                        .clipShape(RoundedRectangle(cornerRadius:12))
                        .overlay(RoundedRectangle(cornerRadius:12).stroke(.gray.opacity(0.2)))
                    Text(line).font(.system(size:16,weight:.semibold,design:.monospaced)).foregroundStyle(color)
                    Spacer(minLength:0)
                    Text("Native Mac controls    •    Fake status scripts    •    Simulated login")
                        .font(.system(size:15)).foregroundStyle(.secondary)
                }.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                notes.rootView = AnyView(scene)
                notes.frame = rect
                notes.layoutSubtreeIfNeeded()
                let result = notes.bitmapImageRepForCachingDisplay(in:rect)!
                notes.cacheDisplay(in:rect,to:result)
                let file = folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try result.representation(using:.png,properties:[:])!.write(to:file)
                if ticks > 1 { try await clock.sleep(until:start.advanced(by:.milliseconds(160*(tick+1)))) }
            }
        }
        try await settle()
        try await startProbe(signedIn:true)
        try await snapshot(0,"Codex reports a signed-in plan",
                           changed ? "Use ChatGPT is available during the other check." : "The account list still has no plan to select.")
        check((button("Use ChatGPT") != nil) == changed && !state.useChatGPTPlan)
        if changed { try await press("Use ChatGPT") }
        check(state.useChatGPTPlan == changed)
        try await snapshot(1,"Choose the plan before release",
                           changed ? "The native button selects the ChatGPT plan." : "The button remains unavailable.")
        try await finishProbe()
        check(state.agentAccounts[.codex] == .signedIn && state.chatgptSignIn == .chatgpt)
        check((button("Use ChatGPT") != nil) == !changed && state.useChatGPTPlan == changed)
        try await snapshot(2,"The last check finishes",
                           changed ? "The selected plan stays selected." : "Use ChatGPT appears for the first time.")
        state.provider = "OpenAI"
        state.chatgptSignIn = .unchecked
        try await startProbe(signedIn:false)
        check((button("Sign in with ChatGPT") != nil) == changed)
        try await snapshot(3,"A fresh scan finds Codex signed out",
                           changed ? "The sign-in button is ready. The list is still checking." : "Sign-in is unavailable while Claude is checking.")
        if changed { try await press("Sign in with ChatGPT") }
        check((button("Cancel") != nil) == changed && started == (changed ? 1 : 0))
        try await snapshot(4,"Start a simulated sign-in",
                           changed ? "Cancel is available while the fake login is active." : "There is still no sign-in action.")
        if changed { try await press("Cancel") }
        check(cancelled == (changed ? 1 : 0) && button("Cancel") == nil)
        check((button("Try again") != nil) == changed)
        try await snapshot(5,"Cancel before the last result",
                           changed ? "The cancellation callback runs exactly once." : "No login has started.")
        try await finishProbe()
        check(state.agentAccounts[.codex] == .signedOut && !state.useChatGPTPlan)
        check((button("Sign in with ChatGPT") != nil) == !changed)
        try await snapshot(6,"Every status is now known",
                           changed ? "The empty result and retry action are now visible." : "The sign-in action finally appears.")
    }
}
END_Demo_swift
cat > "$root/record.sh" <<'END_record_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    case "$label" in
        main) title="MAIN    /    97ea463f"; results=batch ;;
        combined) title="MAIN + PR #2683    /    3185b8f8"; results=progressive ;;
        base) title="ORIGINAL BASE    /    67d37571"; results=batch ;;
        head) title="PR #2683    /    21f70ee7"; results=progressive ;;
        *) exit 2 ;;
    esac
    ticks=$(printenv TICKS || echo 5)
    frames="$root/$label-frames"
    if [ "$ticks" = 1 ]; then frames="$root/$label-preview"; fi
    mkdir -p "$frames"
    if [ ! -s "$root/$label-build/demo" ] || [ "$root/Demo.swift" -nt "$root/$label-build/demo" ]; then
        sh "$root/link.sh" "$label" demo > "$root/$label-demobuild.log" 2>&1 || { tail -n30 "$root/$label-demobuild.log"; exit 1; }
    fi
    home=$(mktemp -d "$root/ff-fake-home.XXXXXXXX")
    bin="$home/.local/bin"
    mkdir -p "$bin"
    cat > "$bin/codex" <<'SCRIPT'
#!/bin/sh
[ "$1" = warm ] && exit 0
[ "$1 $2" = 'login status' ] || exit 9
if [ -f "$HOME/codex-out" ]; then
   echo 'Not logged in'
   : > "$HOME/codex-done"
   exit 1
fi
echo 'Logged in using ChatGPT'
: > "$HOME/codex-done"
SCRIPT
    cat > "$bin/claude" <<'SCRIPT'
#!/bin/sh
[ "$1" = warm ] && exit 0
[ "$1 $2" = 'auth status' ] || exit 9
: > "$HOME/held"
while [ ! -f "$HOME/release" ]; do /bin/sleep 0.04; done
echo '{"loggedIn":false}'
: > "$HOME/finished"
SCRIPT
    cat > "$bin/agy" <<'SCRIPT'
#!/bin/sh
[ "$1" = warm ] && exit 0
[ "$1 $2" = 'login --status' ] || exit 9
: > "$HOME/agy-done"
exit 1
SCRIPT
    chmod 700 "$bin" "$bin/codex" "$bin/claude" "$bin/agy"
    for fixture in codex claude agy; do env -i HOME="$home" PATH=/usr/bin:/bin "$bin/$fixture" warm; done
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_CODEX_BIN="$bin/codex" \
        FREEFALL_KEYCHAIN_SERVICE=ai.freefall.fixture LABEL="$title" RESULTS="$results" FRAMES="$frames" TICKS="$ticks" \
        "$root/$label-build/demo" > "$root/$label-demo.log" 2>&1 || { tail -n20 "$root/$label-demo.log"; exit 1; }
    grep -E '^(Isolated|STEP)' "$root/$label-demo.log"
done
END_record_sh
cat > "$root/Transcript.swift" <<'END_Transcript_swift'
import AppKit
import SwiftUI

func line(_ file: String, _ term: String) throws -> String {
    let data = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n")
    guard let hit = data.first(where: { $0.contains(term) && !$0.contains("/Users/") }) else {
        throw NSError(domain: term, code: 1)
    }
    return String(hit)
}
let before = [
    try line("main-redgreen.log", "Expectation failed:"),
    try line("main-redgreen.log", "✘ Test run with"),
    try line("main-tests.log", "✔ Test run with")
]
let after = [
    try line("combined-redgreen.log", "✔ Test mixedStatusesKeepTheReadyPlanVisible() passed"),
    try line("combined-tests.log", "✔ Test aReadyAccountIsActionableBeforeOtherChecksFinish() passed"),
    try line("combined-tests.log", "✔ Test aMissingCLIReportsWhileAnotherCheckIsStillPending() passed"),
    try line("combined-tests.log", "✔ Test run with")
]
let original = [
    try line("base-redgreen.log", "✘ Test run with"),
    try line("head-redgreen.log", "✔ Test run with")
]
let rect = CGRect(x: 0, y: 0, width: 1240, height: 460)
_ = NSApplication.shared
let page = VStack(alignment: .leading, spacing: 8) {
    Text("Freefall #2683    /    A ready plan stays available during another check")
        .font(.system(size: 26, weight: .semibold))
    Text("Main 97ea463f    /    Shared assertion, then repository tests")
        .font(.system(size: 18, weight: .semibold)).foregroundStyle(Color(red: 1, green: 0.68, blue: 0.54))
    Text(before.joined(separator: "\n")).font(.system(size: 16, weight: .medium, design: .monospaced)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    Divider().background(.gray)
    Text("Main + PR #2683    /    Local merge tree 3185b8f8")
        .font(.system(size: 18, weight: .semibold)).foregroundStyle(Color(red: 0.40, green: 0.89, blue: 0.67))
    Text(after.joined(separator: "\n")).font(.system(size: 16, weight: .medium, design: .monospaced)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    Divider().background(.gray)
    Text("Same assertion on the original base 67d37571 and PR head 21f70ee7")
        .font(.system(size: 18, weight: .semibold)).foregroundStyle(Color(red: 0.63, green: 0.78, blue: 1.00))
    Text(original.joined(separator: "\n")).font(.system(size: 16, weight: .medium, design: .monospaced)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    Spacer()
    Text("macOS 26.7.3   /   Apple M5   /   Swift 6.4.2   /   Offscreen native controls   /   Playback slowed for reading")
        .font(.system(size: 16, weight: .medium, design: .monospaced)).foregroundStyle(.gray)
}.padding(24).frame(width: rect.width, height: rect.height, alignment: .topLeading)
    .foregroundStyle(Color.white).background(Color(red: 0.067, green: 0.101, blue: 0.152))
let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
let host = NSHostingView(rootView: page)
window.contentView = host
host.frame = rect
host.layoutSubtreeIfNeeded()
let rep = host.bitmapImageRepForCachingDisplay(in: rect)!
host.cacheDisplay(in: rect, to: rep)
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "TestTranscript.png"))
window.orderOut(nil)
END_Transcript_swift
cat > "$root/render.sh" <<'END_render_sh'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
for folder in main combined base head; do
    test "$(find "$folder-frames" -name '*.png' | wc -l | tr -d ' ')" = 35
done
cmp main-demo.log base-demo.log
cmp head-demo.log combined-demo.log
xcrun swift -swift-version 6 Transcript.swift
ffmpeg -hide_banner -y -filter_complex_threads 1 \
  -threads 1 -framerate 5/2 -i 'main-frames/%03d.png' -threads 1 -framerate 5/2 -i 'combined-frames/%03d.png' \
  -threads 1 -framerate 5/2 -i 'base-frames/%03d.png' -threads 1 -framerate 5/2 -i 'head-frames/%03d.png' \
  -threads 1 -loop 1 -framerate 5/2 -t 8 -i 'TestTranscript.png' \
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:712:flags=lanczos,format=rgb24,setsar=1[a];[2:v][3:v]hstack=inputs=2,select=between(n\,0\,9)+between(n\,25\,29),setpts=N/(2.5*TB),scale=1920:712:flags=lanczos,format=rgb24,setsar=1[b];[4:v]scale=1920:712:flags=lanczos,format=rgb24,setsar=1[c];[a][b][c]concat=n=3:v=1:a=0,fps=10,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an \
  demo.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json demo.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i demo.mp4 -f null -
ffmpeg -hide_banner -threads 1 -filter_threads 1 -v error -y -i demo.mp4 -vf 'select=eq(n\,8)+eq(n\,28)+eq(n\,48)+eq(n\,68)+eq(n\,88)+eq(n\,108)+eq(n\,128)+eq(n\,148)+eq(n\,168)+eq(n\,188)+eq(n\,214)+eq(n\,268),scale=880:-1,tile=2x6' -frames:v 1 preview.png
shasum -a 256 demo.mp4
cat encoding.json
END_render_sh
cd "$root"
for label in main combined base head; do
    sh modules.sh "$label" "$root/trees"
    sh check.sh "$label"
done
TICKS=5 sh record.sh main combined base head
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then
    sh render.sh
fi
