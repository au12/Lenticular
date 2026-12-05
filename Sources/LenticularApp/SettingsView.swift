import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LenticularCore
import LenticularKit
import LenticularRaw
import LenticularDebug

struct SettingsView: View {
    @State var tab = "general"
    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            OutputSettings().tabItem { Label("Output", systemImage: "square.and.arrow.down") }.tag("output")
            DebugPane().tabItem { Label("Debug", systemImage: "ladybug") }.tag("debug")
        }
        .frame(width: 600, height: 520)
    }
}

struct GeneralSettings: View {
    @ObservedObject var prefs = Preferences.shared
    @State private var gpu: Engines.GPUStatus? = nil

    var body: some View {
        Form {
            Section("Processing") {
                Toggle("Merge on the GPU", isOn: $prefs.useGPU)
                if let g = gpu {
                    Label(g.available ? "\(g.name): \(g.detail)" : g.detail, systemImage: g.available ? "checkmark.seal.fill" : "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(g.available ? Color.secondary : Theme.warn)
                } else {
                    HStack { ProgressView().controlSize(.small); Text("Checking the GPU…").font(.callout).foregroundStyle(.secondary) }
                }
                Toggle("Leave out blurry frames", isOn: $prefs.dropBlurry)
                Toggle("Smooth moving water (long exposure)", isOn: $prefs.smoothMotion)
                Toggle("Verify and repair", isOn: $prefs.verify)
            }
            Section("When a merge finishes") {
                Toggle("Play a sound", isOn: $prefs.playSound)
                Toggle("Open the result", isOn: $prefs.openAfter)
                HStack {
                    Text("Open with")
                    Spacer()
                    Text(prefs.openWithApp.isEmpty ? "Default app" : (prefs.openWithApp as NSString).lastPathComponent).foregroundStyle(.secondary)
                    Button("Choose…") {
                        let p = NSOpenPanel()
                        p.directoryURL = URL(fileURLWithPath: "/Applications")
                        p.allowedContentTypes = [.application]
                        if p.runModal() == .OK, let u = p.url { prefs.openWithApp = u.path }
                    }
                    if !prefs.openWithApp.isEmpty { Button("Reset") { prefs.openWithApp = "" } }
                }
                .disabled(!prefs.openAfter)
            }
            Section("About") {
                LabeledContent("Version", value: "\(BuildInfo.version) (\(BuildInfo.build), \(BuildInfo.commit))")
                LabeledContent("RAW decoding", value: "FlashRaw \(RawDecoder.version)")
            }
        }
        .formStyle(.grouped)
        .task {
            let s = await Task.detached(priority: .utility) { Engines.gpu().status }.value
            gpu = s
        }
    }
}

struct OutputSettings: View {
    @ObservedObject var prefs = Preferences.shared

    var body: some View {
        Form {
            Section("Default formats") {
                ForEach(ExportFormat.allCases) { f in
                    FormatRow(format: f, on: Binding(
                        get: { prefs.formats.contains(f) },
                        set: { v in if v { prefs.formats.insert(f) } else if prefs.formats.count > 1 { prefs.formats.remove(f) } }))
                }
            }
            Section("Defaults") {
                Picker("Resolution", selection: $prefs.scale) { ForEach(ScaleChoice.allCases) { Text($0.title).tag($0) } }
                Picker("Crop", selection: $prefs.aspect) { ForEach(AspectChoice.allCases) { Text($0.title).tag($0) } }
                Picker("Sharpening", selection: $prefs.sharpen) { ForEach(SharpenChoice.allCases) { Text($0.title).tag($0) } }
                Picker("Save to", selection: $prefs.outputLocation) {
                    Text("Next to the originals").tag(OutputLocation.nextToOriginals)
                    Text("A folder").tag(OutputLocation.folder)
                }
                if prefs.outputLocation == .folder {
                    HStack {
                        Text(prefs.outputFolder.isEmpty ? "No folder chosen" : prefs.outputFolder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            p.canCreateDirectories = true
                            if p.runModal() == .OK, let u = p.url { prefs.outputFolder = u.path }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
