import Foundation

/// A 2D point or vector in continuous image coordinates. Pixel (i, j) covers [i, i+1) × [j, j+1),
/// so its centre is at (i + 0.5, j + 0.5).
public typealias Vec2 = SIMD2<Double>

/// A 3×3 matrix, row-major. Used for homographies (projective maps of the plane).
public struct Mat3: Equatable, Codable, Sendable, CustomStringConvertible {
    public var m: [Double]   // 9 entries, row-major

    public init(_ m: [Double]) {
        precondition(m.count == 9)
        self.m = m
    }

    public static let identity = Mat3([1, 0, 0, 0, 1, 0, 0, 0, 1])

    public static func translation(_ tx: Double, _ ty: Double) -> Mat3 {
        Mat3([1, 0, tx, 0, 1, ty, 0, 0, 1])
    }

    public static func scale(_ sx: Double, _ sy: Double) -> Mat3 {
        Mat3([sx, 0, 0, 0, sy, 0, 0, 0, 1])
    }

    /// Rotation by `angle` radians about `center`, then translation, then uniform scale about center.
    public static func similarity(angle: Double, scale s: Double = 1, translation t: Vec2 = .zero, center c: Vec2 = .zero) -> Mat3 {
        let ca = cos(angle) * s, sa = sin(angle) * s
        // p' = R(p - c) + c + t
        let tx = c.x + t.x - (ca * c.x - sa * c.y)
        let ty = c.y + t.y - (sa * c.x + ca * c.y)
        return Mat3([ca, -sa, tx, sa, ca, ty, 0, 0, 1])
    }

    @inlinable public subscript(r: Int, c: Int) -> Double {
        get { m[r * 3 + c] }
        set { m[r * 3 + c] = newValue }
    }

    @inlinable public func apply(_ p: Vec2) -> Vec2 {
        let w = m[6] * p.x + m[7] * p.y + m[8]
        let iw = abs(w) > 1e-15 ? 1.0 / w : 1e15
        return Vec2((m[0] * p.x + m[1] * p.y + m[2]) * iw, (m[3] * p.x + m[4] * p.y + m[5]) * iw)
    }

    public static func * (a: Mat3, b: Mat3) -> Mat3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 {
            for j in 0..<3 {
                r[i * 3 + j] = a.m[i * 3] * b.m[j] + a.m[i * 3 + 1] * b.m[3 + j] + a.m[i * 3 + 2] * b.m[6 + j]
            }
        }
        return Mat3(r)
    }

    public var determinant: Double {
        m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    public var inverse: Mat3? {
        let d = determinant
        guard abs(d) > 1e-18, d.isFinite else { return nil }
        let id = 1.0 / d
        return Mat3([
            (m[4] * m[8] - m[5] * m[7]) * id, (m[2] * m[7] - m[1] * m[8]) * id, (m[1] * m[5] - m[2] * m[4]) * id,
            (m[5] * m[6] - m[3] * m[8]) * id, (m[0] * m[8] - m[2] * m[6]) * id, (m[2] * m[3] - m[0] * m[5]) * id,
            (m[3] * m[7] - m[4] * m[6]) * id, (m[1] * m[6] - m[0] * m[7]) * id, (m[0] * m[4] - m[1] * m[3]) * id,
        ])
    }

    /// Scaled so that m[8] == 1 (when possible).
    public var normalized: Mat3 {
        let s = m[8]
        guard abs(s) > 1e-15 else { return self }
        return Mat3(m.map { $0 / s })
    }

    /// The local linear part (Jacobian) of the projective map at point p: 2×2 row-major.
    public func jacobian(at p: Vec2) -> (Double, Double, Double, Double) {
        let u = m[0] * p.x + m[1] * p.y + m[2]
        let v = m[3] * p.x + m[4] * p.y + m[5]
        let w = m[6] * p.x + m[7] * p.y + m[8]
        let w2 = w * w
        let a = (m[0] * w - u * m[6]) / w2
        let b = (m[1] * w - u * m[7]) / w2
        let c = (m[3] * w - v * m[6]) / w2
        let d = (m[4] * w - v * m[7]) / w2
        return (a, b, c, d)
    }

    /// Rotation angle (radians) and mean scale of the local linear part at p.
    public func rotationAndScale(at p: Vec2) -> (angle: Double, scale: Double) {
        let (a, b, c, d) = jacobian(at: p)
        let angle = atan2(c - b, a + d)
        let scale = sqrt(abs(a * d - b * c))
        return (angle, scale)
    }

    public var isFinite: Bool { m.allSatisfy { $0.isFinite } }

    public var description: String {
        String(format: "[%.5f %.5f %.3f; %.5f %.5f %.3f; %.3g %.3g %.4f]", m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
    }
}

/// An axis-aligned rectangle in pixel units.
public struct PixelRect: Equatable, Codable, Sendable, CustomStringConvertible {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var area: Int { width * height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var description: String { "\(width)×\(height) at (\(x), \(y))" }
}

extension Vec2 {
    @inlinable public var length: Double { (x * x + y * y).squareRoot() }
}
