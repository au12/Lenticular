#if canImport(SwiftUI) && os(macOS)
import SwiftUI
import AppKit
import LenticularCore

/// Settings → Debug: the switch, what's being recorded, and the one-file export.
public struct DebugPane: View {
    @State private var enabled = DebugSupport.isEnabled
    @State private var snapshot: DebugRecorder.Snapshot? = nil
    @State private var copied = false
    let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { enabled }, set: { v in enabled = v; DebugSupport.isEnabled = v; refresh() })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Debug mode").font(.headline)
                    Text("Records logs, timings and resource use on this Mac so a problem can be traced. Nothing leaves your Mac unless you send the file.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)

            HStack(spacing: 10) {
                Button("Export Diagnostics…") { DebugPane.exportBundle() }
                    .keyboardShortcut("d", modifiers: [.command, .option])
                Button(copied ? "Copied" : "Copy Summary") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DebugReport.summary(), forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                }
                Button("Show Folder") { NSWorkspace.shared.open(DebugRecorder.shared.directory) }
                Spacer()
                Button("Clear", role: .destructive) { DebugRecorder.shared.clear(); refresh() }
            }

            if let s = snapshot {
                if let p = s.previous {
                    Label("The previous session ended unexpectedly (started \(DebugReport.text(p["started"] ?? .null))). It's in the next export.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.callout)
                }
                GroupBox("Now") {
                    VStack(alignment: .leading, spacing: 4) {
                        row("Memory", s.sample["rss_mb"].map { "\(DebugReport.text($0)) MB (peak \(DebugReport.text(s.sample["peak_rss_mb"] ?? .null)) MB)" } ?? "–")
                        row("CPU", s.sample["cpu_pct"].map { String(format: "%.0f%%", DebugReport.num($0)) } ?? "–")
                        row("Thermal", s.sample["thermal"].map(DebugReport.text) ?? "–")
                        row("Recorded", "\(s.bytes / 1024) KB in \(DebugRecorder.shared.directory.lastPathComponent)")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !s.timers.isEmpty {
                    GroupBox("Timings") {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(s.timers.prefix(10).enumerated()), id: \.offset) { _, t in
                                HStack {
                                    Text(t.name).font(.caption.monospaced())
                                    Spacer()
                                    Text("\(t.count)× · p50 \(DebugReport.sec(t.p50)) · max \(DebugReport.sec(t.max))").font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                let problems = s.sites.filter { $0.level >= .warning }
                if !problems.isEmpty {
                    GroupBox("Warnings and errors") {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(problems.prefix(8).enumerated()), id: \.offset) { _, p in
                                Text("\(p.site) ×\(p.count): \(p.last)").font(.caption.monospaced()).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
    }

    func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.secondary).frame(width: 80, alignment: .leading); Text(v) }.font(.callout)
    }

    func refresh() { snapshot = DebugRecorder.shared.isRunning || enabled ? DebugRecorder.shared.snapshot() : nil }

    /// Save panel → one .zip with everything.
    @MainActor public static func exportBundle() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DebugSupport.defaultReportName()
        panel.canCreateDirectories = true
        panel.message = "One file with the logs, telemetry and crash reports. Send it along with a description of what happened."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try DebugReport.export(to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}
#endif
