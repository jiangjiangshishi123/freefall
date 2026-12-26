#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
base=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=b8dff177ecb69363fbc409987a29edaed70412e6
test "$(git rev-parse "$head^")" = "$base"
test "$(git rev-parse "$head:app/Tests/FreefallAppTests/TaskModeTests.swift")" = e2a307effa30caecb28e5ee0424c4f160b26abc7
git diff --check "$base" "$head"
git diff --stat "$base" "$head"
root=$(mktemp -d)
printf 'Temporary Mac task tests in %s\n' "$root"
mkdir -p "$root/main" "$root/after"
git archive "$base" app | tar -xf - -C "$root/main"
git archive "$head" app | tar -xf - -C "$root/after"
compare() {
    for name in FreefallCore FreefallClient; do
        diff -qr "$root/main/app/Sources/$name" "$root/$1/app/Sources/$name"
    done
    cmp "$root/after/app/Tests/FreefallAppTests/TaskModeTests.swift" "$root/$1/app/Tests/FreefallAppTests/TaskModeTests.swift"
}
compare after
# Optional. Use these public PR commits only if they are available in the clone.
if [ "$WITH_RELATED" = 1 ]; then
    all=$head
    while read -r number branch tree; do
        test "$(git merge-tree --write-tree "$head" "$branch")" = "$tree"
        all=$(git merge-tree --write-tree --merge-base="$(git merge-base "$base" "$branch")" "$all" "$branch")
        mkdir -p "$root/with$number"
        git archive "$tree" app | tar -xf - -C "$root/with$number"
        compare "with$number"
    done <<'BRANCHES'
2579 d8fc55adb9638c0bfc61477815e52e2623abccee 1df22de01f339ec70e2d9201bfe2cad48226923e
3246 9e3711c0460dee1ba3d2a6cc4b0f9c46ce1244ab 858b02c8c5ea0d8fe1d943440d71304da1e4845d
3278 12a05b7997daaa5c85749d7265f586c84ccfeca8 7dc928ffa1cc1065caa4cb135653d7ffdae17089
BRANCHES
    test "$all" = ba82d1772ec01365e9f4da65f3355bd66a4ebffc
    mkdir -p "$root/withAll"
    git archive "$all" app | tar -xf - -C "$root/withAll"
    compare withAll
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
cat > "$root/compile.sh" <<'END_compile_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root/main-build"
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
cat > "$root/link.sh" <<'END_link_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
latest="$root/main-build"
label=$1
action=$2
source=$3
out="$root/$label-build"
mkdir -p "$out"
if [ "$label" = before ]; then own="$latest"; else own="$out"; fi
set -- "$own/FreefallApp.o" "$latest/FreefallCore.o" "$latest/FreefallClient.o"
tests="$source/app/Tests/FreefallAppTests"
case "$action" in
    tests) set -- "$@" "$root/main-runner.swift" "$tests/OnboardingAccessibilityTests.swift" "$tests/HistoryViewTests.swift" \
       "$tests/TaskBookTests.swift" "$tests/TaskModeTests.swift" "$tests/PopoverLayoutTests.swift"
       for f in HistoryReplayGuardTests HistoryReplayTests AnswerCardScrollTests AnswerCardTests; do
           if [ -s "$tests/$f.swift" ]; then set -- "$@" "$tests/$f.swift"; fi
       done ;;
    probe) set -- "$@" "$root/probe.swift" ;;
    demo) set -- "$@" "$root/Demo.swift" ;;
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
if [ "$label" = before ]; then set -- "$@" --filter 'tasksKeepTheirSessionModeDuringAModelChange|recentAndHistoryIdentifyTheRecordedModeAlongsideStatus|oldHistoryUsesKnownModeNamesWithoutGuessing'; fi
ret=0
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.mode-tests \
  "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (tasksKeepTheir|recentAndHistory|oldHistoryUses|run with)|^✘ Test .+ failed after' "$root/$label-tests.log" | tail -n12
if [ "$label" = before ]; then test "$ret" = 1; else test "$ret" = 0; fi
END_check_sh
cat > "$root/compat.sh" <<'END_compat_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for variant in "$@"; do
    printf '\n%s\n' "$variant"
    sh "$root/compile.sh" "$variant" "$root/$variant"
    sh "$root/check.sh" "$variant" "$root/$variant"
done
END_compat_sh
cat > "$root/probe.swift" <<'END_probe_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallCore
@testable import FreefallClient

@main struct Probe {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        HistoryStore.enabled = false
        KeychainStore.service = "ai.freefall.history-mode.\(UUID())"
        let suite = "ai.freefall.history-mode.\(UUID())"
        let d = UserDefaults(suiteName:suite)!
        defer { d.removePersistentDomain(forName:suite) }
        d.set("OpenAI", forKey:"provider")
        let state=AppState(store:d)
        state.keyIsSaved = { _ in false }
        state.savedKeyAccounts = { [] }
        state.readPermissions = { .init(screenRecording:false,accessibility:false,microphone:.denied) }
        state.ensureBrain = { _,_ in preconditionFailure("No connection") }
        state.brainIsRunning = { false }
        state.shortcutsChanged = { preconditionFailure("No shortcuts") }
        state.brainKeys = { _ in [:] }
        state.chatgptSignIn = .missing
        state.agentAccounts = [.codex:.missing,.claude:.missing,.antigravity:.missing]
        let folder=URL(fileURLWithPath: ProcessInfo.processInfo.environment["OUTPUT"]!)
        let here=Date(timeIntervalSince1970:1700000000)
        var groups = [String:Set<Data>]()
        let scenario:[(String,InputMode,Bool)] = [("OpenAI",.background,false),("OpenAI",.drive,true),("Demo",.background,false),("OpenAI",.guide,false)]
        for (provider,requested,consent) in scenario {
            state.provider=provider
            state.driveConsent=consent
            state.mode=requested
            let mode=state.effectiveMode.rawValue
            var records:[TaskRecord]=[]
            TaskBook.update(TaskUpdated(taskID:"1", state:"active",title:"Open the notes"),session:"fake",mode:mode,in:&records,now:here)
            state.provider="OpenAI"
            state.mode = .background
            TaskBook.update(TaskUpdated(taskID:"1", state:"done",title:"Open the notes"),session:"fake",mode:state.effectiveMode.rawValue,in:&records,now:here.addingTimeInterval(2.0))
            state.tasks=records
            let t=state.recent.first!
            precondition(t.mode==mode)
            let pop=PopoverView(state:state)
            let history=HistoryView(state:state)
            for (surface,view,w,h) in [("Recent", AnyView(pop.recent),332,64), ("History", AnyView(history.row(t)),194,40)] {
                let rect=CGRect(x:0,y:0,width:w,height:h)
                let window=NSWindow(contentRect:rect, styleMask:.borderless,backing:.buffered,defer:false)
                defer { window.orderOut(nil) }
                window.appearance = NSAppearance(named:.aqua)
                let host=NSHostingView(rootView:view.frame(width:CGFloat(w),height:CGFloat(h)).background(.white)
                    .environment(\.colorScheme,.light).environment(\.accessibilityEnabled,true))
                window.contentView=host
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for:.milliseconds(16)) }
                guard !window.isVisible, state.session==nil else { exit(1) }
                func report(_ item:AnyObject) -> [String] {
                    var values = [String]()
                    if let value: String = item.accessibilityValue?(), !value.isEmpty { values.append(value) }
                    for next in item.accessibilityChildren?() ?? [] { values += report(next as AnyObject) }
                    return values
                }
                let vals = report(host)
                let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds)!
                host.cacheDisplay(in:host.bounds,to:rep)
                let png=rep.representation(using:.png,properties:[:])!
                groups[surface,default:[]].insert(png)
                try png.write(to:folder.appendingPathComponent("\(surface)-\(mode).png"))
                print("\(surface) | \(provider) | requested=\(requested.rawValue) | record=\(t.mode) | current=\(state.mode.rawValue) | AX=\(vals)")
            }
        }
        for key in groups.keys.sorted() { print("\(key) distinct renders for 4 saved modes = \(groups[key]!.count)") }
    }
}
END_probe_swift
cat > "$root/classification.sh" <<'END_classification_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in before after; do
    dest="$root/$label-records"
    mkdir -p "$dest"
    home=$(mktemp -d "$root/check.XXXXXX")
    sh "$root/link.sh" "$label" probe "$root"
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.mode-classification OUTPUT="$dest" \
         "$root/$label-build/probe" > "$root/$label-records.log"
    cat "$root/$label-records.log"
    count=1
    if [ "$label" = after ]; then count=4; fi
    test "$(grep -c "distinct renders for 4 saved modes = $count" "$root/$label-records.log")" = 2
done
END_classification_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallCore
@testable import FreefallClient

@main struct ModeRecording {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        HistoryStore.enabled = false
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: env["FRAMES"]!)
        let ticks = Int(env["TICKS"]!)!
        let changed = env["BUILD"] == "after"
        let clock = ContinuousClock()
        let rect = CGRect(x:0,y:0,width:638,height:492)
        let deck = NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        let card = NSHostingView(rootView:AnyView(EmptyView()))
        deck.contentView = card
        deck.appearance = NSAppearance(named:.aqua)
        defer { deck.orderOut(nil) }
        let accent = changed ? Color(red:0,green:0.38,blue:0.26) : Color(red:0.64,green:0.20,blue:0.04)
        func check(_ ok:Bool, _ line:Int = #line) {
            if !ok { print("Fixture check failed",line);exit(1) }
        }
        func values(_ node:AnyObject) -> [String] {
            let value:String? = node.accessibilityValue?()
            return [value].compactMap { $0 } + (node.accessibilityChildren?() ?? []).flatMap { values($0 as AnyObject) }
        }
        func task(_ id:String, _ title:String, _ mode:String, _ state:String="done", _ steps:[Step]=[]) -> TaskRecord {
            let start = Date().addingTimeInterval(-135)
            return TaskRecord(id:id,title:title,state:state,started:start,ended:start.addingTimeInterval(2),mode:mode,steps:steps)
        }
        let changes:[(String,InputMode,String)] = [
            ("Demo",.drive,"OpenAI"),("OpenAI",.drive,"Demo"),
            ("Demo",.background,"OpenAI"),("OpenAI",.background,"Demo")
        ]
        let wanted = ["Dry-run","Drive","Dry-run","Background","Dry-run","dry-run steps","Dry-run","Unknown mode"]
        for index in 0..<8 {
            let suite = "ai.freefall.mode-offline.\(UUID())"
            KeychainStore.service = suite
            let store = UserDefaults(suiteName:suite)!
            defer { store.removePersistentDomain(forName:suite) }
            store.set("OpenAI",forKey:"provider")
            let s = AppState(store:store)
            s.onboarded = true
            s.keyIsSaved = { _ in false }
            s.savedKeyAccounts = { [] }
            s.brainKeys = { _ in [:] }
            s.readPermissions = { .init(screenRecording:false,accessibility:false,microphone:.denied) }
            s.recordReadiness = { _ in }
            s.ensureBrain = { _,_ in preconditionFailure("No connection") }
            s.shortcutsChanged = { preconditionFailure("No shortcuts") }
            s.agentAccounts = [.codex:.missing,.claude:.missing,.antigravity:.missing]
            s.chatgptSignIn = .missing
            s.consent = Disclosure.Consent(accepted:Set(s.recipients(includeLive:false)))
            let heading:String
            let context:String
            let result:String
            var recentWidth:CGFloat = 332
            var rowWidth:CGFloat = 194
            if index < 4 {
                let (provider,requested,next) = changes[index]
                s.provider = provider
                s.driveConsent = true
                s.mode = requested
                var config = s.sessionConfig(at:SessionConfig().brainURL)
                config.captureEnabled = false
                config.inputTap = false
                let session = ClientSession(config:config)
                s.session = session
                s.brainSession = "fixture"
                s.wire(session)
                s.brainIsRunning = { true }
                var stopping = false
                s.stopOwnBrain = { _ in stopping = true }
                s.chooseModel(next)
                check(stopping && s.session === session && s.effectiveMode != config.mode)
                session.events.task(TaskUpdated(taskID:"1",state:"active",title:"Open the notes"))
                let active = s.current!.mode
                session.events.task(TaskUpdated(taskID:"1",state:"done",title:"Open the notes"))
                let data = HistoryStore.encoded(s.tasks,session:s.brainSession)!
                let saved = try JSONDecoder().decode([TaskRecord].self,from:data)
                check(saved.count == 1 && saved[0].steps.isEmpty)
                check(active == saved[0].mode && active == (changed ? config.mode : s.effectiveMode).rawValue)
                check(session.connection.task == nil && session.connection.sentFrames == 0)
                s.tasks = saved
                print("CHANGE \(provider) -> \(next) | switch=\(requested.rawValue) | session=\(config.mode.rawValue) | next=\(s.effectiveMode.rawValue) | active=\(active) | saved=\(saved[0].mode)")
                heading = "\(provider) → \(next) with \(requested.title) selected"
                context = "The current session reports its task while the model is changing."
                result = "Session    \(config.mode.rawValue)      Saved    \(saved[0].mode)"
            } else if index == 4 {
                s.tasks = [task("1","Open the notes","dry-run"),task("2","Open the notes","background"),task("3","Open the notes","guide")]
                heading = "Three completed requests with the same title"
                context = "Dry-run, Background and Guide are saved in that order."
                result = changed ? "All three modes are visible." : "Every row shows the same checkmark."
            } else if index == 5 {
                let steps = [
                    Step(id:"1",line:"click 20 40",text:"Clicked",status:.done,via:"dry-run"),
                    Step(id:"2",line:"click 60 80",text:"Clicked",status:.done,via:"hid-events")
                ]
                s.tasks = [task("1","Review the notes","drive","done",steps),task("2","Open the notes","drive")]
                heading = "A Drive session contains a simulated step"
                context = "Only the first request has a recorded dry-run command."
                result = changed ? "The full description retains Drive." : "The two mode descriptions both say Drive."
            } else if index == 6 {
                s.tasks = [task("1",String(repeating:"Check the shared calendar for the meeting ",count:3),"dryRun","stopped"),
                           task("2",String(repeating:"查看项目状态", count:8),"guide","queued")]
                heading = "Long titles and older records"
                context = "A stopped dry run and queued Guide task in narrower rows."
                result = changed ? "Status and mode remain distinct." : "Only the status is available to the reader."
                recentWidth = 254
                rowWidth = 166
            } else {
                s.tasks = [task("1","Review the draft","future","interrupted"), task("2","Check the time","dry-run")]
                heading = "An unrecognized saved value"
                context = "The app cannot infer this older record's mode from today's settings."
                result = changed ? "The app labels the mode as unknown." : "The raw value reaches the detail line."
            }
            let history = HistoryView(state:s)
            let popover = PopoverView(state:s)
            let dark = index == 6 || index == 7
            let height:CGFloat = 132
            func host(_ view:AnyView, width:CGFloat) -> (NSWindow, NSHostingView<AnyView>) {
                let r = CGRect(x:0,y:0,width:width+20,height:height+16)
                let window = NSWindow(contentRect:r,styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                let body = view.frame(width:width,height:height,alignment:.center)
                    .padding(.horizontal,10).padding(.vertical,8)
                    .background(Theme.Palette.surface).environment(\.colorScheme,dark ? .dark : .light)
                    .environment(\.accessibilityEnabled,true)
                let host = NSHostingView(rootView:AnyView(body))
                window.contentView = host
                return (window,host)
            }
            let left = host(AnyView(popover.recent),width:recentWidth)
            let column = VStack(alignment:.leading,spacing:7) {
                ForEach(s.recent) { record in history.row(record) }
            }
            let right = host(AnyView(column),width:rowWidth)
            defer { left.0.orderOut(nil); right.0.orderOut(nil) }
            for _ in 0..<5 {
                left.1.layoutSubtreeIfNeeded()
                right.1.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(14))
            }
            check(!left.0.isVisible && !right.0.isVisible && !deck.isVisible)
            check(left.1.frame.width == recentWidth+20 && right.1.frame.width == rowWidth+20)
            let recent = values(left.1).filter { $0 != "Recent" && !$0.isEmpty }
            let sidebar = values(right.1).filter { !$0.isEmpty }
            print("ROW \(index+1) | widths=\(Int(recentWidth))/\(Int(rowWidth)) | recent=\(recent) | history=\(sidebar)")
            check(recent == sidebar && sidebar.count == s.recent.count)
            check(sidebar[0].contains(wanted[index]) == changed)
            let meta = history.meta(s.recent[0],waited:0)
            print("META \(index+1) | \(meta)")
            func image(_ view:NSView) -> NSImage {
                let rep = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
                view.cacheDisplay(in:view.bounds,to:rep)
                let image = NSImage(size:view.bounds.size)
                image.addRepresentation(rep)
                return image
            }
            let start = clock.now
            for tick in 0..<ticks {
                let leftImage = image(left.1)
                let rightImage = image(right.1)
                let page = VStack(alignment:.leading,spacing:11) {
                    Text(changed ? "AFTER    /    RECORDED SESSION MODE" : "BEFORE    /    MAIN 97ea463f")
                        .font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(heading).font(.system(size:23,weight:.semibold))
                    Text(context).font(.system(size:16))
                    HStack(alignment:.top,spacing:14) {
                        VStack(alignment:.leading,spacing:6) {
                            Text("Recent    /    \(Int(recentWidth)) pt")
                            Image(nsImage:leftImage).clipShape(RoundedRectangle(cornerRadius:11))
                        }.frame(width:352,alignment:.leading)
                        VStack(alignment:.leading,spacing:6) {
                            Text("History rows    /    \(Int(rowWidth)) pt")
                            Image(nsImage:rightImage).clipShape(RoundedRectangle(cornerRadius:11))
                        }.frame(width:214,alignment:.leading)
                    }.font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Text(result).font(.system(size:18,weight:.semibold,design:.monospaced)).foregroundStyle(accent)
                    Text("First row's accessibility value").font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Text(sidebar[0]).font(.system(size:19,weight:.semibold))
                    Text(meta).font(.system(size:15)).foregroundStyle(.secondary)
                    Spacer(minLength:0)
                    Text("Mac native views   •   Synthetic task updates   •   No connection or input")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                card.rootView = AnyView(page)
                card.frame = rect
                card.layoutSubtreeIfNeeded()
                let bitmap = card.bitmapImageRepForCachingDisplay(in:rect)!
                card.cacheDisplay(in:rect,to:bitmap)
                let file = folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try bitmap.representation(using:.png,properties:[:])!.write(to:file)
                if ticks > 1 { try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1)))) }
            }
        }
    }
}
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
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.mode-demo \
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
    try line("before-demo.log","CHANGE Demo -> OpenAI | switch=drive"),
    try line("before-demo.log","CHANGE OpenAI -> Demo | switch=drive"),
    try line("before-tests.log","✘ Test tasksKeepTheirSessionModeDuringAModelChange() failed"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","CHANGE Demo -> OpenAI | switch=drive"),
    try line("after-demo.log","CHANGE OpenAI -> Demo | switch=drive"),
    try line("after-tests.log","✔ Test tasksKeepTheirSessionModeDuringAModelChange() passed"),
    try line("after-tests.log","✔ Test recentAndHistoryIdentifyTheRecordedModeAlongsideStatus() passed"),
    try line("after-tests.log","✔ Test oldHistoryUsesKnownModeNamesWithoutGuessing() passed"),
    try line("after-tests.log","✔ Test run with")
]
let rect = CGRect(x:0,y:0,width:1276,height:492)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac task history    /    A session keeps its own mode when the provider changes")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main 97ea463f").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Same regressions plus History, task bookkeeping, command box and onboarding checks")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("The first two lines in each run show the session mode and the value read back from encoded History.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Unstarted sessions    /    Native offscreen controls")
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
for side in before after; do test "$(find "$side-frames" -name '*.png'|wc -l|tr -d ' ')" = 80; done
xcrun swift -swift-version 6 Transcript.swift
ffmpeg -hide_banner -y -filter_complex_threads 1 \
  -threads 1 -framerate 4 -i 'before-frames/%03d.png' -threads 1 -framerate 4 -i 'after-frames/%03d.png' \
  -threads 1 -loop 1 -framerate 4 -t 8 -i 'TestTranscript.png' \
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:740:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:740:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an task-mode.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json task-mode.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i task-mode.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i task-mode.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,331),scale=884:-1,tile=2x5' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 task-mode.mp4
END_render_sh
cd "$root"
sh modules.sh main "$root"
sh check.sh before "$root/after"
sh compile.sh after "$root/after"
sh check.sh after "$root/after"
sh classification.sh
TICKS=10 sh record.sh
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ]; then sh compat.sh with2579 with3246 with3278 withAll; fi
