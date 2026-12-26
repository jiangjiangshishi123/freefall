#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
base=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=4c509ff518224283444910e9f903f574c6a1ae9a
root=$(mktemp -d)
echo "Reproduction folder $root"
mkdir -p "$root/latest" "$root/after" "$root/tests" "$root/isolated-home" "$root/before-build" "$root/after-build" "$root/before/app/Sources/FreefallApp"
git archive "$base" app | tar -xf - -C "$root/latest"
git archive "$head" app | tar -xf - -C "$root/after"
cp "$root/latest/app/Sources/FreefallApp/SettingsView.swift" "$root/before/app/Sources/FreefallApp/"
for target in FreefallCore FreefallClient; do
    diff -qr "$root/latest/app/Sources/$target" "$root/after/app/Sources/$target"
done
cp "$root/after/app/Tests/FreefallAppTests/AskFieldFocusTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/AskReturnsFocusTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallCoreTests/CommandBoxTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/CommandPanelFitTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallCoreTests/ModelChoiceTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/OnboardingAccessibilityTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/PopoverLayoutTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/SettingsDestinationTests.swift" "$root/tests/"
cp "$root/after/app/Tests/FreefallAppTests/SettingsNavigationTests.swift" "$root/tests/"
cat > "$root/base-build.sh" <<'END_base_build_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
src="$root/latest/app/Sources"
lib="$root/latest-libs"
mkdir -p "$lib" "$root/isolated-home"
for name in FreefallCore FreefallClient; do
    if [ ! -s "$lib/$name.o" ]; then
        set -- "$src/$name/"*.swift
        if [ "$name" = FreefallClient ]; then set -- "$@" "$src/FreefallClient/UI/"*.swift; fi
        xcrun swiftc -swift-version 5 -parse-as-library -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
            -module-name "$name" -I "$lib" -enable-testing -emit-module -emit-module-path "$lib/$name.swiftmodule" \
            -emit-object -o "$lib/$name.o" "$@" > "$root/$name-compile.log" 2>&1 || { tail -n35 "$root/$name-compile.log"; exit 1; }
    fi
    test -s "$lib/$name.swiftmodule"
    ls -lh "$lib/$name.o"
done
for label in latest; do
    own="$root/$label-build"
    mkdir -p "$own"
    if [ ! -s "$own/FreefallApp.o" ]; then
        xcrun swiftc -swift-version 5 -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
            -Xfrontend -entry-point-function-name -Xfrontend FreefallApp_main -module-name FreefallApp \
            -enable-testing -emit-module -emit-module-path "$own/FreefallApp.swiftmodule" -emit-object \
            -o "$own/FreefallApp.o" -I "$lib" "$root/$label/app/Sources/FreefallApp/"*.swift > "$root/$label-compile.log" 2>&1 || { tail -n35 "$root/$label-compile.log"; exit 1; }
    fi
    xcrun nm "$own/FreefallApp.o" | grep -q ' T _FreefallApp_main$'
    ls -lh "$own/FreefallApp.o"
done
END_base_build_sh
cat > "$root/main-runner.swift" <<'END_main_runner_swift'
import Testing
@main struct RunTests {
    static func main() async {
        await Testing.__swiftPMEntryPoint() as Never
    }
}
END_main_runner_swift
cat > "$root/compile.sh" <<'END_compile_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root"
own="$root/after-build"
lib="$latest/latest-libs"
mkdir -p "$own" "$root/isolated-home"
xcrun swiftc -swift-version 5 -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
    -Xfrontend -entry-point-function-name -Xfrontend FreefallApp_main -module-name FreefallApp \
    -enable-testing -emit-module -emit-module-path "$own/FreefallApp.swiftmodule" -emit-object \
    -o "$own/FreefallApp.o" -I "$lib" "$root/after/app/Sources/FreefallApp/"*.swift
xcrun nm "$own/FreefallApp.o" | grep -q ' T _FreefallApp_main$'
END_compile_sh
cat > "$root/link.sh" <<'END_link_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root"
label=$1
action=$2
out="$root/$label-build"
mkdir -p "$out" "$root/isolated-home"
libs="$latest/latest-libs"
case "$label" in
    before) own="$latest/latest-build" ;;
    after) own="$root/after-build" ;;
    *) exit 2 ;;
esac
set -- "$own/FreefallApp.o" "$libs/FreefallCore.o" "$libs/FreefallClient.o"
case "$action" in
    red) set -- "$@" "$root/main-runner.swift" "$root/tests/OnboardingAccessibilityTests.swift" "$root/tests/SettingsDestinationTests.swift" ;;
    tests) set -- "$@" "$root/main-runner.swift" "$root/tests/"*.swift ;;
    demo) set -- "$@" "$root/Demo.swift" "$out/FixtureSettings.swift"
        if [ "$label" = after ]; then set -- "$@" -D CHANGED; fi ;;
    *) exit 2 ;;
esac
platform=$(xcrun --sdk macosx --show-sdk-platform-path)
fw="$platform/Developer/Library/Frameworks"
plugins="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -target arm64-apple-macos14.0 -module-name Probe \
  -I "$own" -I "$libs" -F "$fw" -Xlinker -rpath -Xlinker "$fw" -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -plugin-path "$plugins" -framework AppKit -framework SwiftUI -framework Carbon -framework Security \
  -framework ScreenCaptureKit -framework AVFoundation -framework Speech -framework ApplicationServices \
  -framework CoreAudio -framework AudioToolbox -framework ServiceManagement \
  -o "$out/$action" "$@"
END_link_sh
cat > "$root/check.sh" <<'END_check_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    sh "$root/link.sh" "$label" tests > "$root/$label-tests-build.log" 2>&1 || { tail -n36 "$root/$label-tests-build.log"; exit 1; }
    ret=0
    env -i PATH=/usr/bin:/bin HOME="$root/isolated-home" CFFIXED_USER_HOME="$root/isolated-home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.nav-tests \
        "$root/$label-build/tests" > "$root/$label-tests.log" 2>&1 || ret=$?
    grep -E '^✘ Test |^✔ Test (commandBoxButtonsIdentify|commandBoxRoutes|shortcutWarning|run with)|^✔ Suite' "$root/$label-tests.log" | tail -n22
    test "$ret" = 0
done
END_check_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

final class InertLogin: LoginItemService {
    var state: LoginItemState { .off }
    func register() throws { preconditionFailure("No registration") }
    func unregister() throws { preconditionFailure("No registration") }
}
final class NoDevices: AudioInputListing {
    func inputDevices() -> [AudioInputDevice] { preconditionFailure("No device list") }
}

@main struct Demo {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: env["FRAMES"]!)
        let ticks = Int(env["TICKS"] ?? "10")!
        HistoryStore.enabled = false
        KeychainStore.service = "ai.freefall.routing.\(UUID().uuidString)"
        let suite = "ai.freefall.routing.\(UUID().uuidString)"
        let store = UserDefaults(suiteName:suite)!
        defer { store.removePersistentDomain(forName:suite) }
        store.set("OpenAI", forKey:"provider")
        let state = AppState(store:store, loginItem:LaunchAtLogin(service: InertLogin()), microphones:NoDevices())
        state.keyIsSaved = { _ in false }
        state.savedKeyAccounts = { [] }
        state.brainKeys = { _ in [:] }
        state.ensureBrain = { _,_ in preconditionFailure("No connection") }
        state.readPermissions = { .init(screenRecording:false, accessibility:false, microphone:.denied) }
        state.shortcutsChanged = { preconditionFailure("No shortcut registration") }
        state.agentAccounts = OnboardingRender.accounts([])
        state.chatgptSignIn = .missing
        state.draft = "Unsent request"
        let mic = MicrophonePermission(readStatus:{.denied}, request:{preconditionFailure("No prompt")})
        let names = SettingsView.Pane.allCases.map(\.rawValue)
        var opened = 0
        var box = PopoverView(state:state, openSettings:{ opened += 1 }, maximumHeight:700)
        #if CHANGED
        let phase = "AFTER   /   #3288"
        let requests = SettingsView.PaneRequests(nil)
        box.settingsRequests = requests
        #else
        let phase = "BEFORE   /   MAIN 97ea463f"
        #endif
        let command = NSWindow(contentViewController: box.makeController())
        defer { command.orderOut(nil) }
        func settle(_ w:NSWindow) async throws {
            for _ in 0..<6 {
                w.layoutIfNeeded()
                w.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(18))
            }
        }
        try await settle(command)
        guard CommandBoxFocus.focus(command), let ask=CommandBoxFocus.askField(in: command.contentView!),
              let editor=ask.currentEditor() else { print("No synthetic editor"); exit(1) }
        func list(_ parent:NSView) -> NSTableView? {
            if let table=parent as? NSTableView { return table }
            for sub in parent.subviews { if let found=list(sub) { return found } }
            return nil
        }
        var settings:NSWindow?
        var originalTable:NSTableView?
        var draft: Binding<KeychainDraft>?
        var starts=0
        func mountSettings() -> NSWindow {
            #if CHANGED
            var root=FixtureSettings(state: state, pane: requests.value ?? .general, mic: mic, paneRequests: requests)
            #else
            var root=FixtureSettings(state: state, mic: mic)
            #endif
            root.observeDraft = { value in draft=value; starts += 1 }
            let host=NSHostingController(rootView: root.environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light))
            let w=NSWindow(contentViewController:host)
            w.appearance = NSAppearance(named:.aqua)
            return w
        }
        defer { settings?.orderOut(nil) }
        let buttons = NSWindow(contentRect: NSRect(x:0,y:0,width:346,height:135),
                               styleMask:.borderless, backing:.buffered, defer:false)
        buttons.appearance = NSAppearance(named:.aqua)
        defer { buttons.orderOut(nil) }
        func action(_ title:String, _ content:AnyView) -> NSHostingView<AnyView> {
            let rendered=AnyView(content.frame(width:332).environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light))
            let host=NSHostingView(rootView:rendered)
            host.frame=CGRect(x:0,y:0,width:346,height:135)
            host.layoutSubtreeIfNeeded()
            func button(_ item:AnyObject) -> AnyObject? {
                if item.accessibilityRole?() == .button && item.accessibilityLabel?()==title { return item }
                for child in item.accessibilityChildren?() ?? [] {
                    if let found = button(child as AnyObject) { return found }
                }
                return nil
            }
            guard let control=button(host), control.accessibilityPerformPress?() == true else {
                print("No control",title); exit(1)
            }
            return host
        }
        func image(_ target:NSView) -> NSImage {
            let rep=target.bitmapImageRepForCachingDisplay(in:target.bounds)!
            target.cacheDisplay(in:target.bounds,to:rep)
            let result=NSImage(size:target.bounds.size)
            result.addRepresentation(rep)
            return result
        }
        let rect=CGRect(x:0,y:0,width:620,height:580)
        let capture=NSWindow(contentRect:rect, styleMask:.borderless,backing:.buffered,defer:false)
        capture.appearance=NSAppearance(named:.aqua)
        let card=NSHostingView(rootView:AnyView(EmptyView()))
        capture.contentView=card
        defer { capture.orderOut(nil) }
        let scenes=[
            ("First open with a missing key", "Pick a real model", "Models"),
            ("Return to the manually selected page", "Settings", "About"),
            ("Choose an alternative model", "Other models", "Models"),
            ("Resolve a shortcut conflict", "Change", "Shortcuts"),
            ("The gear keeps the previous page", "Settings", ""),
            ("Return to the model settings", "Other models", "Models")
        ]
        let clock=ContinuousClock()
        for (index,scene) in scenes.enumerated() {
            let (heading,title,intended)=scene
            if index==1 {
                guard let previous=settings, let table=list(previous.contentView!), let about=names.firstIndex(of:"About") else { exit(1) }
                table.selectRowIndexes(IndexSet(integer:about),byExtendingSelection:false)
                try await settle(previous)
                guard table.selectedRow == about else { print("manual selection failed"); exit(1) }
            }
            if index==2 { state.chatgptSignIn = .chatgpt }
            let prior = settings.flatMap { list($0.contentView!) }.map { names[$0.selectedRow] } ?? "Closed"
            let item:AnyView
            switch index {
            case 0,2,5: item=AnyView(box.modelOffer(state.modelOffer!))
            case 1: item=AnyView(box.footer)
            case 3: item=AnyView(box.shortcutNotice("The talk shortcut is in use. Pick another shortcut.",dismissable:false))
            default: item=AnyView(box.header)
            }
            let trigger=action(title,item)
            if settings == nil { settings=mountSettings() }
            let w=settings!
            try await settle(w)
            guard let table=list(w.contentView!), table.numberOfRows==names.count, table.selectedRow>=0 else {
                print("No selection"); exit(1)
            }
            if originalTable==nil { originalTable=table }
            if index == 0 {
                var example = KeychainDraft()
                example.value="temporary synthetic input"
                draft?.wrappedValue=example
                try await settle(w)
            }
            let current=names[table.selectedRow]
            let expected=intended.isEmpty ? prior : intended
            let same=originalTable === table && starts==1
            let kept=editor === command.firstResponder && ask.currentEditor() === editor
            let intact=state.draft=="Unsent request" && draft?.wrappedValue.value=="temporary synthetic input"
            print("STEP \(index+1) | \(title) | from=\(prior) | pane=\(current) | expected=\(expected) | same window=\(same) | editor=\(kept) | drafts=\(intact)")
            guard same && kept && intact && opened==index+1 && !w.isVisible && !command.isVisible && !buttons.isVisible && state.session==nil else { exit(1) }
            #if CHANGED
            guard current==expected && requests.value==nil else { exit(1) }
            #endif
            let accent=current==expected ? Color(red:0.00,green:0.39,blue:0.26):Color(red:0.68,green:0.22,blue:0.05)
            let start=clock.now
            for tick in 0..<ticks {
                let source=image(trigger)
                let sidebar=image(table)
                let page=VStack(alignment:.leading,spacing:11) {
                    Text(phase).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(heading).font(.system(size:23,weight:.semibold))
                    HStack(alignment:.top,spacing:20) {
                        VStack(alignment:.leading,spacing:12) {
                            Text("Command box   /   \(title)").font(.system(size:16,weight:.medium))
                            Image(nsImage:source).frame(width:346,height:135).background(.white)
                                .clipShape(RoundedRectangle(cornerRadius:10))
                            Text("Previous pane    \(prior)").font(.system(size:16,weight:.medium,design:.monospaced))
                            Text("Expected pane    \(expected)").font(.system(size:16,weight:.medium,design:.monospaced))
                            Text("Actual pane      \(current)").font(.system(size:16,weight:.semibold,design:.monospaced)).foregroundStyle(accent)
                        }.frame(width:346,alignment:.leading)
                        VStack(alignment:.leading,spacing:12) {
                            Text("Settings sidebar").font(.system(size:16,weight:.medium))
                            Image(nsImage:sidebar).frame(width:190,height:300,alignment:.topLeading).clipped()
                                .background(Color(red:0.90,green:0.92,blue:0.95)).clipShape(RoundedRectangle(cornerRadius:10))
                        }
                    }
                    Text("Ask editor retained   •   Both synthetic drafts kept")
                        .font(.system(size:17,weight:.semibold))
                    Text("Native controls with fake account, permission and login checks. The Settings window stays offscreen.").font(.system(size:16)).foregroundStyle(.secondary)
                    Spacer()
                    Text("macOS 26.7.3   /   Apple M5   /   No system input")
                        .font(.system(size:14,design:.monospaced)).foregroundStyle(.secondary)
                }.padding(22).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.95,green:0.96,blue:0.975)).environment(\.colorScheme,.light)
                card.rootView=AnyView(page)
                card.frame=rect
                card.layoutSubtreeIfNeeded()
                let bmp=card.bitmapImageRepForCachingDisplay(in:rect)!
                card.cacheDisplay(in:rect,to:bmp)
                let file=String(format:"%03d.png",index*ticks+tick)
                try bmp.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(file))
                if ticks>1 {try await clock.sleep(until:start.advanced(by:.milliseconds(250*(tick+1))))}
            }
        }
    }
}
END_Demo_swift
cat > "$root/record.sh" <<'END_record_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
    ticks="${TICKS:-10}"
    dir="$root/$label-frames"
    if [ "$ticks" = 1 ]; then dir="$root/$label-preview"; fi
    mkdir -p "$dir"
    if [ ! -f "$root/$label-build/demo" ] || [ "$root/Demo.swift" -nt "$root/$label-build/demo" ]; then
        sh "$root/link.sh" "$label" demo > "$root/$label-demo-build.log" 2>&1 || { cat "$root/$label-demo-build.log"; exit 1; }
    fi
    env -i PATH=/usr/bin:/bin HOME="$root/isolated-home" CFFIXED_USER_HOME="$root/isolated-home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.navigation-tests \
        FRAMES="$dir" TICKS="$ticks" "$root/$label-build/demo" > "$root/$label-demo.log" 2>&1 || { cat "$root/$label-demo.log"; exit 1; }
    cat "$root/$label-demo.log"
done
END_record_sh
cat > "$root/settings-fixture.py" <<'END_settings_fixture_py'
from pathlib import Path
for phase in ['before','after']:
    src=Path(phase+'/app/Sources/FreefallApp/SettingsView.swift').read_text()
    a=src.index('struct SettingsView: View {')
    b=src.index('    @ObservedObject var state: AppState',a)
    support='''@testable import FreefallApp
private enum MockStore {
    static func has(account: String) -> Bool { false }
    static func save(_ value: String, account: String) -> Bool { preconditionFailure("No writes") }
}

struct FixtureSettings: View {
    typealias Pane = FreefallApp.SettingsView.Pane
'''
    support+='    var observeDraft: (Binding<KeychainDraft>) -> Void = { _ in }\n'
    raw=(src[:a]+support+src[b:]).replace('KeychainStore.', 'MockStore.')
    raw=raw.replace('        .frame(width: 700, height: 520)\n','        .frame(width: 700, height: 520)\n        .onAppear { observeDraft($keyDraft) }\n')
    assert 'observeDraft($keyDraft)' in raw and 'KeychainStore.' not in raw
    Path(phase+'-build/FixtureSettings.swift').write_text(raw)
END_settings_fixture_py
cat > "$root/check-merges.sh" <<'END_check_merges_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
lib="$root/latest-libs"
for pr in "$@"; do
    src="$root/merge$pr/app/Sources"
    own="$root/merged-$pr"
    mkdir -p "$own" "$root/isolated-home"
    diff -qr "$src/FreefallClient" "$root/after/app/Sources/FreefallClient"
    core="$lib/FreefallCore.o"
    if [ "$pr" = 3289 ]; then
        core="$own/FreefallCore.o"
        xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -whole-module-optimization \
            -target arm64-apple-macos14.0 -module-name FreefallCore -enable-testing \
            -emit-module -emit-module-path "$own/FreefallCore.swiftmodule" \
            -emit-object -o "$core" "$src/FreefallCore/"*.swift > "$own/core.log" 2>&1 || { tail -n14 "$own/core.log"; exit 1; }
    else
        diff -qr "$src/FreefallCore" "$root/after/app/Sources/FreefallCore"
    fi
    xcrun swiftc -swift-version 5 -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
        -Xfrontend -entry-point-function-name -Xfrontend FreefallApp_main -module-name FreefallApp \
        -enable-testing -emit-module -emit-module-path "$own/FreefallApp.swiftmodule" -emit-object \
        -o "$own/FreefallApp.o" -I "$own" -I "$lib" "$src/FreefallApp/"*.swift > "$own/app.log" 2>&1 || { tail -n20 "$own/app.log"; exit 1; }
    echo "PR $pr   app compiled"
    tests="$root/merge$pr/app/Tests/FreefallAppTests"
    set -- "$tests/SettingsDestinationTests.swift" "$tests/SettingsNavigationTests.swift" "$tests/OnboardingAccessibilityTests.swift"
    case "$pr" in
        2570) set -- "$@" "$tests/SpeechModelsTests.swift" "$tests/SpeechModelSettingsTests.swift" ;;
        3278) set -- "$@" "$tests/AnswerCardTests.swift" "$tests/AnswerCardScrollTests.swift" "$tests/PopoverLayoutTests.swift" ;;
        3289) set -- "$@" "$tests/AppNoteEditingTests.swift" ;;
        *) exit 2 ;;
    esac
    platform=$(xcrun --sdk macosx --show-sdk-platform-path)
    fw="$platform/Developer/Library/Frameworks"
    plugins="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
    xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -target arm64-apple-macos14.0 -module-name Probe \
      -I "$own" -I "$lib" -F "$fw" -Xlinker -rpath -Xlinker "$fw" -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
      -plugin-path "$plugins" -framework AppKit -framework SwiftUI -framework Carbon -framework Security \
      -framework ScreenCaptureKit -framework AVFoundation -framework Speech -framework ApplicationServices \
      -framework CoreAudio -framework AudioToolbox -framework ServiceManagement \
      -o "$own/tests" "$own/FreefallApp.o" "$core" "$lib/FreefallClient.o" "$root/main-runner.swift" "$@" \
      > "$own/build.log" 2>&1 || { tail -n24 "$own/build.log"; exit 1; }
    env -i PATH=/usr/bin:/bin HOME="$root/isolated-home" CFFIXED_USER_HOME="$root/isolated-home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.nav-tests \
        "$own/tests" > "$own/tests.log" 2>&1 || { tail -n25 "$own/tests.log"; exit 1; }
    echo "PR $pr   combined tests"
    grep -E '^✔ (Suite SpeechModelsTests|Test (settingsKeeps|revisitingVoice|readTheEndOf|aShortCommand|commandBoxRoutes|shortcutWarning|run with))' "$own/tests.log"
done
END_check_merges_sh
(
    cd "$root"
    sh base-build.sh
    sh link.sh before red
    code=0
    env -i PATH=/usr/bin:/bin HOME="$root/isolated-home" CFFIXED_USER_HOME="$root/isolated-home" \
        FREEFALL_KEYCHAIN_SERVICE=ai.freefall.nav-tests "$root/before-build/red" \
        --filter commandBoxButtonsIdentifyWhereToFixSetup > before-red.log 2>&1 || code=$?
    cat before-red.log
    test "$code" = 1
    sh compile.sh
    sh check.sh after
    python3 settings-fixture.py
    sh record.sh before after
)
tree=$(git merge-tree --write-tree "$head" 760b1d4488b8db6d272fa05fc21d77c27803bbde)
test "$tree" = b0c7b70e1bbe233ec1e1f2e206b88822f6feaf2d
mkdir -p "$root/merge2570"
git archive "$tree" app | tar -xf - -C "$root/merge2570"
tree=$(git merge-tree --write-tree "$head" 12a05b7997daaa5c85749d7265f586c84ccfeca8)
test "$tree" = 9f5e9ab6961bdb068b73d50de511383ad6c601f6
mkdir -p "$root/merge3278"
git archive "$tree" app | tar -xf - -C "$root/merge3278"
tree=$(git merge-tree --write-tree "$head" aca3c56e7c1bf6b4d4f37ef5fcaed72111bd668c)
test "$tree" = 855dcabca3c9e20e170b5be130165b8ca8877a86
mkdir -p "$root/merge3289"
git archive "$tree" app | tar -xf - -C "$root/merge3289"
sh "$root/check-merges.sh" 2570 3278 3289
