import SwiftUI
import AppKit
import LenticularCore
import LenticularKit

/// Demo mode (`--demo welcome|burst|processing|result|settings`): synthetic bursts so the UI can be
/// shown and screenshotted without RAW files. CI uses it for the README pictures.
enum Demo {
    static var args: [String] { CommandLine.arguments }
    static var isOn: Bool { args.contains("--demo") }

    static func argument(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var state: String { argument("--demo") ?? "welcome" }
    nonisolated(unsafe) static var didSetUp = false
    nonisolated(unsafe) static var settingsWindow: NSWindow?

    @MainActor static func setUp(_ model: AppModel) {
        guard isOn, !didSetUp else { return }
        didSetUp = true
        switch state {
        case "burst":
            model.add(burst())
            captureWindow(after: 3)
        case "processing":
            let b = burst()
            model.add(b)
            let job = StackJob(frames: b.frames)
            var states = [StackJob.FrameState](repeating: .decoded, count: b.frames.count)
            for i in 0..<9 { states[i] = .aligned }
            states[9] = .rejected("Blurry (58% of the burst's typical detail)")
            job.freeze(stage: .flow, fraction: 0.47, states: states, detail: "IMG_4219.CR3")
            b.job = job
            captureWindow(after: 4)
        case "result":
            let b = burst(frames: 14)
            model.add(b)
            let job = StackJob(frames: b.frames)
            b.job = job
            var spec = Synthetic.Spec()
            spec.width = 1500; spec.height = 1000; spec.frames = 14; spec.seed = 7
            let burst = Synthetic.makeBurst(spec)
            let inputs = burst.mosaics.enumerated().map { k, m -> StackInput in
                var info = b.frames[k].info
                info.width = m.width; info.height = m.height
                return StackInput(mosaic: m, info: info)
            }
            var settings = StackSettings()
            settings.scale = 2
            job.preferredLoupe = CGPoint(x: 0.79, y: 0.28)       // the resolution star
            job.startInMemory(inputs, settings: settings, allowGPU: Preferences.shared.useGPU)
            waitThenCapture(job)
        case "settings":
            // a plain window hosting the settings (the Settings scene can't be opened reliably from a script)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let host = NSHostingController(rootView: SettingsView(tab: argument("--settings") ?? "general").preferredColorScheme(.dark))
                let w = NSWindow(contentViewController: host)
                w.title = "Settings"
                w.styleMask = [.titled, .closable]
                w.setContentSize(NSSize(width: 600, height: 520))
                w.center()
                w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                settingsWindow = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { write(w) }
            }
        default:
            captureWindow(after: 3)
        }
    }

    @MainActor static func waitThenCapture(_ job: StackJob) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if job.phase == .done || job.finished != nil { captureWindow(after: 2.5) } else { waitThenCapture(job) }
        }
    }

    /// Sizes the main window and writes its CGWindowID where the screenshot script looks.
    @MainActor static func captureWindow(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let w = mainWindow() else { return }
            let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            w.setContentSize(NSSize(width: min(1280, vf.width - 24), height: min(800, vf.height - 24)))
            w.center()
            w.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if let w = mainWindow() { write(w) }
        }
    }

    @MainActor static func mainWindow() -> NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    @MainActor static func write(_ w: NSWindow) {
        let path = ProcessInfo.processInfo.environment["LENTICULAR_WINDOW_ID_FILE"] ?? "/tmp/lenticular-window-id"
        try? String(w.windowNumber).write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// A believable burst: twelve 5DS R frames shot a sixth of a second apart, with thumbnails
    /// rendered from a synthetic scene.
    @MainActor static func burst(frames n: Int = 12) -> BurstItem {
        var spec = Synthetic.Spec()
        spec.width = 480; spec.height = 320; spec.frames = n; spec.seed = 3; spec.maxShift = 10
        let syn = Synthetic.makeBurst(spec)
        let start = Date(timeIntervalSince1970: 1_764_000_000)
        var items = [FrameItem]()
        for k in 0..<n {
            let name = String(format: "IMG_%04d.CR2", 4211 + k)
            var info = FrameInfo(id: "/Demo/\(name)", fileName: name)
            info.make = "Canon"; info.model = "Canon EOS 5DS R"; info.camera = "Canon EOS 5DS R"
            info.lens = "EF35mm f/1.4L II USM"
            info.exposureTime = 1.0 / 250; info.fNumber = 5.6; info.iso = 100; info.focalLength = 35
            info.width = 8688; info.height = 5792
            info.captureTime = start.addingTimeInterval(Double(k) * 0.2)
            items.append(FrameItem(url: URL(fileURLWithPath: "/Demo/\(name)"), info: info))
        }
        let b = BurstItem(frames: items)
        for (k, m) in syn.mosaics.enumerated() {
            let img = Demosaic.preview(m, longSide: 360)
            if let cg = Imaging.render(img, color: .identity, exposure: 1.1, orientation: 1) { b.thumbnails[items[k].id] = cg }
        }
        return b
    }

    // MARK: animation frames for the README

    @MainActor static func renderAnimation(to dir: URL, fps: Double = 12, seconds: Double = 7) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let n = 8
        for f in 0..<Int(seconds * fps) {
            let t = Double(f) / fps
            let looks = (0..<n).map { i -> PrintLook in
                var l = PrintLook()
                l.arrive = clamp((t - 0.2 - Double(i) * 0.22) / 0.7)
                let alignAt = 2.4 + Double(i) * 0.12
                l.align = smooth((t - alignAt) / 0.6)
                let g = (t - alignAt) / 1.0
                l.glow = g > 0 && g < 1 ? sin(g * .pi) : 0
                if i == 5 { l.align = 0; l.glow = 0; l.reject = clamp((t - 2.9) / 0.9) }
                return l
            }
            let merge = smooth((t - 4.4) / 1.0)
            let fade = 1 - smooth((t - 6.5) / 0.5)
            let view = ZStack {
                Theme.sky
                VStack(spacing: 4) {
                    StackArt(count: n, looks: looks, merge: merge, float: 1, time: t)
                        .opacity(fade)
                        .frame(height: 300)
                    Text(caption(t)).font(.system(size: 17, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.92))
                        .opacity(fade)
                }
                .padding(.vertical, 14)
            }
            .frame(width: 560, height: 360)
            .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: dir.appendingPathComponent(String(format: "frame-%04d.png", f)))
        }
    }

    static func caption(_ t: Double) -> String {
        switch t {
        case ..<2.3: return "A handheld burst, a little different every frame"
        case ..<4.3: return "Every frame aligned, blurry ones left out"
        default: return "One image with more detail than the sensor"
        }
    }

    static func clamp(_ x: Double) -> Double { max(0, min(1, x)) }
    static func smooth(_ x: Double) -> Double { let c = clamp(x); return c * c * (3 - 2 * c) }
}
