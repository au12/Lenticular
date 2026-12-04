import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LenticularCore
import LenticularKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var dropTargeted = false
    @State private var showImporter = false

    var body: some View {
        NavigationSplitView {
            Sidebar(showImporter: $showImporter)
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            ZStack {
                Theme.sky.opacity(0.18).ignoresSafeArea()
                if let b = model.selected {
                    BurstDetail(burst: b)
                        .id(b.id)
                        .transition(.opacity.combined(with: .scale(scale: 0.99)))
                } else if model.selection.count > 1 {
                    MultiBurstView()
                        .transition(.opacity)
                } else {
                    WelcomeView(showImporter: $showImporter)
                        .transition(.opacity)
                }
                if model.importing {
                    ImportingOverlay(status: model.importStatus)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: model.selection)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(providers) { model.open($0) }
            return true
        }
        .overlay {
            if dropTargeted { DropHighlight() }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
                model.open(urls)
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
            }
        }
        .overlay(alignment: .bottom) {
            if let n = model.notice {
                NoticeBanner(text: n) { model.notice = nil }
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: n) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if model.notice == n { withAnimation { model.notice = nil } }
                    }
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.notice)
        .frame(minWidth: 1060, minHeight: 700)
    }
}

func loadURLs(_ providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
    let group = DispatchGroup()
    var urls = [URL]()
    let lock = NSLock()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let u = url { lock.lock(); urls.append(u); lock.unlock() }
            group.leave()
        }
    }
    group.notify(queue: .main) { completion(urls) }
}

struct DropHighlight: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
            .background(RoundedRectangle(cornerRadius: 18).fill(Color.purple.opacity(0.08)))
            .overlay(Label("Drop RAW files or folders", systemImage: "square.stack.3d.down.right").font(.title2.weight(.semibold)))
            .padding(10)
            .allowsHitTesting(false)
    }
}

struct ImportingOverlay: View {
    var status: String
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(status).font(.headline)
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct NoticeBanner: View {
    var text: String
    var close: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.teal)
            Text(text)
            Button(action: close) { Image(systemName: "xmark").font(.caption.weight(.bold)) }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(radius: 12, y: 4)
    }
}

// MARK: sidebar

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @Binding var showImporter: Bool

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                if !model.bursts.isEmpty {
                    Section("Bursts") {
                        ForEach(model.bursts) { b in
                            BurstRow(burst: b)
                                .tag(b.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: UUID.self) { ids in
                let items = model.bursts.filter { ids.contains($0.id) }
                if items.count > 1 {
                    Button("Merge \(items.count) Bursts into One") { withAnimation { model.merge(ids) } }
                        .disabled(model.mergeProblem(ids) != nil)
                    Button("Stack \(items.count) Bursts") { items.forEach { model.stack($0) } }
                    Divider()
                    Button("Remove \(items.count) Bursts", role: .destructive) { model.remove(ids: ids) }
                } else if let b = items.first {
                    Button("Stack") { model.stack(b) }.disabled(b.isRunning)
                    Button("Reveal Originals in Finder") { NSWorkspace.shared.activateFileViewerSelecting(b.frames.map(\.url)) }
                    Divider()
                    Button("Remove", role: .destructive) { model.remove(b) }
                }
            }
            .overlay {
                if model.bursts.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "square.stack.3d.up").font(.system(size: 34)).foregroundStyle(.tertiary)
                        Text("No bursts yet").foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack {
                Button { showImporter = true } label: { Label("Add RAW Files…", systemImage: "plus") }
                Spacer()
                if model.bursts.count > 1 {
                    Button("Stack All") { model.stackAll() }
                }
            }
            .buttonStyle(.borderless)
            .padding(10)
        }
    }
}

struct BurstRow: View {
    @ObservedObject var burst: BurstItem
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            MiniStack(images: Array(burst.frames.prefix(3).compactMap { burst.thumbnails[$0.id] }))
                .frame(width: 46, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(burst.title).font(.body.weight(.medium)).lineLimit(1)
                Text(burst.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            status
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder var status: some View {
        if let job = burst.job {
            JobStatusIcon(job: job)
        } else if model.isQueued(burst) {
            Image(systemName: "clock").foregroundStyle(.secondary)
        }
    }
}

struct JobStatusIcon: View {
    @ObservedObject var job: StackJob
    var body: some View {
        switch job.phase {
        case .decoding, .stacking, .exporting:
            ZStack {
                Circle().stroke(.secondary.opacity(0.25), lineWidth: 3)
                Circle().trim(from: 0, to: job.fraction).stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
            .animation(.linear(duration: 0.2), value: job.fraction)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
        case .cancelled:
            Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        }
    }
}

/// Three thumbnails fanned like prints.
struct MiniStack: View {
    var images: [CGImage]
    var body: some View {
        ZStack {
            ForEach(Array(images.enumerated().reversed()), id: \.offset) { i, img in
                Image(decorative: img, scale: 1)
                    .resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(0.9), lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                    .rotationEffect(.degrees(Double(i) * -6))
                    .offset(x: Double(i) * 3, y: Double(i) * -3)
            }
            if images.isEmpty {
                RoundedRectangle(cornerRadius: 4).fill(Theme.sky).frame(width: 36, height: 26)
                    .overlay(Image(systemName: "photo.stack").foregroundStyle(.white.opacity(0.8)))
            }
        }
    }
}

// MARK: detail router

struct BurstDetail: View {
    @ObservedObject var burst: BurstItem
    var body: some View {
        if let job = burst.job {
            JobDetail(burst: burst, job: job)
        } else {
            BurstView(burst: burst)
        }
    }
}

struct JobDetail: View {
    @ObservedObject var burst: BurstItem
    @ObservedObject var job: StackJob
    /// The merge animation plays for a moment before the result slides in.
    @State private var revealed = false

    var body: some View {
        content
            .onAppear { if job.phase == .done { revealed = true } }
            .onChange(of: job.phase) { phase in
                guard phase == .done else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    withAnimation(.easeInOut(duration: 0.5)) { revealed = true }
                }
            }
    }

    @ViewBuilder var content: some View {
        switch job.phase {
        case .decoding, .stacking, .exporting:
            ProcessingView(burst: burst, job: job)
        case .done:
            if let r = job.result, revealed {
                ResultView(burst: burst, job: job, result: r).transition(.opacity.combined(with: .scale(scale: 1.02)))
            } else {
                ProcessingView(burst: burst, job: job)
            }
        case .failed(let message):
            FailedView(burst: burst, message: message)
        case .cancelled:
            BurstView(burst: burst, note: "Cancelled. Change anything you like and stack again.")
        }
    }
}

struct FailedView: View {
    @ObservedObject var burst: BurstItem
    var message: String
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 54)).foregroundStyle(Theme.warn)
            Text("That merge didn't work").font(.largeTitle.weight(.semibold))
            Text(message).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 560)
            HStack(spacing: 14) {
                Button("Back to the Burst") { burst.job = nil }
                Button("Export Diagnostics…") { DiagnosticsActions.exportBundle() }
            }
            .controlSize(.large)
            Text("Diagnostics bundle the logs and telemetry of this run into one file you can send.")
                .font(.callout).foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
