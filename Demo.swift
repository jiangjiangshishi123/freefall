import AppKit
import SwiftUI
import FreefallCore
import FreefallClient
@testable import FreefallApp

@main struct Demo {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        setbuf(stdout,nil)
        let env=ProcessInfo.processInfo.environment
        let changed=env["BUILD"]=="after"
        let folder=URL(fileURLWithPath:env["FRAMES"]!)
        let ticks=Int(env["TICKS"]!)!
        let clock=ContinuousClock()
        let suite="ai.freefall.synthetic-now.\(UUID())"
        KeychainStore.service=suite
        let defaults=UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        defaults.set("Local",forKey:"provider")
        let home=URL(fileURLWithPath:env["HOME"]!)
        let state=AppState(store:defaults,memory:MemoryStore(directory:home.appendingPathComponent("fixture")))
        state.chatgptSignIn = .missing
        state.keyIsSaved={_ in false}
        state.readPermissions={preconditionFailure("No permission checks")}
        state.ensureBrain={_,_ in preconditionFailure("No service")}
        state.draft="Unsent draft"
        state.brainSession="fixture"
        state.tasks=[TaskRecord(id:"task",run:"fixture/1",title:"Test actions",state:"active",started:Date(),mode:"background")]
        let box=PopoverView(state:state,maximumHeight:720)
        let ask=NSWindow(contentViewController:box.makeController())
        ask.styleMask = .borderless
        defer {ask.orderOut(nil)}
        func check(_ ok:Bool, _ line:Int = #line) {
            if !ok {print("Fixture failed at",line);exit(1)}
        }
        func settle() async throws {
            for _ in 0..<6 {
                ask.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(18))
            }
        }
        try await settle()
        let field=CommandBoxFocus.askField(in:ask.contentView!)!
        check(ask.makeFirstResponder(field))
        let editor=field.currentEditor()
        check(editor != nil)
        let rect=CGRect(x:0,y:0,width:594,height:454)
        let deck=NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
        deck.appearance=NSAppearance(named:.aqua)
        let page=NSHostingView(rootView:AnyView(EmptyView()))
        deck.contentView=page
        defer {deck.orderOut(nil)}
        let cases: [(String, String, ExecOutcome, String)] = [
            ("Click in a dry run", "click 50 60", ExecOutcome(ok: true, via: "dry-run"), "Dry run. Click planned"),
            ("A dispatched click", "click 50 60", ExecOutcome(ok: true, via: "pid-events"), "Click dispatched"),
            ("Click refused before sending", "click 50 60",
             ExecOutcome(ok: false, error: "off_target_window", via: "none"), "Click not sent"),
            ("A failed action after dispatch", "click 50 60",
             ExecOutcome(ok: false, error: "partial", via: "hid-events"), "Click failed"),
            ("Text delivery unconfirmed", "type \"Demo\"",
             ExecOutcome(ok: true, via: "pid-events", observed: ["confirm": Executor.unconfirmed]),
             "Text entry dispatched, not confirmed"),
            ("A keyboard shortcut", "press cmd+l", ExecOutcome(ok: true, via: "hid-events"), "Key press dispatched"),
            ("A control press", "press #2", ExecOutcome(ok: true, via: "ax-press"), "Control press dispatched"),
            ("Selecting a sidebar row", "press #2", ExecOutcome(ok: true, via: "ax-select"), "Control press dispatched"),
            ("Selecting by click", "click 10 20", ExecOutcome(ok: true, via: "ax-select"), "Click dispatched"),
            ("Text entry", "type #3 \"Sample words\"", ExecOutcome(ok: true, via: "ax-insert"), "Text entry dispatched"),
            ("An app name", "open \"Example App\"", ExecOutcome(ok: true, via: "workspace"), "Open request dispatched"),
        ]
        let stage=changed ? "AFTER    /    NOW LABELS ONLY" : "BEFORE    /    v0.4.0   e2644207"
        let accent=changed ? Color(red:0,green:0.39,blue:0.26) : Color(red:0.65,green:0.22,blue:0.04)
        for (index,item) in cases.enumerated() {
            let (heading, line, receipt, expected) = item
            let (via, ok) = (receipt.via, receipt.ok)
            state.commandDone(WireCommand(cmdID: "sample", line: line), receipt)
            guard var step = state.current?.steps.first else { preconditionFailure("Missing step") }
            check(step.line == line && step.via == via && step.ok == ok)
            step.act = 400
            TaskBook.record(step, session: "fixture", in: &state.tasks)
            try await settle()
            check(state.current?.steps == [step])
            let root=box.stepRow(step,time:0).frame(width:312,height:24).background(P.surfaceSunken)
                .environment(\.accessibilityEnabled,true).environment(\.colorScheme,.light)
            let host=NSHostingView(rootView:root)
            let w=NSWindow(contentRect:CGRect(x:0,y:0,width:312,height:24),
                           styleMask:.borderless,backing:.buffered,defer:false)
            w.appearance=NSAppearance(named:.aqua)
            w.contentView=host
            defer {w.orderOut(nil)}
            host.layoutSubtreeIfNeeded()
            let nodes=(host.accessibilityChildren() ?? []).map{$0 as AnyObject}
            check(nodes.count==1)
            let element=nodes[0]
            let name=element.accessibilityLabel?() ?? ""
            let value:String=element.accessibilityValue?() ?? ""
            let focused=ask.firstResponder===editor && field.currentEditor()===editor && state.draft=="Unsent draft"
            check(focused && !ask.isVisible && !w.isVisible && !deck.isVisible && state.session==nil)
            if changed {check(name==expected && value=="0.4 seconds")}
            print("ROW \(index+1) | via=\(via) | ok=\(ok) | label=\(name) | value=\(value) | Ask focus=\(focused)")
            let start=clock.now
            for tick in 0..<ticks {
                let native=host.bitmapImageRepForCachingDisplay(in:host.bounds)!
                host.cacheDisplay(in:host.bounds,to:native)
                let image=NSImage(size:host.bounds.size)
                image.addRepresentation(native)
                let number=String(format:"%03d",index*ticks+tick)
                let bytes=Data(bytes:native.bitmapData!,count:native.bytesPerRow*native.pixelsHigh)
                try bytes.write(to:folder.appendingPathComponent(number+".pixels"))
                let content=VStack(alignment:.leading,spacing:12) {
                    Text(stage).font(.system(size:15,weight:.bold,design:.monospaced)).foregroundStyle(accent)
                    Text(heading).font(.system(size:25,weight:.semibold))
                    Text("Synthetic result    \(via)    /    ok = \(String(ok))")
                        .font(.system(size:15,weight:.medium,design:.monospaced)).foregroundStyle(.secondary)
                    Text("Visible row in Now").font(.system(size:16,weight:.medium))
                    Image(nsImage:image).resizable().frame(width:468,height:36)
                        .frame(width:546,height:65).background(P.surfaceSunken).clipShape(RoundedRectangle(cornerRadius:10))
                    Text("Accessible label").font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Text(name).font(.system(size:20,weight:.semibold,design:.monospaced)).foregroundStyle(accent)
                        .padding(.horizontal,12).frame(width:546,height:48,alignment:.leading)
                        .background(.white).clipShape(RoundedRectangle(cornerRadius:9))
                    Text("Accessible value").font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
                    Text(value).font(.system(size:17,weight:.medium,design:.monospaced))
                    Text("Ask editor kept focus    •    Draft unchanged")
                        .font(.system(size:16,weight:.semibold))
                    Spacer(minLength:0)
                    Text("Native Mac controls   /   No commands, audio or keyboard events")
                        .font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(24).frame(width:rect.width,height:rect.height,alignment:.topLeading)
                    .background(Color(red:0.94,green:0.96,blue:0.98)).environment(\.colorScheme,.light)
                page.rootView=AnyView(content)
                page.frame=rect
                page.layoutSubtreeIfNeeded()
                let result=page.bitmapImageRepForCachingDisplay(in:rect)!
                page.cacheDisplay(in:rect,to:result)
                try result.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(number+".png"))
                if ticks>1 {try await clock.sleep(until:start.advanced(by:.milliseconds(200*(tick+1))))}
            }
        }
    }
}
