import Foundation

/// Stable IDs are saved independently of menu order. All added profiles await CarWithin road tests.
enum MotorcycleProfile: String, CaseIterable {
    case cfmoto700MT, cfmoto800MT, cfmoto675SRR, benelliTRK, vogeDS800X, zontes368E, zontes368G, zontes703RR, qjSRT550
    case kove625X, moriniXCape1200, kove450Rally, kove800X, shouqu, koveInstrument, ns150la, sundiroNS125LA, yadea5

    enum Transport { case easyConn, yunmo, thinkerRide, shouqu, erya, yadea }
    var transport: Transport {
        switch self {
        case .yadea5: return .yadea
        case .koveInstrument: return .erya
        case .shouqu: return .shouqu
        case .kove625X, .moriniXCape1200: return .yunmo
        case .kove450Rally, .kove800X: return .thinkerRide
        default: return .easyConn
        }
    }
    var title: String {
        let names: [Self: String] = [
            .cfmoto700MT: "春风 700MT-ADV", .cfmoto800MT: "春风 800MT", .cfmoto675SRR: "春风 675SRR",
            .benelliTRK: "贝纳利 TRK 502/702/702X", .vogeDS800X: "无极 DS800X", .zontes368E: "升仕 368E",
            .zontes368G: "升仕 368G", .zontes703RR: "升仕 703RR", .qjSRT550: "钱江 SRT550",
            .kove625X: "凯越 625X", .moriniXCape1200: "摩托莫里尼 X-Cape 1200",
            .kove450Rally: "凯越 450 Rally", .kove800X: "凯越 800X", .shouqu: "首驱 480×208", .koveInstrument: "凯越仪表",
            .ns150la: "新大洲本田 NS150LA",
            .sundiroNS125LA: "本田 NS125LA 5 寸",
            .yadea5: "雅迪 5 寸"]
        return CWL(names[self]!)
    }
    var menuTitle: String { (self == .shouqu || self == .kove625X || self == .yadea5) ? title : title + CWL("（实验）") }
    var width: Int {
        switch self { case .yadea5, .sundiroNS125LA: return 800; case .shouqu: return 960; case .kove625X, .koveInstrument: return 640; case .moriniXCape1200: return 1024
        case .kove450Rally: return 1280; case .kove800X: return 600; case .ns150la: return 896; default: return 1280 }
    }
    var height: Int {
        switch self { case .yadea5, .sundiroNS125LA: return 480; case .shouqu: return 416; case .kove625X, .koveInstrument: return 480; case .moriniXCape1200: return 464
        case .kove450Rally: return 640; case .kove800X: return 1024; case .ns150la: return 768; default: return 720 }
    }
    var fps: Int { transport == .shouqu ? 5 : (transport == .yunmo || transport == .erya || transport == .yadea) ? 10 : 30 }
    /// 本田车机固定把自己放在 P2P 网关位。
    var defaultAddress: String {
        if self == .yadea5 { return YadeaProtocol.defaultTarget }
        if self == .sundiroNS125LA { return "192.168.13.1" }
        return transport == .yunmo ? "192.168.4.1" : ""
    }
    var byteCatBLE: Bool { self == .kove450Rally }
    var detail: String {
        switch transport {
        case .erya: return CWL("Erya · JPEG · 目标 10 FPS · 尺寸由仪表协商")
        case .shouqu: return CWL("480×208 · JPEG · 目标 5 FPS · 仪表逐帧拉取")
        case .easyConn: return CWL("EasyConn / PXC · H.264 · 尺寸由仪表协商")
        case .yunmo: return CWL("Yunmo · JPEG · 目标 10 FPS · 尺寸由仪表协商")
        case .thinkerRide: return "ThinkerRide · H.264 · \(width)×\(height) · 30 FPS"
        case .yadea: return CWL("800×480 · JPEG · 可调帧率与画质")
        }
    }
    var instructions: String {
        var text = self == .shouqu ? CWL("首驱 480×208 已收到实车投屏成功反馈。先让 iPhone 加入仪表 Wi-Fi，启动仪表互联页面，再在这里启动 CarPlay。声音沿用 iPhone 或蓝牙。") : CWL("此车型尚未通过 CarWithin 实车验证。先让 iPhone 加入仪表 Wi-Fi，启动仪表互联页面，再在这里启动 CarPlay。声音沿用 iPhone 或蓝牙。")
        if self == .kove625X {
            return CWL("已收到凯越 625X 实车出画反馈。先打开仪表互联页面，让 iPhone 加入仪表 Wi-Fi，再启动 CarPlay。")
        }
        if self == .koveInstrument {
            text += "\n" + CWL("适用于官方凯越 App 的 Wi-Fi 仪表方案，尚未确认具体车型。先手动加入仪表 Wi-Fi，IP 与端口按仪表二维码填写；默认画面端口 11111、控制端口 11113。仅支持 JPEG 420，暂不包含蓝牙配网、二维码扫描和车把控制。测试后请导出诊断日志，并反馈车型、仪表固件及官方 App 是否能投屏。")
        }
        if self == .shouqu {
            text += "\n" + CWL("在系统设置加入 DIRECT-WJMT_ 开头的仪表 Wi-Fi，并核对 Wi-Fi 预设。IP 留空尝试本机网段 .1，失败时填写仪表实际地址。首次先前台测试；480×208 是投屏区域，仪表英寸数尚待确认。")
        }
        if self == .ns150la {
            text += "\n" + CWL("在系统设置加入 DIRECT-go-SDH- 开头的仪表 Wi-Fi。仪表 IP 留空时使用本机网段 .1。投屏窗口为 448×384，使用 iPhone 操作 CarPlay。")
        }
        if self == .sundiroNS125LA {
            text += "\n" + CWL("适用 2025/2026 款 NS125LA ABS 版 5 寸 TFT；CBS 版是普通液晶仪表，没有视频通道，不适用。先在系统「设置 → WLAN」加入仪表热点 DIRECT-LA-xxxxxx（默认密码 12345678），在仪表上打开投屏页面，再在这里启动 CarPlay。仪表地址 192.168.13.1，画面按 800×480@30 协商。若连上就断，先强制退出官方「新大洲本田」App：它常驻占用 10920–10922 端口。iOS 没有 Wi-Fi Direct，只能加入车机热点，不能静默 P2P。")
        }
        if self == .yadea5 {
            return CWL("雅迪 5 寸走官方投屏协议：控制面 TCP 8888，画面面 UDP 8889 分片 JPEG（支持帧率/画质调节与断线自动重连）。先在 iPhone 设置里加入以 YD 开头、以 ICM 结尾的仪表热点并打开仪表投屏页面，再回到这里点启动；地址留空自动取同网段网关 .1，如果只认固定地址请填 192.168.7.1。画面默认铺满整块面板，可在上方调节目标帧率、画质与抗卡顿、缩放和上下位置；车把按键日志会显示「仪表上行 1A 01 00」，填入对应动作即可。")
        }
        if transport == .thinkerRide { text += "\n" + CWL("先扫描并选择自己的仪表蓝牙。连接会执行配对和投屏启停，请按仪表提示确认。") }
        if self == .kove450Rally { text += "\n" + CWL("连接过程中，在仪表上长按向上键开启投屏。") }
        if self == .cfmoto675SRR { text += "\n" + CWL("部分固件使用 Wi-Fi Direct；需先确认 iPhone 能加入仪表网络，不能保证所有固件可用。") }
        if self == .zontes368G || self == .zontes703RR || self == .kove800X { text += "\n" + CWL("上游仍有部分功能或车型兼容性未确认，车把控制尚未接入。") }
        return text
    }
    var pxcProfile: CfmotoProfile {
        if self == .sundiroNS125LA {
            // 实车：800×480，wantFps=0，按 24 FPS 编；bitRate 请求 4 194 304。
            return .init(width: 800, height: 480, fps: 24, bitrate: 4_194_304,
                         label: title, discoversEasyConn: true, pxcVariant: .ns125la)
        }
        return .init(width: width, height: height, fps: 30, bitrate: self == .ns150la ? 4_000_000 : 3_500_000,
              label: title, discoversEasyConn: true, pxcVariant: self == .ns150la ? .ns150la : .standard)
    }
}
