import Foundation

/// .cube 格式的 3D LUT（读取外部 LUT、导出自己的调色）
struct CubeLUT {
    var title: String? = nil
    let size: Int
    /// RGB 三个一组，红色变化最快，其次绿色，最后蓝色
    let data: [Float]
    var domainMin: (Double, Double, Double) = (0, 0, 0)
    var domainMax: (Double, Double, Double) = (1, 1, 1)

    enum ParseError: Error { case noSize, badData, unsupported1D, badDomain }

    static func load(url: URL) throws -> CubeLUT {
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        return try parse(text: text)
    }

    static func parse(text: String) throws -> CubeLUT {
        var title: String?
        var size = 0
        var has1D = false
        var values: [Float] = []
        var dMin = (0.0, 0.0, 0.0), dMax = (1.0, 1.0, 1.0)

        func finite(_ s: Substring, fallback: Double) -> Double {
            guard let v = Double(s), v.isFinite else { return fallback }
            return v
        }

        let clean = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        for rawLine in clean.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard let first = parts.first else { continue }
            if first == "TITLE" {
                var rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
                    rest = String(rest.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                }
                if !rest.isEmpty { title = rest }
            } else if first == "LUT_1D_SIZE" {
                has1D = true
            } else if first == "LUT_3D_SIZE", parts.count > 1 {
                size = Int(parts[1]) ?? 0
                if size >= 2 && size <= 128 {
                    values.reserveCapacity(size * size * size * 3)
                }
            } else if first == "DOMAIN_MIN", parts.count > 3 {
                dMin = (finite(parts[1], fallback: 0), finite(parts[2], fallback: 0), finite(parts[3], fallback: 0))
            } else if first == "DOMAIN_MAX", parts.count > 3 {
                dMax = (finite(parts[1], fallback: 1), finite(parts[2], fallback: 1), finite(parts[3], fallback: 1))
            } else if parts.count >= 3,
                      let ch = first.first, ch.isNumber || ch == "-" || ch == "+" || ch == ".",
                      let v0 = Float(first), v0.isFinite,
                      let v1 = Float(parts[1]), v1.isFinite,
                      let v2 = Float(parts[2]), v2.isFinite {
                values.append(v0); values.append(v1); values.append(v2)
            }
        }
        if has1D && size < 2 { throw ParseError.unsupported1D }
        guard size >= 2 && size <= 128 else { throw ParseError.noSize }
        guard dMax.0 > dMin.0 && dMax.1 > dMin.1 && dMax.2 > dMin.2 else { throw ParseError.badDomain }
        let expected = size * size * size * 3
        guard values.count >= expected else { throw ParseError.badData }
        return CubeLUT(
            title: title,
            size: size,
            data: Array(values.prefix(expected)),
            domainMin: dMin,
            domainMax: dMax
        )
    }

    /// 三线性插值取样
    func sample(_ rIn: Double, _ gIn: Double, _ bIn: Double) -> (Double, Double, Double) {
        let n = size - 1
        func norm(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
            CM.clamp((v - lo) / max(hi - lo, 1e-6)) * Double(n)
        }
        let fr = norm(rIn, domainMin.0, domainMax.0)
        let fg = norm(gIn, domainMin.1, domainMax.1)
        let fb = norm(bIn, domainMin.2, domainMax.2)
        let r0 = min(Int(fr), n - 1), g0 = min(Int(fg), n - 1), b0 = min(Int(fb), n - 1)
        let tr = fr - Double(r0), tg = fg - Double(g0), tb = fb - Double(b0)

        @inline(__always) func at(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Double {
            Double(data[((b * size + g) * size + r) * 3 + c])
        }
        var out = [0.0, 0.0, 0.0]
        for c in 0..<3 {
            let c000 = at(r0, g0, b0, c), c100 = at(r0 + 1, g0, b0, c)
            let c010 = at(r0, g0 + 1, b0, c), c110 = at(r0 + 1, g0 + 1, b0, c)
            let c001 = at(r0, g0, b0 + 1, c), c101 = at(r0 + 1, g0, b0 + 1, c)
            let c011 = at(r0, g0 + 1, b0 + 1, c), c111 = at(r0 + 1, g0 + 1, b0 + 1, c)
            let c00 = c000 + (c100 - c000) * tr
            let c10 = c010 + (c110 - c010) * tr
            let c01 = c001 + (c101 - c001) * tr
            let c11 = c011 + (c111 - c011) * tr
            let c0 = c00 + (c10 - c00) * tg
            let c1 = c01 + (c11 - c01) * tg
            out[c] = c0 + (c1 - c0) * tb
        }
        return (out[0], out[1], out[2])
    }

    /// 把 RGBA 浮点 LUT 数据（Core Image 用的格式）写成 .cube 文件
    static func writeCube(rgba: [Float], size: Int, title: String, to url: URL) throws {
        var s = "# Created by Lumen 光调\nTITLE \"\(title)\"\nLUT_3D_SIZE \(size)\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n"
        s.reserveCapacity(size * size * size * 30)
        let count = size * size * size
        for i in 0..<count {
            let r = rgba[i * 4], g = rgba[i * 4 + 1], b = rgba[i * 4 + 2]
            s += String(format: "%.6f %.6f %.6f\n", r, g, b)
        }
        try s.write(to: url, atomically: true, encoding: .utf8)
    }
}
