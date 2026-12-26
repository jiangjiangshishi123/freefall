import Foundation
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// The installer onboarding and Settings share, driven by a fake
/// `speech-model` tool that prints fixed lines. No brain, no model, no download.
@MainActor
@Suite(.serialized) struct SpeechModelsTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ffspeech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// A tool that answers `speech-model status|install <id>` with `script`.
    func models(_ script: String) throws -> SpeechModels {
        let tool = dir.appendingPathComponent("tool").path
        try ("#!/bin/sh\n" + script + "\n").write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        let m = SpeechModels()
        m.tool = { (tool, $0) }
        return m
    }

    func wait(_ m: SpeechModels, until done: @escaping () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test func installReportsProgressAndHandsBackTheReadyModel() async throws {
        let m = try models("""
        case "$2" in
          status) echo "parakeet:v3 missing"; echo "whisper:small ready";;
          install) echo "progress 0.5"; sleep 0.2; echo "progress 1"; echo ready;;
        esac
        """)
        m.refresh()
        await wait(m) { m.state("whisper:small") == .ready }
        #expect(m.state("parakeet:v3") == .missing)
        var picked: String?
        // The status run may still be finishing: one tool at a time, so retry until it is accepted.
        for _ in 0..<250 where m.working == nil && picked == nil {
            m.install("parakeet:v3") { picked = "parakeet:v3" }
            if m.working == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        #expect(m.working == "parakeet:v3" || picked == "parakeet:v3")
        await wait(m) { picked != nil }
        #expect(picked == "parakeet:v3")
        #expect(m.state("parakeet:v3") == .ready)
        #expect(m.working == nil)
    }

    @Test func aRejectedHashIsShownAndNothingIsSelected() async throws {
        let m = try models(#"echo "progress 0.9"; echo "error The downloaded file vocab.txt is not the expected one. Try again."; exit 1"#)
        var picked = false
        m.install("whisper:small") { picked = true }
        await wait(m) { m.working == nil }
        #expect(!picked)
        #expect(m.state("whisper:small") == .failed("The downloaded file vocab.txt is not the expected one. Try again."))
    }

    @Test func cancelStopsTheToolAndTheModelIsMissing() async throws {
        let m = try models(#"echo "progress 0.1"; exec sleep 30"#)
        var picked = false
        m.install("whisper:turbo") { picked = true }
        await wait(m) { m.state("whisper:turbo") == .downloading(0.1) }
        m.cancel()
        #expect(m.working == nil)
        #expect(m.state("whisper:turbo") == .missing)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(!picked)
        #expect(m.state("whisper:turbo") == .missing)
    }
}

/// A mixed list includes two different Download buttons and two Remove buttons.
/// No installer starts: the row sees only the synthetic model states.
@MainActor
@Test func settingsSpeechActionsIdentifyTheirModels() {
    let state = onboardingState()
    state.speechModel = "whisper:small"
    let section = SpeechRecognitionSection(state: state)
    var install = SpeechInstall()
    func rows() -> some View {
        let models = SpeechModels(preview: install)
        return VStack {
            ForEach(LocalSpeechModel.all) { section.row($0, models: models) }
        }
    }
    let checking = speechControls(rows(), role: .busyIndicator)
    #expect(Set(checking.keys) == Set(LocalSpeechModel.all.map { "Checking \($0.name)" }))
    install.status(line: "parakeet:v3 missing")
    install.status(line: "canary:180m-flash missing")
    install.status(line: "whisper:small ready")
    install.status(line: "whisper:turbo ready")
    #expect(speechControls(rows()) == [
        "Download Parakeet v3": "670 MB", "Download Canary 180M Flash": "580 MB",
        "Remove Whisper Small": "In use", "Remove Whisper Turbo": "Installed",
    ])
    let cloud = speechControls(rows(), hints: true)
    #expect(cloud["Remove Whisper Small"]?.contains("Cloud") == true)
    state.voiceLocal = true
    let local = speechControls(rows(), hints: true)
    #expect(local["Remove Whisper Small"]?.contains("local Whisper server") == true)
    #expect(local["Remove Whisper Turbo"] == cloud["Remove Whisper Turbo"])

    install.begin("parakeet:v3")
    install.install(line: "progress 0.42")
    #expect(speechControls(rows())["Cancel Parakeet v3 download"] == "42 percent")
    #expect(speechControls(rows(), role: .progressIndicator).keys.contains("Downloading Parakeet v3"))
    install.install(line: "error Interrupted")
    _ = install.ended()
    #expect(speechControls(rows())["Try again to download Parakeet v3"] == "670 MB")
    state.speechModel = "whisper:turbo"
    let changed = speechControls(rows())
    #expect(changed["Remove Whisper Turbo"] == "In use")
    #expect(changed["Remove Whisper Small"] == "Installed")
}
