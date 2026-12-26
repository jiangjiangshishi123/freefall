#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
py=$(printenv PYTHON || echo "$PWD/.venv/bin/python")
if [ ! -x "$py" ];then py=$(command -v python3);fi
base=d39501b304e91aaad5c1e28ef16f0a8408ca9446
head=393ed1f638439e2f469662598e2bc73979fd5394
test "$(git rev-parse "$head^")" = "$base"
git diff --check "$base" "$head"
git diff --stat "$base" "$head"
while read -r oid name;do
    test "$(git rev-parse "$head:$name")" = "$oid"
done <<'TEST_BLOBS'
271fa92325a7e6840cbb8a776c8ebbd8a8ab3e51 app/Tests/FreefallAppTests/InsertPreviewTests.swift
TEST_BLOBS
root=$(mktemp -d)
echo "Temporary Mac text previews in $root"
mkdir -p "$root/trees/before" "$root/trees/after"
git archive "$base" app src | tar -xf - -C "$root/trees/before"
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
3278 12a05b7997daaa5c85749d7265f586c84ccfeca8 a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a be28cc6b92e3a8b79a422c75c050a1555fcc7c6f
3299 4c509ff518224283444910e9f903f574c6a1ae9a 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 c53d72c5f2a96db0f9c09690b35ce589ba8691fa
3311 b8dff177ecb69363fbc409987a29edaed70412e6 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 0026d01351932a2b5c5c656f0bd47224ed4d0057
3323 e0db7ffa239dcfcfff92e0bb866154a5063011be 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 da7e627533dfe2395615c7937437bd7fa6843cd6
3353 6a86dfb07630c8e43b9f95bd7f02fd2b7b20ea00 d39501b304e91aaad5c1e28ef16f0a8408ca9446 cbef23bf21c3a13468d7300f8a88e4fc61fd8c89
RELATED
    test "$joined" = 9e61a0a3db64bb257b3ebaeb4a075ca0f604abc8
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
@main struct RunTests {
    static func main() async {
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
if [ "$label" = before ]; then own="$latest"; else own="$out"; fi
set -- "$own/FreefallApp.o" "$latest/FreefallCore.o" "$latest/FreefallClient.o"
tests="$source/app/Tests/FreefallAppTests"
case "$action" in
    tests) set -- "$@" "$root/main-runner.swift" "$tests/InsertPreviewTests.swift" "$tests/PopoverLayoutTests.swift" \
         "$source/app/Tests/FreefallCoreTests/CompanionTests.swift" "$source/app/Tests/FreefallCoreTests/CommandBoxTests.swift"
       for f in AnswerCardScrollTests AnswerCardTests SettingsDestinationTests SettingsNavigationTests;do
         if [ -s "$tests/$f.swift" ];then set -- "$@" "$tests/$f.swift";fi
       done
       if [ -s "$tests/SettingsDestinationTests.swift" ];then set -- "$@" "$tests/OnboardingAccessibilityTests.swift";fi ;;
    demo) set -- "$@" "$root/Demo.swift" ;;
    box) set -- "$@" "$root/ShortBox.swift" ;;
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
if [ "$label" = before ]; then set -- "$@" --filter 'previewTheLinePreparedForInsert'; fi
ret=0
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.answer-preview-tests \
  "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (previewTheLine|run with)|^✘ Test .+ failed after' "$root/$label-tests.log" | tail -n12
if [ "$label" = before ]; then test "$ret" = 1; else test "$ret" = 0; fi
END_check_sh
cat > "$root/source-check.py" <<'END_source_check_py'
from pathlib import Path
import sys
source=Path(sys.argv[1]).resolve()/"src"
sys.path.insert(0,str(source))
from freefall import commands
from freefall.server import session

assert Path(commands.__file__).resolve().is_relative_to(source)
assert Path(session.__file__).resolve().is_relative_to(source)
text = "Review the project summary. " * 71 + "Share notes only after review."
say = commands.parse_line("say " + commands.quote(text))
assert say.verb == "say" and say.args["text"] == text and len(text) == 2018
# Only pure formatting. No socket, request, session, or input command.
candidate = text[:2000]
assert candidate.endswith("Share notes ") and "only after review." not in candidate
normalized = session.insert_text(candidate)
assert normalized == candidate.rstrip() and len(normalized)==1999
print("Planner say scalars",len(text),"| Mac prefix",len(candidate),"| server-normalized",len(normalized))
print("Original ending",text[-30:])
print("Normalized ending",normalized[-30:])
END_source_check_py
cat > "$root/probe.swift" <<'END_probe_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

@main struct PreviewProbe {
    @MainActor static func main() {
        _ = NSApplication.shared
        HistoryStore.enabled=false
        let suite="ai.freefall.preflight.\(UUID())"
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        store.set("Local",forKey:"provider")
        let home=URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)
        let state=AppState(store:store,memory:MemoryStore(directory:home.appendingPathComponent("fake-memory")))
        state.keyIsSaved={_ in false}
        state.brainKeys={_ in [:]}
        state.readPermissions={preconditionFailure("No permission checks")}
        state.ensureBrain={_,_ in preconditionFailure("No service")}
        let ending="only after review."
        let prefix=String(repeating:"Review the project summary. ",count:71)
        let msg=prefix+"Share notes "+ending
        let cases=[("plain","Meet at 3."),("lines","At 3 pm.\n\nBring  slides.\tThanks"),("long",msg),("no text","\u{200B}\u{200E}"),("multiscalar",String(repeating:"👍🏽",count:1010))]
        for (label,value) in cases {
            state.showAnswer(value)
            let candidate=state.answer.flatMap(AnswerText.forInsert)
            let row=PopoverView(state:state).answerCard(state.answer!)
            let host=NSHostingView(rootView:row.frame(width:332).environment(\.accessibilityEnabled,true))
            host.frame=CGRect(x:0,y:0,width:332,height:410)
            host.layoutSubtreeIfNeeded()
            let controls=(host.accessibilityChildren() ?? []).map{ $0 as AnyObject }.filter{$0.accessibilityRole?() == .button}
            let insert=controls.first{$0.accessibilityLabel?()=="Insert"}
            print(label,"original",value.unicodeScalars.count,"candidate",candidate?.unicodeScalars.count ?? 0,
                  "enabled",insert?.isAccessibilityEnabled?()==true,"hint",insert?.accessibilityHelp?() ?? "-")
            if label=="long" {
                print("Original ends",value.suffix(30))
                print("Prepared text ends",candidate!.suffix(30))
            }
            precondition(state.session==nil && state.pendingText.isEmpty)
        }
    }
}
END_probe_swift
cat > "$root/probe.sh" <<'END_probe_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
libs="$root/before-build"
xcrun swiftc -j1 -swift-version 5 -Onone -parse-as-library -target arm64-apple-macos14.0 -I "$libs" \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework ServiceManagement -framework Security \
  -framework Carbon -framework ScreenCaptureKit -framework Speech -framework ApplicationServices \
  -framework CoreAudio -framework AudioToolbox -o "$root/probe" "$root/probe.swift" \
  "$libs/FreefallApp.o" "$libs/FreefallCore.o" "$libs/FreefallClient.o"
home=$(mktemp -d "$root/check.XXXXXX")
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.preview-check OUTPUT="$root" "$root/probe"
END_probe_sh
cat > "$root/ShortBox.swift" <<'END_ShortBox_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

private final class UnusedBoard:PasteboardWriting {
    var writes=0
    func write(_ text:String) -> Bool {writes += 1;return false}
}
@main struct CheckBox {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        setbuf(stdout,nil)
        let suite="ai.freefall.readonly-short.\(UUID())"
        KeychainStore.service=suite
        let defaults=UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        defaults.set("Local",forKey:"provider")
        let state=AppState(store:defaults)
        let board=UnusedBoard()
        state.pasteboard=board
        state.draft="Unsent request"
        state.chatgptSignIn = .missing
        state.keyIsSaved={ _ in false }
        state.readPermissions={preconditionFailure("No permissions")}
        state.ensureBrain={_,_ in preconditionFailure("No connection")}
        state.frontmostPID={nil}
        let msg=String(repeating:"Review the project summary. ",count:71)+"Share notes only after review."
        state.showAnswer(msg)
        let candidate=AnswerText.forInsert(msg)!
        let view=PopoverView(state:state,maximumHeight:480).environment(\.accessibilityEnabled,true)
        let host=NSHostingController(rootView:view)
        host.sizingOptions=[.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)
        let w=NSWindow(contentViewController:host)
        w.styleMask = .borderless
        defer {w.orderOut(nil)}
        func check(_ ok:Bool,_ line:Int = #line) {
            if !ok {print("Fixture failure at",line);exit(1)}
        }
        func settle() async throws {
            for _ in 0..<12 { host.view.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(15)) }
        }
        func views(_ node:NSView)->[NSView] { [node]+node.subviews.flatMap(views) }
        try await settle()
        var scroll=views(host.view).compactMap{$0 as? NSScrollView}.first{$0.frame.width==360}!
        var doc=scroll.documentView!
        check(CommandBoxFocus.focus(w))
        let field=CommandBoxFocus.askField(in:host.view)!
        let editor=field.currentEditor()
        try await settle()
        func nodes(_ xs:[Int])->[AnyObject] {
            var result=[AnyObject]()
            for x in xs {
                for y in stride(from:scroll.documentVisibleRect.minY+2,to:scroll.documentVisibleRect.maxY,by:5) {
                    let point=w.convertPoint(toScreen:doc.convert(CGPoint(x:CGFloat(x),y:y),to:nil))
                    if let e=host.view.accessibilityHitTest(point) as AnyObject? {result.append(e)}
                }
            }
            return result
        }
        func atEnd() async throws {
            doc.scrollToVisible(CGRect(x:0,y:doc.bounds.maxY-1,width:1,height:1))
            try await settle()
        }
        func buttons() -> Set<String> {
            let hits=nodes([52,115,220,285])
            return Set(hits.filter{$0.accessibilityRole?() == .button}.compactMap{$0.accessibilityLabel?()}.compactMap{$0})
        }
        let original=Int(doc.bounds.height)
        print("initial",host.view.frame.size,"activity",scroll.documentVisibleRect,"document",doc.bounds,"buttons",buttons().sorted())
        let combined=ProcessInfo.processInfo.environment["LABEL"]=="joined"
        if combined {
            let more=nodes([195,205,225,245]).first{$0.accessibilityRole?() == .button && $0.accessibilityLabel?()=="Show more"}
            check(more?.accessibilityPerformPress?()==true)
            try await settle()
            check(doc.bounds.height > CGFloat(original))
        }
        try await atEnd()
        print("bottom before preview",scroll.documentVisibleRect,buttons().sorted())
        let preview=nodes([45,85,125,175]).first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?()=="Preview Insert" }
        guard let preview else {exit(3)}
        let old=doc.frame.height
        check(preview.accessibilityPerformPress?()==true)
        try await settle()
        check(doc.frame.height>old && host.view.bounds.height<=480)
        try await atEnd()
        let final=nodes([52,120,220]).contains { item in
            guard item.accessibilityRole?() == .staticText,let text:String=item.accessibilityValue?() else{return false}
            return text.utf8.elementsEqual(candidate.utf8)
        }
        let editorKept=editor != nil && w.firstResponder===editor && field.currentEditor()===editor
        print("expanded | document=\(Int(doc.frame.height)) | viewport=\(Int(scroll.contentSize.height)) | candidate at end=\(final) | Ask focused=\(editorKept) | clipboard writes=\(board.writes)")
        check(final && editorKept)
        state.showAnswer("A new answer\nwith two lines.")
        try await settle()
        scroll=views(host.view).compactMap{$0 as? NSScrollView}.first{$0.frame.width==360}!
        doc=scroll.documentView!
        try await settle()
        check(doc.frame.height < CGFloat(original))
        try await atEnd()
        print("replacement at end",buttons().sorted(),"doc",doc.frame.size)
        check(buttons().contains("Preview Insert") && !buttons().contains("Hide Insert preview"))
        check(state.draft=="Unsent request" && !state.insertPending && state.pendingText.isEmpty && state.session==nil && board.writes==0 && !w.isVisible)
    }
}
END_ShortBox_swift
cat > "$root/box.sh" <<'END_box_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@";do
   sh "$root/link.sh" "$label" box "$root" > "$root/$label-box-build.log" 2>&1 || { head -n15 "$root/$label-box-build.log";exit 1; }
   home=$(mktemp -d "$root/check.XXXXXX")
   env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.preview-box LABEL="$label" \
       "$root/$label-build/box" > "$root/$label-box.log" 2>&1 || { head -n15 "$root/$label-box.log";exit 1; }
   cat "$root/$label-box.log"
done
END_box_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

private final class Board:PasteboardWriting {
    var text:String?
    func write(_ text:String)->Bool {self.text=text;return true}
}

private struct Card:View {
    @ObservedObject var state:AppState
    let width:CGFloat
    var body:some View {
        if let answer=state.answer {
            PopoverView(state:state).answerCard(answer)
                .frame(width:width)
                .fixedSize(horizontal:false,vertical:true)
                .environment(\.accessibilityEnabled,true)
                .environment(\.colorScheme,.light)
        }
    }
}

@main struct PreviewRecording {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        setbuf(stdout,nil)
        let env=ProcessInfo.processInfo.environment
        let changed=env["BUILD"]=="after"
        let folder=URL(fileURLWithPath:env["FRAMES"]!)
        let ticks=Int(env["TICKS"]!)!
        let clock=ContinuousClock()
        let suite="ai.freefall.offline-preview.\(UUID())"
        KeychainStore.service=suite
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        store.set("Local",forKey:"provider")
        let memory=MemoryStore(directory:URL(fileURLWithPath:env["HOME"]!).appendingPathComponent("no-memory"))
        let state=AppState(store:store,memory:memory)
        state.keyIsSaved = {_ in false}
        state.savedKeyAccounts={[]}
        state.brainKeys={_ in [:]}
        state.draft="Unsent request"
        state.ensureBrain={_,_ in preconditionFailure("No network")}
        state.readPermissions={preconditionFailure("No permission checks")}
        state.chatgptSignIn = .missing
        let board=Board()
        state.pasteboard=board
        let host=NSHostingView(rootView:Card(state:state,width:332))
        let w=NSWindow(contentRect:CGRect(x:0,y:0,width:332,height:200),
                       styleMask:.borderless,backing:.buffered,defer:false)
        w.contentView=host
        w.appearance=NSAppearance(named:.aqua)
        defer {w.orderOut(nil)}
        let rect=CGRect(x:0,y:0,width:626,height:558)
        let frame=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        frame.appearance=NSAppearance(named:.aqua)
        let card=NSHostingView(rootView:AnyView(EmptyView()))
        frame.contentView=card
        defer {frame.orderOut(nil)}
        let accent=changed ? Color(red:0,green:0.38,blue:0.26):Color(red:0.68,green:0.21,blue:0.04)
        let phase=changed ? "AFTER    /    READ-ONLY PREVIEW":"BEFORE    /    MAIN d39501b3"
        func check(_ valid:Bool,_ line:Int = #line){
            if !valid {print("Unexpected result at",line);exit(1)}
        }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                let size=host.fittingSize
                if size.height>0 { w.setContentSize(size) }
                try await Task.sleep(for:.milliseconds(20))
            }
        }
        func nodes(_ parent:AnyObject)->[AnyObject] {
            [parent]+(parent.accessibilityChildren?() ?? []).flatMap{nodes($0 as AnyObject)}
        }
        func button(_ name:String)->AnyObject? {
            nodes(host).first{$0.accessibilityRole?() == .button && $0.accessibilityLabel?()==name}
        }
        func press(_ name:String) async throws {
            check(["Preview Insert","Hide Insert preview","Copy"].contains(name))
            check(button(name)?.accessibilityPerformPress?()==true)
            try await settle()
        }
        func change(_ text:String,width:CGFloat=332,error:Bool=false) async throws {
            if error {state.showProblem(text)} else {state.showAnswer(text)}
            host.rootView=Card(state:state,width:width)
            try await settle()
        }
        func scene(_ index:Int,_ title:String,_ detail:String,_ note:String,tail:Bool=false) async throws {
            let text=state.answer!
            let prepared=state.answerIsProblem ? nil:AnswerText.forInsert(text)
            let source=text.unicodeScalars.count
            let count=prepared?.unicodeScalars.count ?? 0
            let expanded=button("Hide Insert preview") != nil
            let closed=button("Preview Insert") != nil
            let values=nodes(host).filter{$0.accessibilityRole?() == .staticText}.compactMap { n->String? in n.accessibilityValue?() }
            let emptyNotice=values.contains{$0.contains("nothing to insert")}
            let empty = !state.answerIsProblem && prepared==nil
            let differs=prepared.map{!$0.utf8.elementsEqual(text.utf8)} ?? false
            check((expanded || closed)==(changed && differs))
            check(emptyNotice==(changed && empty))
            if let prepared,expanded {check(values.contains{$0.utf8.elementsEqual(prepared.utf8)})}
            check(!w.isVisible && !frame.isVisible && !state.insertPending && state.session==nil && state.pendingText.isEmpty)
            check(state.draft=="Unsent request")
            let preview=expanded ? "open" : closed ? "closed" : emptyNotice ? "empty notice" : "none"
            let preparedCount=state.answerIsProblem ? "n/a" : String(count)
            let copyLength=board.text?.unicodeScalars.count ?? 0
            print("STEP \(index+1) | source=\(source) | prepared=\(preparedCount) | preview=\(preview) | fake copy=\(copyLength) | pending=false | draft intact=true")
            let start=clock.now
            for tick in 0..<ticks {
                let h=min(host.bounds.height,334)
                let top=tail == host.isFlipped ? host.bounds.height-h:0
                let bounds=CGRect(x:0,y:top,width:host.bounds.width,height:h)
                let bitmap=host.bitmapImageRepForCachingDisplay(in:bounds)!
                host.cacheDisplay(in:bounds,to:bitmap)
                let image=NSImage(size:bounds.size)
                image.addRepresentation(bitmap)
                let content=VStack(alignment:.leading,spacing:12) {
                    Text(phase).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(title).font(.system(size:24,weight:.semibold))
                    Text(detail).font(.system(size:16)).lineLimit(2).frame(height:40,alignment:.topLeading)
                    HStack(alignment:.top,spacing:17) {
                        Image(nsImage:image).frame(width:354,height:354)
                            .background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                        VStack(alignment:.leading,spacing:10) {
                            Text("Unicode code points").font(.system(size:15,weight:.semibold))
                            Text("Original    \(source)").font(.system(size:16,weight:.medium,design:.monospaced))
                            Text("Prepared    \(preparedCount)").font(.system(size:16,weight:.medium,design:.monospaced))
                            Divider()
                            Text(note).font(.system(size:17,weight:.medium)).fixedSize(horizontal:false,vertical:true)
                            Spacer()
                            Text("Preview").font(.system(size:14,weight:.medium)).foregroundStyle(.secondary)
                            Text(preview).font(.system(size:20,weight:.semibold)).foregroundStyle(accent)
                            Text("Insert never pressed").font(.system(size:15,weight:.medium))
                        }.frame(width:202,height:342,alignment:.topLeading)
                    }
                    Spacer(minLength:0)
                    Text("Native answer card    •    Synthetic replies    •    In-memory Copy test")
                        .font(.system(size:15)).foregroundStyle(.secondary)
                }.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                card.rootView=AnyView(content)
                card.frame=rect
                card.layoutSubtreeIfNeeded()
                let out=card.bitmapImageRepForCachingDisplay(in:rect)!
                card.cacheDisplay(in:rect,to:out)
                let file=folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try out.representation(using:.png,properties:[:])!.write(to:file)
                if ticks>1 {try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1))))}
            }
        }
        try await change("Meet at 3 pm.")
        try await scene(0,"An unchanged answer","The prepared text is identical to the reply.","No extra control is needed.")
        try await change("At 3 pm.\n\nBring  slides.\tThanks",width:240)
        try await scene(1,"Line breaks and extra spaces","This card is 240 points wide. The existing formatter produces one line.","The original has three lines. Insert prepares one.")
        if changed {try await press("Preview Insert")}
        try await scene(2,"Inspect the prepared line","The test uses the preview button only when one exists.","The tab and line breaks become single spaces.")
        let text=String(repeating:"Review the project summary. ",count:71)+"Share notes only after review."
        try await change(text)
        check(button("Hide Insert preview")==nil)
        try await scene(3,"The last condition is outside the limit","The original ends with “Share notes only after review.”","The reply is 18 code points longer than the Mac limit.")
        if changed {try await press("Preview Insert")}
        try await scene(4,"Check the ending","The right panel reports counts from the Mac formatter. A long open preview is shown at its end.","The Mac line ends at “Share notes”. The review condition is missing.",tail:true)
        if changed {try await press("Hide Insert preview")}
        check(board.text==nil)
        try await press("Copy")
        check(board.text==text)
        try await scene(5,"Copy keeps the full reply","The test replaces the pasteboard with a simple memory object.","The copy retained all 2,018 code points, including “only after review.”")
        board.text=nil
        try await change("\u{200E}\u{200F}")
        try await scene(6,"Formatting alone produces no line","This synthetic reply contains only two invisible format marks.","The Mac formatter returns no text.")
        try await change("Please review the model settings.\nTry again.",error:true)
        check(button("Insert")==nil && button("Copy a report") != nil)
        try await scene(7,"An error card stays unchanged","No preview is offered for an error.","The existing report action stays available.")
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
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.preview-demo \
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
    try line("before-demo.log","STEP 4 |"),
    try line("before-demo.log","STEP 5 |"),
    try line("before-tests.log","✘ Test previewTheLinePreparedForInsert(example:) with"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","STEP 4 |"),
    try line("after-demo.log","STEP 5 |"),
    try line("after-demo.log","STEP 6 |"),
    try line("after-tests.log","✔ Test previewTheLinePreparedForInsert(example:) with"),
    try line("after-tests.log","✔ Test run with"),
    try line("after-box.log","expanded |")
]
let rect = CGRect(x:0,y:0,width:1252,height:558)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac answer card    /    Preview the prepared text before using Insert")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main d39501b3").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Same preview cases, local answer formatting, command box layout and scroll checks")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("The long reply keeps its condition in the test copy. The prepared Mac line drops it. Insert was never pressed.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Synthetic answers    /    Native offscreen controls")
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
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:856:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:856:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an insert-preview.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json insert-preview.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i insert-preview.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i insert-preview.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,331),scale=884:-1,tile=2x5' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 insert-preview.mp4
END_render_sh
cd "$root"
sh modules.sh before "$root/trees"
sh check.sh before "$root/trees/after"
sh compile.sh after "$root/trees/after"
sh check.sh after "$root/trees/after"
sh probe.sh
home=$(mktemp -d "$root/check.XXXXXX")
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 "$py" "$root/source-check.py" "$root/trees/before"
sh box.sh after
TICKS=10 sh record.sh
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ];then
    for part in FreefallCore FreefallClient; do diff -qr "$root/trees/before/app/Sources/$part" "$root/trees/joined/app/Sources/$part";done
    sh compile.sh joined "$root/trees/joined"
    sh check.sh joined "$root/trees/joined"
    sh box.sh joined
fi
