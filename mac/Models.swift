import Foundation
import Security

// Presets support legacy preferences. New model IDs require an explicit protocol.
enum LiveProtocol: String, Codable {
    case bidi, omni
    var acceptsText: Bool { self == .bidi }
    var requiresResponseID: Bool { self == .omni }
    // Committed audio buffers need fresh image input even on an unchanged desktop.
    var permitsFrameCoalescing: Bool { self == .bidi }
}

typealias Packet = [String: Any]

enum Models {
    static let google = ["gemini-live-1", "gemini-4-live"]
    static let ali = ["qwen3.8-omni-flash-realtime", "qwen3.5-omni-plus-realtime", "qwen3.5-omni-flash-realtime"]
    static let holo = ["holo4-35b-a3b", "holo4-27b", "holo3-1-35b-a3b"]
    static let vl = ["qwen3-vl-plus", "qwen3-vl-flash"]
    static let sharedEndpointPresets: Set<String> = ["qwen3.5-omni-plus-realtime", "qwen3.5-omni-flash-realtime"]
    static let regions = ["cn-beijing", "ap-southeast-1"]
}

struct Preferences: Codable, Equatable {
    var live = Models.google[0]
    var primary = "holo"
    var holo = Models.holo[0]
    var qwen = Models.vl[0]
    var region = Models.regions[0]
    var workspace = ""
    var sound = true
    var allowClick = false

    // Absent in v1 preferences. No implicit route for an unknown ID.
    var explicitProtocol: LiveProtocol?
    var liveProtocol: LiveProtocol { explicitProtocol ?? (Models.google.contains(live) ? .bidi : .omni) }
    var isGoogle: Bool { liveProtocol == .bidi }
    var requiresWorkspace: Bool {
        liveProtocol == .omni && !Models.sharedEndpointPresets.contains(live)
    }
    static func validModel(_ value: String) -> Bool {
        value.unicodeScalars.count <= 192 &&
        value.range(of: #"\A[\p{L}\p{N}_][\p{L}\p{N}_.:+@/-]*\z"#, options: .regularExpression) != nil &&
        !value.components(separatedBy: "/").contains(where: { ["", ".", ".."].contains($0) })
    }
    mutating func selectPreset(_ name: String) {
        explicitProtocol = nil; live = name
    }
    var primaryModel: String { primary == "holo" ? holo : qwen }
    var liveTitle: String { isGoogle ? "Gemini" : "通义千问" }
    var primaryTitle: String { primary == "holo" ? "Holo" : "Qwen VL" }
    var packet: Packet { groundingPacket(nil) }
    func groundingPacket(_ custom: VisualConnection?) -> Packet {
        let presets = [["model": holo, "format": "structured"], ["model": qwen, "format": "pair"]]
        let selected = custom?.profile ?? presets[primary == "holo" ? 0 : 1]
        // The comparison command always names the two presets in its own consent dialog.
        return ["type": "configure", "grounding": selected, "comparison": presets]
    }
    var valid: Bool {
        Self.validModel(live) && (explicitProtocol != nil || (Models.google + Models.ali).contains(live))
        && Models.holo.contains(holo) && Models.vl.contains(qwen)
        && ["holo", "qwen"].contains(primary) && Models.regions.contains(region)
    }
    static func configured(in defaults: UserDefaults = .standard) -> Preferences? {
        guard let data = defaults.data(forKey: "models.v1"),
              let p = try? JSONDecoder().decode(Self.self, from: data), p.valid else { return nil }
        return p
    }
    static func load(from defaults: UserDefaults = .standard) -> Preferences {
        if let existing = configured(in: defaults) { return existing }
        var p = Preferences()
        p.sound = defaults.object(forKey: "daily.sound") as? Bool ?? true
        p.allowClick = defaults.bool(forKey: "daily.actions")
        return p
    }
    // Changing subtitles before onboarding must not mark a service as connected.
    func saveDaily(in defaults: UserDefaults = .standard) {
        if var existing = Self.configured(in: defaults) {
            existing.sound = sound; existing.allowClick = allowClick
            if let data = try? JSONEncoder().encode(existing) { defaults.set(data, forKey: "models.v1") }
        } else {
            defaults.set(sound, forKey: "daily.sound")
            defaults.set(allowClick, forKey: "daily.actions")
        }
    }
    func save() {
        if valid { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "models.v1") }
    }
    func aliyunHost(requireSpace: Bool) throws -> String {
        guard Models.regions.contains(region) else { throw Problem("space") }
        // Both supported regions have workspace-bound endpoints. Never select
        // another region, and never use a shared endpoint when a space is required.
        if workspace.isEmpty && !requireSpace {
            return region == "cn-beijing" ? "dashscope.aliyuncs.com" : "dashscope-intl.aliyuncs.com"
        }
        let label = workspace.lowercased()
        guard !["workspaceid", "workspace-id"].contains(label),
              !label.hasPrefix("sk-"), !label.hasPrefix("aiza"),
              label.range(of: #"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#, options: .regularExpression) != nil
        else { throw Problem("space") }
        return "\(label).\(region).maas.aliyuncs.com"
    }
}

struct Problem: Error {
    let code: String
    init(_ code: String) { self.code = code }
    var label: String {
        switch code {
        case "hKey": return "请在设置 → 连接服务中补填 Holo 定位密钥"
        case "qKey": return "请在设置 → 连接服务中填写百炼密钥"
        case "gKey": return "请在设置 → 连接服务中填写 Gemini 密钥"
        case "keychain": return "钥匙串不可用，请检查访问权限"
        case "space": return "请核对百炼业务空间 ID 与地域"
        case "chatAddress": return "请核对模型名及服务根地址（含 /v1）。非本机须用 HTTPS，不可含参数。"
        case "invalidKey": return "请只填 Key 本身，不含空格或 Bearer"
        case "display": return "主屏或缩放发生变化，请重试"
        case "ambiguousControl": return "窗口中有多个同名控件，请说明具体位置。未执行操作。"
        case "control": return "无法复核该控件，未执行操作"
        case "menuItem": return "找不到可用的原生命令，请手动操作"
        case "key": return "按键不可用，未执行"
        case "notReady": return "Qura 还没准备好，请稍后再试或重新打开"
        case "cancelled": return "已取消"
        case "capture": return "未能采集主屏，请检查屏幕录制权限后重开"
        case "screenPermission": return "请允许屏幕录制，并按系统提示退出重开"
        case "microphone": return "请允许麦克风访问并检查输入设备"
        case "output": return "音频设备中断，请重新开始"
        case "ax": return "请到设置 → 隐私与权限中申请辅助功能"
        case "scope": return "请在主屏浏览器打开本地 HTML，只选网页内容"
        case "pageChanged": return "网页、窗口或遮挡已变化，已停止区域共享"
        case "field": return "请使用有标签、可编辑且为空的普通文本框或搜索框"
        case "windowChoice": return "请指定已运行应用中唯一的窗口标题片段，或手动选窗"
        case "appScope": return "应用不在已授权范围，请指定应用发起任务"
        case "missingApp": return "找不到应用，请核对应用名或在隐私与权限中指定应用"
        case "ambiguousApp": return "多个应用同名，请在隐私与权限中指定应用"
        case "outsideWindow": return "定位点超出目标窗口，未执行"
        case "fieldBusy": return "已有内容，未覆盖原文"
        case "assetVersion": return "作品版本已变化，请基于当前版本继续。"
        case "assetExport": return "导出结果未能核对，请检查保存位置。"
        case "readOnly": return "目标控件不可写，未输入"
        case "startupPanel": return "当前为对话框，请先处理面板或新建空白文档"
        case "focus": return "未能核对主屏前台窗口，已停止后续操作"
        case "step": return "已停止连续操作，请核对画面后再发指令"
        case "feedback": return "未能确认新画面，已停止任务，请核对页面"
        case "partial": return "已发出部分操作，未能复核，请检查实际结果"
        case "shortcut": return "无法注册 Control + Option + Q，请检查快捷键冲突"
        case "enableActions": return "请先在日常设置中开启“允许 Qura 操作电脑”"
        case "http400", "http422": return "请求格式或模型参数不匹配"
        case "http401": return "鉴权失败，请核对 Key 和地域"
        case "http402": return "请检查推理余额或付费权限"
        case "http403": return "无模型权限或地域不匹配"
        case "http404": return "模型或接口不可用"
        case "http429": return "触发限流或额度不足"
        case "http500", "http502", "http503": return "模型服务暂时不可用"
        case "not_found": return "目标不唯一或未找到"
        case "incomplete", "bad_point": return "返回的坐标无效"
        case "bad_target": return "请用一行描述目标，最多 240 字"
        case "bad_tool": return "已忽略无效工具请求"
        case "sensitive": return "敏感请求已略过，请手动操作"
        case "protocol": return "会话参数或协议不匹配，请核对模型"
        case "network": return "连接失败，请检查网络和模型配置"
        case "expired": return "会话将到期，请重新开始"
        case "timeout": return "已超时，请重试"
        case "voice_only": return "此通道请用语音，文字可直接定位"
        case "core": return "Qura 启动失败，请重新打开或查看帮助"
        case "overload": return "待发送数据积压，已停止共享"
        case "stale": return "界面已变化，请重新定位"
        case "ownWindow": return "落点被悬浮窗遮住，请拖开后重试"
        case "blocked": return "前台窗口、遮挡或输入状态不符合操作条件"
        case "oversize": return "图像超出传输限制"
        case "budget": return "本次操作额度不足，请重新开始"
        case "rate": return "请求过快，请稍后再试"
        case "reviewExpired": return "确认超时，未执行"
        default: return code.hasPrefix("http") ? "接口错误 \(code.dropFirst(4))" : "请求未完成"
        }
    }
}

enum Secret: String, CaseIterable {
    case google = "gKey", ali = "qKey", holo = "hKey"
    var title: String {
        switch self {
        case .google: return "Gemini"
        case .ali: return "百炼"
        case .holo: return "Holo"
        }
    }
    private var query: Packet {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.qura.desktop.models.v1", kSecAttrAccount as String: rawValue]
    }
    func read() throws -> String {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let result = SecItemCopyMatching(q as CFDictionary, &item)
        if result == errSecItemNotFound { throw Problem(rawValue) }
        guard result == errSecSuccess, let data = item as? Data,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else { throw Problem("keychain") }
        let key = try Self.checked(text)
        guard !key.isEmpty else { throw Problem(rawValue) }
        return key
    }
    func clear() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Problem("keychain") }
    }
    static func checked(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 2048, text.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else { throw Problem("invalidKey") }
        return text
    }
    func save(_ value: String) throws {
        let text = try Self.checked(value)
        if text.isEmpty { return }
        let data = Data(text.utf8)
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = "Qura · \(title)"
        var result = SecItemAdd(q as CFDictionary, nil)
        if result == errSecDuplicateItem {
            let change = [kSecValueData as String: data]
            result = SecItemUpdate(query as CFDictionary, change as CFDictionary)
        }
        guard result == errSecSuccess else { throw Problem("keychain") }
    }
}

func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
func millis(_ start: TimeInterval) -> Int { max(0, Int((now() - start) * 1000)) }
func problemCode(_ error: Error) -> String {
    if let p = error as? Problem { return p.code }
    return (error as? URLError)?.code == .timedOut ? "timeout" : "network"
}
