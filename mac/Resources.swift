import AppKit
import AVFoundation
import AVKit
import CryptoKit
import UniformTypeIdentifiers

/// The provider never receives a URL. Detect replacement and in-place changes before reuse.
struct LocalAsset: Equatable {
    let url: URL
    let digest: Data
    let id: String
    static func read(_ url: URL) async throws -> LocalAsset {
        guard url.isFileURL else { throw Problem("assetExport") }
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let size = attrs.fileSize,
              size > 0, size <= 8_589_934_592 else { throw Problem("assetExport") }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256(), length = 0
        while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation(); length += bytes.count
            guard length <= size else { throw Problem("assetExport") }
            hash.update(data: bytes)
        }
        guard length == size else { throw Problem("assetExport") }
        return LocalAsset(url: url, digest: Data(hash.finalize()), id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
    }
    func validate() async throws {
        guard try await Self.read(url).digest == digest else { throw Problem("assetVersion") }
    }
}

struct MediaEdit: Equatable {
    let source: LocalAsset
    let duration: Double, tracks: Int
    var start: Double, end: Double
    var gains: [Int: Double] = [:]
    static func inspect(_ file: LocalAsset) async throws -> MediaEdit {
        let movie = AVURLAsset(url: file.url)
        let seconds = try await movie.load(.duration).seconds
        let video = try await movie.loadTracks(withMediaType: .video)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        guard seconds.isFinite, (0.001...86400).contains(seconds), !video.isEmpty, audio.count <= 32,
              try await movie.load(.isPlayable) else { throw Problem("assetExport") }
        return MediaEdit(source: file, duration: seconds, tracks: audio.count, start: 0, end: seconds)
    }
    func export(to url: URL) async throws -> LocalAsset {
        try await source.validate()
        let movie = AVURLAsset(url: source.url)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        guard audio.count == tracks, let session = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else { throw Problem("assetExport") }
        session.outputURL = url; session.outputFileType = .mp4
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                                        end: CMTime(seconds: end, preferredTimescale: 60000))
        if !gains.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audio.enumerated().map { index, track in
                let p = AVMutableAudioMixInputParameters(track: track)
                p.setVolume(Float(pow(10.0, (gains[index + 1] ?? 0) / 20.0)), at: .zero)
                return p
            }
            session.audioMix = mix
        }
        try Task.checkCancellation()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { done.resume() }
                if Task.isCancelled { session.cancelExport() }
            }
        }, onCancel: { session.cancelExport() })
        try Task.checkCancellation()
        guard session.status == .completed else { throw Problem("assetExport") }
        let output = try await LocalAsset.read(url)
        let check = try await MediaEdit.inspect(output)
        guard abs(check.duration - (end - start)) <= 0.15, tracks == 0 || check.tracks > 0 else { throw Problem("assetExport") }
        try await source.validate()
        return output
    }
}

struct Draft: Equatable {
    var scene = Artwork()
    var text = ""
    var media: MediaEdit?

    private static func validText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.unicodeScalars.count <= 6000 && value.unicodeScalars.allSatisfy { scalar in
            if scalar.value == 10 { return true }
            switch scalar.properties.generalCategory {
            case .control, .format, .unassigned, .privateUse, .surrogate, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
    }
    func revisedText(_ action: String, _ data: Packet) throws -> String {
        if action == "text_replace", let value = data["text"] as? String, Self.validText(value) { return value }
        guard action == "text_patch", let original = data["original"] as? String,
              let replacement = data["replacement"] as? String, Self.validText(original),
              replacement.isEmpty || Self.validText(replacement) else { throw Problem("bad_tool") }
        // Opposite search directions also detect overlapping matches.
        guard let first = text.range(of: original, options: .literal),
              let last = text.range(of: original, options: [.literal, .backwards]), first == last,
              text[first].utf8.elementsEqual(original.utf8),
              text.indices.contains(first.lowerBound), first.upperBound == text.endIndex || text.indices.contains(first.upperBound)
        else { throw Problem("assetVersion") }
        let revised = text.replacingCharacters(in: first, with: replacement)
        guard Self.validText(revised), revised != text else { throw Problem("assetVersion") }
        return revised
    }
    func excerpt(_ data: Packet) throws -> Packet {
        guard let offset = Spot.integer(data["offset"]), let length = Spot.integer(data["length"]),
              (1...1200).contains(length), offset >= 0, offset <= text.unicodeScalars.count - length else { throw Problem("bad_tool") }
        let scalars = text.unicodeScalars
        let start = scalars.index(scalars.startIndex, offsetBy: offset)
        let end = scalars.index(start, offsetBy: length)
        return ["offset": offset, "length": length, "text": String(scalars[start..<end])]
    }
}

/// History is bounded, in memory and session-local. Undo never resurrects a file grant.
struct RevisionStore {
    private(set) var draft = Draft()
    private(set) var version = 0
    private var past: [Draft] = [], future: [Draft] = []
    private(set) var files: [String: LocalAsset] = [:]
    mutating func edit(_ next: Draft, at base: Int) throws {
        guard base == version, next != draft else { throw Problem("assetVersion") }
        past.append(draft); if past.count > 20 { past.removeFirst() }
        future.removeAll(); advance(to: next)
    }
    mutating func move(undo: Bool, at base: Int) throws {
        guard base == version else { throw Problem("assetVersion") }
        if undo {
            guard let older = past.popLast() else { throw Problem("assetVersion") }
            future.append(draft); advance(to: older)
        } else {
            guard let newer = future.popLast() else { throw Problem("assetVersion") }
            past.append(draft); advance(to: newer)
        }
    }
    // One ordering clock for mutations, separate validity for each output.
    // Never store export grants in the undo stack.
    private mutating func advance(to next: Draft) {
        if next.scene != draft.scene { files["scene"] = nil }
        if !next.text.utf8.elementsEqual(draft.text.utf8) { files["text"] = nil }
        if next.media != draft.media { files["media"] = nil }
        draft = next; version += 1
    }
    func contains(_ kind: String) -> Bool {
        switch kind {
        case "scene": return !draft.scene.shapes.isEmpty
        case "text": return !draft.text.isEmpty
        case "media": return draft.media != nil
        default: return false
        }
    }
    mutating func register(_ file: LocalAsset, as kind: String, at base: Int) throws {
        guard base == version, contains(kind) else { throw Problem("assetVersion") }
        files[kind] = file
    }
    func resolve(_ kind: String, artifact: Any?) throws -> LocalAsset {
        guard let id = artifact as? String, let file = files[kind], file.id == id else { throw Problem("assetVersion") }
        return file
    }
    // Metadata only. Registered file IDs do not attest that the bytes still match.
    var snapshot: Packet {
        var result: Packet = ["assets": ["scene", "text", "media"].filter { contains($0) },
                              "exports": files.mapValues { $0.id }, "undo": !past.isEmpty, "redo": !future.isEmpty]
        if contains("scene") { result["sceneCount"] = draft.scene.shapes.count }
        if contains("text") { result["textLength"] = draft.text.unicodeScalars.count }
        if let media = draft.media {
            let gains = (0..<media.tracks).map { media.gains[$0 + 1] ?? 0 }
            let metadata: Packet = ["duration": media.duration, "start": media.start, "end": media.end, "gains": gains]
            result["media"] = metadata
        }
        return result
    }
}

@MainActor final class ResourceWorkspace {
    private var store = RevisionStore()
    var version: Int { store.version }
    private var panel: NSOpenPanel?
    private var preview: FloatingPanel?
    var visible: Bool { preview != nil || anchor != nil }
    private var player: AVPlayer?
    private var picker: NSSharingServicePicker?
    private var anchor: FloatingPanel?
    private var sessionID = UUID()
    private var folder: URL?
    func cancelPending() { panel?.cancel(nil); panel = nil }
    func hide() {
        player?.pause(); player = nil; preview?.orderOut(nil); preview = nil
        anchor?.orderOut(nil); anchor = nil; picker = nil
    }
    func reset() {
        cancelPending(); hide(); store = RevisionStore(); folder = nil; sessionID = UUID()
    }
    static let automatic: Set<String> = ["asset_status", "scene_list", "scene_patch", "text_replace", "text_patch", "asset_undo", "asset_redo", "media_range", "audio_level"]
    static let titles = ["asset_status": "检查作品状态", "scene_patch": "编辑画布", "text_replace": "更新纯文本草稿", "asset_undo": "撤销编辑",
        "scene_list": "查看画布对象", "text_read": "发送草稿片段给当前模型？", "text_patch": "局部修改草稿",
        "asset_redo": "重做编辑", "media_select": "选择本机视频", "media_range": "设置媒体区间", "audio_level": "调整音轨",
        "asset_preview": "预览作品", "asset_export": "导出新文件", "desktop_background": "更换主屏背景", "share_options": "打开分享选项"]
    private static let kinds = ["scene": "画布", "text": "文本", "media": "视频"]
    private static func number(_ raw: Any?) throws -> Double {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw Problem("bad_tool") }
        return n.doubleValue
    }
    func review(_ action: String, _ data: Packet) throws -> String {
        guard let base = Spot.integer(data["version"]), base == version else { throw Problem("assetVersion") }
        let fields = Set(data.keys).subtracting(["version"])
        let info = "本机工作区 · 第 \(base) 版\n"
        switch action {
        case "scene_patch" where fields == ["shapes"]:
            guard let rows = data["shapes"] as? [Packet] else { throw Problem("bad_tool") }
            _ = try store.draft.scene.applying(rows)
            return info + "修改 \(rows.count) 个图形对象，不修改桌面内容。"
        case "scene_list" where fields == ["offset"]:
            _ = try store.draft.scene.page(offset: Spot.integer(data["offset"]) ?? -1)
            return info + "只读取对象标识、位置和样式，不含文字。"
        case "text_read" where fields == ["offset", "length"]:
            _ = try store.draft.excerpt(data)
            guard let start = Spot.integer(data["offset"]), let length = Spot.integer(data["length"]) else { throw Problem("bad_tool") }
            return info + "将第 \(start + 1)–\(start + length) 个 Unicode 码点的原文发送给当前对话模型。可能含私人信息。"
        case "text_replace" where fields == ["text"], "text_patch" where fields == ["original", "replacement"]:
            let text = try store.draft.revisedText(action, data)
            return info + "更新会话内草稿（\(text.count) 字），不改动其他应用。"
        case "media_select" where fields.isEmpty: return info + "由你选择本机视频。只返回时长和音轨数。"
        case "media_range" where fields == ["start", "end"]:
            let a = try Self.number(data["start"]), b = try Self.number(data["end"])
            guard let media = store.draft.media, a >= 0, a < b, b <= media.duration else { throw Problem("bad_tool") }
            return info + "使用原片 \(a)–\(b) 秒区间，保留原文件。"
        case "audio_level" where fields == ["track", "gainDB"]:
            let gain = try Self.number(data["gainDB"])
            guard let media = store.draft.media, let track = Spot.integer(data["track"]), track > 0, track <= media.tracks,
                  (-60...0).contains(gain) else { throw Problem("bad_tool") }
            return info + "音轨 \(track) · \(gain) dB，保留原文件。"
        case "asset_undo" where fields.isEmpty, "asset_redo" where fields.isEmpty: return info + "只调整草稿，不更改已导出的文件。"
        case "asset_status" where fields.isEmpty: return info + "只读作品状态，不包含文件路径或正文。"
        case "desktop_background" where fields == ["artifact"]:
            let file = try store.resolve("scene", artifact: data["artifact"])
            return info + "将主屏壁纸改为 \(file.url.lastPathComponent)"
        case "asset_preview", "asset_export", "share_options":
            guard let kind = data["asset"] as? String, let title = Self.kinds[kind], store.contains(kind) else { throw Problem("assetVersion") }
            if action == "share_options" || (action == "asset_preview" && kind == "media") {
                guard fields == ["asset", "artifact"] else { throw Problem("bad_tool") }
                let file = try store.resolve(kind, artifact: data["artifact"])
                let effect = action == "share_options" ? "请自行检查附件、选择收件人和发送。" : "仅在本机请求播放。"
                return info + "\(title) · \(file.url.lastPathComponent)\n" + effect
            }
            guard fields == ["asset"] else { throw Problem("bad_tool") }
            return info + title + (action == "asset_export" ? " · 存入下载目录下的新文件，不覆盖。" : " · 仅在本机显示。")
        default: throw Problem("bad_tool")
        }
    }
    private func choose() async throws -> URL {
        let sheet = NSOpenPanel(); sheet.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        sheet.canChooseDirectories = false; sheet.allowsMultipleSelection = false
        panel = sheet
        let response = await withCheckedContinuation { (done: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            sheet.begin { done.resume(returning: $0) }
        }
        guard panel === sheet else { throw CancellationError() }
        panel = nil
        guard response == .OK, let url = sheet.url else { throw Problem("cancelled") }
        return url
    }
    private func destination(_ kind: String, version: Int) throws -> URL {
        let fm = FileManager.default
        if folder == nil {
            let downloads = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let dir = downloads.appendingPathComponent("Qura-" + sessionID.uuidString, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]); folder = dir
        }
        guard let folder, try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw Problem("assetExport") }
        let ext = kind == "media" ? "mp4" : (kind == "scene" ? "png" : "txt")
        return folder.appendingPathComponent("\(kind)-v\(version)-\(UUID().uuidString.prefix(8)).\(ext)")
    }
    private func render(_ kind: String, map: DisplayMap) async throws -> LocalAsset {
        let draft = store.draft
        let url = try destination(kind, version: version)
        if kind == "media" {
            guard let media = draft.media else { throw Problem("assetVersion") }
            return try await media.export(to: url)
        }
        let data: Data
        if kind == "scene" {
            let (w, h) = map.size(detail: true)
            data = try draft.scene.png(size: CGSize(width: CGFloat(w), height: CGFloat(h)))
        } else {
            guard !draft.text.isEmpty else { throw Problem("assetVersion") }
            data = Data(draft.text.utf8)
        }
        try Task.checkCancellation(); try data.write(to: url, options: .withoutOverwriting)
        let file = try await LocalAsset.read(url)
        guard file.digest == Data(SHA256.hash(data: data)) else { throw Problem("assetExport") }
        return file
    }
    private func display(_ kind: String, map: DisplayMap) throws {
        let rect = kind == "scene" ? map.cocoa : map.visible.insetBy(dx: map.visible.width * 0.18, dy: map.visible.height * 0.2)
        let window = FloatingPanel(size: rect.size, interactive: kind != "scene")
        window.level = .floating; window.setFrame(rect, display: true)
        let box = CGRect(origin: .zero, size: rect.size)
        switch kind {
        case "scene":
            guard !store.draft.scene.shapes.isEmpty else { throw Problem("assetVersion") }
            let canvas = ArtworkView(frame: box); canvas.scene = store.draft.scene; window.contentView = canvas
        case "text":
            guard !store.draft.text.isEmpty else { throw Problem("assetVersion") }
            let scroll = NSScrollView(frame: box); scroll.hasVerticalScroller = true
            let text = NSTextView(frame: box); text.isEditable = false; text.string = store.draft.text
            text.font = .systemFont(ofSize: 18); text.textContainerInset = NSSize(width: 20, height: 20)
            text.isVerticallyResizable = true; text.textContainer?.widthTracksTextView = true
            scroll.documentView = text; window.contentView = scroll
        default:
            guard let file = store.files[kind] else { throw Problem("assetVersion") }
            let view = AVPlayerView(frame: box); let p = AVPlayer(url: file.url)
            player = p; view.player = p; window.contentView = view; p.play()
        }
        preview = window; window.orderFrontRegardless()
    }
    func perform(_ action: String, _ data: Packet, map: DisplayMap, check: () throws -> Void,
                 choosing: (Bool) throws -> Void, dispatch: () -> Void) async throws -> (Packet, ActivityEvent.Stage, String) {
        try check(); _ = try review(action, data)
        let base = version, stamp = sessionID
        func current() throws {
            try check()
            guard sessionID == stamp, version == base else { throw Problem("assetVersion") }
        }
        let kind = data["asset"] as? String ?? "scene"
        var next = store.draft
        var evidence: Packet = ["observation": "edited"]
        var stage = ActivityEvent.Stage.edited, note = "已更新本机草稿"
        switch action {
        case "asset_status":
            evidence = ["observation": "inspected", "state": store.snapshot]
            stage = .inspected; note = "已读取本机作品状态"
        case "scene_list":
            let page = try store.draft.scene.page(offset: Spot.integer(data["offset"]) ?? -1)
            evidence = ["observation": "listed", "page": page]
            stage = .inspected; note = "已读取画布对象信息"
        case "text_read":
            evidence = ["observation": "excerpt", "excerpt": try store.draft.excerpt(data)]
            stage = .inspected; note = "已提取获准的草稿片段"
        case "asset_undo", "asset_redo":
            try store.move(undo: action == "asset_undo", at: base); hide()
        case "asset_export":
            dispatch()
            let file = try await render(kind, map: map)
            try current(); try store.register(file, as: kind, at: base)
            evidence = ["observation": "file_verified", "artifact": file.id]; stage = .exported
            note = "下载/\(file.url.deletingLastPathComponent().lastPathComponent)/\(file.url.lastPathComponent)"
        case "asset_preview":
            if kind == "media" {
                let file = try store.resolve(kind, artifact: data["artifact"])
                try await file.validate(); try current()
                _ = try store.resolve(kind, artifact: file.id)
            }
            hide(); try display(kind, map: map)
            evidence = ["observation": "presented"]; stage = .presented; note = "已请求预览，可从菜单收起"
        case "desktop_background", "share_options":
            let file = try store.resolve(kind, artifact: data["artifact"])
            try await file.validate(); try current()
            _ = try store.resolve(kind, artifact: file.id)
            if action == "desktop_background" {
                guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == map.id }) else { throw Problem("display") }
                dispatch(); try NSWorkspace.shared.setDesktopImageURL(file.url, for: screen, options: [:])
                guard NSWorkspace.shared.desktopImageURL(for: screen)?.standardizedFileURL == file.url.standardizedFileURL else { throw Problem("assetExport") }
                evidence = ["observation": "background_verified"]; stage = .background; note = "已核对主屏背景"
            } else {
                let host = FloatingPanel(size: NSSize(width: 2, height: 2), interactive: false)
                host.setFrameOrigin(CGPoint(x: map.visible.midX, y: map.visible.midY)); host.orderFrontRegardless()
                guard let view = host.contentView else { throw Problem("assetExport") }
                anchor = host; let options = NSSharingServicePicker(items: [file.url]); picker = options
                dispatch(); options.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
                evidence = ["observation": "picker_requested"]; stage = .sharing; note = "请自行选择收件人并核对附件，未代发"
            }
        default:
            switch action {
            case "scene_patch": next.scene = try next.scene.applying(data["shapes"] as? [Packet] ?? [])
            case "text_replace", "text_patch": next.text = try next.revisedText(action, data)
            case "media_select":
                try choosing(true)
                let url = try await choose()
                try current(); try choosing(false)
                let file = try await LocalAsset.read(url)
                let media = try await MediaEdit.inspect(file); next.media = media
                evidence = ["observation": "selected", "tracks": media.tracks, "duration": media.duration]
            case "media_range": next.media?.start = try Self.number(data["start"]); next.media?.end = try Self.number(data["end"])
            case "audio_level":
                guard let index = Spot.integer(data["track"]) else { throw Problem("bad_tool") }
                next.media?.gains[index] = try Self.number(data["gainDB"])
            default: throw Problem("bad_tool")
            }
            try current(); try store.edit(next, at: base); hide()
        }
        evidence["version"] = version
        return (evidence, stage, note)
    }
}
