import SwiftUI

/// 右侧调整面板：直角、发丝线分隔，像一台精密仪器。
/// 上面是直方图，中间是当前图层的信息，下面按页展示参数（不再无限下滑）。
struct Inspector: View {
    @EnvironmentObject var doc: EditDocument

    var body: some View {
        VStack(spacing: 0) {
            HistogramPanel(histogram: doc.histogram)
            hairline

            ZStack(alignment: .top) {
                if let id = doc.selectedLayerID, doc.selectedLayer != nil {
                    LayerInspector(layer: doc.layerBinding(id))
                        .id(id)
                        .transition(.focusPull)
                } else {
                    BasicInspector(basic: $doc.state.basic)
                        .transition(.focusPull)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .animation(.spring(response: 0.45, dampingFraction: 0.88), value: doc.selectedLayerID)
        }
        .background(Ink.surface)
    }

    private var hairline: some View {
        Rectangle().fill(Ink.line).frame(height: 0.5)
    }
}

/// 面板标题区
struct InspectorHeader<Trailing: View>: View {
    let symbol: String
    let title: String
    let english: String
    let trailing: Trailing

    init(symbol: String, title: String, english: String, @ViewBuilder trailing: () -> Trailing) {
        self.symbol = symbol
        self.title = title
        self.english = english
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(Ink.text)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                Text(english)
                    .font(.micro)
                    .tracking(1.8)
                    .foregroundStyle(Ink.text3)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }
}

struct BasicInspector: View {
    @EnvironmentObject var doc: EditDocument
    @Binding var basic: BasicSettings

    var body: some View {
        VStack(spacing: 0) {
            InspectorHeader(symbol: "slider.horizontal.3", title: L("基础调整", "Basic"), english: "BASIC") {
                Button {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.75)) { doc.resetBasic() }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(BareIconStyle())
                .help(L("恢复全部基础调整", "Reset all basic adjustments"))
            }
            ScrollView(.vertical, showsIndicators: false) {
                BasicPanel(basic: $basic)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

struct LayerInspector: View {
    @EnvironmentObject var doc: EditDocument
    @Binding var layer: AdjustmentLayer
    @AppStorage("lumen.inspector.showBasicUnderLayer") private var showBasicSection = true

    private var subtitle: String {
        guard layer.kind == .lut else { return layer.kind.english }
        if let path = layer.params.lut.path, let lut = doc.lutCache[path] {
            return "\(layer.kind.english) · \(lut.size)³"
        }
        return layer.params.lut.path == nil
            ? "\(layer.kind.english) · \(L("未选择", "EMPTY"))"
            : "\(layer.kind.english) · \(L("缺失", "MISSING"))"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: layer.kind.symbol)
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(Ink.text)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    TextField(L("图层名称", "Layer name"), text: $layer.name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Ink.text)
                    HStack(spacing: 6) {
                        Text(subtitle).font(.micro).tracking(1.8).foregroundStyle(Ink.text3)
                        HelpBadge(key: "layer.\(layer.kind.rawValue)")
                    }
                }
                Spacer(minLength: 8)
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { layer.visible.toggle() }
                } label: {
                    Image(systemName: layer.visible ? "eye" : "eye.slash")
                }
                .buttonStyle(BareIconStyle())
                .help(layer.visible ? L("隐藏图层", "Hide layer") : L("显示图层", "Show layer"))

                Menu {
                    if layer.kind == .lut {
                        Button(L("导入并更换 LUT…", "Import & Replace LUT…")) {
                            doc.chooseLUT(for: layer.id)
                        }
                        Divider()
                    }
                    Button(L("重置参数", "Reset Settings")) {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.75)) { layer.resetParams() }
                    }
                    Button(L("复制图层", "Duplicate Layer")) { doc.duplicateLayer(layer.id) }
                    Divider()
                    Button(L("上移一层", "Move Up")) { doc.moveLayer(layer.id, up: true) }
                    Button(L("下移一层", "Move Down")) { doc.moveLayer(layer.id, up: false) }
                    Divider()
                    Button(L("删除图层", "Delete Layer"), role: .destructive) { doc.deleteLayer(layer.id) }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13))
                        .foregroundStyle(Ink.text)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 4)

            HStack(spacing: 10) {
                Text(L("混合", "Blend"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.text2)
                Spacer()
                Picker("", selection: $layer.blendMode) {
                    ForEach(LayerBlendMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 150, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ScrubRow(L("不透明度", "Opacity"), value: $layer.opacity, range: 0...100, defaultValue: 100,
                     help: "opacity", suffix: "%")

            HStack(spacing: 8) {
                Text(L("蒙版", "Mask"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.text2)
                Spacer()
                if layer.mask.isActive {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { layer.mask.invert.toggle() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(BareIconStyle(size: 24, active: layer.mask.invert))
                    .help(L("反转蒙版", "Invert mask"))
                }
                Picker("", selection: $layer.mask.kind) {
                    ForEach(MaskKind.allCases) { k in
                        Text(k.title).tag(k)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 140, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, layer.mask.isActive ? 2 : 6)

            if layer.mask.kind == .radial {
                ScrubRow(L("羽化", "Softness"), value: $layer.mask.softness, range: 0...100, defaultValue: 55)
            } else if layer.mask.kind == .lumaRange {
                ScrubRow(L("最低亮度", "Min Luma"), value: $layer.mask.lumaMin, range: 0...1, defaultValue: 0.55, decimals: 2)
                ScrubRow(L("最高亮度", "Max Luma"), value: $layer.mask.lumaMax, range: 0...1, defaultValue: 1.0, decimals: 2)
                ScrubRow(L("过渡羽化", "Falloff"), value: $layer.mask.lumaFalloff, range: 0.01...0.5, defaultValue: 0.15, decimals: 2)
            } else if layer.mask.kind == .colorRange {
                HStack(spacing: 8) {
                    Text(L("目标色", "Target Color"))
                        .font(.system(size: 12))
                        .foregroundStyle(Ink.text2)
                    Spacer()
                    Circle()
                        .fill(Color(red: layer.mask.targetR, green: layer.mask.targetG, blue: layer.mask.targetB))
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(Ink.lineStrong, lineWidth: 0.6))
                    Button {
                        doc.eyedropper = doc.eyedropper == .colorRangeMask(layer.id) ? nil : .colorRangeMask(layer.id)
                    } label: {
                        Image(systemName: "eyedropper")
                    }
                    .buttonStyle(BareIconStyle(size: 24, active: doc.eyedropper == .colorRangeMask(layer.id)))
                    .help(L("吸取目标颜色", "Sample target color"))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 4)
                ScrubRow(L("颜色容差", "Tolerance"), value: $layer.mask.colorTolerance, range: 0.02...1.0, defaultValue: 0.28, decimals: 2)
                ScrubRow(L("边缘柔和", "Softness"), value: $layer.mask.colorSoftness, range: 0.02...1.0, defaultValue: 0.25, decimals: 2)
            } else if layer.mask.kind == .brush {
                HStack(spacing: 8) {
                    Button { doc.maskBrushErase = false } label: {
                        Label(L("画笔", "Paint"), systemImage: "paintbrush.pointed")
                    }
                    .buttonStyle(GlassButtonStyle(prominent: !doc.maskBrushErase))
                    Button { doc.maskBrushErase = true } label: {
                        Label(L("橡皮", "Erase"), systemImage: "eraser")
                    }
                    .buttonStyle(GlassButtonStyle(prominent: doc.maskBrushErase))
                    Spacer()
                    Button(L("清空", "Clear")) {
                        layer.mask.strokes.removeAll()
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(layer.mask.strokes.isEmpty)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 4)
                ScrubRow(L("笔刷大小", "Brush Size"), value: $doc.maskBrushSize, range: 0.01...0.25, defaultValue: 0.06, decimals: 2)
                ScrubRow(L("硬度", "Hardness"), value: $doc.maskBrushHardness, range: 0...1, defaultValue: 0.5, decimals: 2)
                ScrubRow(L("羽化", "Feather"), value: $layer.mask.feather, range: 0...100, defaultValue: 20)
            }

            Rectangle().fill(Ink.line).frame(height: 0.5)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    panel
                        .opacity(layer.visible ? 1 : 0.45)
                        .animation(.easeOut(duration: 0.2), value: layer.visible)

                    if doc.hasImage {
                        Rectangle().fill(Ink.line).frame(height: 0.5).padding(.top, 4)
                        BasicInlineSection(basic: $doc.state.basic, expanded: $showBasicSection)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder private var panel: some View {
        switch layer.kind {
        case .curves: CurvesPanel(params: $layer.params.curves)
        case .levels: LevelsPanel(params: $layer.params.levels)
        case .brightnessContrast: BrightnessContrastPanel(params: $layer.params.brightnessContrast)
        case .exposure: ExposurePanel(params: $layer.params.exposure)
        case .vibrance: VibrancePanel(params: $layer.params.vibrance)
        case .hueSaturation: HueSatPanel(params: $layer.params.hueSaturation)
        case .hsl: HSLPanel(params: $layer.params.hsl)
        case .colorBalance: ColorBalancePanel(params: $layer.params.colorBalance)
        case .selectiveColor: SelectiveColorPanel(params: $layer.params.selectiveColor)
        case .channelMixer: ChannelMixerPanel(params: $layer.params.channelMixer)
        case .blackWhite: BlackWhitePanel(params: $layer.params.blackWhite)
        case .photoFilter: PhotoFilterPanel(params: $layer.params.photoFilter)
        case .gradientMap: GradientMapPanel(params: $layer.params.gradientMap)
        case .colorGrading: ColorGradingPanel(params: $layer.params.colorGrading)
        case .posterize: PosterizePanel(params: $layer.params.posterize)
        case .threshold: ThresholdPanel(params: $layer.params.threshold)
        case .invert: SimpleNotePanel(text: L("反相没有参数。用上面的不透明度控制程度；50% 时画面会变成一片灰，这是正常的。", "Invert has no settings. Use Opacity above to control the strength; at 50% the image turns flat gray, which is expected."))
        case .desaturate: SimpleNotePanel(text: L("去色会把照片直接变成灰度（按 PS 的方式取每个像素最亮和最暗通道的平均）。想精细控制每种颜色的明暗，请用「黑白」。", "Desaturate turns the photo grayscale directly (averaging each pixel's brightest and darkest channels, like Photoshop). For control over how each color renders, use Black & White."))
        case .lut: LUTPanel(layerID: layer.id, params: $layer.params.lut)
        case .shadowsHighlights: ShadowsHighlightsPanel(params: $layer.params.shadowsHighlights)
        case .hdrToning: HDRToningPanel(params: $layer.params.hdrToning)
        case .matchColor: MatchColorPanel(layerID: layer.id, params: $layer.params.matchColor)
        case .replaceColor: ReplaceColorPanel(layerID: layer.id, params: $layer.params.replaceColor)
        case .equalize: EqualizePanel(layerID: layer.id, params: $layer.params.equalize)
        }
    }
}

struct SimpleNotePanel: View {
    let text: String
    var body: some View {
        NoteText(text).padding(.top, 8)
    }
}

/// 选中图层时在下方直接提供的可折叠「基础调整」区块，避免为调曝光/白平衡切回左侧栏
private struct BasicInlineSection: View {
    @EnvironmentObject var doc: EditDocument
    @Binding var basic: BasicSettings
    @Binding var expanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12))
                            .foregroundStyle(Ink.text2)
                        Text(L("基础调整", "Basic"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Ink.text)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Ink.text3)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if doc.state.basic != BasicSettings() {
                    Button {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.75)) { doc.resetBasic() }
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(BareIconStyle(size: 24))
                    .help(L("恢复全部基础调整", "Reset all basic adjustments"))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            if expanded {
                BasicPanel(basic: $basic)
                    .transition(.opacity)
            }
        }
    }
}
