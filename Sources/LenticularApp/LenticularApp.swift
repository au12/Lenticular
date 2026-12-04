import SwiftUI
import AppKit
import LenticularCore
import LenticularKit
import LenticularRaw
import LenticularDebug

@main
struct LenticularMain: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    init() {
        // Debug mode (removable: this line, the Debug settings tab, and the LenticularDebug target)
        DebugSupport.installIfEnabled(environment: ["flashraw": .string(RawDecoder.version), "app_version": .string(BuildInfo.version),
                                                    "app_build": .string(BuildInfo.build), "commit": .string(BuildInfo.commit)])
    }

    var body: some Scene {
        WindowGroup("Lenticular") {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .onAppear {
                    delegate.model = model
                    model.onJobFinished = { burst, job in AppDelegate.finished(burst: burst, job: job) }
                    Demo.setUp(model)
                    Engines.warmUp()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add RAW Files…") { AppDelegate.openPanel(model) }.keyboardShortcut("o")
            }
            CommandMenu("Burst") {
                Button(model.selection.count > 1 ? "Stack Selected" : "Stack") { model.stackSelected() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.selection.isEmpty)
                Button("Stack All") { model.stackAll() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(model.bursts.isEmpty)
                Divider()
                Button("Merge Selected Bursts") { withAnimation { model.merge(model.selection) } }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(model.mergeProblem(model.selection) != nil)
                Divider()
                Button("Cancel") { if let b = model.selected { model.cancel(b) } }
                    .disabled(!(model.selected?.isRunning ?? false))
                Button(model.selection.count > 1 ? "Remove Selected" : "Remove") { model.remove(ids: model.selection) }
                    .disabled(model.selection.isEmpty)
                Button("Clear Finished") { model.clearFinished() }
            }
            CommandGroup(after: .help) {
                Button("Export Diagnostics…") { DiagnosticsActions.exportBundle() }
                    .keyboardShortcut("d", modifiers: [.command, .option])
                Button("Copy Debug Summary") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DebugReport.summary(), forType: .string)
                }
            }
        }
        Settings {
            SettingsView().preferredColorScheme(.dark)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // SIGTERM (kill, pkill, launchd) is a polite request to quit: end the session cleanly
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        termSource = src
        // CI: render the stacking animation to PNG frames, then quit
        if let dir = Demo.argument("--render-animation") {
            Task { @MainActor in
                Demo.renderAnimation(to: URL(fileURLWithPath: dir))
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        DebugSupport.shutdown()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in self.model?.open(urls) }
    }

    @MainActor static func openPanel(_ model: AppModel) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.message = "Choose the RAW files of one or more bursts, or folders that hold them."
        p.prompt = "Add"
        if p.runModal() == .OK { model.open(p.urls) }
    }

    @MainActor static func finished(burst: BurstItem, job: StackJob) {
        let prefs = Preferences.shared
        guard job.phase == .done, let r = job.result else { return }
        if prefs.playSound { NSSound(named: "Glass")?.play() }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        if prefs.openAfter, !r.outputs.isEmpty {
            if !prefs.openWithApp.isEmpty {
                NSWorkspace.shared.open(r.outputs, withApplicationAt: URL(fileURLWithPath: prefs.openWithApp),
                                        configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            } else {
                r.outputs.forEach { NSWorkspace.shared.open($0) }
            }
        }
    }
}

enum DiagnosticsActions {
    @MainActor static func exportBundle() { DebugPane.exportBundle() }
}

extension Engines {
    /// Builds the GPU engine and runs its self-test in the background, so the first merge doesn't wait.
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async {
            let s = Engines.gpu().status
            DebugRecorder.shared.environment["gpu"] = .string(s.available ? s.name : "none (\(s.detail))")
        }
    }
}
