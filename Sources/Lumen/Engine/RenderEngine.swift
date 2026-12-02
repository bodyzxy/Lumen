import Foundation
import AppKit
import CoreImage
import CoreGraphics
import Metal
import UniformTypeIdentifiers
import ImageIO

struct Histogram: Equatable {
    var red: [Double]
    var green: [Double]
    var blue: [Double]
    var luma: [Double]
    /// 未归一化的亮度计数（色调均化、自动色阶用）
    var lumaCounts: [Double]
    /// 纯黑 / 纯白像素占比
    var clipLow: Double
    var clipHigh: Double
    /// RGB 波形图（64 列 × 32 行）
    var waveformR: [Float]
    var waveformG: [Float]
    var waveformB: [Float]
    /// 矢量示波器（48 × 48 Cb/Cr 密度）
    var vectorscope: [Float]
}

/// Core Image 渲染管线：
/// 曝光/白平衡（线性空间）→ 高光阴影 → 纹理/清晰度/去朦胧 → 降噪/锐化
/// → [LUT 段 → 空间类图层 → LUT 段 …] → 暗角 → 颗粒
final class RenderEngine {
    let context: CIContext
    let displaySpace = CGColorSpace(name: CGColorSpace.displayP3)!
    let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    static let lutSize = 64

    private var lutCache: [(LUTInputs, Data)] = []
    private let lock = NSLock()

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            context = CIContext(options: [.cacheIntermediates: false])
        }
    }

    // MARK: 读取图片

    static func loadImage(url: URL) -> CIImage? {
        let ext = url.pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext), type.conforms(to: .rawImage),
           let raw = CIRAWFilter(imageURL: url), let out = raw.outputImage {
            return normalized(out)
        }
        if let img = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
            return normalized(img)
        }
        return nil
    }

    static func normalized(_ img: CIImage) -> CIImage {
        let e = img.extent
        let moved = img.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
        return moved.cropped(to: CGRect(x: 0, y: 0, width: floor(e.width), height: floor(e.height)))
    }

    static func downscale(_ img: CIImage, maxSide: CGFloat) -> CIImage {
        let e = img.extent
        let longSide = max(e.width, e.height)
        guard longSide > maxSide else { return img }
        let scaled = img.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: maxSide / longSide,
            kCIInputAspectRatioKey: 1.0
        ])
        return normalized(scaled)
    }

    /// 预览源图先“烘焙”成 16 位浮点位图，之后每次调参都不用重新解码 RAW
    func bake(_ img: CIImage) -> CIImage {
        guard let cg = context.createCGImage(img, from: img.extent, format: .RGBAh, colorSpace: linearSpace) else {
            return img
        }
        return CIImage(cgImage: cg)
    }

    // MARK: LUT（最近用过的几张缓存起来）

    func lutData(for inputs: LUTInputs, luts: [String: CubeLUT]) -> Data {
        lock.lock()
        if let hit = lutCache.firstIndex(where: { $0.0 == inputs }) {
            let data = lutCache[hit].1
            lock.unlock()
            return data
        }
        lock.unlock()
        let floats = LUTBuilder.build(inputs, size: RenderEngine.lutSize, luts: luts)
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        lock.lock()
        lutCache.insert((inputs, data), at: 0)
        if lutCache.count > 8 { lutCache.removeLast() }
        lock.unlock()
        return data
    }

    func invalidateLUTCache(for path: String) {
        lock.lock()
        lutCache.removeAll { $0.0.lutPaths.contains(path) }
        lock.unlock()
    }

    private func applyLUT(_ img: CIImage, _ inputs: LUTInputs, luts: [String: CubeLUT]) -> CIImage {
        if inputs.isIdentity { return img }
        let data = lutData(for: inputs, luts: luts)
        return img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": RenderEngine.lutSize,
            "inputCubeData": data,
            "inputColorSpace": displaySpace
        ])
    }

    // MARK: 主管线

    /// reference：当 source 只是整张图的一部分（放大时的局部高清渲染）时，传入整张图的范围，
    /// 这样清晰度半径、暗角中心、颗粒大小等都和整张图保持一致。
    func process(_ source: CIImage, state: EditState, luts: [String: CubeLUT], reference: CGRect? = nil) -> CIImage {
        let extent = source.extent
        let refExtent = reference ?? extent
        let longSide = max(refExtent.width, refExtent.height)
        let b = state.basic
        var img = source

        // 0. 污点修复 / 仿制
        if !state.spots.isEmpty {
            img = applySpotPatches(img, spots: state.spots, extent: extent, longSide: longSide)
        }

        // 1. 曝光（线性空间，按 EV 计算，和相机一致）
        if b.exposure != 0 {
            img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: b.exposure])
        }

        // 2. 白平衡：在线性空间里调整 RGB 增益，并保持整体亮度不变
        if b.temperature != 0 || b.tint != 0 {
            let g = RenderEngine.whiteBalanceGains(temperature: b.temperature, tint: b.tint)
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: g.0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: g.1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: g.2, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
            ])
        }

        // 3. 高光（压暗部分）与阴影
        if b.highlights < 0 || b.shadows != 0 {
            let hAmount = b.highlights < 0 ? 1 + b.highlights / 100 : 1
            img = img.clampedToExtent().applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": hAmount,
                "inputShadowAmount": b.shadows / 100,
                "inputRadius": max(2, longSide * 0.004)
            ]).cropped(to: extent)
        }

        // 4. 纹理 / 清晰度 / 去朦胧
        img = localContrast(img, amount: b.texture / 100, radius: longSide * 0.0025, strength: 0.9, extent: extent)
        img = localContrast(img, amount: b.clarity / 100, radius: longSide * 0.015, strength: 0.55, extent: extent)
        if b.dehaze > 0 {
            img = localContrast(img, amount: b.dehaze / 100, radius: longSide * 0.06, strength: 0.35, extent: extent)
        }

        // 5. 降噪与锐化
        if b.noiseReduction > 0 {
            img = img.clampedToExtent().applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": b.noiseReduction / 100 * 0.08,
                "inputSharpness": 0.4
            ]).cropped(to: extent)
        }
        if b.sharpen > 0 {
            img = img.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [
                "inputSharpness": b.sharpen / 100 * 1.6
            ]).cropped(to: extent)
        }

        // 6. 图层栈：连续的逐像素图层合成一张 LUT，遇到空间类或带蒙版的图层就先结算再处理它
        var tone: BasicToneParams? = BasicToneParams(b)
        var pending: [AdjustmentLayer] = []
        for layer in state.layers where layer.visible && layer.opacity > 0 {
            if layer.kind.isSpatial || layer.mask.isActive {
                img = applyLUT(img, LUTInputs(tone: tone, layers: pending), luts: luts)
                tone = nil
                pending = []
                let adjusted = layer.kind.isSpatial
                    ? applySpatial(img, layer: layer, extent: extent, longSide: longSide)
                    : applyLUT(img, LUTInputs(tone: nil, layers: [layer]), luts: luts)
                if layer.mask.isActive,
                   let maskImg = buildMaskImage(layer.mask, source: img, extent: extent, longSide: longSide) {
                    img = adjusted.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: img,
                        kCIInputMaskImageKey: maskImg
                    ]).cropped(to: extent)
                } else {
                    img = adjusted
                }
            } else {
                pending.append(layer)
            }
        }
        img = applyLUT(img, LUTInputs(tone: tone, layers: pending), luts: luts)

        // 7. 柔光 Bloom & 胶片红橙光晕 Halation
        if b.bloom > 0 {
            img = applyBloom(img, amount: b.bloom / 100, extent: extent, longSide: longSide)
        }
        if b.halation > 0 {
            img = applyHalation(img, amount: b.halation / 100, extent: extent, longSide: longSide)
        }

        // 8. 暗角
        if b.vignette != 0 {
            img = vignette(img, amount: b.vignette / 100, extent: extent, reference: refExtent)
        }

        // 9. 颗粒
        if b.grain > 0 {
            img = grain(img, amount: b.grain / 100, size: b.grainSize / 100, extent: extent, longSide: longSide)
        }

        img = img.cropped(to: extent)
        if !state.crop.isIdentity {
            img = RenderEngine.applyCropAndTransform(img, crop: state.crop)
        }
        return img
    }

    static func applyCropAndTransform(_ source: CIImage, crop: CropSettings) -> CIImage {
        if crop.isIdentity { return source }
        var img = normalized(source)
        var w = img.extent.width
        var h = img.extent.height
        guard w > 1, h > 1 else { return img }

        let turns = ((crop.quarterTurns % 4) + 4) % 4
        if turns != 0 || crop.flipH || crop.flipV {
            var t = CGAffineTransform(translationX: w / 2, y: h / 2)
            if turns != 0 {
                // Core Image Y-up: 90° CW is -pi/2
                t = t.rotated(by: -CGFloat(turns) * .pi / 2)
            }
            t = t.scaledBy(x: crop.flipH ? -1 : 1, y: crop.flipV ? -1 : 1)
            t = t.translatedBy(x: -w / 2, y: -h / 2)
            img = normalized(img.transformed(by: t))
            w = img.extent.width
            h = img.extent.height
        }

        if abs(crop.perspectiveV) >= 0.1 || abs(crop.perspectiveH) >= 0.1 {
            let vShift = CGFloat(crop.perspectiveV / 100.0) * w * 0.45
            let hShift = CGFloat(crop.perspectiveH / 100.0) * h * 0.45
            let tl = CGPoint(x: max(0, vShift), y: h - max(0, hShift))
            let tr = CGPoint(x: w - max(0, vShift), y: h - max(0, -hShift))
            let bl = CGPoint(x: max(0, -vShift), y: max(0, hShift))
            let br = CGPoint(x: w - max(0, -vShift), y: max(0, -hShift))
            img = normalized(img.applyingFilter("CIPerspectiveCorrection", parameters: [
                "inputTopLeft": CIVector(cgPoint: tl),
                "inputTopRight": CIVector(cgPoint: tr),
                "inputBottomLeft": CIVector(cgPoint: bl),
                "inputBottomRight": CIVector(cgPoint: br)
            ]))
            w = img.extent.width
            h = img.extent.height
        }

        if abs(crop.straighten) >= 1e-3 {
            let rad = -CGFloat(crop.straighten) * .pi / 180.0
            let c = abs(cos(rad)), s = abs(sin(rad))
            let scale = min(w / max(1, w * c + h * s), h / max(1, w * s + h * c))
            var t = CGAffineTransform(translationX: w / 2, y: h / 2)
            t = t.rotated(by: rad)
            t = t.translatedBy(x: -w / 2, y: -h / 2)
            img = img.transformed(by: t)
            let iw = w * scale, ih = h * scale
            let ix = (w - iw) / 2, iy = (h - ih) / 2
            img = normalized(img.cropped(to: CGRect(x: ix, y: iy, width: iw, height: ih)))
            w = img.extent.width
            h = img.extent.height
        }

        let cx = max(0, min(1, crop.x))
        let cy = max(0, min(1, crop.y))
        let cw = max(0.02, min(1 - cx, crop.width))
        let ch = max(0.02, min(1 - cy, crop.height))
        if abs(cx) > 1e-4 || abs(cy) > 1e-4 || abs(cw - 1) > 1e-4 || abs(ch - 1) > 1e-4 {
            // crop.y is top-origin (SwiftUI), CIImage is bottom-origin
            let rect = CGRect(
                x: cx * w,
                y: (1 - cy - ch) * h,
                width: max(2, cw * w),
                height: max(2, ch * h)
            )
            img = normalized(img.cropped(to: rect))
        }
        return img
    }

    static func whiteBalanceGains(temperature: Double, tint: Double) -> (Double, Double, Double) {
        let t = temperature / 100
        let m = tint / 100
        var rg = 1 + 0.32 * t + 0.08 * m
        var gg = 1.0 - 0.22 * m
        var bg = 1 - 0.32 * t + 0.08 * m
        let lum = 0.2126 * rg + 0.7152 * gg + 0.0722 * bg
        rg /= lum; gg /= lum; bg /= lum
        return (rg, gg, bg)
    }

    // MARK: 空间类图层

    private func applySpatial(_ input: CIImage, layer: AdjustmentLayer, extent: CGRect, longSide: CGFloat) -> CIImage {
        let scale = longSide / 1000
        var img = input
        switch layer.kind {
        case .shadowsHighlights:
            let p = layer.params.shadowsHighlights
            if p.shadowsAmount > 0 {
                img = img.clampedToExtent().applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 1.0,
                    "inputShadowAmount": p.shadowsAmount / 100,
                    "inputRadius": max(1, p.shadowsRadius * scale * 0.4)
                ]).cropped(to: extent)
            }
            if p.highlightsAmount > 0 {
                img = img.clampedToExtent().applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 1 - p.highlightsAmount / 100,
                    "inputShadowAmount": 0.0,
                    "inputRadius": max(1, p.highlightsRadius * scale * 0.4)
                ]).cropped(to: extent)
            }
            let correction = p.colorCorrection / 100 * max(p.shadowsAmount, p.highlightsAmount) / 100
            if correction != 0 || p.midtoneContrast != 0 {
                img = img.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 1 + correction * 0.6,
                    kCIInputContrastKey: 1 + p.midtoneContrast / 100 * 0.3,
                    kCIInputBrightnessKey: 0.0
                ])
            }
        case .hdrToning:
            let p = layer.params.hdrToning
            if p.strength > 0 {
                img = img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: max(2, p.radius * scale * 1.2),
                    kCIInputIntensityKey: p.strength / 100 * 1.2
                ]).cropped(to: extent)
            }
            if p.detail != 0 {
                img = localContrast(img, amount: p.detail / 100, radius: 2.5 * scale, strength: 0.8, extent: extent)
            }
            if p.exposure != 0 {
                img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: p.exposure])
            }
            if p.gamma != 1 {
                img = img.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / max(0.1, p.gamma)])
            }
            if p.vibrance != 0 {
                img = img.applyingFilter("CIVibrance", parameters: ["inputAmount": p.vibrance / 100])
            }
            if p.saturation != 0 {
                img = img.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 1 + p.saturation / 100,
                    kCIInputContrastKey: 1.0,
                    kCIInputBrightnessKey: 0.0
                ])
            }
        default:
            break
        }
        if let filterName = ciBlendFilter(for: layer.blendMode) {
            img = img.applyingFilter(filterName, parameters: [kCIInputBackgroundImageKey: input])
        }
        if layer.opacity < 99.9 {
            img = input.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: img,
                kCIInputTimeKey: layer.opacity / 100
            ])
        }
        return img.cropped(to: extent)
    }

    private func ciBlendFilter(for mode: LayerBlendMode) -> String? {
        switch mode {
        case .normal: return nil
        case .multiply: return "CIMultiplyBlendMode"
        case .screen: return "CIScreenBlendMode"
        case .overlay: return "CIOverlayBlendMode"
        case .softLight: return "CISoftLightBlendMode"
        case .hardLight: return "CIHardLightBlendMode"
        case .colorDodge: return "CIColorDodgeBlendMode"
        case .colorBurn: return "CIColorBurnBlendMode"
        case .darken: return "CIDarkenBlendMode"
        case .lighten: return "CILightenBlendMode"
        case .color: return "CIColorBlendMode"
        case .luminosity: return "CILuminosityBlendMode"
        }
    }

    // MARK: - 污点修复与参数化/手绘蒙版

    private func applySpotPatches(_ source: CIImage, spots: [SpotPatch], extent: CGRect, longSide: CGFloat) -> CIImage {
        let w = extent.width, h = extent.height
        guard w > 1, h > 1 else { return source }
        var img = source
        for spot in spots where spot.opacity > 0 {
            let tx = extent.minX + spot.x * w
            let ty = extent.minY + (1 - spot.y) * h
            let sx = extent.minX + spot.sourceX * w
            let sy = extent.minY + (1 - spot.sourceY) * h
            let r = max(2, spot.radius * longSide)
            let r0 = r * max(0.05, 1 - spot.feather)
            let alpha = CM.clamp(spot.opacity / 100)

            let shifted = img.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: tx - sx, y: ty - sy))
                .cropped(to: extent)
            if let rad = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: tx, y: ty),
                "inputRadius0": r0,
                "inputRadius1": r,
                "inputColor0": CIColor(red: alpha, green: alpha, blue: alpha, alpha: 1),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            ])?.outputImage?.cropped(to: extent) {
                img = shifted.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: img,
                    kCIInputMaskImageKey: rad
                ]).cropped(to: extent)
            }
        }
        return img
    }

    private func makeParametricMaskLUT(size: Int = 24, evaluate: (Double, Double, Double) -> Double) -> Data {
        var floats = [Float](repeating: 0, count: size * size * size * 4)
        var idx = 0
        let denom = Double(max(1, size - 1))
        for b in 0..<size {
            let bf = Double(b) / denom
            for g in 0..<size {
                let gf = Double(g) / denom
                for r in 0..<size {
                    let rf = Double(r) / denom
                    let w = Float(CM.clamp(evaluate(rf, gf, bf)))
                    floats[idx] = w
                    floats[idx + 1] = w
                    floats[idx + 2] = w
                    floats[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func buildMaskImage(_ mask: LayerMask, source: CIImage, extent: CGRect, longSide: CGFloat) -> CIImage? {
        let w = extent.width, h = extent.height
        guard w > 1, h > 1 else { return nil }
        var img: CIImage?

        switch mask.kind {
        case .none:
            return nil
        case .linear:
            let p0 = CIVector(x: extent.minX + mask.startX * w, y: extent.minY + (1 - mask.startY) * h)
            let p1 = CIVector(x: extent.minX + mask.endX * w, y: extent.minY + (1 - mask.endY) * h)
            img = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": p0,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                "inputPoint1": p1,
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            ])?.outputImage?.cropped(to: extent)
        case .radial:
            let cx = extent.minX + mask.centerX * w
            let cy = extent.minY + (1 - mask.centerY) * h
            let rx = max(4, mask.radiusX * w)
            let ry = max(4, mask.radiusY * h)
            let soft = max(0.02, mask.softness / 100)
            let r0 = rx * (1 - soft)
            if var rad = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: cx, y: cy),
                "inputRadius0": r0,
                "inputRadius1": rx,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            ])?.outputImage {
                if abs(ry - rx) > 1 {
                    let sy = ry / rx
                    let t = CGAffineTransform(translationX: cx, y: cy)
                        .scaledBy(x: 1, y: sy)
                        .translatedBy(x: -cx, y: -cy)
                    rad = rad.transformed(by: t)
                }
                img = rad.cropped(to: extent)
            }
        case .lumaRange:
            let lo = min(mask.lumaMin, mask.lumaMax)
            let hi = max(mask.lumaMin, mask.lumaMax)
            let f = max(0.005, mask.lumaFalloff)
            let data = makeParametricMaskLUT { r, g, b in
                let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let sLo = CM.smoothstep(lo - f, lo + f * 0.25, y)
                let sHi = 1.0 - CM.smoothstep(hi - f * 0.25, hi + f, y)
                return sLo * sHi
            }
            img = source.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": 24,
                "inputCubeData": data,
                "inputColorSpace": displaySpace
            ]).cropped(to: extent)
        case .colorRange:
            let tol = mask.colorTolerance
            let soft = max(0.015, mask.colorSoftness)
            let tr = mask.targetR, tg = mask.targetG, tb = mask.targetB
            let data = makeParametricMaskLUT { r, g, b in
                let d = sqrt((r - tr) * (r - tr) + (g - tg) * (g - tg) + (b - tb) * (b - tb))
                return 1.0 - CM.smoothstep(tol, tol + soft, d)
            }
            img = source.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": 24,
                "inputCubeData": data,
                "inputColorSpace": displaySpace
            ]).cropped(to: extent)
        case .brush:
            img = rasterizeBrushMask(mask.strokes, extent: extent, feather: mask.feather, longSide: longSide)
        }

        guard var out = img else { return nil }
        if mask.invert {
            out = out.applyingFilter("CIColorInvert").cropped(to: extent)
        }
        return out
    }

    private func rasterizeBrushMask(_ strokes: [MaskBrushStroke], extent: CGRect, feather: Double, longSide: CGFloat) -> CIImage? {
        let w = extent.width, h = extent.height
        let scale = min(1.0, 900.0 / max(w, h))
        let bw = max(16, Int((w * scale).rounded()))
        let bh = max(16, Int((h * scale).rounded()))
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw, space: cs, bitmapInfo: 0) else {
            return nil
        }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: bw, height: bh))

        let shortSide = CGFloat(min(bw, bh))
        for stroke in strokes where !stroke.points.isEmpty {
            let diam = max(3, CGFloat(stroke.size) * shortSide)
            let r = diam / 2
            let val: CGFloat = stroke.erase ? 0 : 1
            let hard = CM.clamp(stroke.hardness)
            let step = max(1.5, r * 0.35)

            func stamp(at pt: MaskPoint) {
                let cx = CGFloat(pt.x) * CGFloat(bw)
                let cy = CGFloat(1 - pt.y) * CGFloat(bh)
                if hard >= 0.95 {
                    ctx.setFillColor(gray: val, alpha: 1)
                    ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: diam, height: diam))
                } else {
                    let inner = r * CGFloat(hard * 0.85)
                    let cols = [CGColor(gray: val, alpha: 1), CGColor(gray: val, alpha: 0)] as CFArray
                    if let grad = CGGradient(colorsSpace: cs, colors: cols, locations: [0, 1]) {
                        ctx.drawRadialGradient(grad, startCenter: CGPoint(x: cx, y: cy), startRadius: inner,
                                               endCenter: CGPoint(x: cx, y: cy), endRadius: r, options: [])
                    }
                }
            }

            if stroke.points.count == 1 {
                stamp(at: stroke.points[0])
            } else {
                for i in 0..<(stroke.points.count - 1) {
                    let a = stroke.points[i], b = stroke.points[i + 1]
                    let dx = CGFloat(b.x - a.x) * CGFloat(bw)
                    let dy = CGFloat(b.y - a.y) * CGFloat(bh)
                    let dist = hypot(dx, dy)
                    let count = max(1, Int(ceil(dist / step)))
                    for k in 0...count {
                        let t = Double(k) / Double(count)
                        stamp(at: MaskPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                    }
                }
            }
        }
        guard let cg = ctx.makeImage() else { return nil }
        var out = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: w / CGFloat(bw), y: h / CGFloat(bh)))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        if feather > 0 {
            let rad = (feather / 100) * max(1, longSide * 0.01)
            out = out.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: rad])
                .cropped(to: extent)
        }
        return out
    }

    private func localContrast(_ img: CIImage, amount: Double, radius: Double, strength: Double, extent: CGRect) -> CIImage {
        guard amount != 0 else { return img }
        let r = max(0.8, radius)
        if amount > 0 {
            return img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: r,
                kCIInputIntensityKey: amount * strength
            ]).cropped(to: extent)
        }
        let blurred = img.clampedToExtent().applyingGaussianBlur(sigma: r * 0.6).cropped(to: extent)
        return img.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: blurred,
            kCIInputTimeKey: min(1, -amount * strength * 1.1)
        ]).cropped(to: extent)
    }

    private func vignette(_ img: CIImage, amount: Double, extent: CGRect, reference: CGRect) -> CIImage {
        let center = CIVector(x: reference.midX, y: reference.midY)
        let half = hypot(reference.width, reference.height) / 2
        let darken = amount > 0
        let a = abs(amount)
        let inner = darken ? CIColor(red: 1, green: 1, blue: 1) : CIColor(red: 0, green: 0, blue: 0)
        let edgeV = darken ? 1 - 0.85 * a : 0.6 * a
        let edge = CIColor(red: edgeV, green: edgeV, blue: edgeV)
        guard let grad = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": center,
            "inputRadius0": half * 0.42,
            "inputRadius1": half * 1.05,
            "inputColor0": inner,
            "inputColor1": edge
        ])?.outputImage?.cropped(to: extent) else { return img }
        return grad.applyingFilter(darken ? "CIMultiplyCompositing" : "CIScreenBlendMode",
                                   parameters: [kCIInputBackgroundImageKey: img])
    }

    private func grain(_ img: CIImage, amount: Double, size: Double, extent: CGRect, longSide: CGFloat) -> CIImage {
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return img }
        let scale = max(1, (1 + size * 3) * longSide / 2400)
        let k = amount * 0.45
        let mono = noise
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0.5 - 0.5 * k, y: 0.5 - 0.5 * k, z: 0.5 - 0.5 * k, w: 1)
            ])
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingGaussianBlur(sigma: scale * 0.35)
            .cropped(to: extent)
        return mono.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: img])
    }

    // MARK: 放大时的局部高清渲染

    /// rect：要渲染的区域（0...1，左上为原点）；pixelWidth：屏幕上需要的像素宽度
    func renderDetail(_ source: CIImage, state: EditState, luts: [String: CubeLUT],
                      rect: CGRect, pixelWidth: CGFloat) -> CGImage? {
        let ext = source.extent
        let crop = CGRect(x: ext.minX + rect.minX * ext.width,
                          y: ext.minY + (1 - rect.maxY) * ext.height,
                          width: rect.width * ext.width,
                          height: rect.height * ext.height).integral.intersection(ext)
        guard crop.width >= 2, crop.height >= 2 else { return nil }
        // 多留一圈边，避免清晰度、去朦胧这类大半径效果在边缘出现断层
        let margin = max(ext.width, ext.height) * 0.03
        let region = source.cropped(to: crop.insetBy(dx: -margin, dy: -margin).intersection(ext))
        var out = process(region, state: state, luts: luts, reference: ext).cropped(to: crop)
        let k = min(1, pixelWidth / crop.width)
        if k < 0.98 {
            out = out.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1.0])
            out = RenderEngine.normalized(out)
        }
        return context.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: displaySpace)
    }

    /// 把 CGImage 缩成小缩略图
    func thumbnail(of cg: CGImage, maxSide: Double) -> CGImage? {
        let w0 = Double(cg.width), h0 = Double(cg.height)
        let s = min(1, maxSide / max(w0, h0))
        let w = max(1, Int(w0 * s)), h = max(1, Int(h0 * s))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: displaySpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: 输出与分析

    func renderCG(_ img: CIImage) -> CGImage? {
        context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: displaySpace)
    }

    /// 把 CGImage 缩小到指定长边并取出 8 位 RGBA 像素
    func pixels(of cg: CGImage, maxSide: Double) -> (data: [UInt8], width: Int, height: Int) {
        let w0 = Double(cg.width), h0 = Double(cg.height)
        let s = min(1, maxSide / max(w0, h0))
        let w = max(1, Int(w0 * s)), h = max(1, Int(h0 * s))
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: displaySpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (data, w, h)
    }

    private func applyBloom(_ img: CIImage, amount: Double, extent: CGRect, longSide: CGFloat) -> CIImage {
        let thresh = 0.62
        let glow = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
            "inputBiasVector": CIVector(x: -thresh, y: -thresh, z: -thresh, w: 0)
        ])
        .applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ])
        .clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(4, longSide * 0.022)])
        .cropped(to: extent)
        .applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: amount * 1.15, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: amount * 1.15, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: amount * 1.15, w: 0)
        ])
        return glow.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: extent)
    }

    private func applyHalation(_ img: CIImage, amount: Double, extent: CGRect, longSide: CGFloat) -> CIImage {
        let thresh = 0.76
        let halo = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1.0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0.7, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.2, w: 0),
            "inputBiasVector": CIVector(x: -thresh, y: -thresh, z: -thresh, w: 0)
        ])
        .applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ])
        .clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(5, longSide * 0.018)])
        .cropped(to: extent)
        .applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: amount * 1.35, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: amount * 0.42, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: amount * 0.10, w: 0)
        ])
        return halo.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: extent)
    }

    func histogram(of cg: CGImage) -> Histogram {
        let (px, w, h) = pixels(of: cg, maxSide: 360)
        var r = [Double](repeating: 0, count: 256)
        var g = r, b = r, l = r
        let wCols = 64, wRows = 32
        var wfR = [Float](repeating: 0, count: wCols * wRows)
        var wfG = wfR, wfB = wfR
        let vSize = 48
        var vec = [Float](repeating: 0, count: vSize * vSize)

        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let rv = Int(px[i * 4]), gv = Int(px[i * 4 + 1]), bv = Int(px[i * 4 + 2])
                r[rv] += 1; g[gv] += 1; b[bv] += 1
                let lv = min(255, Int(0.299 * Double(rv) + 0.587 * Double(gv) + 0.114 * Double(bv)))
                l[lv] += 1

                let col = min(wCols - 1, x * wCols / max(1, w))
                wfR[col * wRows + min(wRows - 1, rv * wRows / 256)] += 1
                wfG[col * wRows + min(wRows - 1, gv * wRows / 256)] += 1
                wfB[col * wRows + min(wRows - 1, bv * wRows / 256)] += 1

                let ycbcr = CM.toYCbCr(Double(rv) / 255, Double(gv) / 255, Double(bv) / 255)
                let vx = max(0, min(vSize - 1, Int((ycbcr.1 + 0.5) * Double(vSize))))
                let vy = max(0, min(vSize - 1, Int((0.5 - ycbcr.2) * Double(vSize))))
                vec[vy * vSize + vx] += 1
            }
        }
        func norm(_ a: [Double]) -> [Double] {
            let m = max(a[1..<255].max() ?? 1, 1)
            return a.map { min(1, $0 / m) }
        }
        func normGrid(_ a: [Float], cap: Float) -> [Float] {
            let m = max(a.max() ?? 1, 1) * cap
            return a.map { min(1, sqrt($0 / m)) }
        }
        let total = Double(max(1, w * h))
        return Histogram(
            red: norm(r), green: norm(g), blue: norm(b), luma: norm(l), lumaCounts: l,
            clipLow: l[0] / total, clipHigh: l[255] / total,
            waveformR: normGrid(wfR, cap: 0.45),
            waveformG: normGrid(wfG, cap: 0.45),
            waveformB: normGrid(wfB, cap: 0.45),
            vectorscope: normGrid(vec, cap: 0.35)
        )
    }

    /// 图片在 YCbCr 空间的颜色统计（匹配颜色用）
    func colorStats(of cg: CGImage) -> ColorStats {
        let (px, w, h) = pixels(of: cg, maxSide: 256)
        var sum = [0.0, 0.0, 0.0], sq = [0.0, 0.0, 0.0]
        let n = Double(max(1, w * h))
        for i in 0..<(w * h) {
            let c = CM.toYCbCr(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255)
            let v = [c.0, c.1, c.2]
            for k in 0..<3 { sum[k] += v[k]; sq[k] += v[k] * v[k] }
        }
        let mean = sum.map { $0 / n }
        let std = (0..<3).map { k in max(1e-4, (sq[k] / n - mean[k] * mean[k]).squareRoot()) }
        return ColorStats(mean: mean, std: std)
    }

    /// 读取某个位置（0...1，左上为原点）附近 5×5 的平均颜色
    func sampleColor(_ cg: CGImage, at p: CGPoint) -> RGBColor {
        let x = Int(CM.clamp(Double(p.x)) * Double(cg.width - 1))
        let y = Int(CM.clamp(Double(p.y)) * Double(cg.height - 1))
        let size = 5
        var data = [UInt8](repeating: 0, count: size * size * 4)
        data.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(data: ptr.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: displaySpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            // CGContext 原点在左下，需要把目标像素挪到 5×5 区域中央
            let ox = -CGFloat(x) + CGFloat(size / 2)
            let oy = -CGFloat(cg.height - 1 - y) + CGFloat(size / 2)
            ctx.draw(cg, in: CGRect(x: ox, y: oy, width: CGFloat(cg.width), height: CGFloat(cg.height)))
        }
        var r = 0.0, g = 0.0, b = 0.0
        for i in 0..<(size * size) {
            r += Double(data[i * 4]); g += Double(data[i * 4 + 1]); b += Double(data[i * 4 + 2])
        }
        let n = Double(size * size) * 255
        return RGBColor(r: r / n, g: g / n, b: b / n)
    }

    // MARK: 导出

    enum ExportFormat: String, CaseIterable, Identifiable {
        case jpeg = "JPEG", heic = "HEIC", png = "PNG", tiff = "TIFF"
        var id: String { rawValue }
        var ext: String {
            switch self {
            case .jpeg: return "jpg"
            case .png: return "png"
            case .tiff: return "tiff"
            case .heic: return "heic"
            }
        }
        var utType: UTType {
            switch self {
            case .jpeg: return .jpeg
            case .png: return .png
            case .tiff: return .tiff
            case .heic: return .heic
            }
        }
    }

    static func readExif(from url: URL) -> ExifInfo {
        var make = ""
        var model = ""
        var lens = ""
        var focal = 0.0
        var fnum = 0.0
        var exp = 0.0
        var iso = 0

        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let exifAux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]

            make = (tiff?[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            model = (tiff?[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            lens = ((exif?[kCGImagePropertyExifLensModel] as? String)
                ?? (exifAux?[kCGImagePropertyExifAuxLensModel] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if let fl = (exif?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue, fl > 0 { focal = fl }
            if let fn = (exif?[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue, fn > 0 { fnum = fn }
            if let ex = (exif?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, ex > 0 { exp = ex }

            if let isos = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isos.first, first.intValue > 0 {
                iso = first.intValue
            } else if let single = exif?[kCGImagePropertyExifISOSpeedRatings] as? NSNumber, single.intValue > 0 {
                iso = single.intValue
            } else if let speed = exif?[kCGImagePropertyExifISOSpeed] as? NSNumber, speed.intValue > 0 {
                iso = speed.intValue
            }
        }

        if model.isEmpty || lens.isEmpty || focal <= 0 || fnum <= 0 || exp <= 0 || iso <= 0 {
            parseRawExifFallback(url: url, make: &make, model: &model, lens: &lens,
                                 focal: &focal, fnum: &fnum, exp: &exp, iso: &iso)
        }

        let camera = !model.isEmpty ? model : make
        var parts: [String] = []
        if focal > 0 {
            parts.append("\(Int(focal.rounded()))mm")
        }
        if fnum > 0 {
            parts.append(String(format: "f/%.1f", fnum))
        }
        if exp > 0 {
            parts.append(exp >= 1 ? String(format: "%.1fs", exp) : "1/\(max(1, Int((1.0 / exp).rounded())))s")
        }
        if iso > 0 {
            parts.append("ISO \(iso)")
        }
        return ExifInfo(camera: camera, lens: lens, details: parts.joined(separator: "  ·  "))
    }

    /// 当 CGImageSource 未能完整提取 RAW（如 ARW/RAF/CR3 等）标签时，直接扫描 TIFF IFD0/ExifIFD 或内嵌块兜底
    private static func parseRawExifFallback(
        url: URL,
        make: inout String,
        model: inout String,
        lens: inout String,
        focal: inout Double,
        fnum: inout Double,
        exp: inout Double,
        iso: inout Int
    ) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 8 else { return }
        data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)

            @inline(__always)
            func parseTiff(at base: Int) -> Bool {
                let len = bytes.count - base
                guard len >= 8 else { return false }
                let b0 = bytes[base], b1 = bytes[base + 1], b2 = bytes[base + 2], b3 = bytes[base + 3]
                let le: Bool
                if b0 == 0x49 && b1 == 0x49 && (
                    (b2 == 0x2A && b3 == 0x00) ||
                    (b2 == 0x52 && b3 == 0x4F) || // IIRO (ORF)
                    (b2 == 0x52 && b3 == 0x53) || // IIRS (ORF)
                    (b2 == 0x55 && b3 == 0x00)    // IIU\0 (RW2)
                ) {
                    le = true
                } else if b0 == 0x4D && b1 == 0x4D && b2 == 0x00 && b3 == 0x2A {
                    le = false
                } else {
                    return false
                }

                func u16(_ off: Int) -> UInt16? {
                    guard off >= 0, off + 2 <= len else { return nil }
                    let p = base + off
                    let a = UInt16(bytes[p]), b = UInt16(bytes[p + 1])
                    return le ? (a | (b << 8)) : ((a << 8) | b)
                }

                func u32(_ off: Int) -> UInt32? {
                    guard off >= 0, off + 4 <= len else { return nil }
                    let p = base + off
                    let a = UInt32(bytes[p]), b = UInt32(bytes[p + 1]),
                        c = UInt32(bytes[p + 2]), d = UInt32(bytes[p + 3])
                    return le ? (a | (b << 8) | (c << 16) | (d << 24))
                              : ((a << 24) | (b << 16) | (c << 8) | d)
                }

                func ascii(_ off: Int, _ count: Int) -> String {
                    guard off >= 0, off < len, count > 0 else { return "" }
                    let end = min(len, off + min(count, 256))
                    var chars: [UInt8] = []
                    for i in off..<end {
                        let ch = bytes[base + i]
                        if ch == 0 { break }
                        chars.append(ch)
                    }
                    return String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }

                func rational(_ off: Int) -> Double {
                    guard let num = u32(off), let den = u32(off + 4), den > 0 else { return 0 }
                    return Double(num) / Double(den)
                }

                func readIFD(_ ifdOff: Int) -> Int? {
                    guard let rawCount = u16(ifdOff) else { return nil }
                    let count = min(256, Int(rawCount))
                    var exifIfd: Int?
                    for i in 0..<count {
                        let e = ifdOff + 2 + i * 12
                        guard e >= 0, e + 12 <= len,
                              let tag = u16(e), let ty = u16(e + 2), let rawCnt = u32(e + 4) else { break }
                        let cnt = Int(rawCnt)
                        let valOff = e + 8
                        let dataOff: Int
                        if (ty == 2 && cnt > 4) || ty == 5 || ty == 10 {
                            dataOff = Int(u32(valOff) ?? 0)
                        } else {
                            dataOff = valOff
                        }
                        switch tag {
                        case 0x010F where ty == 2 && make.isEmpty:
                            make = ascii(dataOff, cnt)
                        case 0x0110 where ty == 2 && model.isEmpty:
                            model = ascii(dataOff, cnt)
                        case 0xA434 where ty == 2 && lens.isEmpty:
                            lens = ascii(dataOff, cnt)
                        case 0x8769:
                            if let p = u32(valOff), p > 0 { exifIfd = Int(p) }
                        case 0x920A where ty == 5 && focal <= 0:
                            focal = rational(dataOff)
                        case 0x829D where ty == 5 && fnum <= 0:
                            fnum = rational(dataOff)
                        case 0x829A where ty == 5 && exp <= 0:
                            exp = rational(dataOff)
                        case 0x8827 where iso <= 0:
                            if ty == 3 {
                                let off = cnt > 2 ? Int(u32(valOff) ?? 0) : valOff
                                iso = Int(u16(off) ?? 0)
                            } else if ty == 4 {
                                let off = cnt > 1 ? Int(u32(valOff) ?? 0) : valOff
                                iso = Int(u32(off) ?? 0)
                            }
                        case 0x8833 where iso <= 0 && ty == 4 && cnt == 1:
                            iso = Int(u32(valOff) ?? 0)
                        default:
                            break
                        }
                    }
                    return exifIfd
                }

                guard let ifd0Raw = u32(4) else { return false }
                let ifd0 = Int(ifd0Raw)
                guard ifd0 > 0, ifd0 < len else { return false }
                if let exifOff = readIFD(ifd0), exifOff != ifd0, exifOff < len {
                    _ = readIFD(exifOff)
                }
                return true
            }

            func findMarker(_ needle: [UInt8], limit: Int) -> Int? {
                guard limit >= needle.count else { return nil }
                let end = limit - needle.count
                let first = needle[0]
                for i in 0...end where bytes[i] == first {
                    var match = true
                    for j in 1..<needle.count where bytes[i + j] != needle[j] {
                        match = false
                        break
                    }
                    if match { return i }
                }
                return nil
            }

            if !parseTiff(at: 0) {
                let scanLimit = min(bytes.count, 8 * 1024 * 1024)
                if let pos = findMarker([0x45, 0x78, 0x69, 0x66, 0x00, 0x00], limit: scanLimit) {
                    _ = parseTiff(at: pos + 6)
                } else {
                    if let pos = findMarker([0x43, 0x4D, 0x54, 0x31], limit: scanLimit) {
                        _ = parseTiff(at: pos + 4)
                    }
                    if let pos = findMarker([0x43, 0x4D, 0x54, 0x32], limit: scanLimit) {
                        _ = parseTiff(at: pos + 4)
                    }
                }
            }
        }
    }

    func addExifFrame(to cg: CGImage, exif: ExifInfo) -> CGImage? {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let pad = max(24, round(min(w, h) * 0.035))
        let bottom = max(pad * 2.4, round(min(w, h) * 0.095))
        let outW = Int(w + pad * 2)
        let outH = Int(h + pad + bottom)
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: displaySpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.985, green: 0.982, blue: 0.978, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.draw(cg, in: CGRect(x: pad, y: bottom, width: w, height: h))

        let fontSize = max(14, round(bottom * 0.25))
        let rep = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = rep

        let title = exif.camera.isEmpty ? "LUMEN" : exif.camera
        let sub = exif.details.isEmpty ? "Light & Tone" : exif.details
        let titleAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor(white: 0.12, alpha: 1)
        ]
        let subAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize * 0.86, weight: .regular),
            .foregroundColor: NSColor(white: 0.42, alpha: 1)
        ]
        let yMid = bottom * 0.5 - fontSize * 0.65
        (title as NSString).draw(at: CGPoint(x: pad, y: yMid), withAttributes: titleAttr)
        let subSize = (sub as NSString).size(withAttributes: subAttr)
        (sub as NSString).draw(at: CGPoint(x: CGFloat(outW) - pad - subSize.width, y: yMid + 1), withAttributes: subAttr)

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    func export(_ img: CIImage, to url: URL, format: ExportFormat, quality: Double, exif: ExifInfo? = nil, includeExifFrame: Bool = false) throws {
        var outImg = img
        if includeExifFrame && format != .tiff, let exif = exif, let cg = renderCG(img), let framed = addExifFrame(to: cg, exif: exif) {
            outImg = CIImage(cgImage: framed)
        }
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        switch format {
        case .jpeg:
            try context.writeJPEGRepresentation(of: outImg, to: url, colorSpace: displaySpace, options: [q: quality])
        case .heic:
            try context.writeHEIFRepresentation(of: outImg, to: url, format: .RGBA8, colorSpace: displaySpace, options: [q: quality])
        case .png:
            try context.writePNGRepresentation(of: outImg, to: url, format: .RGBA8, colorSpace: displaySpace, options: [:])
        case .tiff:
            try context.writeTIFFRepresentation(of: outImg, to: url, format: .RGBA16, colorSpace: displaySpace, options: [:])
        }
    }
}
