import Foundation

/// 车把按键动作。仪表把按键原始字节从 TCP 8888 上行送过来（命令 0x1A），
/// 例如「仪表上行 1A 01 00」；这七个动作各自绑定一串令牌，改完立即生效。
enum YadeaKeyAction: String, CaseIterable {
    case up, down, left, right, back, pageUp, pageDown

    var title: String {
        switch self {
        case .up: return CWL("上")
        case .down: return CWL("下")
        case .left: return CWL("左")
        case .right: return CWL("右")
        case .back: return CWL("返回")
        case .pageUp: return CWL("上一页（左滑）")
        case .pageDown: return CWL("下一页（右滑）")
        }
    }

    /// CarPlay 侧真正能按的一颗键。CarPlay 只有旋钮和媒体键，没有独立方向键，
    /// 所以上/上一页映射成旋钮上一项，下/下一页映射成旋钮下一项，左右映射成上一曲/下一曲。
    var control: CarPlayControl {
        switch self {
        case .up, .pageUp: return .knobPrevious
        case .down, .pageDown: return .knobNext
        case .left: return .previous
        case .right: return .next
        case .back: return .back
        }
    }

    var storageKey: String { "yadeaKey-" + rawValue }
}

/// 令牌 → 动作 的对照表。令牌统一成大写十六进制、去掉空格和分隔符再比较，
/// 允许只填前半段（填「1A 01」也能命中「1A 01 00」）。
struct YadeaKeyMap {
    private let actions: [YadeaKeyAction: String]

    init() { actions = Self.load().actions }

    init(raw: [String: String]) {
        var table: [YadeaKeyAction: String] = [:]
        for action in YadeaKeyAction.allCases {
            let token = Self.normalize(raw[action.rawValue] ?? "")
            if !token.isEmpty { table[action] = token }
        }
        actions = table
    }

    var isEmpty: Bool { actions.isEmpty }

    func action(forToken token: String) -> YadeaKeyAction? {
        let probe = Self.normalize(token)
        guard !probe.isEmpty else { return nil }
        for action in YadeaKeyAction.allCases {
            guard let mapped = actions[action] else { continue }
            if mapped == probe || mapped.hasPrefix(probe) || probe.hasPrefix(mapped) { return action }
        }
        return nil
    }

    static func normalize(_ token: String) -> String {
        token.uppercased().filter { $0.isHexDigit }
    }

    static func load() -> YadeaKeyMap {
        var raw: [String: String] = [:]
        for action in YadeaKeyAction.allCases {
            raw[action.rawValue] = UserDefaults.standard.string(forKey: action.storageKey) ?? ""
        }
        return YadeaKeyMap(raw: raw)
    }
}
