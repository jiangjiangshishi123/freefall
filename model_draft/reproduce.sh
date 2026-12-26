#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
base=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=6fc12cc8fd81d9a94465cc08ad74f1e8833e9afc
test "$(git rev-parse "$head^")" = "$base"
git diff --check "$base" "$head"
git diff --stat "$base" "$head"
while read -r oid name;do
    test "$(git rev-parse "$head:$name")" = "$oid"
done <<'TEST_BLOBS'
48e71bf7a57b0107c255be115e4255b1dc5ae0cb app/Tests/FreefallAppTests/ModelNameEditingTests.swift
b9e28477693557fbfa87090faec21fda4d463393 app/Tests/FreefallAppTests/ModelNameDraftTests.swift
TEST_BLOBS
root=$(mktemp -d)
echo "Temporary Mac model edits in $root"
mkdir -p "$root/trees/before" "$root/trees/after"
git archive "$base" app | tar -xf - -C "$root/trees/before"
git archive "$head" app | tar -xf - -C "$root/trees/after"
for target in FreefallCore FreefallClient;do
    diff -qr "$root/trees/before/app/Sources/$target" "$root/trees/after/app/Sources/$target"
done
if [ "$WITH_RELATED" = 1 ];then
    joined=$head
    while read -r number branch common tree;do
        test "$(git merge-base "$head" "$branch")" = "$common"
        test "$(git merge-tree --write-tree "$head" "$branch")" = "$tree"
        joined=$(git merge-tree --write-tree --merge-base="$common" "$joined" "$branch")
    done <<'RELATED'
3256 84acbfc41b22eb419370b5fb5c13330288876272 a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a 6e97f36a6f48a4e5fad0c17a2321a5f44312d205
3299 4c509ff518224283444910e9f903f574c6a1ae9a 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 4a27f2586fc36ce6c433f157c3615efe6d577725
3240 e26e98639e54e6206d49db39c347163bdf6a2262 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 f81d1a41435e7a266195eae8548dfb46b2b68e93
3331 1da5236d44620c9d54861a38792fc2f8c8f5df88 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 be13a494d7b7acb71513c697e3c2f12f1e5b701f
3289 aca3c56e7c1bf6b4d4f37ef5fcaed72111bd668c 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 3375b78f658bd4f891b55477fa4afe5cd8d14467
2683 21f70ee7ef4e76c234d8fe53dda41aa3859ee3bc 67d375713405aab12cea4bc5eadab121d822af71 ff06790657f9de9fe03e09508691a18c0023a26a
2544 c2e0d04e0dcf3919cecc207a6e02c9b666eb4f5f 67d375713405aab12cea4bc5eadab121d822af71 7f96d46d93da35dd57f46539238b73cb602a2b28
RELATED
    test "$joined" = d5de756ead3dbd7e4a94fc88e0c002072546b6e3
    mkdir -p "$root/trees/joined"
    git archive "$joined" app | tar -xf - -C "$root/trees/joined"
fi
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
cat > "$root/compile.sh" <<'END_compile_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root/before-build"
label=$1
source=$2
own="$root/$label-build"
mkdir -p "$own"
xcrun swiftc -swift-version 5 -j1 -Onone -whole-module-optimization -target arm64-apple-macos14.0 \
   -Xfrontend -entry-point-function-name -Xfrontend FreefallApp_main -module-name FreefallApp \
   -enable-testing -emit-module -emit-module-path "$own/FreefallApp.swiftmodule" -emit-object \
   -o "$own/FreefallApp.o" -I "$latest" "$source/app/Sources/FreefallApp/"*.swift > "$root/$label-compile.log" 2>&1 || { tail -n30 "$root/$label-compile.log"; exit 1; }
xcrun nm "$own/FreefallApp.o" | grep -q ' T _FreefallApp_main$'
END_compile_sh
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
cat > "$root/link.sh" <<'END_link_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root/before-build"
label=$1
action=$2
source=$3
out="$root/$label-build"
mkdir -p "$out"
if [ "$label" = joined ]; then latest="$out";fi
if [ "$label" = before ]; then own="$latest"; else own="$out"; fi
set -- "$own/FreefallApp.o" "$latest/FreefallCore.o" "$latest/FreefallClient.o"
tests="$source/app/Tests/FreefallAppTests"
case "$action" in
    tests) set -- "$@" "$root/main-runner.swift" "$tests/ModelNameEditingTests.swift" "$tests/OnboardingAccessibilityTests.swift" \
         "$tests/OnboardingModelChangeTests.swift" "$source/app/Tests/FreefallCoreTests/ModelChoiceTests.swift"
       if [ "$label" != before ];then
         for f in ModelNameDraftTests SettingsDestinationTests SettingsNavigationTests OnboardingHeightTests OnboardingWindowTests SessionPlannerTests SessionPlannerReportTests FirstModelAppTests MemorySummaryTests AppNoteEditingTests;do
            if [ -s "$tests/$f.swift" ];then set -- "$@" "$tests/$f.swift";fi
         done
       fi ;;
    demo) set -- "$@" "$root/Demo.swift" "$out/Fixture.swift" ;;
    fit) set -- "$@" "$root/Fit.swift" "$out/Fixture.swift" ;;
    *) exit 2 ;;
esac
platform=$(xcrun --sdk macosx --show-sdk-platform-path)
fw="$platform/Developer/Library/Frameworks"
plugins="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -target arm64-apple-macos14.0 -module-name Probe \
  -I "$own" -I "$latest" -F "$fw" -Xlinker -rpath -Xlinker "$fw" -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -plugin-path "$plugins" -framework AppKit -framework SwiftUI -framework Carbon -framework Security \
  -framework ScreenCaptureKit -framework AVFoundation -framework Speech -framework ApplicationServices \
  -framework CoreAudio -framework AudioToolbox -framework ServiceManagement \
  -o "$out/$action" "$@"
END_link_sh
cat > "$root/check.sh" <<'END_check_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
label=$1
source=$2
sh "$root/link.sh" "$label" tests "$source" > "$root/$label-tests-build.log" 2>&1 || { tail -n35 "$root/$label-tests-build.log"; exit 1; }
home=$(mktemp -d "$root/check.XXXXXX")
set -- --no-parallel
if [ "$label" = before ]; then set -- "$@" --filter 'closingAModelEditKeepsTheSavedNameAndAutomaticSelection|submittingAModelEditUpdatesOtherWindowsOnlyAfterReturn|switchingProvidersInvalidatesAWindowDraft'; fi
ret=0
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.model-draft-tests \
  "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (closingAModelEdit|submittingAModelEdit|switchingProvidersInvalidates|modelDraft|run with)|^✘ Test .+ failed after' "$root/$label-tests.log" | tail -n12
if [ "$label" = before ]; then test "$ret" = 1; else test "$ret" = 0; fi
END_check_sh
cat > "$root/fixture.py" <<'END_fixture_py'
"""Keep the Mac app's Agent step and footer. Supply consent, account, app and model fixtures."""
from pathlib import Path
import sys
r=Path(__file__).resolve().parent
label=sys.argv[1]
src=r/'trees'/label/'app/Sources/FreefallApp'
def read(name):
    return (src/(name+'.swift')).read_text()
def piece(s,start,stop):
    left=s.index(start)
    return s[left:s.index(stop,left+1)]
outer=read('OnboardingView')
agent=read('OnboardingAgentStep')
settings=read('SettingsView')
fixture='''import AppKit
import SwiftUI
import FreefallClient
import FreefallCore
@testable import FreefallApp
struct SetupFixture: View {
    @ObservedObject var state: AppState
    @ViewState var flow = OnboardingFlow()
    @ViewState var manualOpen: Bool? = true
    @ViewState var keyForm = OnboardingKeyForm()
    let isStatic = false
    let heroHeight: CGFloat = 0
    let hero = EmptyView()
    let grants = [false, false, false, false]
    let allNeededGranted = false
    let neededCount = 0, grantedCount = 0
    let titleSize: CGFloat = 28, subtitleSize: CGFloat = 15
    let pageAnimation: Animation? = nil
    let facts = OnboardingFlow.Facts(consentCovered:false,permissionsGranted:false)
    let height: CGFloat
    let completed: () -> Void
    var body: some View {
        ZStack { OB.surface; stepPage }
            .frame(width:720,height:height)
    }
    func complete() {}
    func move(_ change: (inout OnboardingFlow)->Bool) {
        var next = flow
        if change(&next) { completed() }
    }
    var stepBody: some View { agentStep }
    var keyRow: some View { EmptyView() }
    func dataLine(_ provider: String) -> String { "Local model fixture" }
'''
if 'var modelDraft' in outer:
    fixture+='    @ViewState var modelDraft = ModelNameDraft()\n'
fixture+=piece(outer,'    func primary()','    func complete()')
fixture+=piece(outer,'    var primaryTitle:', '    // MARK: - Layout')
fixture+=piece(outer,'    var stepPage:','    @ViewBuilder var stepBody:')
fixture+=piece(agent,'    static let manualProviders:', '    /// Who receives data')
fixture+=piece(agent,'    func pick(', '    @ViewBuilder var keyRow:')
fixture+=piece(agent,'    var modelRow:', '    /// Asks the provider')
fixture+='}\n'
fixture+='''struct ModelRowFixture: View {
    @ObservedObject var state:AppState
    let onboarding:Bool
    var chosen: BrainLaunch.Provider { BrainLaunch.provider(named:state.provider) }
    let isStatic=false
'''
if 'var modelDraft' in outer:
    fixture+='    @ViewState var modelDraft = ModelNameDraft()\n'
fixture+='''    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            if onboarding { modelRow }
            else {
'''
fixture+=piece(settings,'            LabeledContent("Provider and model")', '            ModelPicksNote(').split('            if let match = state.sessionPlannerMatch')[0]
fixture+='''            }
        }.frame(width:500,height:96).padding(10).background(OB.surface)
    }
'''
fixture+=piece(agent,'    var modelRow:', '    /// Asks the provider')
fixture+='}\n'
# The synthetic account is prefilled. Disable the fallback scan and account buttons.
fixture=fixture.replace('.onAppear { if state.agentAccounts.isEmpty && !isStatic { state.checkAgentAccounts() } }','')
fixture=fixture.replace('state.checkAgentAccounts()', 'preconditionFailure("No account checks")')
fixture=fixture.replace('state.acceptDisclosure()', 'preconditionFailure("No consent")')
(r/(label+'-build')/'Fixture.swift').write_text(fixture)
END_fixture_py
cat > "$root/Fit.swift" <<'END_Fit_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
import FreefallCore
import FreefallClient

@main struct Fit {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        HistoryStore.enabled=false
        setbuf(stdout,nil)
        let suite = "ai.freefall.synthetic-model-box.\(UUID())"
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        let model="fixture-vision:4b"
        store.set("Local",forKey:"provider")
        store.set(model,forKey:"model")
        store.set(true,forKey:"providerPickedForMe")
        let state=AppState(store:store)
        state.keyIsSaved = { _ in false }
        state.chatgptSignIn = .missing
        state.agentAccounts = [.codex:.missing,.claude:.missing,.antigravity:.missing]
        state.readPermissions = { preconditionFailure("No permission checks") }
        state.ensureBrain = { _,_ in preconditionFailure("No backend") }
        let changed = ProcessInfo.processInfo.environment["BUILD"]=="after"
        var applied=0, advanced=0
        state.applyBrainSettings = { applied+=1 }
        for (height, submission) in [(560,true),(700,false)] {
            state.model=model
            state.providerPickedForMe=true
            applied=0
            advanced=0
            let content=SetupFixture(state:state,height:CGFloat(height),completed:{advanced+=1})
                 .environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light)
            let host=NSHostingView(rootView:content)
            let w=NSWindow(contentRect:CGRect(x:0,y:0,width:720,height:height),styleMask:.borderless,backing:.buffered,defer:false)
            defer {w.orderOut(nil)}
            w.appearance=NSAppearance(named:.aqua)
            w.contentView=host
            func settle() async throws {
                for _ in 0..<6 {host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(24))}
            }
            func views(_ parent:NSView) -> [NSView] { [parent]+parent.subviews.flatMap(views) }
            func find(_ name:String,_ item:AnyObject) -> AnyObject? {
                if item.accessibilityLabel?()==name && item.accessibilityRole?() == .button { return item }
                for e in item.accessibilityChildren?() ?? [] { if let v=find(name,e as AnyObject) {return v} }
                return nil
            }
            try await settle()
            let field=views(host).compactMap{$0 as? NSTextField}.first{$0.isEditable && !($0 is NSSecureTextField)}!
            let scroll=views(host).compactMap{$0 as? NSScrollView}.first!
            let doc=scroll.documentView!
            func show() async throws {
                let area=field.convert(field.bounds,to:doc)
                doc.scrollToVisible(CGRect(x:0,y:max(0,area.minY-65),width:700,height:165))
                try await settle()
            }
            try await show()
            let edit="catalog/fixture-vision:latest"
            field.stringValue=edit
            field.delegate?.controlTextDidChange?(Notification(name:NSControl.textDidChangeNotification,object:field))
            try await settle();try await show()
            var next:AnyObject?
            var bounds=CGRect.zero
            for y in stride(from:5,to:100,by:4) {
                let point=w.convertPoint(toScreen:CGPoint(x:635,y:y))
                if let hit=host.accessibilityHitTest(point) as AnyObject?, hit.accessibilityLabel?()=="Continue",
                   hit.accessibilityRole?() == .button,let frame=hit.accessibilityFrame?() {
                    next=hit
                    bounds=w.convertFromScreen(frame)
                    break
                }
            }
            let fieldFrame=field.convert(field.bounds,to:doc)
            var titles=[String]()
            for x in stride(from:Int(fieldFrame.minX),through:Int(fieldFrame.maxX)+14,by:5) {
                for y in stride(from:Int(fieldFrame.minY),through:Int(fieldFrame.maxY)+48,by:5) {
                    let p=w.convertPoint(toScreen:doc.convert(CGPoint(x:x,y:y),to:nil))
                    if let hit=host.accessibilityHitTest(p) as AnyObject?, let role=hit.accessibilityRole?(),role == .button,
                    let name=hit.accessibilityLabel?(),!titles.contains(name) {titles.append(name)}
                }
            }
            print("layout",height,"host",host.frame.size,"Continue",bounds,"field",fieldFrame,"visible",scroll.documentVisibleRect,"controls",titles)
            print("before",state.model,state.providerPickedForMe,applied,advanced)
            guard let next, bounds.minY>=0, bounds.maxY<=CGFloat(height),scroll.documentVisibleRect.contains(fieldFrame),!w.isVisible else { exit(2) }
            guard (state.model==model)==changed,applied==0,advanced==0 else { exit(3) }
            if submission {
                guard field.sendAction(field.action,to:field.target) else {exit(4)}
                try await settle()
            }
            let continuation=find("Continue",host) ?? next
            guard continuation.accessibilityPerformPress?()==true else {exit(5)}
            try await settle()
            print("after",height,"return",submission,"saved",state.model,"automatic",state.providerPickedForMe,"applies",applied,"advances",advanced)
            guard state.model==edit, !state.providerPickedForMe,advanced==1,applied == ((changed || submission) ? 1:0),state.session==nil else {exit(6)}
        }
    }
}
END_Fit_swift
cat > "$root/fit.sh" <<'END_fit_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
   python3 "$root/fixture.py" "$label"
   sh "$root/link.sh" "$label" fit "$root" > "$root/$label-fit-compile.log" 2>&1 || { head -n18 "$root/$label-fit-compile.log";exit 1; }
   home=$(mktemp -d "$root/check.XXXXXX")
   side=after
   if [ "$label" = before ]; then side=before;fi
   ret=0
   env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.fit-model BUILD="$side" \
     "$root/$label-build/fit" > "$root/$label-fit.log" 2>&1 || ret=$?
   echo "$label fit exit $ret";head -n10 "$root/$label-fit.log";test "$ret" = 0
done
END_fit_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

@main struct ModelRecording {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        HistoryStore.enabled=false
        setbuf(stdout,nil)
        let env=ProcessInfo.processInfo.environment
        let folder=URL(fileURLWithPath:env["FRAMES"]!)
        let changed=env["BUILD"]=="after"
        let ticks=Int(env["TICKS"]!)!
        let clock=ContinuousClock()
        func check(_ ok:Bool,_ line:Int = #line) {
            if !ok { print("Unexpected result at line",line); exit(1) }
        }
        let suite="ai.freefall.model-demo.\(UUID().uuidString)"
        KeychainStore.service=suite
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        let initial="vision:4b"
        let address="ws://127.0.0.1:48123/v1/session"
        store.set("Local",forKey:"provider")
        store.set(initial,forKey:"model")
        store.set(address,forKey:"brainURL")
        store.set(true,forKey:"providerPickedForMe")
        let applies=Count()
        func makeState()->AppState {
            let state=AppState(store:store)
            state.keyIsSaved = { _ in false }
            state.savedKeyAccounts = { [] }
            state.brainKeys = { _ in [:] }
            state.brainIsRunning = { true }
            state.stopOwnBrain = { _ in applies.value += 1 }
            state.readPermissions = { preconditionFailure("No permission checks") }
            state.ensureBrain = { _,_ in preconditionFailure("No backend") }
            state.chatgptSignIn = .missing
            state.agentAccounts = [.codex:.missing,.claude:.missing,.antigravity:.missing]
            state.findCodex = { preconditionFailure("No account checks") }
            return state
        }
        let rect=CGRect(x:0,y:0,width:584,height:531)
        let caption=NSHostingView(rootView:AnyView(EmptyView()))
        let deck=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        deck.appearance=NSAppearance(named:.aqua)
        deck.contentView=caption
        defer { deck.orderOut(nil) }
        let accent=changed ? Color(red:0,green:0.39,blue:0.26): Color(red:0.66,green:0.24,blue:0.06)
        let stage=changed ? "AFTER    /    WINDOW DRAFTS" : "BEFORE    /    MAIN 97ea463f"
        func row(_ setup:Bool,state:AppState)->NSWindow {
            let view=ModelRowFixture(state:state,onboarding:setup).environment(\.colorScheme,.light).environment(\.accessibilityEnabled,true)
            let host=NSHostingView(rootView:view)
            let w=NSWindow(contentRect:CGRect(origin:.zero,size:host.fittingSize),styleMask:.borderless,backing:.buffered,defer:false)
            w.appearance=NSAppearance(named:.aqua)
            w.isReleasedWhenClosed=false
            w.contentView=host
            return w
        }
        var s=makeState()
        var settings=row(false,state:s)
        var setup=row(true,state:s)
        defer {settings.orderOut(nil);setup.orderOut(nil)}
        func settle() async throws {
            for _ in 0..<5 {
                settings.contentView?.layoutSubtreeIfNeeded()
                setup.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(22))
            }
        }
        func field(_ w:NSWindow) -> NSTextField {
            func match(_ v:NSView) -> NSTextField? {
                if let f=v as? NSTextField,f.isEditable { return f }
                for child in v.subviews { if let f=match(child) { return f } }
                return nil
            }
            return match(w.contentView!)!
        }
        func button(_ title:String, in node:AnyObject)->AnyObject? {
            if node.accessibilityRole?() == .button && node.accessibilityLabel?()==title {return node}
            for child in node.accessibilityChildren?() ?? [] {
                if let hit=button(title,in:child as AnyObject) {return hit}
            }
            return nil
        }
        func edit(_ name:String, _ window:NSWindow) async throws {
            let input=field(window)
            input.stringValue=name
            input.delegate?.controlTextDidChange?(Notification(name:NSControl.textDidChangeNotification,object:input))
            try await settle()
        }
        func submit(_ window:NSWindow) async throws {
            let input=field(window)
            check(input.sendAction(input.action,to:input.target))
            try await settle()
        }
        func press(_ title:String, _ window:NSWindow) async throws {
            let control=button(title,in:window.contentView!)
            check((control != nil)==changed)
            if let control {
                check(control.accessibilityHelp?()?.isEmpty == false && control.accessibilityPerformPress?()==true)
            }
            try await settle()
        }
        func image(_ target:NSView) -> NSImage {
            let rep=target.bitmapImageRepForCachingDisplay(in:target.bounds)!
            target.cacheDisplay(in:target.bounds,to:rep)
            let output=NSImage(size:target.bounds.size)
            output.addRepresentation(rep)
            return output
        }
        func scene(_ step:Int,_ heading:String,_ message:String) async throws {
            let original=makeState()
            let saved=store.string(forKey:"model")!
            let automatic=original.providerPickedForMe
            let top=field(settings).stringValue
            let bottom=field(setup).stringValue
            let count=applies.value
            check(s.brainURL==address && original.brainURL==address)
            check(original.model==saved && saved==s.model && s.session==nil)
            check(!settings.isVisible && !setup.isVisible && !deck.isVisible)
            let flag=automatic ? "on":"off"
            print("STEP \(step+1) | Settings=\(top) | Agent=\(bottom) | reload=\(saved) | automatic=\(flag) | apply calls=\(count) | URL kept=true")
            let start=clock.now
            for tick in 0..<ticks {
                let settingsImage=image(settings.contentView!)
                let agentImage=image(setup.contentView!)
                let page=VStack(alignment:.leading,spacing:9) {
                    Text(stage).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(heading).font(.system(size:23,weight:.semibold))
                    Text(message).font(.system(size:16)).lineLimit(2).frame(height:40,alignment:.topLeading)
                    Text("Settings    /    Provider and model").font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Image(nsImage:settingsImage).clipShape(RoundedRectangle(cornerRadius:10))
                    Text("Onboarding    /    Manual model name").font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Image(nsImage:agentImage).clipShape(RoundedRectangle(cornerRadius:10))
                    Text("After reload    \(saved)     Auto pick    \(flag)").font(.system(size:17,weight:.semibold,design:.monospaced)).foregroundStyle(accent)
                    Text("Apply callbacks    \(count)       Custom URL    kept").font(.system(size:16,weight:.medium,design:.monospaced))
                    Spacer(minLength:0)
                    Text("Native Mac rows    •    Temporary settings    •    No connection")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(23).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                caption.rootView=AnyView(page)
                caption.frame=rect
                caption.layoutSubtreeIfNeeded()
                let bitmap=caption.bitmapImageRepForCachingDisplay(in:rect)!
                caption.cacheDisplay(in:rect,to:bitmap)
                let url=folder.appendingPathComponent(String(format:"%03d.png",step*ticks+tick))
                try bitmap.representation(using:.png,properties:[:])!.write(to:url)
                if ticks>1 {try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1))))}
            }
        }
        try await settle()
        try await edit("vis",settings)
        check((s.model==initial)==changed && s.providerPickedForMe==changed)
        try await scene(0,"Pause halfway through an edit",changed ? "The Agent row and the next launch retain the selected model." : "Both views and the next launch already have the unfinished name.")
        try await press("Revert model name",settings)
        check(field(settings).stringValue == (changed ? initial : "vis") && applies.value==0)
        try await scene(1,"Discard the edit",changed ? "Revert restores the saved ID. Automatic selection stays on." : "No Revert button is available.")
        try await edit("visi",setup)
        setup.close()
        settings.close()
        s=makeState()
        settings=row(false,state:s)
        setup=row(true,state:s)
        try await settle()
        check(field(settings).stringValue == (changed ? initial : "visi"))
        try await scene(2,"Close setup and reload preferences",changed ? "A second partial edit on the Agent page never reached the saved model." : "The partial name from the Agent page survives a restart.")
        try await edit("new:7b",setup)
        check(field(settings).stringValue == (changed ? initial : "new:7b"))
        try await scene(3,"Edit the manual setup field",changed ? "Apply and Revert are available on this row too." : "The new name is stored before any submit action.")
        if changed {try await press("Apply model name",setup)} else {try await submit(setup)}
        check(applies.value==1 && s.model=="new:7b" && !s.providerPickedForMe)
        try await scene(4,"Save the chosen model",changed ? "Apply updates both windows and calls the settings handler once." : "Submitting the field finally calls the settings handler.")
        try await edit("local/a:9",settings)
        try await submit(settings)
        try await submit(settings)
        check(applies.value==(changed ? 2:3) && s.model=="local/a:9")
        try await scene(5,"Submit the same model twice",changed ? "The unchanged value does not trigger a second application." : "The same value triggers a second callback.")
        try await edit("stale",settings)
        try await edit("local/b:1",setup)
        try await submit(setup)
        _ = field(settings).sendAction(field(settings).action,to:field(settings).target)
        try await settle()
        check(applies.value==(changed ? 3:5) && s.model=="local/b:1")
        try await scene(6,"The second window commits a new choice",changed ? "The old text cannot overwrite the committed name." : "Submitting the first window repeats the settings callback.")
    }
}
final class Count { var value=0 }
END_Demo_swift
cat > "$root/record.sh" <<'END_record_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
ticks=$(printenv TICKS || echo 10)
for label in before after; do
    frames="$root/$label-frames"
    if [ "$ticks" = 1 ]; then frames="$root/$label-preview"; fi
    mkdir -p "$frames"
    if [ ! -s "$root/$label-build/demo" ] || [ "$root/Demo.swift" -nt "$root/$label-build/demo" ]; then
        sh "$root/link.sh" "$label" demo "$root" > "$root/$label-demo-build.log" 2>&1 || { tail -n25 "$root/$label-demo-build.log"; exit 1; }
    fi
    home=$(mktemp -d "$root/check.XXXXXX")
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.model-draft-demo \
        TICKS="$ticks" BUILD="$label" FRAMES="$frames" "$root/$label-build/demo" > "$root/$label-demo.log" 2>&1 || { tail -n16 "$root/$label-demo.log"; exit 1; }
    cat "$root/$label-demo.log"
done
END_record_sh
cat > "$root/Transcript.swift" <<'END_Transcript_swift'
import AppKit
import SwiftUI

func line(_ file:String, _ term:String) throws -> String {
    let all = try String(contentsOfFile:file,encoding:.utf8).split(separator:"\n")
    guard let found = all.first(where:{ $0.contains(term) && !$0.contains(NSHomeDirectory()) })
    else { throw NSError(domain:term,code:1) }
    return String(found)
}
let before = [
    try line("before-demo.log","STEP 1 |"),
    try line("before-demo.log","STEP 3 |"),
    try line("before-tests.log","✘ Test closingAModelEditKeepsTheSavedNameAndAutomaticSelection() failed"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","STEP 1 |"),
    try line("after-demo.log","STEP 3 |"),
    try line("after-fit.log","after 560 return"),
    try line("after-fit.log","after 700 return"),
    try line("after-tests.log","✔ Test run with"),
    try line("after-tests.log","✔ Test modelDraftHasAccessibleApplyAndRevertButtons")
]
let rect = CGRect(x:0,y:0,width:1168,height:531)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac model settings    /    Keep an unfinished name local to its window")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main 97ea463f").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Settings and setup controls in separate hidden windows")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("At 560 points the fixture submits the field, then chooses Continue. At 700 points it only chooses Continue.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Synthetic settings    /    Native offscreen controls")
        .font(.system(size:16,weight:.medium,design:.monospaced)).foregroundStyle(.gray)
}.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
 .foregroundStyle(.white).background(Color(red:0.067,green:0.101,blue:0.152))
let window=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
let host=NSHostingView(rootView:page)
window.contentView=host
host.frame=rect
host.layoutSubtreeIfNeeded()
let image=host.bitmapImageRepForCachingDisplay(in:rect)!
host.cacheDisplay(in:rect,to:image)
try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"TestTranscript.png"))
window.orderOut(nil)
END_Transcript_swift
cat > "$root/render.sh" <<'END_render_sh'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
for side in before after; do test "$(find "$side-frames" -name '*.png'|wc -l|tr -d ' ')" = 70; done
xcrun swift -swift-version 6 Transcript.swift
ffmpeg -hide_banner -y -filter_complex_threads 1 \
  -threads 1 -framerate 4 -i 'before-frames/%03d.png' -threads 1 -framerate 4 -i 'after-frames/%03d.png' \
  -threads 1 -loop 1 -framerate 4 -t 8 -i 'TestTranscript.png' \
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:872:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:872:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an model-draft.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json model-draft.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i model-draft.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i model-draft.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,302),scale=884:-1,tile=2x5' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 model-draft.mp4
END_render_sh
cd "$root"
sh modules.sh before "$root/trees"
sh check.sh before "$root/trees/after"
sh compile.sh after "$root/trees/after"
sh check.sh after "$root/trees/after"
sh fit.sh before after
TICKS=10 sh record.sh
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ];then
    sh modules.sh joined "$root/trees"
    sh check.sh joined "$root/trees/joined"
    sh fit.sh joined
fi
