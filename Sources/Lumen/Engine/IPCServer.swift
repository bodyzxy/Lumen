import Foundation
import SwiftUI
import AppKit
import Darwin

/// 本地 Unix Domain Socket 服务（~/.lumen/lumen.sock）
/// 供 LumenMCP 实时控制 Lumen.app 界面与 EditDocument，所有修改均在主线程带动画执行。
final class IPCServer {
    static let shared = IPCServer()

    static var socketPath: String {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lumen")
        return dir.appendingPathComponent("lumen.sock").path
    }

    private weak var doc: EditDocument?
    private var serverFD: Int32 = -1
    private var running = false
    private let acceptQueue = DispatchQueue(label: "lumen.ipc.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "lumen.ipc.client", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    func start(doc: EditDocument) {
        self.doc = doc
        guard !running else { return }

        signal(SIGPIPE, SIG_IGN)

        let path = Self.socketPath
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= maxLen else {
            close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            for (i, b) in bytes.enumerated() {
                ptr[i] = b
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }

        serverFD = fd
        running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(Self.socketPath)
    }

    private func acceptLoop() {
        while running && serverFD >= 0 {
            var clientAddr = sockaddr()
            var len = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = accept(serverFD, &clientAddr, &len)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)

        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)

            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<nl)
                buffer.removeSubrange(0...nl)
                if lineData.isEmpty { continue }
                let response = processLine(lineData)
                var out = response
                out.append(0x0A)
                writeAll(fd: fd, data: out)
            }
        }
    }

    private func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func processLine(_ data: Data) -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["method"] as? String else {
            return encodeError(id: nil, code: -32600, message: "Invalid JSON request")
        }
        let reqID = obj["id"]
        let params = obj["params"] as? [String: Any] ?? [:]

        let sem = DispatchSemaphore(value: 0)
        var resultPayload: Data?

        DispatchQueue.main.async { [weak self] in
            guard let self = self, let doc = self.doc else {
                resultPayload = self?.encodeError(id: reqID, code: -32000, message: "EditDocument unavailable")
                sem.signal()
                return
            }
            self.dispatch(method: method, params: params, doc: doc) { outcome in
                switch outcome {
                case .success(let value):
                    resultPayload = self.encodeSuccess(id: reqID, result: value)
                case .failure(let err):
                    resultPayload = self.encodeError(id: reqID, code: err.code, message: err.message)
                }
                sem.signal()
            }
        }

        _ = sem.wait(timeout: .now() + 60)
        return resultPayload ?? encodeError(id: reqID, code: -32001, message: "IPC timeout")
    }

    private struct IPCError: Error {
        let code: Int
        let message: String
    }

    // MARK: - 指令路由（运行在 MainActor / 主线程）

    private func dispatch(method: String, params: [String: Any], doc: EditDocument, done: @escaping (Result<Any, IPCError>) -> Void) {
        switch method {
        case "ping":
            done(.success([
                "status": "ok",
                "hasImage": doc.hasImage,
                "activeSession": doc.activeID?.uuidString as Any,
                "fileName": doc.fileName
            ]))

        case "open_photos":
            guard let paths = params["paths"] as? [String], !paths.isEmpty else {
                done(.failure(IPCError(code: -32602, message: "Missing 'paths' array"))); return
            }
            let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            NSApp.activate(ignoringOtherApps: false)
            doc.open(urls: urls) { ids in
                if ids.isEmpty {
                    done(.failure(IPCError(code: -32002, message: "Failed to open any image from provided paths")))
                } else {
                    let sessions = doc.sessionSummaries().compactMap { Self.toDict($0) }
                    done(.success(["opened_ids": ids.map(\.uuidString), "sessions": sessions]))
                }
            }

        case "list_sessions":
            let sessions = doc.sessionSummaries().compactMap { Self.toDict($0) }
            done(.success(["sessions": sessions, "active_id": doc.activeID?.uuidString as Any]))

        case "switch_session":
            guard let sidStr = params["session_id"] as? String, let sid = UUID(uuidString: sidStr) else {
                done(.failure(IPCError(code: -32602, message: "Invalid 'session_id'"))); return
            }
            guard doc.filmstrip.contains(where: { $0.id == sid }) else {
                done(.failure(IPCError(code: -32004, message: "Session not found"))); return
            }
            doc.switchTo(sid)
            done(.success(["active_id": sid.uuidString]))

        case "close_session":
            let sid: UUID?
            if let s = params["session_id"] as? String {
                sid = UUID(uuidString: s)
            } else {
                sid = doc.activeID
            }
            guard let target = sid, doc.filmstrip.contains(where: { $0.id == target }) else {
                done(.failure(IPCError(code: -32004, message: "Session not found"))); return
            }
            doc.closeSession(target)
            done(.success(["closed_id": target.uuidString]))

        case "get_edit_state":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            done(.success([
                "state": Self.toDict(doc.state) ?? [:],
                "selected_layer_id": doc.selectedLayerID?.uuidString as Any,
                "active_basic_tab": doc.activeBasicTab,
                "compare_mode": doc.compareMode.rawValue,
                "zoom": doc.zoom
            ]))

        case "set_basic_adjustments":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            let patch = params["params"] as? [String: Any] ?? params
            let resetOthers = params["reset_others"] as? Bool ?? false
            let baseObj: Any = resetOthers ? (Self.toDict(BasicSettings()) ?? [:]) : (Self.toDict(doc.state.basic) ?? [:])
            let merged = Self.mergeJSON(base: baseObj, patch: patch)
            guard let data = try? JSONSerialization.data(withJSONObject: merged),
                  let decoded = try? JSONDecoder().decode(BasicSettings.self, from: data) else {
                done(.failure(IPCError(code: -32602, message: "Invalid BasicSettings fields"))); return
            }
            let tab = Self.basicTab(forKeys: Array(patch.keys))
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                doc.selectedLayerID = nil
                if let tab = tab { doc.activeBasicTab = tab }
                doc.state.basic = decoded
            }
            let summary = patch.keys.filter { $0 != "reset_others" }.sorted().prefix(3).joined(separator: ", ")
            doc.showToast("AI · \(L("调整基础参数", "Basic")): \(summary)")
            done(.success(["basic": Self.toDict(doc.state.basic) ?? [:], "active_basic_tab": doc.activeBasicTab]))

        case "reset_adjustments":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            let scope = params["scope"] as? String ?? "all"
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                if scope == "basic" {
                    doc.resetBasic()
                    doc.selectedLayerID = nil
                } else {
                    doc.resetAll()
                }
            }
            doc.showToast("AI · \(L("重置调整", "Reset"))")
            done(.success(["reset": scope]))

        case "add_layer":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let kindStr = params["kind"] as? String, let kind = LayerKind(rawValue: kindStr) else {
                done(.failure(IPCError(code: -32602, message: "Invalid or missing 'kind'"))); return
            }
            var layer = AdjustmentLayer(kind: kind)
            let sameCount = doc.state.layers.filter { $0.kind == kind }.count
            if let name = params["name"] as? String, !name.isEmpty {
                layer.name = name
            } else if sameCount > 0 {
                layer.name = "\(kind.title) \(sameCount + 1)"
            }
            if let opacity = params["opacity"] as? Double {
                layer.opacity = max(0, min(100, opacity))
            }
            if let visible = params["visible"] as? Bool {
                layer.visible = visible
            }
            if let bm = params["blend_mode"] as? String, let mode = LayerBlendMode(rawValue: bm) {
                layer.blendMode = mode
            }
            if let layerParamsPatch = params["params"] as? [String: Any] {
                if let mergedParams = Self.decodeMergedLayerParams(base: layer.params, kind: kind, patch: layerParamsPatch) {
                    layer.params = mergedParams
                } else {
                    done(.failure(IPCError(code: -32602, message: "Invalid 'params' for layer kind '\(kind.rawValue)'"))); return
                }
            }
            if kind == .equalize && layer.params.equalize.curve.isEmpty {
                layer.params.equalize.curve = doc.equalizeCurve()
            }

            withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                if let index = params["index"] as? Int, index >= 0 && index <= doc.state.layers.count {
                    doc.state.layers.insert(layer, at: index)
                } else if let sel = doc.selectedLayerID, let idx = doc.state.layers.firstIndex(where: { $0.id == sel }) {
                    doc.state.layers.insert(layer, at: idx + 1)
                } else {
                    doc.state.layers.append(layer)
                }
                doc.selectedLayerID = layer.id
            }

            if kind == .lut, let path = layer.params.lut.path {
                try? doc.loadLUTFile(for: layer.id, path: path)
            }
            doc.showToast("AI · \(L("添加图层", "Added")) 「\(layer.name)」")
            let latest = doc.state.layers.first(where: { $0.id == layer.id }) ?? layer
            done(.success(["layer": Self.toDict(latest) ?? [:]]))

        case "update_layer":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let idStr = params["layer_id"] as? String, let lid = UUID(uuidString: idStr),
                  let idx = doc.state.layers.firstIndex(where: { $0.id == lid }) else {
                done(.failure(IPCError(code: -32004, message: "Layer not found"))); return
            }
            var layer = doc.state.layers[idx]
            if let name = params["name"] as? String { layer.name = name }
            if let visible = params["visible"] as? Bool { layer.visible = visible }
            if let opacity = params["opacity"] as? Double { layer.opacity = max(0, min(100, opacity)) }
            if let bm = params["blend_mode"] as? String, let mode = LayerBlendMode(rawValue: bm) { layer.blendMode = mode }
            if let patch = params["params"] as? [String: Any] {
                if let merged = Self.decodeMergedLayerParams(base: layer.params, kind: layer.kind, patch: patch) {
                    layer.params = merged
                } else {
                    done(.failure(IPCError(code: -32602, message: "Invalid 'params' for layer '\(layer.kind.rawValue)'"))); return
                }
            }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                doc.selectedLayerID = lid
                doc.state.layers[idx] = layer
            }
            if layer.kind == .lut, let path = layer.params.lut.path {
                try? doc.loadLUTFile(for: lid, path: path)
            }
            doc.showToast("AI · \(L("更新图层", "Updated")) 「\(layer.name)」")
            done(.success(["layer": Self.toDict(doc.state.layers[idx]) ?? [:]]))

        case "set_layer_mask":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let idStr = params["layer_id"] as? String, let lid = UUID(uuidString: idStr),
                  let idx = doc.state.layers.firstIndex(where: { $0.id == lid }) else {
                done(.failure(IPCError(code: -32004, message: "Layer not found"))); return
            }
            var m = doc.state.layers[idx].mask
            if let k = params["kind"] as? String, let kind = MaskKind(rawValue: k) { m.kind = kind }
            if let inv = params["invert"] as? Bool { m.invert = inv }
            if let f = params["feather"] as? Double { m.feather = max(0, min(100, f)) }
            if let sx = params["start_x"] as? Double { m.startX = max(0, min(1, sx)) }
            if let sy = params["start_y"] as? Double { m.startY = max(0, min(1, sy)) }
            if let ex = params["end_x"] as? Double { m.endX = max(0, min(1, ex)) }
            if let ey = params["end_y"] as? Double { m.endY = max(0, min(1, ey)) }
            if let cx = params["center_x"] as? Double { m.centerX = max(0, min(1, cx)) }
            if let cy = params["center_y"] as? Double { m.centerY = max(0, min(1, cy)) }
            if let rx = params["radius_x"] as? Double { m.radiusX = max(0.04, min(0.95, rx)) }
            if let ry = params["radius_y"] as? Double { m.radiusY = max(0.04, min(0.95, ry)) }
            if let sf = params["softness"] as? Double { m.softness = max(0, min(100, sf)) }
            if let lmin = params["luma_min"] as? Double { m.lumaMin = max(0, min(1, lmin)) }
            if let lmax = params["luma_max"] as? Double { m.lumaMax = max(0, min(1, lmax)) }
            if let lf = params["luma_falloff"] as? Double { m.lumaFalloff = max(0.01, min(0.5, lf)) }
            if let tr = params["target_r"] as? Double { m.targetR = max(0, min(1, tr)) }
            if let tg = params["target_g"] as? Double { m.targetG = max(0, min(1, tg)) }
            if let tb = params["target_b"] as? Double { m.targetB = max(0, min(1, tb)) }
            if let ct = params["color_tolerance"] as? Double { m.colorTolerance = max(0.02, min(1, ct)) }
            if let cs = params["color_softness"] as? Double { m.colorSoftness = max(0.02, min(1, cs)) }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                doc.selectedLayerID = lid
                doc.state.layers[idx].mask = m
            }
            doc.showToast("AI · \(L("设置蒙版", "Mask")) (\(m.kind.title))")
            done(.success(["mask": Self.toDict(m) ?? [:]]))

        case "add_spot_patch":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let x = params["x"] as? Double, let y = params["y"] as? Double else {
                done(.failure(IPCError(code: -32602, message: "Missing 'x' and 'y'"))); return
            }
            let r = max(0.005, min(0.15, params["radius"] as? Double ?? 0.025))
            let sx = params["source_x"] as? Double ?? (x + 0.04 <= 0.96 ? x + 0.04 : max(0.04, x - 0.04))
            let sy = params["source_y"] as? Double ?? y
            let patch = SpotPatch(x: max(0, min(1, x)), y: max(0, min(1, y)), radius: r,
                                  sourceX: max(0, min(1, sx)), sourceY: max(0, min(1, sy)))
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                doc.state.spots.append(patch)
            }
            doc.showToast("AI · \(L("污点修复", "Spot Heal"))")
            done(.success(["spot_count": doc.state.spots.count]))

        case "layer_action":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let idStr = params["layer_id"] as? String, let lid = UUID(uuidString: idStr),
                  doc.state.layers.contains(where: { $0.id == lid }),
                  let action = params["action"] as? String else {
                done(.failure(IPCError(code: -32602, message: "Invalid 'layer_id' or 'action'"))); return
            }
            switch action {
            case "delete": doc.deleteLayer(lid)
            case "duplicate": doc.duplicateLayer(lid)
            case "move_up": doc.moveLayer(lid, up: true)
            case "move_down": doc.moveLayer(lid, up: false)
            case "select":
                withAnimation(.spring(response: 0.4, dampingFraction: 0.86)) { doc.selectedLayerID = lid }
            default:
                done(.failure(IPCError(code: -32602, message: "Unknown layer action '\(action)'"))); return
            }
            done(.success(["ok": true, "layers_count": doc.state.layers.count]))

        case "list_luts":
            let list = LutLibrary.shared.refresh()
            let items: [[String: Any]] = list.map { e in
                [
                    "id": e.id,
                    "name": e.name,
                    "size": e.size,
                    "file_name": e.fileName,
                    "is_favorite": e.isFavorite,
                    "path": userLutPath(e.id)
                ]
            }
            done(.success(["luts": items]))

        case "apply_preset":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            if params["lut_id"] is String || params["lut_name"] is String {
                let list = LutLibrary.shared.ensureLoaded()
                let entry: UserLutEntry?
                if let lid = params["lut_id"] as? String {
                    entry = list.first(where: { $0.id == lid })
                } else if let lname = params["lut_name"] as? String {
                    entry = list.first(where: { $0.name.lowercased() == lname.lowercased() })
                } else {
                    entry = nil
                }
                guard let found = entry else {
                    done(.failure(IPCError(code: -32004, message: "Film LUT not found in library"))); return
                }
                let mode: UserLutApplyMode = (params["reset_all"] as? Bool) == true ? .resetAll : .layer
                doc.applyUserLut(found, mode: mode)
                done(.success([
                    "lut_id": found.id,
                    "name": found.name,
                    "state": Self.toDict(doc.state) ?? [:]
                ]))
            } else if let key = params["preset_key"] as? String,
               let preset = BuiltInPreset.all.first(where: { $0.key == key }) {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.84)) {
                    doc.applyBuiltInPreset(preset)
                }
                doc.showToast("AI · \(L("套用风格", "Applied")) 「\(preset.name)」")
                done(.success(["preset": preset.key, "state": Self.toDict(doc.state) ?? [:]]))
            } else if let path = params["preset_path"] as? String {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                guard let data = try? Data(contentsOf: url),
                      let s = try? JSONDecoder().decode(EditState.self, from: data) else {
                    done(.failure(IPCError(code: -32002, message: "Failed to load preset JSON"))); return
                }
                doc.applyEditState(s, triggerSweep: true)
                doc.showToast("AI · \(L("已套用预设", "Preset applied"))")
                done(.success(["preset_path": url.path, "state": Self.toDict(doc.state) ?? [:]]))
            } else {
                done(.failure(IPCError(code: -32602, message: "Specify 'preset_key', 'preset_path', 'lut_id', or 'lut_name'")))
            }

        case "sync_adjustments":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            if let targets = params["target_session_ids"] as? [String] {
                for t in targets {
                    if let uuid = UUID(uuidString: t) { doc.applyCurrent(to: uuid) }
                }
                done(.success(["synced": targets.count]))
            } else {
                doc.applyCurrentToAll()
                done(.success(["synced": max(0, doc.filmstrip.count - 1)]))
            }

        case "undo":
            guard doc.canUndo else {
                done(.failure(IPCError(code: -32005, message: "Nothing to undo"))); return
            }
            doc.undo()
            doc.showToast("AI · \(L("撤销", "Undo"))")
            done(.success(["can_undo": doc.canUndo, "can_redo": doc.canRedo]))

        case "redo":
            guard doc.canRedo else {
                done(.failure(IPCError(code: -32005, message: "Nothing to redo"))); return
            }
            doc.redo()
            doc.showToast("AI · \(L("重做", "Redo"))")
            done(.success(["can_undo": doc.canUndo, "can_redo": doc.canRedo]))

        case "set_view":
            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                if let mode = params["compare_mode"] as? String {
                    doc.compareMode = (mode == "split") ? .split : .off
                }
                if let pos = params["split_position"] as? Double {
                    doc.splitPosition = min(max(pos, 0.02), 0.98)
                }
                if let orig = params["show_original"] as? Bool {
                    doc.showOriginal = orig
                }
                if let showInsp = params["show_inspector"] as? Bool {
                    doc.showInspector = showInsp
                }
                if let zStr = params["zoom"] as? String {
                    if zStr == "fit" { doc.zoomToFit() }
                    else if zStr == "100%" || zStr == "actual" {
                        doc.setZoom(max(1 / max(doc.fitScale, 0.0001), 2))
                    }
                } else if let zNum = params["zoom"] as? Double {
                    doc.setZoom(zNum)
                }
            }
            done(.success([
                "compare_mode": doc.compareMode.rawValue,
                "split_position": doc.splitPosition,
                "show_original": doc.showOriginal,
                "zoom": doc.zoom
            ]))

        case "get_image_analysis":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            let useOriginal = (params["source"] as? String) == "original"
            let targetCG = useOriginal ? doc.originalImage : (doc.previewImage ?? doc.originalImage)
            doc.currentColorStats { stats in
                var res: [String: Any] = [
                    "file_name": doc.fileName,
                    "source": useOriginal ? "original" : "preview",
                    "width": Int(doc.imageSize.width),
                    "height": Int(doc.imageSize.height)
                ]
                if let cg = targetCG {
                    let hist = useOriginal ? doc.engine.histogram(of: cg) : (doc.histogram ?? doc.engine.histogram(of: cg))
                    res["clip_low_ratio"] = hist.clipLow
                    res["clip_high_ratio"] = hist.clipHigh
                    res["histogram_luma_16bins"] = Self.downsample16(hist.luma)
                    res["histogram_red_16bins"] = Self.downsample16(hist.red)
                    res["histogram_green_16bins"] = Self.downsample16(hist.green)
                    res["histogram_blue_16bins"] = Self.downsample16(hist.blue)
                    let detail = Self.computeTonalAndColorZones(doc.engine, cg: cg, lumaCounts: hist.lumaCounts)
                    for (k, v) in detail { res[k] = v }
                }
                if let st = stats, !useOriginal {
                    res["ycbcr_mean"] = st.mean
                    res["ycbcr_std"] = st.std
                }
                done(.success(res))
            }

        case "sample_color":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let x = params["x"] as? Double, let y = params["y"] as? Double else {
                done(.failure(IPCError(code: -32602, message: "Missing 'x' and 'y' in 0...1"))); return
            }
            let src = (params["source"] as? String == "original") ? doc.originalImage : doc.previewImage
            guard let cg = src else {
                done(.failure(IPCError(code: -32003, message: "Image not rendered yet"))); return
            }
            let c = doc.engine.sampleColor(cg, at: CGPoint(x: x, y: y))
            done(.success(["r": c.r, "g": c.g, "b": c.b, "hex": c.hexString]))

        case "auto_white_balance":
            guard doc.hasImage, let orig = doc.originalImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let x = params["x"] as? Double, let y = params["y"] as? Double else {
                done(.failure(IPCError(code: -32602, message: "Missing 'x' and 'y' in 0...1"))); return
            }
            let c = doc.engine.sampleColor(orig, at: CGPoint(x: x, y: y))
            let wb = EditDocument.neutralizingWhiteBalance(for: c)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                doc.selectedLayerID = nil
                doc.activeBasicTab = 1
                doc.state.basic.temperature = wb.0
                doc.state.basic.tint = wb.1
            }
            doc.showToast("AI · \(L("白平衡校准", "White Balance")) (\(Int(wb.0)), \(Int(wb.1)))")
            done(.success(["temperature": wb.0, "tint": wb.1, "sampled_hex": c.hexString]))

        case "render_preview":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            let maxSide = (params["max_side"] as? Double).map { CGFloat($0) } ?? 1024
            let outPath = params["output_path"] as? String
            doc.renderPreviewJPEG(maxSide: maxSide) { result in
                guard let res = result else {
                    done(.failure(IPCError(code: -32002, message: "Failed to render preview"))); return
                }
                var dict: [String: Any] = [
                    "width": res.width,
                    "height": res.height,
                    "mime_type": "image/jpeg",
                    "base64": res.data.base64EncodedString()
                ]
                if let p = outPath {
                    let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
                    try? res.data.write(to: url)
                    dict["output_path"] = url.path
                }
                done(.success(dict))
            }

        case "export_photo":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let outPath = params["output_path"] as? String else {
                done(.failure(IPCError(code: -32602, message: "Missing 'output_path'"))); return
            }
            let fmtStr = (params["format"] as? String ?? "jpeg").uppercased()
            let format = RenderEngine.ExportFormat(rawValue: fmtStr) ?? .jpeg
            let quality = (params["quality"] as? Double) ?? 0.92
            let maxSide = (params["max_side"] as? Double).map { CGFloat($0) }
            let exifFrame = params["exif_frame"] as? Bool ?? false
            let url = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            doc.exportToURL(url, format: format, quality: quality, maxSide: maxSide, includeExifFrame: exifFrame) { res in
                switch res {
                case .success(let u): done(.success(["output_path": u.path, "format": format.rawValue]))
                case .failure(let e): done(.failure(IPCError(code: -32002, message: e.localizedDescription)))
                }
            }

        case "set_crop":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.84)) {
                doc.selectedLayerID = nil
                doc.activeBasicTab = 5
                if (params["reset"] as? Bool) == true {
                    doc.state.crop = CropSettings()
                } else {
                    if let x = params["x"] as? Double { doc.state.crop.x = max(0, min(0.95, x)) }
                    if let y = params["y"] as? Double { doc.state.crop.y = max(0, min(0.95, y)) }
                    if let w = params["width"] as? Double { doc.state.crop.width = max(0.05, min(1 - doc.state.crop.x, w)) }
                    if let h = params["height"] as? Double { doc.state.crop.height = max(0.05, min(1 - doc.state.crop.y, h)) }
                    if let s = params["straighten"] as? Double { doc.state.crop.straighten = max(-45, min(45, s)) }
                    if let qt = params["quarter_turns"] as? Int { doc.state.crop.quarterTurns = ((qt % 4) + 4) % 4 }
                    if let fh = params["flip_h"] as? Bool { doc.state.crop.flipH = fh }
                    if let fv = params["flip_v"] as? Bool { doc.state.crop.flipV = fv }
                    if let pv = params["perspective_v"] as? Double { doc.state.crop.perspectiveV = max(-45, min(45, pv)) }
                    if let ph = params["perspective_h"] as? Double { doc.state.crop.perspectiveH = max(-45, min(45, ph)) }
                }
            }
            doc.showToast("AI · \(L("裁剪与旋转", "Crop & Straighten"))")
            done(.success(["crop": Self.toDict(doc.state.crop) ?? [:]]))

        case "batch_export":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let outDir = params["output_dir"] as? String else {
                done(.failure(IPCError(code: -32602, message: "Missing 'output_dir'"))); return
            }
            let fmtStr = (params["format"] as? String ?? "jpeg").uppercased()
            let format = RenderEngine.ExportFormat(rawValue: fmtStr) ?? .jpeg
            let quality = (params["quality"] as? Double) ?? 0.92
            let maxSide = (params["max_side"] as? Double).map { CGFloat($0) }
            let exifFrame = params["exif_frame"] as? Bool ?? false
            let dirURL = URL(fileURLWithPath: (outDir as NSString).expandingTildeInPath, isDirectory: true)
            doc.exportAllToDirectory(dirURL, format: format, quality: quality, maxSide: maxSide, includeExifFrame: exifFrame) { res in
                switch res {
                case .success(let urls):
                    done(.success(["output_dir": dirURL.path, "count": urls.count, "files": urls.map { $0.path }]))
                case .failure(let e):
                    done(.failure(IPCError(code: -32002, message: e.localizedDescription)))
                }
            }

        case "export_lut":
            guard doc.hasImage else {
                done(.failure(IPCError(code: -32003, message: "No photo open"))); return
            }
            guard let outPath = params["output_path"] as? String else {
                done(.failure(IPCError(code: -32602, message: "Missing 'output_path'"))); return
            }
            let size = (params["size"] as? Int) ?? 33
            let url = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            doc.exportLUTToURL(url, size: size) { res in
                switch res {
                case .success(let u): done(.success(["output_path": u.path, "size": size]))
                case .failure(let e): done(.failure(IPCError(code: -32002, message: e.localizedDescription)))
                }
            }

        default:
            done(.failure(IPCError(code: -32601, message: "Unknown method '\(method)'")))
        }
    }

    // MARK: - 辅助方法

    private static func basicTab(forKeys keys: [String]) -> Int? {
        for k in keys {
            switch k {
            case "exposure", "contrast", "highlights", "shadows", "whites", "blacks": return 0
            case "temperature", "tint", "vibrance", "saturation": return 1
            case "texture", "clarity", "dehaze", "sharpen", "noiseReduction": return 2
            case "vignette", "grain", "grainSize", "halation", "bloom": return 3
            case "shadowTint", "redHue", "redSaturation", "greenHue", "greenSaturation", "blueHue", "blueSaturation": return 4
            default: continue
            }
        }
        return nil
    }

    private static func toDict<T: Encodable>(_ value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private static func mergeJSON(base: Any, patch: Any) -> Any {
        guard let bDict = base as? [String: Any], let pDict = patch as? [String: Any] else {
            return patch
        }
        var out = bDict
        for (k, v) in pDict {
            if let existing = out[k], existing is [String: Any], v is [String: Any] {
                out[k] = mergeJSON(base: existing, patch: v)
            } else {
                out[k] = v
            }
        }
        return out
    }

    /// 支持两种传入方式：直接传子结构字段（如 {"rgb": [...]}），或传带 key 的字典（如 {"curves": {"rgb": [...]}}）
    private static func decodeMergedLayerParams(base: LayerParams, kind: LayerKind, patch: [String: Any]) -> LayerParams? {
        guard var baseDict = toDict(base) else { return nil }
        let key = kind.rawValue
        let normalizedPatch: [String: Any]
        if patch[key] != nil {
            normalizedPatch = patch
        } else if baseDict[key] != nil {
            normalizedPatch = [key: patch]
        } else {
            normalizedPatch = patch
        }
        let merged = mergeJSON(base: baseDict, patch: normalizedPatch)
        guard let data = try? JSONSerialization.data(withJSONObject: merged),
              let decoded = try? JSONDecoder().decode(LayerParams.self, from: data) else {
            return nil
        }
        baseDict.removeAll()
        return decoded
    }

    private static func downsample16(_ arr: [Double]) -> [Double] {
        guard arr.count >= 256 else { return arr }
        return (0..<16).map { i in
            let slice = arr[(i * 16)..<((i + 1) * 16)]
            let avg = slice.reduce(0, +) / 16.0
            return (avg * 1000).rounded() / 1000
        }
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }

    /// 计算暗部/中间调/高光分区统计、暗部细节留存率、RGB 均值与色偏倾向
    private static func computeTonalAndColorZones(_ engine: RenderEngine, cg: CGImage, lumaCounts: [Double]) -> [String: Any] {
        let (px, w, h) = engine.pixels(of: cg, maxSide: 256)
        let total = max(1, w * h)
        var sCount = 0, mCount = 0, hCount = 0, nearBlack = 0, nearWhite = 0
        var sRGB = [0.0, 0.0, 0.0], mRGB = [0.0, 0.0, 0.0], hRGB = [0.0, 0.0, 0.0], allRGB = [0.0, 0.0, 0.0]
        var sLuma = 0.0, mLuma = 0.0, hLuma = 0.0, satSum = 0.0

        for i in 0..<total {
            let r = Double(px[i * 4]) / 255.0
            let g = Double(px[i * 4 + 1]) / 255.0
            let b = Double(px[i * 4 + 2]) / 255.0
            let y = 0.299 * r + 0.587 * g + 0.114 * b
            let mx = max(r, max(g, b)), mn = min(r, min(g, b))
            satSum += mx > 1e-4 ? (mx - mn) / mx : 0
            allRGB[0] += r; allRGB[1] += g; allRGB[2] += b
            if y < 0.05 { nearBlack += 1 }
            if y > 0.95 { nearWhite += 1 }
            if y < 0.25 {
                sCount += 1; sLuma += y
                sRGB[0] += r; sRGB[1] += g; sRGB[2] += b
            } else if y <= 0.75 {
                mCount += 1; mLuma += y
                mRGB[0] += r; mRGB[1] += g; mRGB[2] += b
            } else {
                hCount += 1; hLuma += y
                hRGB[0] += r; hRGB[1] += g; hRGB[2] += b
            }
        }

        func zoneDict(_ count: Int, _ lumaSum: Double, _ rgbSum: [Double]) -> [String: Any] {
            let d = Double(max(1, count))
            return [
                "ratio": round3(Double(count) / Double(total)),
                "mean_luma": count > 0 ? round3(lumaSum / d) : 0,
                "mean_rgb": count > 0 ? rgbSum.map { round3($0 / d) } : [0, 0, 0]
            ]
        }

        let meanRGB = allRGB.map { round3($0 / Double(total)) }
        let warmCool = meanRGB[0] - meanRGB[2]
        let greenTint = meanRGB[1] - (meanRGB[0] + meanRGB[2]) * 0.5
        var cast = "neutral"
        if abs(warmCool) > 0.035 { cast = warmCool > 0 ? "warm" : "cool" }
        else if abs(greenTint) > 0.025 { cast = greenTint > 0 ? "greenish" : "magenta" }

        let lumaTotal = max(1.0, lumaCounts.reduce(0, +))
        func percentile(_ p: Double) -> Double {
            var acc = 0.0
            let target = p * lumaTotal
            for (idx, c) in lumaCounts.enumerated() {
                acc += c
                if acc >= target { return round3(Double(idx) / 255.0) }
            }
            return 1.0
        }
        let p05 = percentile(0.05), p95 = percentile(0.95)
        return [
            "rgb_mean": meanRGB,
            "saturation_mean": round3(satSum / Double(total)),
            "color_cast_hint": cast,
            "near_black_ratio": round3(Double(nearBlack) / Double(total)),
            "near_white_ratio": round3(Double(nearWhite) / Double(total)),
            "luma_p05": p05,
            "luma_p95": p95,
            "contrast_spread": round3(p95 - p05),
            "shadows": zoneDict(sCount, sLuma, sRGB),
            "midtones": zoneDict(mCount, mLuma, mRGB),
            "highlights": zoneDict(hCount, hLuma, hRGB)
        ]
    }

    private func encodeSuccess(id: Any?, result: Any) -> Data {
        var obj: [String: Any] = ["result": result]
        if let id = id { obj["id"] = id }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"error\":{\"code\":-32603,\"message\":\"Encode error\"}}".utf8)
    }

    private func encodeError(id: Any?, code: Int, message: String) -> Data {
        var obj: [String: Any] = ["error": ["code": code, "message": message]]
        if let id = id { obj["id"] = id }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"error\":{\"code\":-32603,\"message\":\"Encode error\"}}".utf8)
    }
}
