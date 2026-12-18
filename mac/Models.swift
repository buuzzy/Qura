import Foundation
import Security

// These are the only model IDs and origins the native host will send data to.
typealias Packet = [String: Any]

enum Models {
    static let google = ["gemini-live-1", "gemini-4-live"]
    static let ali = ["qwen3.8-omni-flash-realtime", "qwen3.5-omni-plus-realtime", "qwen3.5-omni-flash-realtime"]
    static let holo = ["holo4-35b-a3b", "holo4-27b", "holo3-1-35b-a3b"]
    static let vl = ["qwen3-vl-plus", "qwen3-vl-flash"]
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

    var isGoogle: Bool { Models.google.contains(live) }
    var primaryModel: String { primary == "holo" ? holo : qwen }
    var liveTitle: String { isGoogle ? "Gemini" : "Qwen" }
    var primaryTitle: String { primary == "holo" ? "Holo" : "Qwen VL" }
    var packet: Packet { ["type": "configure", "primary": primary, "holo": holo, "qwen": qwen] }
    var valid: Bool {
        (Models.google + Models.ali).contains(live) && Models.holo.contains(holo) && Models.vl.contains(qwen)
        && ["holo", "qwen"].contains(primary) && Models.regions.contains(region)
    }
    static func load() -> Preferences {
        if let data = UserDefaults.standard.data(forKey: "models.v1"),
           let p = try? JSONDecoder().decode(Self.self, from: data), p.valid { return p }
        return Preferences()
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
        case "hKey": return "请先在设置中保存 Holo Key"
        case "qKey": return "请先在设置中保存百炼 Key"
        case "gKey": return "请先在设置中保存 Gemini Key"
        case "keychain": return "钥匙串不可用，请检查访问权限"
        case "space": return "请核对百炼业务空间 ID 与地域"
        case "invalidKey": return "请只填 Key 本身，不含空格或 Bearer"
        case "display": return "主屏或缩放发生变化，请重试"
        case "control": return "未识别到可操作的普通控件，仅标记"
        case "notReady": return "核心未就绪，可重载或先做坐标自检"
        case "cancelled": return "已取消"
        case "capture": return "未能采集主屏，请检查屏幕录制权限后重开"
        case "screenPermission": return "请允许屏幕录制，并按系统提示退出重开"
        case "microphone": return "请允许麦克风访问并检查输入设备"
        case "output": return "音频设备中断，请重新开始"
        case "ax": return "单击需要辅助功能权限，请授权后重新定位"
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
        case "core": return "核心未就绪，请检查 Python 或重新加载"
        case "overload": return "待发送数据积压，已停止共享"
        case "stale": return "界面已变化，请重新定位"
        case "ownWindow": return "落点被悬浮窗遮住，请拖开后重试"
        case "blocked": return "仅允许前台普通窗口中的单击"
        case "oversize": return "图像超出传输限制"
        case "budget": return "达到本次会话定位上限，请重新开始"
        case "rate": return "定位请求过快，请稍后再试"
        case "reviewExpired": return "确认超时，未单击"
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
