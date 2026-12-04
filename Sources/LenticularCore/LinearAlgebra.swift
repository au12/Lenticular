import Foundation

/// Small dense linear algebra, enough for homography fitting and the joint solve.
public enum LinAlg {
    /// Eigen-decomposition of a symmetric n×n matrix (row-major) by cyclic Jacobi rotations.
    /// Returns eigenvalues ascending and eigenvectors as columns of a row-major n×n matrix.
    public static func symmetricEigen(_ a: [Double], n: Int, maxSweeps: Int = 60) -> (values: [Double], vectors: [Double]) {
        var A = a
        var V = [Double](repeating: 0, count: n * n)
        for i in 0..<n { V[i * n + i] = 1 }
        for _ in 0..<maxSweeps {
            var off = 0.0
            for p in 0..<n { for q in (p + 1)..<n { off += A[p * n + q] * A[p * n + q] } }
            if off < 1e-30 { break }
            for p in 0..<(n - 1) {
                for q in (p + 1)..<n {
                    let apq = A[p * n + q]
                    if abs(apq) < 1e-300 { continue }
                    let app = A[p * n + p], aqq = A[q * n + q]
                    let theta = (aqq - app) / (2 * apq)
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot()
                    let s = t * c
                    for k in 0..<n {
                        let akp = A[k * n + p], akq = A[k * n + q]
                        A[k * n + p] = c * akp - s * akq
                        A[k * n + q] = s * akp + c * akq
                    }
                    for k in 0..<n {
                        let apk = A[p * n + k], aqk = A[q * n + k]
                        A[p * n + k] = c * apk - s * aqk
                        A[q * n + k] = s * apk + c * aqk
                    }
                    for k in 0..<n {
                        let vkp = V[k * n + p], vkq = V[k * n + q]
                        V[k * n + p] = c * vkp - s * vkq
                        V[k * n + q] = s * vkp + c * vkq
                    }
                }
            }
        }
        // sort ascending
        let order = (0..<n).sorted { A[$0 * n + $0] < A[$1 * n + $1] }
        var values = [Double](repeating: 0, count: n)
        var vectors = [Double](repeating: 0, count: n * n)
        for (newCol, oldCol) in order.enumerated() {
            values[newCol] = A[oldCol * n + oldCol]
            for r in 0..<n { vectors[r * n + newCol] = V[r * n + oldCol] }
        }
        return (values, vectors)
    }

    /// Solves A x = b for symmetric positive-definite A (n×n, row-major) by Cholesky.
    /// Returns nil when A is not positive definite.
    public static func choleskySolve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        var L = [Double](repeating: 0, count: n * n)
        for j in 0..<n {
            var sum = a[j * n + j]
            for k in 0..<j { sum -= L[j * n + k] * L[j * n + k] }
            guard sum > 1e-300, sum.isFinite else { return nil }
            let ljj = sum.squareRoot()
            L[j * n + j] = ljj
            let inv = 1.0 / ljj
            for i in (j + 1)..<n {
                var s = a[i * n + j]
                for k in 0..<j { s -= L[i * n + k] * L[j * n + k] }
                L[i * n + j] = s * inv
            }
        }
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = b[i]
            for k in 0..<i { s -= L[i * n + k] * y[k] }
            y[i] = s / L[i * n + i]
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = y[i]
            for k in (i + 1)..<n { s -= L[k * n + i] * x[k] }
            x[i] = s / L[i * n + i]
        }
        return x
    }

    /// Solves A x = b (n×n, row-major) by Gaussian elimination with partial pivoting.
    public static func solve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        var A = a, B = b
        for col in 0..<n {
            var piv = col
            var best = abs(A[col * n + col])
            for r in (col + 1)..<n where abs(A[r * n + col]) > best {
                best = abs(A[r * n + col]); piv = r
            }
            guard best > 1e-14 else { return nil }
            if piv != col {
                for k in 0..<n { A.swapAt(col * n + k, piv * n + k) }
                B.swapAt(col, piv)
            }
            let d = A[col * n + col]
            for r in (col + 1)..<n {
                let f = A[r * n + col] / d
                if f == 0 { continue }
                for k in col..<n { A[r * n + k] -= f * A[col * n + k] }
                B[r] -= f * B[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = B[i]
            for k in (i + 1)..<n { s -= A[i * n + k] * x[k] }
            x[i] = s / A[i * n + i]
        }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }

    /// Median of a sample (copies and partially sorts).
    public static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    public static func median(_ v: [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    /// The q-quantile (0...1) of a sample.
    public static func quantile(_ v: [Float], _ q: Double) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let i = min(s.count - 1, max(0, Int(Double(s.count - 1) * q)))
        return s[i]
    }
}
