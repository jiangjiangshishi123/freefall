#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
base=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=e0db7ffa239dcfcfff92e0bb866154a5063011be
test "$(git rev-parse "$head^")" = "$base"
test "$(git rev-parse "$head:app/Tests/FreefallAppTests/HistoryNavigationTests.swift")" = 4734ec13d8cec20027e03dcc469bd072dbf42243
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
    cmp "$root/after/app/Tests/FreefallAppTests/HistoryNavigationTests.swift" "$root/$1/app/Tests/FreefallAppTests/HistoryNavigationTests.swift"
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
3311 b8dff177ecb69363fbc409987a29edaed70412e6 86868c872afaede9475683352b2186e3197122cf
3299 4c509ff518224283444910e9f903f574c6a1ae9a c4e4b1948b9ce593ea21db1cae19b3912ac2d8fe
2579 d8fc55adb9638c0bfc61477815e52e2623abccee c30fe69c765d2dbb5ef4ed92bfee3ed2d04236f3
3246 9e3711c0460dee1ba3d2a6cc4b0f9c46ce1244ab 2885f94bdb703ebcea4af859034493e1a7dfb0bb
3278 12a05b7997daaa5c85749d7265f586c84ccfeca8 e774472ac997a7904cbd708a00688f1db8a62272
BRANCHES
    test "$all" = 2ed2ab0abc2d1d5dce43f15f2d9680c0e0deed9f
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
       "$tests/TaskBookTests.swift" "$tests/HistoryNavigationTests.swift" "$tests/PopoverLayoutTests.swift"
       for f in SettingsNavigationTests SettingsDestinationTests TaskModeTests HistoryReplayGuardTests HistoryReplayTests AnswerCardScrollTests AnswerCardTests; do
           if [ -s "$tests/$f.swift" ]; then set -- "$@" "$tests/$f.swift"; fi
       done ;;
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
if [ "$label" = before ]; then set -- "$@" --filter 'seeAllClearsTheHistorySearchAndTheFooterKeepsIt|recentOpensTheExactRunAndIgnoresAnExpiredButton'; fi
ret=0
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.history-nav-tests \
  "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (seeAllClears|recentOpens|run with)|^✘ Test .+ failed after' "$root/$label-tests.log" | tail -n12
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
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

@main struct NavigationRecording {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        _ = NSApplication.shared
        HistoryStore.enabled = false
        let env = ProcessInfo.processInfo.environment
        let changed = env["BUILD"] == "after"
        let folder = URL(fileURLWithPath:env["FRAMES"]!)
        let ticks = Int(env["TICKS"]!)!
        let clock = ContinuousClock()
        func check(_ valid:Bool, _ line:Int = #line) {
            if !valid { print("Fixture error at",line);exit(1) }
        }
        let suite = "ai.freefall.read-only-history.\(UUID())"
        KeychainStore.service = suite
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        defaults.set("Local",forKey:"provider")
        let state = AppState(store:defaults)
        state.keyIsSaved = { _ in false }
        state.savedKeyAccounts = { [] }
        state.brainKeys = { _ in [:] }
        state.brainIsRunning = { false }
        state.readPermissions = { .init(screenRecording:false,accessibility:false,microphone:.denied) }
        state.recordReadiness = { _ in }
        state.frontmostPID = { nil }
        state.chatgptSignIn = .missing
        state.agentAccounts = [.codex:.missing,.claude:.missing,.antigravity:.missing]
        var starts = 0
        state.ensureBrain = { _,_ in starts += 1 }
        let draft = "Review later"
        state.draft = draft
        let stamp = Date().addingTimeInterval(-180)
        let records = ["Read notes","Read notes","Open calendar"].enumerated().map { index,title in
            TaskRecord(id:"row\(index)",run:"fixture/\(index)",title:title,state:"done",
                       started:stamp,ended:stamp.addingTimeInterval(2),mode:"background",
                       notes:["Synthetic detail \(index + 1)"])
        }
        state.tasks = records
        var history:NSWindow?
        var opens=0
        let popover = PopoverView(state:state, openHistory:{
            opens += 1
            if history == nil { history = AppWindows.make("history",state:state) }
        })
        func view(_ content:AnyView, _ width:CGFloat=332) -> NSHostingView<AnyView> {
            let element = content.frame(width:width,height:142,alignment:.center)
                .padding(8).background(Theme.Palette.surface)
                .environment(\.colorScheme,.light).environment(\.accessibilityEnabled,true)
            let host = NSHostingView(rootView:AnyView(element))
            host.frame = CGRect(x:0,y:0,width:width+16,height:158)
            host.layoutSubtreeIfNeeded()
            return host
        }
        func buttons(_ view:NSView) -> [AnyObject] {
            (view.accessibilityChildren() ?? []).map { $0 as AnyObject }.filter { $0.accessibilityRole?() == .button }
        }
        let footer = view(AnyView(popover.footer))
        let historyButton = buttons(footer).first { $0.accessibilityLabel?() == "History" }!
        check(historyButton.accessibilityPerformPress?() == true)
        let window = history!
        window.appearance = NSAppearance(named:.aqua)
        defer { window.orderOut(nil) }
        let content = window.contentView!
        func find<T:NSView>(_ type:T.Type, _ node:NSView) -> T? {
            if let v=node as? T { return v }
            for child in node.subviews { if let hit=find(type,child) { return hit } }
            return nil
        }
        func settle() async throws {
            for _ in 0..<8 {
                window.layoutIfNeeded()
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(18))
            }
        }
        try await settle()
        let table = find(NSTableView.self,content)!
        let search = find(NSSearchField.self,content)!
        check(table.numberOfRows == 4)
        func filter(_ text:String) async throws {
            search.stringValue = text
            search.delegate?.controlTextDidChange?(Notification(name:NSControl.textDidChangeNotification,object:search))
            _ = search.sendAction(search.action,to:search.target)
            try await settle()
        }
        func press(_ node:AnyObject) async throws {
            check(node.accessibilityRole?() == .button && node.accessibilityPerformPress?() == true)
            try await settle()
        }
        func localKey(_ target:NSView, _ code:UInt16, _ text:String, _ flags:NSEvent.ModifierFlags) {
            check(target.window?.isVisible != true)
            let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,
                                       windowNumber:target.window?.windowNumber ?? 0,context:nil,characters:text,
                                       charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!
            target.keyDown(with:event)
        }
        func image(_ target:NSView) -> NSImage {
            let rep = target.bitmapImageRepForCachingDisplay(in:target.bounds)!
            target.cacheDisplay(in:target.bounds,to:rep)
            let result=NSImage(size:target.bounds.size)
            result.addRepresentation(rep)
            return result
        }
        let rect=CGRect(x:0,y:0,width:656,height:488)
        let card=NSHostingView(rootView:AnyView(EmptyView()))
        let frame=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        frame.appearance=NSAppearance(named:.aqua)
        frame.contentView=card
        defer { frame.orderOut(nil) }
        let accent=changed ? Color(red:0,green:0.38,blue:0.26) : Color(red:0.64,green:0.21,blue:0.04)
        let phase=changed ? "AFTER    /    READ-ONLY NAVIGATION" : "BEFORE    /    MAIN 97ea463f"
        var recent = view(AnyView(popover.recent))
        let rows=buttons(recent).filter { $0.accessibilityLabel?() != "See all" }
        check(rows.count == (changed ? 3 : 0))
        func snapshot(_ index:Int,_ heading:String,_ subtitle:String) async throws {
            check(state.tasks.allSatisfy { $0.duration >= 0 })
            let query=search.stringValue
            let count=max(0,table.numberOfRows-1)
            let selection=table.selectedRow
            let value=selection > 0 ? String(selection) : "none"
            let width=Int(recent.bounds.width)-16
            print("STEP \(index+1) | search=\(query.isEmpty ? "empty" : query) | tasks=\(count) | selected=\(value) | opens=\(opens) | draft=\(state.draft==draft) | launches=\(starts)")
            check(state.draft==draft && starts==0 && state.session==nil && state.pendingText.isEmpty && state.mode == .background)
            check(!window.isVisible && !frame.isVisible && history===window && window.contentView===content)
            let start=clock.now
            for tick in 0..<ticks {
                let rec=image(recent)
                let field=image(search)
                let list=image(table)
                let page=VStack(alignment:.leading,spacing:10) {
                    Text(phase).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(heading).font(.system(size:24,weight:.semibold))
                    Text(subtitle).font(.system(size:16))
                    HStack(alignment:.top,spacing:16) {
                        VStack(alignment:.leading,spacing:8) {
                            Text("Command box    /    \(width) pt")
                            Image(nsImage:rec).clipShape(RoundedRectangle(cornerRadius:10))
                            Text("Open History requests    \(opens)")
                                .font(.system(size:15,weight:.medium,design:.monospaced))
                        }.frame(width:348,alignment:.leading)
                        VStack(alignment:.leading,spacing:8) {
                            Text("History sidebar")
                            VStack(spacing:0) {
                                Image(nsImage:field)
                                Image(nsImage:list).frame(width:230,height:180,alignment:.topLeading).clipped()
                            }.padding(.vertical,5).background(.white).clipShape(RoundedRectangle(cornerRadius:10))
                        }
                    }.font(.system(size:16,weight:.medium)).foregroundStyle(.secondary)
                    Text("Visible tasks    \(count)        Selected row    \(value)")
                        .font(.system(size:18,weight:.semibold,design:.monospaced)).foregroundStyle(accent)
                    Text("Ask draft kept    •    No replay    •    No connection")
                        .font(.system(size:16,weight:.medium))
                    Spacer(minLength:0)
                    Text("Native offscreen Mac views    /    Synthetic records    /    Same History window")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(23).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                card.rootView=AnyView(page)
                card.frame=rect
                card.layoutSubtreeIfNeeded()
                let result = card.bitmapImageRepForCachingDisplay(in:rect)!
                card.cacheDisplay(in:rect,to:result)
                let url=folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try result.representation(using:.png,properties:[:])!.write(to:url)
                if ticks>1 { try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1)))) }
            }
        }
        try await filter("no such task")
        check(window.makeFirstResponder(search))
        try await press(historyButton)
        check(table.numberOfRows==0 && search.stringValue=="no such task")
        try await snapshot(0,"Open History from the footer","The existing search stays in place.")
        let all=buttons(recent).first { $0.accessibilityLabel?()=="See all" }!
        try await press(all)
        check(table.numberOfRows == (changed ? 4 : 0))
        try await snapshot(1,"Choose See all in Recent",changed ? "The old search clears. All three tasks return." : "An earlier search still hides every task.")
        if changed { try await press(rows[1]) }
        check(table.selectedRow == (changed ? 2 : -1))
        try await snapshot(2,"Inspect the second run named Read notes",changed ? "The second run is selected by its saved identity." : "Recent has no button to inspect a run.")
        if changed {
            check(window.makeFirstResponder(table))
            localKey(table,126,String(UnicodeScalar(NSUpArrowFunctionKey)!),[.function,.numericPad])
            try await settle()
            check(table.selectedRow==1)
        }
        try await snapshot(3,"Move up in the History list",changed ? "The test list selects the first row without reopening History." : "The old filter leaves no row to navigate.")
        try await filter("calendar")
        check(table.numberOfRows==2)
        if changed { try await press(rows[1]) }
        check(table.numberOfRows == (changed ? 4 : 2))
        try await snapshot(4,"A filter hides the requested run",changed ? "Opening the second run reveals it again." : "The sidebar still shows only the calendar task.")
        state.tasks[2].title="Open calendar and check the Wednesday planning notes"
        try await settle()
        let narrow=view(AnyView(popover.recent),254)
        recent=narrow
        let narrowRows=buttons(narrow).filter { $0.accessibilityLabel?() != "See all" }
        if changed { try await press(narrowRows[2]) }
        check(!changed || table.selectedRow==3)
        try await snapshot(5,"Inspect a long title in a narrow box",changed ? "The full row is an inspection button." : "The long title is static text.")
        var replacement=state.tasks.removeLast()
        try await settle()
        let before=opens
        if changed { _ = narrowRows[2].accessibilityPerformPress?() }
        try await settle()
        check(opens==before && table.selectedRow == -1)
        recent=view(AnyView(popover.recent),254)
        try await snapshot(6,"The requested record disappears",changed ? "A stale button cannot open a different task." : "Two recent tasks remain hidden by the search.")
        replacement.run = "new/2"
        replacement.started = stamp.addingTimeInterval(40)
        replacement.ended = replacement.started.addingTimeInterval(2)
        state.tasks.append(replacement)
        try await settle()
        if changed { _ = narrowRows[2].accessibilityPerformPress?() }
        try await settle()
        check(opens==before && (!changed || table.selectedRow == -1))
        recent=view(AnyView(popover.recent),254)
        try await snapshot(7,"A different run reuses the old ID",changed ? "No replacement is selected. The stale request stays ignored." : "The previous filter still limits the list.")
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
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.nav-demo \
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
    try line("before-demo.log","STEP 2 |"),
    try line("before-tests.log","✘ Test seeAllClearsTheHistorySearchAndTheFooterKeepsIt() failed"),
    try line("before-tests.log","✘ Test recentOpensTheExactRunAndIgnoresAnExpiredButton() failed"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","STEP 2 |"),
    try line("after-demo.log","STEP 3 |"),
    try line("after-demo.log","STEP 8 |"),
    try line("after-tests.log","✔ Test seeAllClearsTheHistorySearchAndTheFooterKeepsIt() passed"),
    try line("after-tests.log","✔ Test recentOpensTheExactRunAndIgnoresAnExpiredButton() passed"),
    try line("after-tests.log","✔ Test run with")
]
let rect = CGRect(x:0,y:0,width:1312,height:488)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac History    /    See all clears the old filter and Recent opens the selected run")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main 97ea463f").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Same regressions plus History, task bookkeeping, command box and onboarding checks")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("Step 2 clears the search. Step 3 selects the second matching title. Step 8 declines a stale request.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Synthetic tasks    /    Native offscreen controls")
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
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:714:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:714:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an history-navigation.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json history-navigation.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i history-navigation.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i history-navigation.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,331),scale=884:-1,tile=2x5' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 history-navigation.mp4
END_render_sh
cd "$root"
sh modules.sh main "$root"
sh check.sh before "$root/after"
sh compile.sh after "$root/after"
sh check.sh after "$root/after"
TICKS=10 sh record.sh
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ]; then sh compat.sh withAll with3311 with3299 with2579 with3246 with3278; fi
