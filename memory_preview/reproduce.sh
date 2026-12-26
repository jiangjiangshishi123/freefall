#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
py=$(printenv PYTHON || echo "$PWD/.venv/bin/python")
if [ ! -x "$py" ]; then py=$(command -v python3); fi
base=97ea463fa60fb9d44dce1b1114b1c0ff58abacb9
head=1da5236d44620c9d54861a38792fc2f8c8f5df88
test "$(git rev-parse "$head^")" = "$base"
git diff --check "$base" "$head"
git diff --stat "$base" "$head"
while read -r oid name; do
    test "$(git rev-parse "$head:$name")" = "$oid"
done <<'TEST_BLOBS'
bbb9948faa1157d8d936d5a256a44b3d6a123fdb app/Tests/FreefallAppTests/MemorySummaryTests.swift
f6dbe9b4cddba765e6b99ab27320e94a9f276043 app/Tests/FreefallCoreTests/MemoryContextTests.swift
TEST_BLOBS
root=$(mktemp -d)
echo "Temporary Mac summary checks in $root"
mkdir -p "$root/trees/main" "$root/trees/after"
git archive "$base" app src | tar -xf - -C "$root/trees/main"
git archive "$head" app src | tar -xf - -C "$root/trees/after"
cmp "$root/trees/main/src/freefall/server/session.py" "$root/trees/after/src/freefall/server/session.py"
if [ "$WITH_RELATED" = 1 ]; then
    mac=$head
    while read -r number branch tree; do
        test "$(git merge-tree --write-tree "$head" "$branch")" = "$tree"
        case "$number" in
           1615|2087)
              mkdir -p "$root/trees/with$number"
              git archive "$tree" app | tar -xf - -C "$root/trees/with$number" ;;
           3289|3299) mac=$(git merge-tree --write-tree --merge-base="$base" "$mac" "$branch") ;;
        esac
    done <<'BRANCHES'
1615 0455da29a848dd75552b4e53975c55749da4bdda 4cdfeb293d234b8626236f29cbfbb0a1382b6734
2087 f506d1e47b48a4089cf8a2a28146cca5f0d7aa61 e193f5eed4dbf428d189172fddbc432f3aa9b0b3
3289 aca3c56e7c1bf6b4d4f37ef5fcaed72111bd668c a4f07fe5a22be6fc178f98e83bf30584a5bb0d2f
3299 4c509ff518224283444910e9f903f574c6a1ae9a dfadb0861e4cf0ecde2924014aade3db81132d1d
BRANCHES
    test "$mac" = 657135dec279218dd412a4a115ff0ca08d9ca399
    mkdir -p "$root/trees/withMac"
    git archive "$mac" app | tar -xf - -C "$root/trees/withMac"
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
cat > "$root/link.sh" <<'END_link_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
label=$1
action=$2
src=$3
out="$root/$label-build"
mkdir -p "$out"
if [ "$label" = before ]; then libs="$root/main-build"; else libs="$out"; fi
set -- "$libs/FreefallApp.o" "$libs/FreefallCore.o" "$libs/FreefallClient.o"
tests="$src/app/Tests"
case "$action" in
    tests) set -- "$@" "$root/main-runner.swift" "$tests/FreefallAppTests/MemorySummaryTests.swift" \
               "$tests/FreefallCoreTests/MemoryContextTests.swift" "$tests/FreefallCoreTests/CompanionTests.swift"
           case "$label" in
             with1615) set -- "$@" "$tests/FreefallAppTests/MemorySettingsTests.swift" "$tests/FreefallAppTests/OpenMemoryRefreshTests.swift" ;;
             withMac) set -- "$@" "$tests/FreefallAppTests/AppNoteEditingTests.swift" "$tests/FreefallAppTests/OnboardingAccessibilityTests.swift" "$tests/FreefallAppTests/SettingsDestinationTests.swift" "$tests/FreefallAppTests/SettingsNavigationTests.swift" ;;
           esac ;;
    demo) set -- "$@" "$root/Demo.swift" ;;
    *) exit 2 ;;
esac
platform=$(xcrun --sdk macosx --show-sdk-platform-path)
fw="$platform/Developer/Library/Frameworks"
plugins="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
xcrun swiftc -swift-version 5 -j1 -Onone -parse-as-library -target arm64-apple-macos14.0 -module-name Probe \
  -I "$libs" -F "$fw" -Xlinker -rpath -Xlinker "$fw" -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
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
src=$2
sh "$root/link.sh" "$label" tests "$src" > "$root/$label-tests-build.log" 2>&1 || { tail -n20 "$root/$label-tests-build.log"; exit 1; }
home=$(mktemp -d "$root/check.XXXXXX")
set -- --no-parallel
if [ "$label" = before ];then set -- "$@" --filter 'MemoryContextTests|memorySyncOmitsAWholeEntryAndRespectsTheMemorySwitch';fi
ret=0
env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.memory-context \
    "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (run with|memorySyncOmits|keepTheQualifier|countScalars|aSectionStarts|oversizedFirstEntry)|^✘ Test .+ failed after' "$root/$label-tests.log" | cut -c1-156 | tail -n16
if [ "$label" = before ];then test "$ret" = 1;else test "$ret" = 0;fi
END_check_sh
cat > "$root/compat.sh" <<'END_compat_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@"; do
  echo "$label"
  dir="$root/trees/$label"
  cmp "$root/trees/after/app/Tests/FreefallCoreTests/MemoryContextTests.swift" "$dir/app/Tests/FreefallCoreTests/MemoryContextTests.swift"
  cmp "$root/trees/after/app/Tests/FreefallAppTests/MemorySummaryTests.swift" "$dir/app/Tests/FreefallAppTests/MemorySummaryTests.swift"
  if [ "$label" = with1615 ];then
     mkdir -p "$root/$label-build"
     for target in FreefallCore FreefallClient;do
         diff -qr "$root/trees/after/app/Sources/$target" "$dir/app/Sources/$target"
         cp -p "$root/after-build/$target.o" "$root/after-build/$target.swiftmodule" "$root/$label-build/"
     done
  fi
  sh "$root/modules.sh" "$label" "$root/trees" > "$root/$label-build.log" 2>&1 || { tail -n16 "$root/$label-build.log";exit 1; }
  sh "$root/check.sh" "$label" "$dir"
done
END_compat_sh
cat > "$root/Bounds.swift" <<'END_Bounds_swift'
import Foundation
import FreefallCore

// Build an independent list of all possible complete prefixes in saved order.
@main struct Bounds {
    static func main() {
        let marker = "[No complete memory entry fits.]"
        let fragments = ["x", "中", "\u{2067}مرحبا\u{2069}", "e\u{301}", "👩🏽‍💻", "one | two\nthree", "e"+String(repeating:"\u{301}",count:9)]
        var cases=0, notices=0, shorter=0
        for n in 0...12 {
            for m in 0...12 {
                for shift in fragments.indices {
                    func entries(_ count:Int, _ tag:String) -> [MemoryStore.Entry] {
                        (0..<count).map { i in
                            let fragment=fragments[(i+shift)%fragments.count]
                            let item=tag+String(i)+" "+String(repeating:fragment,count:195)
                            return .init(text:String(item.prefix(200)),at:Date(timeIntervalSince1970:0))
                        }
                    }
                    var c=MemoryStore.Contents()
                    c.preferences=entries(n,"p")
                    c.tasks=entries(m,"t")
                    let items=c.preferences+c.tasks
                    let fullPrefixes=(0...items.count).map { length -> String in
                        var lines=[String]()
                        let p=Array(c.preferences.prefix(length))
                        let t=Array(c.tasks.prefix(max(0,length-n)))
                        if !p.isEmpty { lines.append("Stated preferences: "+p.map(\.text).joined(separator:" | ")) }
                        if !t.isEmpty { lines.append("Recent tasks (newest first): "+t.map(\.text).joined(separator:" | ")) }
                        return lines.joined(separator:"\n")
                    }
                    let old=fullPrefixes.last!.prefixScalars(1500)
                    let longest=fullPrefixes.last(where:{$0.unicodeScalars.count<=1500})!
                    let actual=MemoryStore.context(c)
                    if !items.isEmpty && longest.isEmpty {
                        precondition(actual==marker)
                        notices+=1
                    } else {
                        precondition(actual.utf8.elementsEqual(longest.utf8) && old.utf8.starts(with:actual.utf8))
                        if actual.utf8.count<old.utf8.count { shorter+=1 }
                    }
                    precondition(actual.unicodeScalars.count<=1500)
                    cases+=1
                }
            }
        }
        print("Full-prefix comparisons=\(cases) | shortened=\(shorter) | fixed notices=\(notices) | unexpected text=0")
    }
}
END_Bounds_swift
cat > "$root/bounds.sh" <<'END_bounds_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
lib="$root/after-build"
xcrun swiftc -swift-version 5 -j1 -parse-as-library -target arm64-apple-macos14.0 -I "$lib" \
    "$root/Bounds.swift" "$lib/FreefallCore.o" -o "$lib/bounds"
home=$(mktemp -d "$root/check.XXXXXX")
env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin "$lib/bounds"
END_bounds_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

@main struct Demo {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        setbuf(stdout,nil)
        HistoryStore.enabled=false
        let env=ProcessInfo.processInfo.environment
        let home=URL(fileURLWithPath:env["HOME"]!)
        let folder=URL(fileURLWithPath:env["FRAMES"]!)
        let changed=env["BUILD"]=="after"
        let ticks=Int(env["TICKS"]!)!
        let clock=ContinuousClock()
        let rect=CGRect(x:0,y:0,width:614,height:497)
        let frame=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        let card=NSHostingView(rootView:AnyView(EmptyView()))
        frame.appearance=NSAppearance(named:.aqua)
        frame.contentView=card
        defer {frame.orderOut(nil)}
        let accent=changed ? Color(red:0,green:0.38,blue:0.26) : Color(red:0.65,green:0.20,blue:0.05)
        let phase=changed ? "AFTER    /    COMPLETE SAVED ENTRIES" : "BEFORE    /    MAIN 97ea463f"
        func check(_ ok:Bool,_ line:Int = #line) {
            if !ok { print("Unexpected result on line",line);exit(1) }
        }
        let titles=["A short summary", "A condition at the end of a preference", "One task falls outside the budget",
                    "Exactly 1,500 Unicode scalars", "One more scalar", "The first entry alone is too large",
                    "Memory is switched off", "There are no saved entries"]
        let conditional="I prefer using dark mode on the calendar and planning pages only when presenting at night."
        let expected=[0,9,1,0,1,2,0,0]
        for index in titles.indices {
            let dir=home.appendingPathComponent("fixture-\(index)")
            let memory=MemoryStore(directory:dir)
            let suite="ai.freefall.memory-demo.\(UUID())"
            KeychainStore.service=suite
            let store=UserDefaults(suiteName:suite)!
            defer {store.removePersistentDomain(forName:suite)}
            store.set("Local",forKey:"provider")
            let filler=(1...7).map { i in "Page \(i) " + String(repeating:"a",count:193) }
            let heading="Recent tasks (newest first): "
            let prefix=heading+filler.reversed().joined(separator:" | ")+" | "
            let suffix=" | Cafe\u{301} 👩🏽‍💻 \u{2067}مرحبا\u{2069}"
            let room=MemoryStore.maxContextChars-prefix.unicodeScalars.count-suffix.unicodeScalars.count
            let exact=String(repeating:"x",count:room)+suffix
            switch index {
            case 0: memory.record(task:"I prefer notes in a single column")
            case 1,6:
                memory.record(task:conditional)
                for i in 1...7 {
                    let p="I prefer the notes on page \(i) to include "
                    memory.record(task:p+String(repeating:"a",count:MemoryStore.maxEntryChars-p.count))
                }
            case 2,3,4:
                memory.record(task:index==2 ? String(repeating:"b",count:200) : exact+(index==4 ? "!" : ""))
                for t in filler { memory.record(task:t) }
            case 5:
                memory.record(task:"An older entry that must stay out")
                let cluster="e"+String(repeating:"\u{301}",count:8)
                memory.record(task:String(repeating:cluster,count:200))
            default: break
            }
            let saved=MemoryStore(directory:dir)
            let bytes=try? Data(contentsOf:saved.url)
            let state=AppState(store:store,memory:saved)
            state.keyIsSaved = { _ in false }
            state.savedKeyAccounts = { [] }
            state.brainKeys = { _ in [:] }
            state.readPermissions = { .init(screenRecording:false,accessibility:false,microphone:.denied) }
            state.ensureBrain = { _,_ in preconditionFailure() }
            state.companion.memoryEnabled = index != 6
            var cfg=SessionConfig()
            cfg.captureEnabled=false
            cfg.inputTap=false
            let client=ClientSession(config:cfg)
            state.session=client
            state.status = .connected
            var messages=[String]()
            client.connection.sentTap = { event in
                if event.type == EventType.memorySet, let text=event.data["text"]?.string {messages.append(text)}
            }
            state.sendMemory()
            check(messages.count==1 && client.connection.task==nil && client.connection.sentFrames==0)
            let text=messages[0]
            let count=text.unicodeScalars.count
            check(text.utf8.elementsEqual(state.memoryContext.utf8) && count<=1500)
            let label:String
            let explanation:String
            switch index {
            case 0:
                check(text.contains("single column"))
                label="Both entries fit."
                explanation="The same preference and task reach the outgoing message."
            case 1:
                check(saved.contents.preferences.last?.text==conditional)
                check(changed ? !text.contains("dark mode") : text.hasSuffix("calendar and planning pages"))
                label=changed ? "No partial preference is sent." : "The condition is missing."
                explanation="The saved preference ends with “only when presenting at night.”"
            case 2:
                check(changed ? !text.contains("bbbb") : text.hasSuffix("bbbb"))
                label=changed ? "Seven complete tasks are included." : "The eighth task is cut short."
                explanation="Eight synthetic tasks contain 200 characters each."
            case 3:
                check(count==1500 && text.utf8.elementsEqual((prefix+exact).utf8))
                label="The last entry fits exactly."
                explanation="The test includes combining marks, emoji and right-to-left text."
            case 4:
                check(changed ? !text.contains("Cafe") : text.utf8.elementsEqual((prefix+exact).utf8))
                label=changed ? "The last entry stays out." : "The last scalar disappears."
                explanation="The same final entry now ends with one additional character."
            case 5:
                check(changed ? text=="[No complete memory entry fits.]" : count==1500)
                check(!text.contains("An older entry"))
                label=changed ? "Only a fixed notice is sent." : "The first item is fragmented."
                explanation="200 composed characters occupy 1,800 scalars. No older item moves up."
            case 6:
                check(text.isEmpty && bytes != nil)
                label="The outgoing summary is empty."
                explanation="Turning Memory off keeps the local file intact."
            default:
                check(text.isEmpty && bytes == nil)
                label="An empty store still sends empty text."
                explanation="There is no placeholder in the normal empty case."
            }
            try Data(text.utf8).write(to:folder.appendingPathComponent("case-\(index+1).txt"))
            let mic=MicrophonePermission(readStatus:{.denied},request:{preconditionFailure()})
            let pane=SettingsView(state:state,mic:mic,memoryContents:saved.contents)
            let content=VStack(alignment:.leading,spacing:10) { pane.memorySection }
                .toggleStyle(CanopySwitch()).padding(14)
                .frame(width:520,alignment:.topLeading).fixedSize(horizontal:false,vertical:true)
                .background(Theme.Palette.surface).environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light)
            let host=NSHostingView(rootView:content)
            let window=NSWindow(contentRect:CGRect(origin:.zero,size:host.fittingSize),
                                styleMask:.borderless,backing:.buffered,defer:false)
            window.appearance=NSAppearance(named:.aqua)
            window.contentView=host
            defer {window.orderOut(nil)}
            for _ in 0..<6 {host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(18))}
            var notices=[String]()
            var height:CGFloat=0
            for child in host.accessibilityChildren() ?? [] {
                let node=child as AnyObject
                guard node.accessibilityRole?() == .staticText, let value:String=node.accessibilityValue?(),
                      value.contains("fit in this summary") || value.hasPrefix("Kept only on this Mac") else {continue}
                if value.contains("fit in this summary") {notices.append(value)}
                if let f=node.accessibilityFrame?() {
                    height=max(height,host.convert(window.convertFromScreen(f),from:nil).maxY)
                }
            }
            let omitted=expected[index]
            let intended=omitted==1 ? "One saved entry does not fit in this summary. It stays in Memory."
                                    : "\(omitted) saved entries do not fit in this summary. They stay in Memory."
            check(notices == (changed && omitted>0 ? [intended] : []))
            check(height>40 && height<160)
            check((try? Data(contentsOf:saved.url))==bytes && !window.isVisible && !frame.isVisible)
            let marker=notices.isEmpty ? "none" : "\(omitted)"
            print("CASE \(index+1) | entries=\(saved.contents.preferences.count+saved.contents.tasks.count) | scalars=\(count) | omitted notice=\(marker) | file unchanged=true | socket=false")
            let start=clock.now
            for tick in 0..<ticks {
                let bmp=host.bitmapImageRepForCachingDisplay(in:host.bounds)!
                host.cacheDisplay(in:host.bounds,to:bmp)
                let image=NSImage(size:host.bounds.size)
                image.addRepresentation(bmp)
                let page=VStack(alignment:.leading,spacing:12) {
                    Text(phase).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(titles[index]).font(.system(size:24,weight:.semibold))
                    Text(explanation).font(.system(size:16)).lineLimit(2).frame(height:42,alignment:.topLeading)
                    Text("Settings → Privacy → Memory").font(.system(size:16,weight:.medium)).foregroundStyle(.secondary)
                    Image(nsImage:image).frame(width:520,height:ceil(height)+7,alignment:.topLeading).clipped()
                        .frame(width:562,height:148).background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                    Text(label).font(.system(size:20,weight:.semibold)).foregroundStyle(accent)
                    Text("memory.set    \(count) scalars     Omission count    \(marker)")
                        .font(.system(size:16,weight:.medium,design:.monospaced))
                    Text("Stored file unchanged    •    No socket or model call")
                        .font(.system(size:16,weight:.medium))
                    Spacer(minLength:0)
                    Text("Native Mac controls    /    Synthetic entries    /    Message observed locally")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                card.rootView=AnyView(page)
                card.frame=rect
                card.layoutSubtreeIfNeeded()
                let result=card.bitmapImageRepForCachingDisplay(in:rect)!
                card.cacheDisplay(in:rect,to:result)
                let file=folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try result.representation(using:.png,properties:[:])!.write(to:file)
                if ticks>1 {try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1))))}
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
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.memory-demo \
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
    try line("before-demo.log","CASE 2 |"),
    try line("before-tests.log","✘ Test keepTheQualifierOrOmitTheEntirePreference() failed"),
    try line("before-tests.log","✘ Test memorySyncOmitsAWholeEntryAndRespectsTheMemorySwitch() failed"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","CASE 2 |"),
    try line("after-demo.log","CASE 6 |"),
    try line("after-tests.log","✔ Test keepTheQualifierOrOmitTheEntirePreference() passed"),
    try line("after-tests.log","✔ Test countScalarsIncludingHeadingsAndSeparators() passed"),
    try line("after-tests.log","✔ Test memorySyncOmitsAWholeEntryAndRespectsTheMemorySwitch() passed"),
    try line("after-tests.log","✔ Test run with")
]
let rect = CGRect(x:0,y:0,width:1228,height:497)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac Memory    /    A saved preference keeps its qualifier or stays out of the summary")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main 97ea463f").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Same regressions plus the existing companion and local storage tests")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:17,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("Case 2 omits a partial preference. In case 6 a fixed notice preserves the session without any saved text.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Synthetic entries    /    Native offscreen controls")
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
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:778:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:778:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an memory-summary.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json memory-summary.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i memory-summary.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i memory-summary.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,331),scale=884:-1,tile=2x5' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 memory-summary.mp4
END_render_sh
cat > "$root/server-check.py" <<'END_server_check_py'
import asyncio
import json
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0,str(Path(sys.argv[1]).resolve()/"src"))
from freefall.server import session as server

assert Path(server.__file__).resolve().is_relative_to((Path(sys.argv[1])/"src").resolve())
assert server.MAX_MEMORY_CHARS==2000

async def check(name, body):
    # Only exercise the receiver of memory.set, with an inert warming hook.
    state=SimpleNamespace(memory="previous",_history=["earlier task"],start_warming=lambda:None)
    await server.Session.receive(state,json.dumps({"type":"memory.set","data":{"text":body}}))
    assert state.memory == body
    assert len(state._history) == int(bool(body))
    if body:
        hint=server.memory_hint(state.memory)
        segment=hint.split(server.MEMORY_START+"\n",1)[1].split("\n"+server.MEMORY_END,1)[0]
        assert segment == body
    print(name,"scalars",len(body),"previous tasks retained",len(state._history))

async def main():
    await check("empty","")
    await check("nonempty fallback","[No complete memory entry fits.]")
    await check("Mac limit","a"*1499+"界")
    await check("server limit","a"*1999+"界")
    for fixture in sys.argv[2:]:
        path=Path(fixture)
        await check(path.name,path.read_text())

asyncio.run(main())
END_server_check_py
cd "$root"
sh modules.sh main "$root/trees"
sh check.sh before "$root/trees/after"
sh modules.sh after "$root/trees"
sh check.sh after "$root/trees/after"
sh bounds.sh
TICKS=10 sh record.sh
home=$(mktemp -d "$root/check.XXXXXX")
for side in before after; do
    echo "$side Python receiver"
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1         "$py" "$root/server-check.py" "$root/trees/after" "$root/$side-frames/"case-*.txt
done
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ]; then sh compat.sh with1615 with2087 withMac; fi
