import SwiftUI

/// How one print in the stack looks right now.
struct PrintLook {
    var arrive: Double = 1      // 0 = above the stack and invisible, 1 = in place
    var align: Double = 0       // 0 = handheld misalignment, 1 = perfectly registered
    var reject: Double = 0      // 0 = in the stack, 1 = tumbled away
    var glow: Double = 0        // flash when aligned
}

/// The isometric stack of photo prints (the app icon, alive): each print shows the same dusk
/// landscape with a lenticular cloud, drawn in vectors so it can float, align and merge.
struct StackArt: View {
    var count: Int = 5
    var looks: [PrintLook] = []
    /// 0 = loose stack, 1 = merged into one print.
    var merge: Double = 0
    /// Overall sway / float strength.
    var float: Double = 1
    var time: Double = 0

    var body: some View {
        Canvas { ctx, size in
            StackArt.draw(&ctx, size: size, count: count, looks: looks, merge: merge, float: float, time: time)
        }
    }

    static func jitter(_ i: Int) -> (dx: Double, dy: Double, rot: Double) {
        // stable pseudo-random misalignment per print
        let a = sin(Double(i) * 12.9898 + 4.1) * 43758.5453
        let b = sin(Double(i) * 78.233 + 1.7) * 12345.6789
        let c = sin(Double(i) * 39.425 + 2.9) * 24680.1357
        func frac(_ x: Double) -> Double { x - floor(x) }
        return ((frac(a) - 0.5) * 0.10, (frac(b) - 0.5) * 0.08, (frac(c) - 0.5) * 0.12)
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, count: Int, looks: [PrintLook], merge: Double, float: Double, time: Double) {
        let width = Double(size.width), height = Double(size.height)
        let n = max(1, count)
        // a print spans 1.49 s across and 0.86 s down; the whole stack rises at most 0.3 s
        let step: Double = n > 1 ? min(0.075, 0.30 / Double(n - 1)) : 0
        let s: Double = min(width / 1.62, height / (0.95 + step * Double(n - 1) + 0.1))
        let spacing: Double = s * step * (1 - merge * 0.92)
        let cx: Double = width / 2
        let cy: Double = height / 2 + spacing * Double(n - 1) / 2
        // soft vapour under the stack
        let vapourRect = CGRect(x: cx - s * 0.55, y: cy - s * 0.12 + spacing * 0.6, width: s * 1.1, height: s * 0.42)
        let vapour = Path(ellipseIn: vapourRect)
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: s * 0.08))
            l.fill(vapour, with: .color(.white.opacity(0.10 + 0.05 * sin(time * 0.8))))
        }
        for i in 0..<n {
            let look = i < looks.count ? looks[i] : PrintLook()
            if look.arrive <= 0.001 || look.reject >= 0.999 { continue }
            let j = jitter(i)
            let loose: Double = (1 - look.align) * (1 - merge)
            let bob: Double = float * sin(time * 1.3 + Double(i) * 0.7) * s * 0.008 * (1 - merge)
            let arriveLift: Double = (1 - easeOut(look.arrive)) * s * 0.55
            let tumble: Double = easeIn(look.reject)
            let tx: Double = cx + tumble * s * 0.9
            let ty: Double = cy - spacing * Double(i) + bob - arriveLift + tumble * s * 0.35
            let t = CGAffineTransform(translationX: tx, y: ty)
            let c30: Double = cos(Double.pi / 6) * s, s30: Double = sin(Double.pi / 6) * s
            let iso = CGAffineTransform(a: c30, b: s30, c: -c30, d: s30, tx: 0, ty: 0)
            let angle: Double = j.rot * loose + tumble * 1.4
            let local = CGAffineTransform(translationX: j.dx * loose, y: j.dy * loose).rotated(by: angle)
            let m = local.concatenating(iso).concatenating(t)
            let alpha: Double = min(1, look.arrive * 1.6) * (1 - tumble)
            var layer = ctx
            layer.opacity = alpha
            drawPrint(&layer, transform: m, s: s, time: time + Double(i) * 0.37, glow: look.glow, isTop: i == n - 1, rejected: look.reject > 0)
        }
    }

    static func easeOut(_ x: Double) -> Double { let c = max(0, min(1, x)); return 1 - pow(1 - c, 3) }
    static func easeIn(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * c }

    static func drawPrint(_ ctx: inout GraphicsContext, transform m: CGAffineTransform, s: Double, time: Double, glow: Double, isTop: Bool, rejected: Bool) {
        let w = 0.5, h = 0.36
        let paper = Path(CGRect(x: -w, y: -h, width: 2 * w, height: 2 * h)).applying(m)
        // shadow
        ctx.drawLayer { l in
            l.addFilter(.shadow(color: .black.opacity(0.35), radius: s * 0.02, x: 0, y: s * 0.012))
            l.fill(paper, with: .color(Color(white: 0.96)))
        }
        if glow > 0 {
            ctx.drawLayer { l in
                l.addFilter(.blur(radius: s * 0.03))
                l.stroke(paper, with: .color(Color(red: 0.5, green: 1, blue: 0.85).opacity(0.8 * glow)), lineWidth: s * 0.02)
            }
        }
        // the photo
        let inset = 0.035
        let photoRect = CGRect(x: -w + inset, y: -h + inset, width: 2 * (w - inset), height: 2 * (h - inset))
        var photo = ctx
        photo.clip(to: Path(photoRect).applying(m))
        photo.concatenate(m)
        drawLandscape(&photo, rect: photoRect, time: time)
        if rejected {
            photo.fill(Path(photoRect), with: .color(Color(red: 1, green: 0.3, blue: 0.3).opacity(0.25)))
        }
        // lenticular shimmer sweeping across
        let sweep = (sin(time * 0.9) * 0.5 + 0.5) * 1.6 - 0.3
        photo.fill(Path(photoRect), with: .linearGradient(
            Gradient(stops: [.init(color: .clear, location: max(0, sweep - 0.18)),
                             .init(color: .white.opacity(isTop ? 0.20 : 0.10), location: max(0, min(1, sweep))),
                             .init(color: .clear, location: min(1, sweep + 0.18))]),
            startPoint: CGPoint(x: photoRect.minX, y: photoRect.minY), endPoint: CGPoint(x: photoRect.maxX, y: photoRect.maxY)))
        ctx.stroke(paper, with: .color(.black.opacity(0.08)), lineWidth: 0.6)
    }

    /// Dusk over a lake: sky, lenticular cloud, sun, mountains, reflection. Local coordinates.
    static func drawLandscape(_ ctx: inout GraphicsContext, rect r: CGRect, time: Double) {
        // "up" in the photo is toward -y
        let horizon = r.minY + r.height * 0.58
        ctx.fill(Path(CGRect(x: r.minX, y: r.minY, width: r.width, height: horizon - r.minY)), with: .linearGradient(
            Gradient(colors: [Color(red: 0.16, green: 0.14, blue: 0.36), Color(red: 0.55, green: 0.33, blue: 0.55), Color(red: 0.98, green: 0.62, blue: 0.48)]),
            startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: horizon)))
        // sun
        let sun = CGPoint(x: r.minX + r.width * 0.70, y: horizon - r.height * 0.13)
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: r.height * 0.06))
            l.fill(Path(ellipseIn: CGRect(x: sun.x - r.height * 0.16, y: sun.y - r.height * 0.16, width: r.height * 0.32, height: r.height * 0.32)),
                   with: .color(Color(red: 1, green: 0.8, blue: 0.55).opacity(0.7)))
        }
        ctx.fill(Path(ellipseIn: CGRect(x: sun.x - r.height * 0.05, y: sun.y - r.height * 0.05, width: r.height * 0.1, height: r.height * 0.1)),
                 with: .color(Color(red: 1, green: 0.95, blue: 0.82)))
        // the lenticular cloud: stacked lens shapes
        let cx = r.minX + r.width * (0.42 + 0.01 * sin(time * 0.3)), cy = r.minY + r.height * 0.22
        for k in 0..<4 {
            let kw = r.width * (0.30 - Double(k) * 0.05), kh = r.height * 0.045
            let y = cy - Double(k) * kh * 0.85
            let lens = Path(ellipseIn: CGRect(x: cx - kw / 2, y: y - kh / 2, width: kw, height: kh))
            ctx.fill(lens, with: .linearGradient(Gradient(colors: [Color(red: 1, green: 0.88, blue: 0.86).opacity(0.95), Color(red: 0.78, green: 0.58, blue: 0.72).opacity(0.9)]),
                                                  startPoint: CGPoint(x: cx, y: y - kh / 2), endPoint: CGPoint(x: cx, y: y + kh / 2)))
        }
        // mountains
        var ridge = Path()
        ridge.move(to: CGPoint(x: r.minX, y: horizon))
        let steps = 24
        for i in 0...steps {
            let u = Double(i) / Double(steps)
            let hgt = 0.10 + 0.07 * sin(u * 9 + 1.2) * (0.6 + 0.4 * abs(sin(u * 23))) + 0.02 * sin(u * 51)
            ridge.addLine(to: CGPoint(x: r.minX + u * r.width, y: horizon - hgt * r.height))
        }
        ridge.addLine(to: CGPoint(x: r.maxX, y: horizon))
        ridge.closeSubpath()
        ctx.fill(ridge, with: .linearGradient(Gradient(colors: [Color(red: 0.30, green: 0.22, blue: 0.40), Color(red: 0.18, green: 0.14, blue: 0.28)]),
                                               startPoint: CGPoint(x: r.midX, y: horizon - r.height * 0.18), endPoint: CGPoint(x: r.midX, y: horizon)))
        // lake with the sun's reflection
        let lake = CGRect(x: r.minX, y: horizon, width: r.width, height: r.maxY - horizon)
        ctx.fill(Path(lake), with: .linearGradient(Gradient(colors: [Color(red: 0.45, green: 0.30, blue: 0.48), Color(red: 0.14, green: 0.12, blue: 0.28)]),
                                                    startPoint: CGPoint(x: r.midX, y: horizon), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        for k in 0..<5 {
            let y = horizon + lake.height * (0.12 + Double(k) * 0.17)
            let wv = r.width * (0.10 - Double(k) * 0.012) * (1 + 0.15 * sin(time * 1.5 + Double(k)))
            ctx.fill(Path(CGRect(x: sun.x - wv / 2, y: y, width: wv, height: lake.height * 0.035)),
                     with: .color(Color(red: 1, green: 0.85, blue: 0.65).opacity(0.55 - Double(k) * 0.08)))
        }
    }
}

/// A gently floating stack that loops forever (welcome screen, about box).
struct FloatingStack: View {
    var count = 5
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            StackArt(count: count, looks: (0..<count).map { i in
                PrintLook(arrive: 1, align: 0.55 + 0.45 * (0.5 + 0.5 * sin(t * 0.6 + Double(i) * 0.4)), reject: 0, glow: 0)
            }, merge: 0, float: 1, time: t)
        }
    }
}
