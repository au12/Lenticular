import SwiftUI
import LenticularCore
import LenticularKit

/// Several bursts selected in the sidebar: merge them into one before stacking, or stack each.
struct MultiBurstView: View {
    @EnvironmentObject var model: AppModel
    @State private var merging = false

    var body: some View {
        let parts = model.selectedBursts
        let ids = Set(parts.map(\.id))
        let problem = model.mergeProblem(ids)
        let frames = parts.reduce(0) { $0 + $1.frames.count }
        VStack(spacing: 26) {
            Spacer(minLength: 20)
            fan(parts)
                .frame(height: 170)
            VStack(spacing: 8) {
                Text("\(parts.count) bursts selected")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                Text(summary(parts, frames: frames))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.75)) { merging = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { model.merge(ids) }
                        merging = false
                    }
                } label: {
                    Label("Merge into One Burst of \(frames) Frames", systemImage: "rectangle.stack.badge.plus")
                        .frame(minWidth: 300)
                }
                .buttonStyle(GlowButtonStyle(enabled: problem == nil))
                .disabled(problem != nil)
                Button("Stack Each Separately") { model.stackSelected() }
                    .buttonStyle(.link)
                if let p = problem {
                    Pill(text: p, systemImage: "exclamationmark.triangle.fill", tint: Theme.warn)
                } else {
                    Text("Merging puts every frame into one burst, in capture order, before stacking.\nUse it when a pause split one handheld series in two.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            Spacer(minLength: 20)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// One fanned print per burst; they slide together when merging.
    func fan(_ parts: [BurstItem]) -> some View {
        let shown = Array(parts.prefix(5))
        let n = shown.count
        return ZStack {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, b in
                let offset = Double(i) - Double(n - 1) / 2
                printCard(for: b)
                    .rotationEffect(.degrees(merging ? offset * 2 : offset * 9))
                    .offset(x: merging ? offset * 6 : offset * 92, y: merging ? 0 : abs(offset) * 10)
                    .zIndex(Double(n - i))
            }
        }
    }

    func printCard(for b: BurstItem) -> some View {
        let img = b.frames.lazy.compactMap { b.thumbnails[$0.id] }.first
        return ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.white)
            Group {
                if let img {
                    Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(Theme.sky)
                }
            }
            .frame(width: 140, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .offset(y: -8)
            Text("\(b.frames.count)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.black.opacity(0.55))
                .offset(y: 56)
        }
        .frame(width: 152, height: 132)
        .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
    }

    func summary(_ parts: [BurstItem], frames: Int) -> String {
        let times = parts.flatMap { $0.frames.compactMap(\.info.captureTime) }.sorted()
        var s = "\(frames) frames"
        if let a = times.first, let b = times.last {
            let span = b.timeIntervalSince(a)
            s += span < 90 ? String(format: " over %.0f seconds", span) : String(format: " over %.0f minutes", span / 60)
        }
        if let cam = parts.first?.frames.first?.info.camera, !cam.isEmpty { s += " · \(cam)" }
        return s
    }
}
