#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
WITH_RELATED=$(printenv WITH_RELATED || echo 0)
base=d39501b304e91aaad5c1e28ef16f0a8408ca9446
head=6a86dfb07630c8e43b9f95bd7f02fd2b7b20ea00
test "$(git rev-parse "$head^")" = "$base"
git diff --check "$base" "$head"
git diff --stat "$base" "$head"
while read -r oid name;do
    test "$(git rev-parse "$head:$name")" = "$oid"
done <<'TEST_BLOBS'
1e80942fe92158728bf1b7247a7c058b3a80c316 app/Tests/FreefallAppTests/HistoryAnswerTests.swift
22215ec83656767fc203b607b88c833ef504f6d5 app/Tests/FreefallAppTests/GuideAnswerRecordTests.swift
TEST_BLOBS
root=$(mktemp -d)
echo "Temporary Guide history checks in $root"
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
3311 b8dff177ecb69363fbc409987a29edaed70412e6 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 b6e5fb9cb9d50b2f778b6cd453f196e782ee3a7b
3323 e0db7ffa239dcfcfff92e0bb866154a5063011be 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 dc2a04348d591b56efc1a26fea60d73e701b8938
3278 12a05b7997daaa5c85749d7265f586c84ccfeca8 a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a 52e68e2d2b270ab689e272e496d5a239b3b90d12
2579 d8fc55adb9638c0bfc61477815e52e2623abccee 97ea463fa60fb9d44dce1b1114b1c0ff58abacb9 1f015fee229833796c2c998ff18cb3aadeb9e4a4
3246 9e3711c0460dee1ba3d2a6cc4b0f9c46ce1244ab a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a cce93e466c83b920e94d317bd31f534545dc63cb
RELATED
    test "$joined" = a2418896e3fdf8a0ea53a76b0a524e4d159b6e6c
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
    tests) set -- "$@" "$root/main-runner.swift" "$tests/OnboardingAccessibilityTests.swift" "$tests/HistoryViewTests.swift" \
       "$tests/TaskBookTests.swift" "$tests/HistoryAnswerTests.swift" "$tests/PopoverLayoutTests.swift"
       for f in HistoryNavigationTests TaskModeTests HistoryReplayGuardTests HistoryReplayTests AnswerCardScrollTests AnswerCardTests; do
           if [ -s "$tests/$f.swift" ]; then set -- "$@" "$tests/$f.swift"; fi
       done
       if [ "$label" != before ]; then set -- "$@" "$tests/GuideAnswerRecordTests.swift";fi ;;
    demo) set -- "$@" "$root/Demo.swift" ;;
    stress) set -- "$@" "$root/Stress.swift" ;;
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
if [ "$label" = before ]; then set -- "$@" --filter 'readACompletedGuideAnswerInHistoryWithoutReplayingIt'; fi
ret=0
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.history-answer-tests \
  "$root/$label-build/tests" "$@" > "$root/$label-tests.log" 2>&1 || ret=$?
echo "$label exit $ret"
grep -E '^[✘✔] Test (readACompleted|guideAnswer|run with)|^✘ Test .+ failed after' "$root/$label-tests.log" | tail -n12
if [ "$label" = before ]; then test "$ret" = 1; else test "$ret" = 0; fi
END_check_sh
cat > "$root/probe.swift" <<'END_probe_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp
@main struct GuideProbe {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        HistoryStore.enabled=false
        let suite="ai.freefall.synthetic-read-answer.\(UUID())"
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        store.set("Local",forKey:"provider")
        let home=URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)
        let folder=URL(fileURLWithPath:ProcessInfo.processInfo.environment["OUTPUT"]!)
        let state=AppState(store:store,memory:MemoryStore(directory:home.appendingPathComponent("fixture")))
        state.mode = .guide
        state.keyIsSaved={ _ in false }
        state.savedKeyAccounts={ [] }
        state.brainKeys={ _ in [:] }
        state.readPermissions={ preconditionFailure("No permissions") }
        state.ensureBrain={ _,_ in preconditionFailure("No connection") }
        state.chatgptSignIn = .missing
        let history=HistoryView(state:state)
        var labels=Set<String>()
        var images=Set<Data>()
        var lineValues=Set<String>()
        for final in ["Keep the first column.","Keep the last column."] {
            state.brainSession="example"
            state.tasks=[]
            let started=Date(timeIntervalSince1970:1700000000)
            for phase in ["active","done"] {
                TaskBook.update(TaskUpdated(taskID:"1",state:phase,title:"How do I sort my notes?"),session:state.brainSession,
                                mode:"guide",in:&state.tasks,now:started.addingTimeInterval(phase=="active" ? 0:2))
                if phase=="active" {
                    let line="answer \"## Sort settings\\n1. Open the list view.\\n2. Review the headers.\\n3. "+final+"\""
                    state.commandDone(WireCommand(cmdID:"1",line:line,mode:"guide"),ExecOutcome(ok:true,via:"overlay"))
                }
            }
            let encoded=HistoryStore.encoded(state.tasks,session:state.brainSession)!
            let copy=try JSONDecoder().decode([TaskRecord].self,from:encoded)[0]
            let step=copy.steps[0]
            lineValues.insert(step.line)
            guard case .draw(let spec)? = CommandParser.parse(step.line)?.command, spec.shape == .answer,
                  spec.text?.hasSuffix(final)==true else { print("fixture parse failure");exit(1) }
            let row=history.actionRow(1,step,scale:1)
            let host=NSHostingView(rootView:row.frame(width:520,height:62).background(.white)
                .environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light))
            let w=NSWindow(contentRect:CGRect(x:0,y:0,width:520,height:62),styleMask:.borderless,backing:.buffered,defer:false)
            w.appearance=NSAppearance(named:.aqua)
            w.contentView=host
            defer {w.orderOut(nil)}
            for _ in 0..<6 {host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(18))}
            let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds)!
            host.cacheDisplay(in:host.bounds,to:rep)
            let png=rep.representation(using:.png,properties:[:])!
            images.insert(png)
            try png.write(to:folder.appendingPathComponent("row-\(lineValues.count).png"))
            let rowLabels=(host.accessibilityChildren() ?? []).compactMap { ($0 as AnyObject).accessibilityLabel?() }.compactMap{$0}
            labels.formUnion(rowLabels)
            print("saved tail=\(final) | detail words=\(step.text) | AX=\(rowLabels.joined(separator:"; "))")
            precondition(!w.isVisible && state.session==nil)
        }
        print("distinct saved lines=\(lineValues.count) | row images=\(images.count) | accessibility labels=\(labels.count)")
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
env -i PATH=/usr/bin:/bin HOME="$home" CFFIXED_USER_HOME="$home" FREEFALL_KEYCHAIN_SERVICE=ai.freefall.guide-history OUTPUT="$root" "$root/probe"
END_probe_sh
cat > "$root/Stress.swift" <<'END_Stress_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

@main struct Stress {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        _ = NSApplication.shared
        let suite="ai.freefall.guide-stress.\(UUID().uuidString)"
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        store.set("Local",forKey:"provider")
        let home=URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)
        let s=AppState(store:store,memory:MemoryStore(directory:home.appendingPathComponent("unused")))
        s.draft="Unsent"
        s.companion.memoryEnabled=false
        s.ensureBrain={_,_ in preconditionFailure("No connection")}
        s.readPermissions={preconditionFailure("No permissions")}
        s.keyIsSaved={_ in false}
        s.chatgptSignIn = .missing
        let date=Date(timeIntervalSince1970:1_700_000_000)
        func task(_ id:String,_ texts:[String])->TaskRecord {
            let steps=texts.enumerated().map { j,t in
                let body="answer \""+t+"\""
                return Step(id:String(j+1),line:body,text:Step.words(for:body),status:.done,via:"overlay")
            }
            return TaskRecord(id:id,run:"run-"+id,title:"How do I review a file?",state:"done",started:date,ended:date.addingTimeInterval(1),mode:"guide",steps:steps)
        }
        let long=String(repeating:"图表标注",count:970)+"最后一项"
        let word=String(repeating:"a",count:3970)+" The end."
        let records=[
            task("a",["The [label](https://example.invalid/) appears here.","Read the [reference](https://example.invalid/)."]),
            task("b",[long]),task("c",[word])
        ]
        s.tasks=records
        s.persistsHistory=true
        defer {s.persistsHistory=false}
        func check(_ ok:Bool,_ line:Int = #line) { if !ok {print("Failed at",line);exit(1)} }
        func all(_ view:NSView)->[NSView] {[view]+view.subviews.flatMap(all)}
        func hit(_ host:NSView,_ doc:NSView, x:CGFloat,y:CGFloat)->AnyObject? {
            let point=host.window!.convertPoint(toScreen:doc.convert(CGPoint(x:x,y:y),to:nil))
            return host.accessibilityHitTest(point) as AnyObject?
        }
        func content(_ index:Int) -> some View {
            HistoryView(state:s).detail(records[index-1])
                .frame(width:600,height:318).environment(\.accessibilityEnabled,true)
        }
        let viewer=NSHostingView(rootView:content(1))
        let w=NSWindow(contentRect:CGRect(x:0,y:0,width:600,height:318),styleMask:.borderless,backing:.buffered,defer:false)
        w.contentView=viewer
        w.isReleasedWhenClosed=false
        w.appearance=NSAppearance(named:.aqua)
        defer {w.orderOut(nil)}
        let host=w.contentView!
        func settle() async throws {
            for _ in 0..<8 {
                w.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(17))
            }
        }
        try await settle()
        let scrollers=all(host).compactMap{$0 as? NSScrollView}
        let scroll=scrollers.first{$0.frame.width>320}!
        let doc=scroll.documentView!
        check(w.makeFirstResponder(host))
        let prior=w.firstResponder
        let x:CGFloat=74
        func action(_ label:String) -> AnyObject? {
            for delta in stride(from:15,through:255,by:4) {
                guard let e=hit(host,doc,x:x,y:scroll.documentVisibleRect.minY+CGFloat(delta)),
                      e.accessibilityRole?() == .button, e.accessibilityLabel?()==label else {continue}
                return e
            }
            return nil
        }
        func textEnding(_ ending:String) -> Bool {
            for delta in stride(from:1,through:Int(scroll.contentSize.height)-2,by:4) {
                guard let e=hit(host,doc,x:x,y:scroll.documentVisibleRect.minY+CGFloat(delta)),
                      e.accessibilityRole?() == .staticText,let text:String=e.accessibilityValue?() else {continue}
                if text.hasSuffix(ending) && !text.contains("example.invalid") {return true}
            }
            return false
        }
        for (index,ending) in [(1,"Read the reference."),(2,"最后一项"),(3,"The end.")] {
            viewer.rootView=content(index)
            try await settle()
            doc.scrollToVisible(CGRect(x:0,y:0,width:1,height:1))
            try await settle()
            let label=index==1 ? "Read Guide answer 2 of 2":"Read Guide answer"
            let trigger=action(label)
            if trigger==nil {
                print("layout",scroll.frame,doc.frame)
                for y in stride(from:10,to:240,by:12) {
                    if let item=hit(host,doc,x:x,y:CGFloat(y)) {print("hit",y,item.accessibilityRole?()?.rawValue ?? "-",item.accessibilityLabel?() ?? "-")}
                }
            }
            check(trigger?.accessibilityPerformPress?()==true)
            try await settle()
            if index==1 {
                check(action("Read Guide answer 1 of 2") != nil)
                check(action("Hide Guide answer 2 of 2") != nil)
            }
            let width=doc.frame.width
            let height=doc.frame.height
            doc.scrollToVisible(CGRect(x:0,y:height-1,width:1,height:1))
            try await settle()
            let end=textEnding(ending)
            let kept=w.firstResponder===prior
            let inside=doc.frame.width<=scroll.contentSize.width+1
            print("TASK \(index) | ending=\(end) | viewer focus=\(kept) | horizontal fit=\(inside) | document=\(Int(width))x\(Int(height))")
            check(end && kept && inside)
            check(!w.isVisible && s.session==nil && s.tasks==records && s.draft=="Unsent" && s.pendingText.isEmpty)
        }
    }
}
END_Stress_swift
cat > "$root/stress.sh" <<'END_stress_sh'
#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
for label in "$@";do
    sh "$root/link.sh" "$label" stress "$root" > "$root/$label-stress-build.log" 2>&1 || { head -n16 "$root/$label-stress-build.log";exit 1; }
    home=$(mktemp -d "$root/check.XXXXXX")
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.guide-stress \
      "$root/$label-build/stress" > "$root/$label-stress.log" 2>&1 || { head -n16 "$root/$label-stress.log";exit 1; }
    cat "$root/$label-stress.log"
done
END_stress_sh
cat > "$root/Demo.swift" <<'END_Demo_swift'
import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

private struct Detail:View {
    let state:AppState
    let record:TaskRecord
    var body:some View {
        HistoryView(state:state).detail(record)
            .frame(width:600,height:326)
            .environment(\.accessibilityEnabled,true)
            .environment(\.colorScheme,.light)
    }
}

@main struct GuideHistoryRecording {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        setbuf(stdout,nil)
        let env=ProcessInfo.processInfo.environment
        let changed=env["BUILD"]=="after"
        let ticks=Int(env["TICKS"]!)!
        let folder=URL(fileURLWithPath:env["FRAMES"]!)
        let suite="ai.freefall.synthetic-history.\(UUID())"
        KeychainStore.service=suite
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        store.set("Local",forKey:"provider")
        let memory=MemoryStore(directory:URL(fileURLWithPath:env["HOME"]!).appendingPathComponent("unused"))
        let state=AppState(store:store,memory:memory)
        state.companion.memoryEnabled=false
        state.draft="Unsent draft"
        state.chatgptSignIn = .missing
        state.keyIsSaved={_ in false}
        state.savedKeyAccounts={[]}
        state.brainKeys={_ in [:]}
        state.ensureBrain={_,_ in preconditionFailure("No provider")}
        state.readPermissions={preconditionFailure("No permission checks")}
        let start=Date(timeIntervalSince1970:1700000000)
        func check(_ valid:Bool, _ line:Int = #line) {
            if !valid {print("Fixture error at",line);exit(1)}
        }
        func record(_ number:Int, _ text:String, _ status:String="done", _ mode:String="guide") throws -> TaskRecord {
            let session="fixture-\(number)"
            var tasks=[TaskRecord]()
            TaskBook.update(TaskUpdated(taskID:"1",state:"active",title:"How do I sort my notes?"),
                            session:session,mode:mode,in:&tasks,now:start)
            let line="answer \""+text+"\""
            let first=Step(id:"1",line:line,text:Step.words(for:line),status:.done,via:"overlay")
            let done=Step(id:"2",line:"done \"Finished\"",text:"Finished",status:.done,via:"noop")
            TaskBook.record(first,session:session,in:&tasks)
            TaskBook.record(done,session:session,in:&tasks)
            TaskBook.update(TaskUpdated(taskID:"1",state:status,title:"How do I sort my notes?"),
                            session:session,mode:mode,in:&tasks,now:start.addingTimeInterval(2))
            let data=HistoryStore.encoded(tasks,session:session)!
            return try JSONDecoder().decode([TaskRecord].self,from:data)[0]
        }
        let prefix="## Sort settings\\n1. Open the list view.\\n2. Review the headers.\\n3. "
        let first=try record(1,prefix+"Keep the first column.")
        let second=try record(2,prefix+"Keep the last column.")
        let long=try record(3,String(repeating:"Review the next heading.\\n",count:34)+"Final step. Close the sidebar.")
        let stopped=try record(4,"Never offered after a stopped task.","stopped")
        let dry=try record(5,"Never offered as a completed Guide answer.","done","dry-run")
        let redacted=try record(6,"[redacted]")
        let tasks=[first,second,long,stopped,dry,redacted]
        state.tasks=tasks
        state.persistsHistory=true  // show the loaded in-memory fixture only
        defer {state.persistsHistory=false}
        let host=NSHostingView(rootView:Detail(state:state,record:first))
        let w=NSWindow(contentRect:CGRect(x:0,y:0,width:600,height:326),styleMask:.borderless,backing:.buffered,defer:false)
        w.appearance=NSAppearance(named:.aqua)
        w.contentView=host
        defer {w.orderOut(nil)}
        func settle() async throws {
            for _ in 0..<6 {host.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(18))}
        }
        func scrollView(_ view:NSView)->NSScrollView? {
            if let scroll=view as? NSScrollView {return scroll}
            for child in view.subviews {if let target=scrollView(child) {return target}}
            return nil
        }
        try await settle()
        let scroll=scrollView(host)!
        let doc=scroll.documentView!
        func select(_ record:TaskRecord) async throws {
            host.rootView=Detail(state:state,record:record)
            try await settle()
            doc.scrollToVisible(CGRect(x:0,y:0,width:1,height:1))
            try await settle()
        }
        func visible(_ x:Int=74) -> [AnyObject] {
            var result=[AnyObject]()
            for y in stride(from:scroll.documentVisibleRect.minY+2,to:scroll.documentVisibleRect.maxY,by:5) {
                let p=w.convertPoint(toScreen:doc.convert(CGPoint(x:CGFloat(x),y:y),to:nil))
                if let node=host.accessibilityHitTest(p) as AnyObject? { result.append(node) }
            }
            return result
        }
        func button(_ title:String)->AnyObject? {
            visible().first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?()==title }
        }
        func press(_ title:String) async throws {
            let control=button(title)
            check((control != nil)==changed)
            if let control {
                let hint=control.accessibilityHelp?() ?? ""
                check(!hint.isEmpty && control.accessibilityPerformPress?()==true)
                try await settle()
            }
        }
        let frame=CGRect(x:0,y:0,width:648,height:542)
        let deck=NSWindow(contentRect:frame,styleMask:.borderless,backing:.buffered,defer:false)
        deck.appearance=NSAppearance(named:.aqua)
        let notes=NSHostingView(rootView:AnyView(EmptyView()))
        deck.contentView=notes
        defer {deck.orderOut(nil)}
        let phase=changed ? "AFTER    /    READ SAVED GUIDE ANSWERS" : "BEFORE    /    MAIN d39501b3"
        let accent=changed ? Color(red:0,green:0.38,blue:0.27):Color(red:0.68,green:0.21,blue:0.07)
        let clock=ContinuousClock()
        func scene(_ index:Int,_ title:String,_ caption:String,_ suffix:String?=nil) async throws {
            let nodes=visible()
            let values=nodes.filter{$0.accessibilityRole?() == .staticText}.compactMap { node -> String? in node.accessibilityValue?() }
            let tail=values.contains{ value in suffix.map{ value.hasSuffix($0) } ?? false }
            let hide=button("Hide Guide answer") != nil
            let read=button("Read Guide answer") != nil
            check(tail == (changed && suffix != nil))
            if index>=6 {check(!hide && !read)}
            check(!nodes.contains{ $0.accessibilityRole?() == .link })
            check(!w.isVisible && !deck.isVisible && state.session==nil)
            check(state.tasks==tasks && state.memoryContext.isEmpty && state.pendingText.isEmpty && state.draft=="Unsent draft")
            check(scroll.documentVisibleRect.width<=600.5)
            let label=read ? "Read" : hide ? "Hide" : "none in view"
            let ending=suffix == nil ? "n/a" : String(tail)
            print("STEP \(index+1) | control=\(label) | ending accessible=\(ending) | rows unchanged=true | requests=0 | memory off=true")
            let moment=clock.now
            for tick in 0..<ticks {
                let bounds=scroll.documentVisibleRect.intersection(doc.bounds)
                let bitmap=doc.bitmapImageRepForCachingDisplay(in:bounds)!
                doc.cacheDisplay(in:bounds,to:bitmap)
                let content=NSImage(size:bounds.size)
                content.addRepresentation(bitmap)
                let panel=VStack(alignment:.leading,spacing:10) {
                    Text(phase).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(title).font(.system(size:24,weight:.semibold))
                    Text(caption).font(.system(size:16)).lineLimit(2).frame(height:38,alignment:.topLeading)
                    Image(nsImage:content).frame(width:600,height:326,alignment:.topLeading)
                        .background(.white).clipShape(RoundedRectangle(cornerRadius:12))
                    Text("Draft preserved    •    No replay    •    No memory update")
                        .font(.system(size:16,weight:.semibold)).foregroundStyle(accent)
                    Spacer(minLength:0)
                    Text("Mac History detail    /    Synthetic records    /    Commands never executed")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(24).frame(width:frame.width,height:frame.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                notes.rootView=AnyView(panel)
                notes.frame=frame
                notes.layoutSubtreeIfNeeded()
                let result=notes.bitmapImageRepForCachingDisplay(in:frame)!
                notes.cacheDisplay(in:frame,to:result)
                let file=folder.appendingPathComponent(String(format:"%03d.png",index*ticks+tick))
                try result.representation(using:.png,properties:[:])!.write(to:file)
                if ticks>1 {try await clock.sleep(until:moment.advanced(by:.milliseconds(200*(tick+1))))}
            }
        }
        try await scene(0,"Return to a completed Guide task",changed ? "The saved answer is collapsed until the user asks for it." : "History shows the start of the command and the word “Answered”.")
        try await press("Read Guide answer")
        try await scene(1,"Read the first answer",changed ? "The final step says to keep the first column." : "The last line does not fit in the action row.","Keep the first column.")
        if changed {try await press("Hide Guide answer")}
        try await scene(2,"Hide the saved answer",changed ? "The text collapses. The action timeline stays intact." : "No separate answer control is available.")
        if changed {try await press("Read Guide answer")}
        try await select(second)
        check(button("Hide Guide answer")==nil)
        try await scene(3,"Switch to a task with the same title",changed ? "The new task starts collapsed, even with a reused command ID." : "The two commands have identical previews.")
        try await press("Read Guide answer")
        try await scene(4,"Read the other run",changed ? "This run says to keep the last column." : "The two different endings still look the same.","Keep the last column.")
        try await select(long)
        try await press("Read Guide answer")
        doc.scrollToVisible(CGRect(x:0,y:doc.frame.maxY-1,width:1,height:1))
        try await settle()
        try await scene(5,"Reach the end of a long answer",changed ? "The last sentence and the original action log are both reachable." : "The scroll view only contains the action log.","Final step. Close the sidebar.")
        try await select(stopped)
        try await scene(6,"A stopped task stays ineligible","The existing timeline remains. No read action is offered.")
        try await select(dry)
        try await scene(7,"A preview stays a preview","Dry-run records do not get a Guide answer control.")
        try await select(redacted)
        try await scene(8,"An explicitly hidden answer stays hidden","No text is recovered from a hidden marker.")
        HistoryStore.enabled=false
        defer {HistoryStore.enabled=true}
        try await select(first)
        check(button("Read Guide answer")==nil)
        print("History disabled | read action=false")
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
    env -i HOME="$home" CFFIXED_USER_HOME="$home" PATH=/usr/bin:/bin FREEFALL_KEYCHAIN_SERVICE=ai.freefall.guide-history \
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
    try line("before-tests.log","✘ Test readACompletedGuideAnswerInHistoryWithoutReplayingIt() failed"),
    try line("before-tests.log","✘ Test run with")
]
let after = [
    try line("after-demo.log","STEP 2 |"),
    try line("after-demo.log","STEP 6 |"),
    try line("after-demo.log","History disabled"),
    try line("after-tests.log","✔ Test guideAnswersNeverUseOtherCommandsOrHiddenText() passed"),
    try line("after-tests.log","✔ Test readACompletedGuideAnswerInHistoryWithoutReplayingIt() passed"),
    try line("after-tests.log","✔ Test run with"),
    try line("after-stress.log","TASK 2 |")
]
let rect = CGRect(x:0,y:0,width:1296,height:542)
_ = NSApplication.shared
let page = VStack(alignment:.leading,spacing:11) {
    Text("Mac History    /    Read an accepted Guide answer after its card has gone")
        .font(.system(size:26,weight:.semibold))
    Text("Before    /    Main d39501b3").font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:1,green:0.68,blue:0.54))
    Text(before.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Divider().background(.gray)
    Text("After    /    Answer checks, task and layout tests, and native viewer focus")
        .font(.system(size:19,weight:.semibold)).foregroundStyle(Color(red:0.40,green:0.89,blue:0.67))
    Text(after.joined(separator:"\n")).font(.system(size:16,weight:.medium,design:.monospaced)).lineSpacing(6).fixedSize(horizontal:false,vertical:true)
    Spacer(minLength:0)
    Text("The test scrolls to the actual last sentence. Task 2 of the extra checks uses continuous Chinese text.")
        .font(.system(size:18))
    Text("macOS 26.7.3    /    Apple M5    /    Swift 6.4.2    /    Synthetic history    /    Native offscreen controls")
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
for side in before after; do test "$(find "$side-frames" -name '*.png'|wc -l|tr -d ' ')" = 90; done
xcrun swift -swift-version 6 Transcript.swift
ffmpeg -hide_banner -y -filter_complex_threads 1 \
  -threads 1 -framerate 4 -i 'before-frames/%03d.png' -threads 1 -framerate 4 -i 'after-frames/%03d.png' \
  -threads 1 -loop 1 -framerate 4 -t 8 -i 'TestTranscript.png' \
  -filter_complex '[0:v][1:v]hstack=inputs=2,scale=1920:802:flags=lanczos,format=rgb24,setsar=1[a];[2:v]scale=1920:802:flags=lanczos,format=rgb24,setsar=1[b];[a][b]concat=n=2:v=1:a=0,fps=12,format=yuv420p[out]' \
  -map '[out]' -map_metadata -1 -c:v libx264 -threads 1 -preset fast -crf 15 -movflags +faststart -an guide-history.mp4 > render.log 2>&1
ffprobe -v error -show_entries stream=codec_name,width,height,duration,nb_frames:format_tags -of json guide-history.mp4 > encoding.json
ffmpeg -threads 1 -v error -xerror -i guide-history.mp4 -f null -
ffmpeg -threads 1 -filter_threads 1 -v error -y -i guide-history.mp4 -vf 'select=eq(n\,6)+eq(n\,36)+eq(n\,66)+eq(n\,96)+eq(n\,126)+eq(n\,156)+eq(n\,186)+eq(n\,216)+eq(n\,246)+eq(n\,276)+eq(n\,306)+eq(n\,360),scale=884:-1,tile=2x6' -frames:v 1 preview.png
cat encoding.json
shasum -a 256 guide-history.mp4
END_render_sh
cd "$root"
sh modules.sh before "$root/trees"
sh check.sh before "$root/trees/after"
sh compile.sh after "$root/trees/after"
sh check.sh after "$root/trees/after"
sh probe.sh
sh stress.sh after
TICKS=10 sh record.sh
if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then sh render.sh; fi
if [ "$WITH_RELATED" = 1 ];then
    for part in FreefallCore FreefallClient; do diff -qr "$root/trees/before/app/Sources/$part" "$root/trees/joined/app/Sources/$part";done
    sh compile.sh joined "$root/trees/joined"
    sh check.sh joined "$root/trees/joined"
    sh stress.sh joined
fi
