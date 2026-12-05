import SwiftUI
import AppKit
import LenticularCore
import LenticularKit

/// A burst before merging: its frames, a verdict, and the choices that matter.
struct BurstView: View {
    @ObservedObject var burst: BurstItem
    var note: String? = nil
    @EnvironmentObject var model: AppModel
    @ObservedObject var prefs = Preferences.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let n = note { Pill(text: n, systemImage: "arrow.uturn.backward.circle", tint: .secondary) }
                Filmstrip(burst: burst)
                HStack(alignment: .top, spacing: 18) {
                    OptionsCard(burst: burst)
                    OutputCard()
                }
                stackButton
            }
            .padding(26)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
    }

    var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(burst.title).font(.system(size: 28, weight: .bold, design: .rounded))
                Text(details).foregroundStyle(.secondary)
            }
            Spacer()
            let v = burst.verdict
            Pill(text: v.message, systemImage: v.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill", tint: v.ok ? Theme.good : Theme.warn)
                .frame(maxWidth: 440, alignment: .trailing)
        }
    }

    var details: String {
        guard let f = burst.frames.first?.info else { return "" }
        var parts = [f.camera]
        if !f.lens.isEmpty { parts.append(f.lens) }
        if !f.exposureLabel.isEmpty { parts.append(f.exposureLabel) }
        parts.append("\(f.width)×\(f.height)")
        return parts.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    var stackButton: some View {
        HStack {
            Spacer()
            VStack(spacing: 8) {
                Button { model.stack(burst) } label: {
                    Label(model.isQueued(burst) ? "Queued" : "Stack \(burst.included.count) Frames", systemImage: "square.stack.3d.up.fill")
                        .frame(minWidth: 240)
                }
                .buttonStyle(GlowButtonStyle(enabled: burst.included.count >= 3))
                .disabled(burst.included.count < 3 || model.isQueued(burst))
                .keyboardShortcut(.return, modifiers: .command)
                Text(predicted).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.top, 6)
    }

    var predicted: String {
        guard let f = burst.frames.first?.info, f.width > 0 else { return "" }
        let mp = Double(f.width * f.height) / 1e6
        if let s = prefs.scale.value {
            return String(format: "About %.0f MP before cropping (%.0f MP sensor × %.2g²)", mp * s * s, mp, s)
        }
        return String(format: "Scale picked from how much the frames moved (up to %.0f MP from a %.0f MP sensor)", mp * 4, mp)
    }
}

struct Filmstrip: View {
    @ObservedObject var burst: BurstItem
    @EnvironmentObject var model: AppModel

    var body: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Frames").font(.headline)
                    Spacer()
                    Text("Click a frame to leave it out · right-click to choose the reference").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 10) {
                        ForEach(burst.frames) { f in
                            FrameTile(frame: f, image: burst.thumbnails[f.id], isReference: burst.referenceID == f.id)
                                .onTapGesture { withAnimation(.spring(response: 0.3)) { burst.toggle(f) } }
                                .contextMenu {
                                    Button("Use as Reference") { burst.referenceID = f.id }.disabled(!f.included)
                                    Button("Choose Reference Automatically") { burst.referenceID = nil }
                                    Divider()
                                    Button(f.included ? "Leave Out" : "Include") { burst.toggle(f) }
                                    Button("Split Burst Before This Frame") { withAnimation { model.split(burst, at: f.id) } }
                                        .disabled(burst.frames.first?.id == f.id || burst.isRunning)
                                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

struct FrameTile: View {
    var frame: FrameItem
    var image: CGImage?
    var isReference: Bool
    @State private var hover = false

    var body: some View {
        VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let img = image {
                        Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Theme.sky).overlay(ProgressView().controlSize(.small))
                    }
                }
                .frame(width: 132, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .saturation(frame.included ? 1 : 0)
                .opacity(frame.included ? 1 : 0.45)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isReference ? Theme.ember : .white.opacity(hover ? 0.5 : 0.12), lineWidth: isReference ? 2.5 : 1))
                Image(systemName: frame.included ? "checkmark.circle.fill" : "circle")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, frame.included ? Theme.good : .black.opacity(0.4))
                    .font(.title3)
                    .padding(5)
                if isReference {
                    Label("Reference", systemImage: "star.fill").font(.caption2.weight(.bold))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Theme.ember, in: Capsule()).foregroundStyle(.black)
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: 132, height: 88)
            .scaleEffect(hover ? 1.03 : 1)
            Text(frame.url.lastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1).frame(width: 132)
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .help(frame.info.exposureLabel)
    }
}

struct OptionsCard: View {
    @ObservedObject var burst: BurstItem
    @ObservedObject var prefs = Preferences.shared

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Text("Merge").font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Resolution").font(.subheadline).foregroundStyle(.secondary)
                    Picker("Resolution", selection: $prefs.scale) {
                        ForEach(ScaleChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(prefs.scale == .auto ? "Lenticular measures how much your hand moved and picks the highest scale the burst supports." :
                         "2× is the practical ceiling for handheld super-resolution; beyond what a burst supports you get size, not detail.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sharpening").font(.subheadline).foregroundStyle(.secondary)
                    Picker("Sharpening", selection: $prefs.sharpen) {
                        ForEach(SharpenChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(prefs.sharpen == .off ? "The merge is left as it comes out: clean, but softer than the detail it holds. Fine if you sharpen in your raw editor." :
                         "Undoes the softness the merge itself adds, so the recovered detail shows, without halos. Flat areas stay smooth.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Crop").font(.subheadline).foregroundStyle(.secondary)
                    Picker("Crop", selection: $prefs.aspect) {
                        ForEach(AspectChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    Text("Edges that not enough frames covered are trimmed automatically, so nothing ragged is left.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $prefs.removeMoving) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Erase moving things")
                        Text("People, cars and birds that pass through are taken out instead of kept from the reference.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $prefs.smoothMotion) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Smooth moving water")
                        Text("Water, waves and leaves that move through the whole burst blend like a long exposure. People and cars passing through are still left out.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $prefs.dropBlurry) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Leave out blurry frames")
                        Text("Frames with camera shake are skipped; partly soft ones count less where they're soft.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $prefs.verify) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Verify and repair")
                        Text("Checks the result against every frame and re-merges any tile that disagrees.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct OutputCard: View {
    @ObservedObject var prefs = Preferences.shared

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Save as").font(.headline)
                    Spacer()
                    Menu("Presets") {
                        ForEach(ExportFormat.presets, id: \.name) { p in
                            Button(p.name) { prefs.formats = Set(p.formats) }
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                }
                ForEach(ExportFormat.allCases) { f in
                    FormatRow(format: f, on: Binding(
                        get: { prefs.formats.contains(f) },
                        set: { v in if v { prefs.formats.insert(f) } else if prefs.formats.count > 1 { prefs.formats.remove(f) } }))
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Where").font(.subheadline).foregroundStyle(.secondary)
                    Picker("Where", selection: $prefs.outputLocation) {
                        Text("Next to the originals").tag(OutputLocation.nextToOriginals)
                        Text(prefs.outputFolder.isEmpty ? "Choose a folder…" : (prefs.outputFolder as NSString).lastPathComponent).tag(OutputLocation.folder)
                    }
                    .labelsHidden()
                    .onChange(of: prefs.outputLocation) { v in
                        if v == .folder { chooseFolder() }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Use This Folder"
        if p.runModal() == .OK, let u = p.url {
            prefs.outputFolder = u.path
        } else if prefs.outputFolder.isEmpty {
            prefs.outputLocation = .nextToOriginals
        }
    }
}

struct FormatRow: View {
    var format: ExportFormat
    @Binding var on: Bool
    var body: some View {
        Toggle(isOn: $on) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(format.title)
                    if format == .dng { Text("best").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1).background(Theme.good.opacity(0.2), in: Capsule()).foregroundStyle(Theme.good) }
                    if format == .dngMosaic { Text("beta").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1).background(Theme.warn.opacity(0.2), in: Capsule()).foregroundStyle(Theme.warn) }
                }
                Text(format.subtitle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }
}
