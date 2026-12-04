import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LenticularCore
import LenticularKit

struct ResultView: View {
    @ObservedObject var burst: BurstItem
    @ObservedObject var job: StackJob
    let result: JobResult
    @EnvironmentObject var model: AppModel
    @ObservedObject var prefs = Preferences.shared
    @State private var split: Double = 0.5
    @State private var loupePoint: CGPoint? = nil
    @State private var loupeImages: (CGImage?, CGImage?) = (nil, nil)
    @State private var celebrateFrom = Date()
    /// 0: whole image; 1: 100%; 2: 200% (single frame and merge side by side at actual pixels).
    @State private var zoom = 0
    @State private var zoomImages: (CGImage?, CGImage?) = (nil, nil)
    @State private var compareSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Group {
                    if zoom == 0 {
                        CompareView(before: result.before, after: result.merged, trust: prefs.showTrust ? result.trust : nil,
                                    split: $split, loupePoint: $loupePoint,
                                    onDoubleClick: { p in loupePoint = p; if result.hasFullImage { setZoom(1) } })
                    } else {
                        ZoomCompareView(before: zoomImages.1, after: zoomImages.0, split: $split,
                                        onPan: pan, onDoubleClick: { setZoom(0) })
                    }
                }
                .padding(18)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { compareSize = g.size }
                        .onChange(of: g.size) { compareSize = $0; refreshZoom() }
                })
                Confetti(start: celebrateFrom).allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                Picker("Zoom", selection: Binding(get: { zoom }, set: { setZoom($0) })) {
                    Text("Fit").tag(0)
                    Text("100%").tag(1)
                    Text("200%").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .disabled(!result.hasFullImage)
                .help(result.hasFullImage ? "Compare at actual pixels; drag to move around, double-click to go back"
                                          : "Actual-pixel views are kept for the latest merge only")
                .padding(8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 26)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ReportPanel(burst: burst, job: job, result: result, loupe: loupeImages, loupePoint: loupePoint)
                .frame(width: 330)
        }
        .onChange(of: loupePoint) { p in
            guard let p else { return }
            let r = result
            Task.detached(priority: .userInitiated) {
                let images = r.loupe(u: Double(p.x), v: Double(p.y), size: 320)
                await MainActor.run { loupeImages = images }
            }
            refreshZoom()
        }
        .onAppear {
            celebrateFrom = Date()
            if loupePoint == nil { loupePoint = job.preferredLoupe ?? result.bestLoupePoint }
        }
    }

    func setZoom(_ z: Int) {
        guard z != zoom else { return }
        if z > 0 && zoom == 0 { zoomImages = (nil, nil) }
        zoom = z
        refreshZoom()
    }

    /// Actual-pixel crops filling the compare area, around the loupe point.
    func refreshZoom() {
        guard zoom > 0, let p = loupePoint, compareSize.width > 40, compareSize.height > 40 else { return }
        let f = CGFloat(zoom)
        let w = Int((compareSize.width - 36) * displayScale / f), h = Int((compareSize.height - 36) * displayScale / f)
        let r = result
        Task.detached(priority: .userInitiated) {
            let images = r.loupe(u: Double(p.x), v: Double(p.y), width: w, height: h)
            await MainActor.run { if zoom > 0 { zoomImages = images } }
        }
    }

    /// Dragging the zoomed view moves the loupe point the other way (the picture follows the hand).
    func pan(_ t: CGSize) {
        guard let p = loupePoint else { return }
        let (dw, dh) = result.displaySize
        let f = CGFloat(zoom == 0 ? 1 : zoom)
        let du = -t.width * displayScale / f / CGFloat(max(1, dw))
        let dv = -t.height * displayScale / f / CGFloat(max(1, dh))
        loupePoint = CGPoint(x: min(1, max(0, p.x + du)), y: min(1, max(0, p.y + dv)))
    }
}

/// Single frame and merge at actual pixels, with the same divider; drag to pan.
struct ZoomCompareView: View {
    let before: CGImage?
    let after: CGImage?
    @Binding var split: Double
    var onPan: (CGSize) -> Void
    var onDoubleClick: () -> Void
    @State private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { g in
            let size = g.size
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.black.opacity(0.35))
                if let b = before, let a = after {
                    ZStack(alignment: .topLeading) {
                        Image(decorative: b, scale: 1).resizable().interpolation(.none)
                            .frame(width: size.width, height: size.height)
                        Image(decorative: a, scale: 1).resizable().interpolation(.none)
                            .frame(width: size.width, height: size.height)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: size.width * (1 - split)).frame(maxWidth: .infinity, alignment: .trailing)
                            }
                    }
                    .offset(drag)
                } else {
                    ProgressView().controlSize(.large).frame(width: size.width, height: size.height)
                }
                Rectangle().fill(.white).frame(width: 2, height: size.height)
                    .shadow(color: .black.opacity(0.5), radius: 3)
                    .offset(x: size.width * split - 1)
                Circle().fill(.white).frame(width: 30, height: 30)
                    .overlay(Image(systemName: "arrow.left.and.right").font(.caption.weight(.bold)).foregroundStyle(.black))
                    .shadow(radius: 4)
                    .offset(x: size.width * split - 15, y: size.height / 2 - 15)
                    .highPriorityGesture(DragGesture().onChanged { v in
                        split = min(0.98, max(0.02, v.location.x / size.width))
                    })
                Text("Single frame").font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
                    .offset(x: 10, y: 10)
                Text("Lenticular").font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.accent, in: Capsule()).foregroundStyle(.white)
                    .offset(x: size.width - 90, y: 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { onDoubleClick() }
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { drag = $0.translation }
                .onEnded { v in
                    onPan(v.translation)          // the offset stays until the new crop arrives
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { drag = .zero }
                })
            .onChange(of: after.map { ObjectIdentifier($0) }) { _ in drag = .zero }
        }
    }
}

/// Before (single frame) on the left, Lenticular on the right, with a draggable divider.
struct CompareView: View {
    let before: CGImage
    let after: CGImage
    let trust: CGImage?
    @Binding var split: Double
    @Binding var loupePoint: CGPoint?
    var onDoubleClick: ((CGPoint) -> Void)? = nil

    var body: some View {
        GeometryReader { g in
            let ar = Double(after.width) / Double(max(1, after.height))
            let fit = fitRect(aspect: ar, in: g.size)
            ZStack(alignment: .topLeading) {
                Image(decorative: before, scale: 1).resizable().interpolation(.high)
                    .frame(width: fit.width, height: fit.height)
                    .offset(x: fit.minX, y: fit.minY)
                ZStack {
                    Image(decorative: after, scale: 1).resizable().interpolation(.high)
                    if let t = trust {
                        Image(decorative: t, scale: 1).resizable().interpolation(.medium).opacity(0.5).blendMode(.multiply)
                    }
                }
                .frame(width: fit.width, height: fit.height)
                .mask(alignment: .leading) {
                    Rectangle().frame(width: fit.width * (1 - split)).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .offset(x: fit.minX, y: fit.minY)
                // divider
                Rectangle().fill(.white).frame(width: 2, height: fit.height)
                    .shadow(color: .black.opacity(0.5), radius: 3)
                    .offset(x: fit.minX + fit.width * split - 1, y: fit.minY)
                Circle().fill(.white).frame(width: 30, height: 30)
                    .overlay(Image(systemName: "arrow.left.and.right").font(.caption.weight(.bold)).foregroundStyle(.black))
                    .shadow(radius: 4)
                    .offset(x: fit.minX + fit.width * split - 15, y: fit.midY - 15)
                    .gesture(DragGesture().onChanged { v in
                        split = min(0.98, max(0.02, (v.location.x - fit.minX) / fit.width))
                    })
                // labels
                Text("Single frame").font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
                    .offset(x: fit.minX + 10, y: fit.minY + 10)
                Text("Lenticular").font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.accent, in: Capsule()).foregroundStyle(.white)
                    .offset(x: fit.maxX - 90, y: fit.minY + 10)
                if let p = loupePoint {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.ember, lineWidth: 2)
                        .frame(width: 26, height: 26)
                        .offset(x: fit.minX + fit.width * p.x - 13, y: fit.minY + fit.height * p.y - 13)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2, coordinateSpace: .local) { loc in
                guard fit.contains(loc) else { return }
                onDoubleClick?(CGPoint(x: (loc.x - fit.minX) / fit.width, y: (loc.y - fit.minY) / fit.height))
            }
            .onTapGesture(coordinateSpace: .local) { loc in
                guard fit.contains(loc) else { return }
                loupePoint = CGPoint(x: (loc.x - fit.minX) / fit.width, y: (loc.y - fit.minY) / fit.height)
            }
        }
    }

    func fitRect(aspect: Double, in size: CGSize) -> CGRect {
        var w = size.width, h = size.width / aspect
        if h > size.height { h = size.height; w = h * aspect }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }
}

struct ReportPanel: View {
    @ObservedObject var burst: BurstItem
    @ObservedObject var job: StackJob
    let result: JobResult
    let loupe: (CGImage?, CGImage?)
    let loupePoint: CGPoint?
    @EnvironmentObject var model: AppModel
    @ObservedObject var prefs = Preferences.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ScoreRing(score: result.stack.quality.score)
                        .frame(width: 74, height: 74)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(result.stack.quality.summary).font(.headline).fixedSize(horizontal: false, vertical: true)
                        Text(String(format: "%.1f MP → %.1f MP", result.sourceMegapixels, result.megapixels)).font(.title3.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    stat("Frames", "\(result.stack.mergedFrameCount) of \(job.frames.count) merged")
                    stat("Scale", String(format: "%.2g× (advisor: %.2g×)", result.stack.scale, result.stack.advice.recommended))
                    stat("Size", "\(result.width) × \(result.height)")
                    stat("Hand shake", shake)
                    stat("Time", "\(result.elapsed.clock) · \(job.engineName)")
                }
                .font(.callout)

                HStack {
                    Button { NSWorkspace.shared.activateFileViewerSelecting(result.outputs) } label: { Label("Show in Finder", systemImage: "folder") }
                        .disabled(result.outputs.isEmpty)
                    Menu {
                        Button("Default App") { result.outputs.forEach { NSWorkspace.shared.open($0) } }
                        if !prefs.openWithApp.isEmpty {
                            Button((prefs.openWithApp as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")) { openWith(URL(fileURLWithPath: prefs.openWithApp)) }
                        }
                        Divider()
                        Button("Choose App…") { chooseApp() }
                    } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                    .disabled(result.outputs.isEmpty)
                    .fixedSize()
                }
                .controlSize(.large)

                if !result.outputs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(result.outputs, id: \.self) { u in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.fill").foregroundStyle(.secondary)
                                Text(u.lastPathComponent).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            }
                            .onTapGesture(count: 2) { NSWorkspace.shared.open(u) }
                        }
                    }
                }

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("100% loupe").font(.headline)
                        Spacer()
                        Text("click the image").font(.caption).foregroundStyle(.secondary)
                    }
                    if result.hasFullImage {
                        HStack(spacing: 8) {
                            LoupeTile(image: loupe.0 == nil ? nil : loupe.1,
                                      label: result.stack.sharpening == nil ? "Single frame" : "Single frame, same sharpening")
                            LoupeTile(image: loupe.0, label: "Lenticular")
                        }
                    } else {
                        Text("To keep memory free, 100% crops are kept for the latest merge only. Open the saved file to look closer.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle("Show where frames were rejected", isOn: $prefs.showTrust).toggleStyle(.switch).font(.callout)

                if !result.stack.quality.details.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Notes").font(.headline)
                        ForEach(result.stack.quality.details, id: \.self) { d in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "circle.fill").font(.system(size: 5)).padding(.top, 6).foregroundStyle(.secondary)
                                Text(d).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }

                Divider()
                DisclosureGroup("Frames") {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(result.stack.frames) { f in
                            FrameReportRow(report: f)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.headline)

                Divider()
                HStack {
                    Button("Stack Again…") { burst.job = nil }
                    Spacer()
                    Button("Remove", role: .destructive) { model.remove(burst) }
                }
            }
            .padding(18)
        }
        .background(.ultraThinMaterial)
    }

    var shake: String {
        let kept = result.stack.frames.filter(\.kept)
        let shift = kept.map(\.shift).max() ?? 0, rot = kept.map { abs($0.rotation) }.max() ?? 0
        return String(format: "up to %.1f px and %.2f°", shift, rot)
    }

    @ViewBuilder func stat(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v)
        }
    }

    func openWith(_ app: URL) {
        let cfg = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(result.outputs, withApplicationAt: app, configuration: cfg, completionHandler: nil)
    }

    func chooseApp() {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.application]
        p.prompt = "Open With"
        if p.runModal() == .OK, let u = p.url {
            prefs.openWithApp = u.path
            openWith(u)
        }
    }
}

struct LoupeTile: View {
    var image: CGImage?
    var label: String
    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Rectangle().fill(.black.opacity(0.3))
                if let i = image {
                    Image(decorative: i, scale: 2).resizable().interpolation(.none).aspectRatio(contentMode: .fill)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 156, height: 156)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct FrameReportRow: View {
    var report: FrameReport
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: report.kept ? (report.isReference ? "star.circle.fill" : "checkmark.circle.fill") : "minus.circle.fill")
                .foregroundStyle(report.kept ? (report.isReference ? Theme.ember : Theme.good) : Theme.warn)
            VStack(alignment: .leading, spacing: 1) {
                Text(report.name).font(.caption.monospaced()).lineLimit(1)
                if report.kept {
                    Text(String(format: "moved %.1f px, %.2f° · sharp %.0f%% · trusted %.0f%%", report.shift, report.rotation, report.sharpness * 100, report.trust * 100))
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(report.reason ?? "Left out").font(.caption2).foregroundStyle(Theme.warn)
                }
            }
        }
        .font(.body)
    }
}

struct ScoreRing: View {
    var score: Int
    @State private var shown: Double = 0
    var color: Color { score >= 85 ? Theme.good : (score >= 65 ? Theme.warn : Theme.bad) }
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.1), lineWidth: 8)
            Circle().trim(from: 0, to: shown / 100).stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round)).rotationEffect(.degrees(-90))
            VStack(spacing: -2) {
                Text("\(Int(shown))").font(.system(size: 24, weight: .bold, design: .rounded)).monospacedDigit()
                Text("quality").font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .onAppear { withAnimation(.easeOut(duration: 1.2)) { shown = Double(score) } }
    }
}

/// A one-shot burst of little prints and sparkles when a merge finishes.
struct Confetti: View {
    var start: Date
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSince(start)
            Canvas { ctx, size in
                guard t < 2.4 else { return }
                let colors: [Color] = [Theme.ember, Theme.teal, Theme.rose, .white, Color(red: 0.7, green: 0.6, blue: 1)]
                for i in 0..<70 {
                    let a = Double(i) * 2.399963
                    let speed = 220 + Double((i * 37) % 160)
                    let x = size.width / 2 + cos(a) * speed * t
                    let y = size.height * 0.45 + sin(a) * speed * t * 0.75 + 260 * t * t
                    let alpha = max(0, 1 - t / 2.4)
                    let r = CGRect(x: x, y: y, width: 7, height: 5)
                    var c = ctx
                    c.translateBy(x: r.midX, y: r.midY)
                    c.rotate(by: .radians(a + t * 6))
                    c.fill(Path(CGRect(x: -3.5, y: -2.5, width: 7, height: 5)), with: .color(colors[i % colors.count].opacity(alpha)))
                }
            }
        }
    }
}
