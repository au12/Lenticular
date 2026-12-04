import SwiftUI
import LenticularCore
import LenticularKit

/// Remembers when each print changed state, so the stack can animate from timestamps.
@MainActor
final class StackAnimator: ObservableObject {
    struct Track { var arrived: Date?; var aligned: Date?; var rejected: Date? }
    var tracks: [Track] = []
    var mergedAt: Date?

    func sync(_ states: [StackJob.FrameState], done: Bool) {
        if tracks.count != states.count { tracks = Array(repeating: Track(), count: states.count) }
        let now = Date()
        for (i, s) in states.enumerated() {
            switch s {
            case .waiting: break
            case .decoded:
                if tracks[i].arrived == nil { tracks[i].arrived = now.addingTimeInterval(Double(i) * 0.04) }
            case .aligned:
                if tracks[i].arrived == nil { tracks[i].arrived = now }
                if tracks[i].aligned == nil { tracks[i].aligned = now.addingTimeInterval(Double(i) * 0.08) }
            case .rejected, .failed:
                if tracks[i].arrived == nil { tracks[i].arrived = now }
                if tracks[i].rejected == nil { tracks[i].rejected = now.addingTimeInterval(Double(i) * 0.05) }
            }
        }
        if done && mergedAt == nil { mergedAt = now }
    }

    func looks(at date: Date, stage: StackProgress.Stage) -> [PrintLook] {
        // while aligning, every print eases toward registration with the progress
        let aligning: Double
        switch stage {
        case .preparing, .scoring: aligning = 0
        case .matching: aligning = 0.25
        case .solving: aligning = 0.55
        case .flow, .trust: aligning = 0.8
        default: aligning = 0.92
        }
        return tracks.map { t in
            var l = PrintLook()
            l.arrive = t.arrived.map { min(1, max(0, date.timeIntervalSince($0) / 0.7)) } ?? 0
            l.align = t.aligned.map { min(1, max(0, date.timeIntervalSince($0) / 0.6)) } ?? aligning * l.arrive
            l.reject = t.rejected.map { min(1, max(0, date.timeIntervalSince($0) / 0.9)) } ?? 0
            if let a = t.aligned {
                let dt = date.timeIntervalSince(a)
                l.glow = dt > 0 && dt < 1.2 ? sin(min(1, dt / 1.2) * .pi) : 0
            }
            return l
        }
    }

    func merge(at date: Date) -> Double {
        guard let m = mergedAt else { return 0 }
        return min(1, max(0, date.timeIntervalSince(m) / 1.1))
    }
}

struct ProcessingView: View {
    @ObservedObject var burst: BurstItem
    @ObservedObject var job: StackJob
    @EnvironmentObject var model: AppModel
    @StateObject private var animator = StackAnimator()

    var body: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 6)
            TimelineView(.animation) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                StackArt(count: job.frames.count, looks: animator.looks(at: tl.date, stage: job.stage),
                         merge: animator.merge(at: tl.date), float: 1, time: t)
            }
            .frame(height: 360)
            .onAppear { animator.sync(job.frameStates, done: job.phase == .done) }
            .onChange(of: job.frameStates) { animator.sync($0, done: job.phase == .done) }
            .onChange(of: job.phase) { animator.sync(job.frameStates, done: $0 == .done) }

            VStack(spacing: 8) {
                Text(headline).font(.system(size: 26, weight: .bold, design: .rounded))
                    .contentTransition(.opacity)
                    .animation(.easeInOut, value: headline)
                Text(job.detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            ProgressBar(fraction: job.fraction)
                .frame(maxWidth: 520)
            HStack(spacing: 18) {
                Label(String(format: "%.0f%%", job.fraction * 100), systemImage: "percent")
                Label(job.elapsed.clock, systemImage: "clock")
                if let r = job.remaining { Label("about \(r.clock) left", systemImage: "hourglass") }
                if !job.engineName.isEmpty { Label(job.engineName, systemImage: job.engineName.hasPrefix("GPU") ? "cpu.fill" : "cpu") }
            }
            .font(.callout).foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)

            FrameChips(job: job)
                .frame(maxWidth: 760)

            Button("Cancel", role: .cancel) { model.cancel(burst) }
                .keyboardShortcut(.escape, modifiers: [])
                .controlSize(.large)
            Spacer(minLength: 6)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var headline: String {
        switch job.phase {
        case .decoding: return "Reading RAW files"
        case .exporting: return "Writing files"
        case .done: return "Done"
        default: return job.stage.rawValue
        }
    }
}

struct ProgressBar: View {
    var fraction: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                Capsule().fill(Theme.accent)
                    .frame(width: max(8, g.size.width * fraction))
                    .overlay(
                        TimelineView(.animation) { tl in
                            let x = (tl.date.timeIntervalSinceReferenceDate * 0.6).truncatingRemainder(dividingBy: 1)
                            LinearGradient(colors: [.clear, .white.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 80)
                                .offset(x: (g.size.width * fraction + 80) * x - 80)
                        }
                        .clipShape(Capsule())
                    )
                    .animation(.easeOut(duration: 0.3), value: fraction)
            }
        }
        .frame(height: 10)
    }
}

struct FrameChips: View {
    @ObservedObject var job: StackJob
    var body: some View {
        let cols = [GridItem(.adaptive(minimum: 150), spacing: 8)]
        LazyVGrid(columns: cols, spacing: 8) {
            ForEach(Array(job.frames.enumerated()), id: \.offset) { i, f in
                let state = i < job.frameStates.count ? job.frameStates[i] : .waiting
                HStack(spacing: 6) {
                    icon(state)
                    Text(f.url.lastPathComponent).lineLimit(1).font(.caption.monospaced())
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                .help(reason(state))
                .animation(.spring(response: 0.35), value: state)
            }
        }
    }

    @ViewBuilder func icon(_ s: StackJob.FrameState) -> some View {
        switch s {
        case .waiting: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .decoded: Image(systemName: "photo").foregroundStyle(Theme.teal)
        case .aligned: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
        case .rejected: Image(systemName: "minus.circle.fill").foregroundStyle(Theme.warn)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.bad)
        }
    }

    func reason(_ s: StackJob.FrameState) -> String {
        switch s {
        case .rejected(let r), .failed(let r): return r
        case .aligned: return "Aligned and merged"
        case .decoded: return "Read"
        case .waiting: return "Waiting"
        }
    }
}
