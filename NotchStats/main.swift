import Cocoa
import Darwin
import ServiceManagement

// MARK: - 项目路径（开源版）
// 克隆到 ~/notchkit 即可直接用；安装脚本会把实际路径写入 ~/.notchkit/project-root。
// 也可以设置环境变量 NOTCHKIT_ROOT 覆盖。
enum ProjectPaths {
    static var root: String {
        if let e = ProcessInfo.processInfo.environment["NOTCHKIT_ROOT"], !e.isEmpty { return e }
        let cfg = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".notchkit/project-root")
        if let s = try? String(contentsOf: cfg, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("notchkit").path
    }
    static var progressURL: URL {
        URL(fileURLWithPath: root).appendingPathComponent(".notchstats/progress.json")
    }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onScroll: ((NSEvent) -> Void)?
    override func scrollWheel(with event: NSEvent) {
        onScroll?(event)
        super.scrollWheel(with: event)
    }
}

// MARK: - 系统指标
final class Metrics {
    private var lastCPUUser: Double = 0
    private var lastCPUSys: Double = 0
    private var lastCPUNice: Double = 0
    private var lastCPUIdle: Double = 0
    private var haveCPU = false

    private var lastNetIn: UInt64 = 0
    private var lastNetOut: UInt64 = 0
    private var lastNetTime: TimeInterval = 0
    private var haveNet = false

    func cpuUsage() -> Double {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &load) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let user = Double(load.cpu_ticks.0)
        let sys = Double(load.cpu_ticks.1)
        let idle = Double(load.cpu_ticks.2)
        let nice = Double(load.cpu_ticks.3)
        let total = user + sys + idle + nice
        var pct = 0.0
        if haveCPU {
            let dTotal = total - lastCPUUser - lastCPUSys - lastCPUIdle - lastCPUNice
            let dUsed = (user + sys + nice) - (lastCPUUser + lastCPUSys + lastCPUNice)
            if dTotal > 0 { pct = max(0, min(100, dUsed / dTotal * 100)) }
        }
        lastCPUUser = user; lastCPUSys = sys; lastCPUIdle = idle; lastCPUNice = nice; haveCPU = true
        return pct
    }

    func memory() -> (used: UInt64, total: UInt64) {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        let page = UInt64(sysconf(_SC_PAGESIZE))
        let total = ProcessInfo.processInfo.physicalMemory
        guard kr == KERN_SUCCESS else { return (0, total) }
        let usedPages = UInt64(vm.active_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
        return (min(total, usedPages * page), total)
    }

    func loadAverage() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        let n = getloadavg(&loads, 3)
        return n > 0 ? loads[0] : 0
    }

    private func netTotals() -> (inBytes: UInt64, outBytes: UInt64) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (0, 0) }
        var inB: UInt64 = 0, outB: UInt64 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let ifa = p.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data {
                let name = String(cString: ifa.ifa_name)
                let up = (ifa.ifa_flags & UInt32(IFF_UP)) != 0
                let loop = (ifa.ifa_flags & UInt32(IFF_LOOPBACK)) != 0
                if up && !loop && name.hasPrefix("en") {
                    let d = data.assumingMemoryBound(to: if_data.self).pointee
                    inB += UInt64(d.ifi_ibytes)
                    outB += UInt64(d.ifi_obytes)
                }
            }
            ptr = p.pointee.ifa_next
        }
        freeifaddrs(ifaddr)
        return (inB, outB)
    }

    func network() -> (inBps: Double, outBps: Double) {
        let (inB, outB) = netTotals()
        let now = Date().timeIntervalSince1970
        var inBps = 0.0, outBps = 0.0
        if haveNet && now > lastNetTime {
            let dt = now - lastNetTime
            if inB >= lastNetIn { inBps = Double(inB - lastNetIn) / dt }
            if outB >= lastNetOut { outBps = Double(outB - lastNetOut) / dt }
        }
        lastNetIn = inB; lastNetOut = outB; lastNetTime = now; haveNet = true
        return (inBps, outBps)
    }

    func battery() -> (pct: Int, charging: Bool, text: String) {
        let s = run("/usr/bin/pmset", ["-g", "batt"])
        var pct = 0
        if let r = s.range(of: #"(\d+)%"#, options: .regularExpression) {
            pct = Int(s[r].replacingOccurrences(of: "%", with: "")) ?? 0
        }
        let charging = s.contains("; charging;") || s.contains("AC Power")
        let text = charging ? "充电中" : "电池供电"
        return (pct, charging, text)
    }

    func disk() -> (used: UInt64, total: UInt64) {
        let url = URL(fileURLWithPath: "/")
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let total = (attrs[.systemSize] as? NSNumber)?.uint64Value,
              let free = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value else { return (0, 0) }
        return (total > free ? total - free : 0, total)
    }

    private func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch { return "" }
    }
}

func fmtBytes(_ n: Double) -> String {
    if n >= 1024 * 1024 { return String(format: "%.1f MB/s", n / 1024 / 1024) }
    if n >= 1024 { return String(format: "%.0f KB/s", n / 1024) }
    return String(format: "%.0f B/s", n)
}

func fmtGB(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1024 / 1024 / 1024) }

func currentBuildVersion() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "开发版"
}

// MARK: - 小曲线
final class SparklineView: NSView {
    var values: [Double] = []
    var values2: [Double] = []
    var referenceValue: Double? = nil
    var color: NSColor = .controlAccentColor
    var color2: NSColor? = nil
    var filled = true
    var lineWidth: CGFloat = 1.6

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !values.isEmpty else { return }
        let w = bounds.width, h = bounds.height
        let pad: CGFloat = 2
        var all = values + values2
        if let ref = referenceValue { all.append(ref) }
        // 自适应缩放：价格/电量/磁盘这种小波动才看得出曲线，不会被压成一条直线
        let mn = all.min() ?? 0
        let mx = all.max() ?? 1
        let span = mx - mn
        let lo = span > 1e-9 ? mn - span * 0.15 : mn - max(1, abs(mn) * 0.02)
        let hi = span > 1e-9 ? mx + span * 0.15 : mx + max(1, abs(mx) * 0.02)
        let range = max(hi - lo, 1e-9)
        func point(_ i: Int, _ v: Double, _ count: Int) -> NSPoint {
            let x = pad + CGFloat(i) / CGFloat(max(1, count - 1)) * (w - pad * 2)
            let y = pad + CGFloat((v - lo) / range) * (h - pad * 2)
            return NSPoint(x: x, y: y)
        }
        func drawLine(_ arr: [Double], _ col: NSColor) {
            guard arr.count > 1 else { return }
            let p = NSBezierPath()
            p.lineWidth = lineWidth
            p.lineJoinStyle = .round
            p.lineCapStyle = .round
            for i in 0..<arr.count {
                let pt = point(i, arr[i], arr.count)
                if i == 0 { p.move(to: pt) } else { p.line(to: pt) }
            }
            col.setStroke()
            p.stroke()
        }
        // 淡淡的填充（第一条曲线；BTC/电量/磁盘关闭填充，只保留线）
        if filled && values.count > 1 {
            let fill = NSBezierPath()
            fill.move(to: point(0, values[0], values.count))
            for i in 1..<values.count { fill.line(to: point(i, values[i], values.count)) }
            fill.line(to: NSPoint(x: w - pad, y: pad))
            fill.line(to: NSPoint(x: pad, y: pad))
            fill.close()
            color.withAlphaComponent(0.10).setFill()
            fill.fill()
        }
        drawLine(values, color)
        if let c2 = color2, !values2.isEmpty { drawLine(values2, c2) }
        if let ref = referenceValue, ref >= lo, ref <= hi {
            let y = pad + CGFloat((ref - lo) / range) * (h - pad * 2)
            let baseline = NSBezierPath()
            baseline.move(to: NSPoint(x: pad, y: y))
            baseline.line(to: NSPoint(x: w - pad, y: y))
            baseline.lineWidth = 1
            baseline.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.white.withAlphaComponent(0.18).setStroke()
            baseline.stroke()
        }
    }
}

// MARK: - 卡片
final class CardView: NSView {
    let titleLabel = NSTextField(labelWithString: "")
    let valueLabel = NSTextField(labelWithString: "—")
    let subLabel = NSTextField(labelWithString: "")
    let spark = SparklineView()
    let iconView = NSImageView()
    let title: String
    let color: NSColor
    let twoSeries: Bool

    init(frame: NSRect, title: String, color: NSColor, twoSeries: Bool = false, icon: String = "circle.fill") {
        self.title = title
        self.color = color
        self.twoSeries = twoSeries
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.075).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor

        iconView.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
        iconView.contentTintColor = color
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 21, weight: .bold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        addSubview(valueLabel)

        subLabel.font = NSFont.systemFont(ofSize: 10)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        spark.color = color
        spark.color2 = twoSeries ? NSColor.systemOrange : nil
        addSubview(spark)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        iconView.frame = NSRect(x: 12, y: h - 25, width: 17, height: 17)
        titleLabel.frame = NSRect(x: 34, y: h - 23, width: w - 46, height: 15)
        if twoSeries {
            valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .bold)
            valueLabel.frame = NSRect(x: 12, y: h - 46, width: w - 24, height: 22)
        } else {
            valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold)
            valueLabel.frame = NSRect(x: 12, y: h - 50, width: w - 24, height: 26)
        }
        subLabel.frame = NSRect(x: 12, y: h - 67, width: w - 24, height: 14)
        spark.frame = NSRect(x: 12, y: 8, width: w - 24, height: 26)
    }

    func update(value: String, sub: String, values: [Double], values2: [Double] = []) {
        valueLabel.stringValue = value
        subLabel.stringValue = sub
        spark.values = values
        spark.values2 = values2
        spark.needsDisplay = true
    }
}


// MARK: - 多资产行情定义
struct MarketDefinition {
    let id: String
    let tabTitle: String
    let title: String
    let badge: String
    let symbol: String?
    let precision: Int
    let color: NSColor
    let sourceNote: String
}

enum MarketCatalog {
    static let all: [MarketDefinition] = [
        MarketDefinition(id: "index", tabTitle: "指数", title: "留海板指数", badge: "指", symbol: nil, precision: 0,
                         color: .systemCyan, sourceNote: "综合：6 币等权 24h 40% · 上涨广度 25% · BTC 短线 20% · 黄金反向 15%"),
        MarketDefinition(id: "btc", tabTitle: "BTC", title: "BTC/USDT", badge: "₿", symbol: "BTCUSDT", precision: 2,
                         color: NSColor(calibratedRed: 0.969, green: 0.576, blue: 0.102, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "eth", tabTitle: "ETH", title: "ETH/USDT", badge: "Ξ", symbol: "ETHUSDT", precision: 2,
                         color: NSColor(calibratedRed: 0.38, green: 0.46, blue: 0.94, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "bnb", tabTitle: "BNB", title: "BNB/USDT", badge: "B", symbol: "BNBUSDT", precision: 2,
                         color: NSColor(calibratedRed: 0.94, green: 0.75, blue: 0.10, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "sol", tabTitle: "SOL", title: "SOL/USDT", badge: "S", symbol: "SOLUSDT", precision: 2,
                         color: NSColor(calibratedRed: 0.58, green: 0.36, blue: 0.96, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "xrp", tabTitle: "XRP", title: "XRP/USDT", badge: "X", symbol: "XRPUSDT", precision: 4,
                         color: NSColor(calibratedRed: 0.20, green: 0.70, blue: 0.86, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "doge", tabTitle: "DOGE", title: "DOGE/USDT", badge: "Ð", symbol: "DOGEUSDT", precision: 4,
                         color: NSColor(calibratedRed: 0.84, green: 0.70, blue: 0.27, alpha: 1), sourceNote: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情"),
        MarketDefinition(id: "xau", tabTitle: "黄金", title: "国际现货黄金 · XAU/USD", badge: "Au", symbol: nil, precision: 2,
                         color: NSColor(calibratedRed: 0.94, green: 0.72, blue: 0.22, alpha: 1), sourceNote: "5 分钟走势 · 国际现货黄金 XAU/USD · xaus.com")
    ]

    static let btc = all.first(where: { $0.id == "btc" }) ?? all[1]

    static func definition(_ id: String) -> MarketDefinition {
        all.first(where: { $0.id == id }) ?? btc
    }
}

struct MarketSnapshot {
    var price: Double?
    var pct: Double?
    var high: Double?
    var low: Double?
    var values: [Double]
}

struct MarketIndexSnapshot {
    let score: Double
    let label: String
    let dailyAverage: Double?
    let breadthUp: Int
    let breadthTotal: Int
    let btcShortPct: Double?
    let goldPct: Double?
    let series: [Double]
}

func marketPriceText(_ value: Double?, precision: Int) -> String {
    guard let value = value else { return "—" }
    let nf = NumberFormatter()
    nf.numberStyle = .decimal
    nf.locale = Locale(identifier: "en_US")
    nf.minimumFractionDigits = precision
    nf.maximumFractionDigits = precision
    return "$" + (nf.string(from: NSNumber(value: value)) ?? String(format: "%.\(precision)f", value))
}

// MARK: - 资产标识
final class AssetBadgeView: NSView {
    var badgeText = "₿"
    var color = NSColor.systemOrange

    func configure(_ definition: MarketDefinition) {
        badgeText = definition.badge
        color = definition.color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
        let scale: CGFloat = badgeText.count > 1 ? 0.40 : 0.58
        let font = NSFont.systemFont(ofSize: bounds.width * scale, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let str = NSAttributedString(string: badgeText, attributes: attrs)
        let sz = str.size()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: bounds.midX, y: bounds.midY)
            if badgeText == "₿" { ctx.rotate(by: -0.22) }
            str.draw(at: NSPoint(x: -sz.width / 2, y: -sz.height / 2 + 1))
            ctx.restoreGState()
        }
    }
}

// MARK: - BTC 小卡
final class MarketCardView: NSView {
    let logo = AssetBadgeView()
    let titleLabel = NSTextField(labelWithString: "BTC/USDT")
    let priceLabel = NSTextField(labelWithString: "—")
    let changeLabel = NSTextField(labelWithString: "")
    let subLabel = NSTextField(labelWithString: "24h 高 —  低 —")
    let spark = SparklineView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.075).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor

        addSubview(logo)

        titleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        priceLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold)
        priceLabel.textColor = .labelColor
        priceLabel.lineBreakMode = .byTruncatingTail
        addSubview(priceLabel)

        changeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        changeLabel.textColor = .systemGreen
        addSubview(changeLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        spark.color = NSColor(calibratedRed: 0.969, green: 0.576, blue: 0.102, alpha: 1.0)
        spark.filled = false
        addSubview(spark)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        logo.frame = NSRect(x: 12, y: (bounds.height - 40) / 2, width: 40, height: 40)
        titleLabel.frame = NSRect(x: 62, y: bounds.height - 29, width: 130, height: 14)
        priceLabel.frame = NSRect(x: 62, y: bounds.height - 56, width: 128, height: 26)
        changeLabel.frame = NSRect(x: 178, y: bounds.height - 51, width: 86, height: 18)
        subLabel.frame = NSRect(x: 62, y: 7, width: 200, height: 12)
        spark.frame = NSRect(x: 272, y: 10, width: 122, height: bounds.height - 20)
    }

    func update(_ snapshot: MarketSnapshot, definition: MarketDefinition) {
        logo.configure(definition)
        titleLabel.stringValue = definition.title
        priceLabel.stringValue = marketPriceText(snapshot.price, precision: definition.precision)
        if let pct = snapshot.pct {
            changeLabel.stringValue = String(format: "%+.2f%%", pct)
            changeLabel.textColor = pct >= 0 ? .systemGreen : .systemRed
            changeLabel.isHidden = false
        } else {
            changeLabel.stringValue = "连接中…"
            changeLabel.textColor = .secondaryLabelColor
        }
        subLabel.stringValue = "24h 高 \(marketPriceText(snapshot.high, precision: definition.precision)) · 低 \(marketPriceText(snapshot.low, precision: definition.precision))"
        spark.color = definition.color
        spark.values = snapshot.values
        spark.needsDisplay = true
    }
}


// MARK: - 行情详情页（第二页）
final class MarketDetailView: NSView {
    let logo = AssetBadgeView()
    let titleLabel = NSTextField(labelWithString: "BTC/USDT")
    let priceLabel = NSTextField(labelWithString: "—")
    let changeLabel = NSTextField(labelWithString: "")
    let subLabel = NSTextField(labelWithString: "24h 高 —  低 —")
    let chart = SparklineView()
    let footnote = NSTextField(labelWithString: "1 分钟收盘价 · 最近 32 分钟 · Binance 公共行情")
    let alertLabel = NSTextField(labelWithString: "")
    var tabButtons: [NSButton] = []
    var selectedID = "btc"
    var onSelect: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        for (i, item) in MarketCatalog.all.enumerated() {
            let button = NSButton(title: item.tabTitle, target: self, action: #selector(assetClicked(_:)))
            button.tag = i
            button.isBordered = false
            button.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            addSubview(button)
            tabButtons.append(button)
        }

        addSubview(logo)

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        priceLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .bold)
        priceLabel.textColor = .labelColor
        priceLabel.lineBreakMode = .byTruncatingTail
        addSubview(priceLabel)

        changeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        changeLabel.textColor = .systemGreen
        addSubview(changeLabel)

        subLabel.font = NSFont.systemFont(ofSize: 11)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        addSubview(subLabel)

        chart.color = NSColor(calibratedRed: 0.969, green: 0.576, blue: 0.102, alpha: 1.0)
        chart.filled = true
        chart.lineWidth = 2.2
        addSubview(chart)

        footnote.font = NSFont.systemFont(ofSize: 9)
        footnote.textColor = NSColor.white.withAlphaComponent(0.38)
        addSubview(footnote)

        alertLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        alertLabel.textColor = .systemOrange
        alertLabel.alignment = .right
        alertLabel.isHidden = true
        alertLabel.lineBreakMode = .byTruncatingTail
        addSubview(alertLabel)
        updateTabStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        for (i, button) in tabButtons.enumerated() {
            button.frame = NSRect(x: 10 + CGFloat(i) * 47, y: h - 36, width: 45, height: 24)
        }
        logo.frame = NSRect(x: 20, y: h - 102, width: 56, height: 56)
        titleLabel.frame = NSRect(x: 90, y: h - 66, width: 210, height: 16)
        priceLabel.frame = NSRect(x: 90, y: h - 120, width: 300, height: 48)
        changeLabel.frame = NSRect(x: 90, y: h - 146, width: 150, height: 20)
        subLabel.frame = NSRect(x: 20, y: h - 174, width: w - 40, height: 16)
        chart.frame = NSRect(x: 20, y: 42, width: w - 40, height: h - 226)
        footnote.frame = NSRect(x: 20, y: 16, width: w - 40, height: 14)
        alertLabel.frame = NSRect(x: 184, y: h - 66, width: w - 204, height: 16)
    }

    @objc func assetClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < MarketCatalog.all.count else { return }
        onSelect?(MarketCatalog.all[sender.tag].id)
    }

    func setSelected(_ id: String) {
        selectedID = MarketCatalog.definition(id).id
        updateTabStyle()
    }

    private func updateTabStyle() {
        for (i, button) in tabButtons.enumerated() {
            let item = MarketCatalog.all[i]
            let on = item.id == selectedID
            button.layer?.backgroundColor = on ? item.color.withAlphaComponent(0.32).cgColor : NSColor.white.withAlphaComponent(0.055).cgColor
            button.contentTintColor = on ? .white : NSColor.white.withAlphaComponent(0.58)
        }
    }

    func showAlert(_ text: String) {
        alertLabel.stringValue = text
        alertLabel.isHidden = text.isEmpty
    }

    func update(_ snapshot: MarketSnapshot, definition: MarketDefinition) {
        setSelected(definition.id)
        logo.configure(definition)
        titleLabel.stringValue = definition.title
        priceLabel.stringValue = marketPriceText(snapshot.price, precision: definition.precision)
        if let pct = snapshot.pct {
            changeLabel.stringValue = String(format: "%+.2f%%  ·  24h", pct)
            changeLabel.textColor = pct >= 0 ? .systemGreen : .systemRed
        } else {
            changeLabel.stringValue = "连接中…"
            changeLabel.textColor = .secondaryLabelColor
        }
        subLabel.stringValue = "24h 最高 \(marketPriceText(snapshot.high, precision: definition.precision))   ·   最低 \(marketPriceText(snapshot.low, precision: definition.precision))"
        chart.color = definition.color
        chart.referenceValue = nil
        chart.values = snapshot.values
        chart.needsDisplay = true
        footnote.stringValue = definition.sourceNote
    }

    func updateIndex(_ index: MarketIndexSnapshot?, definition: MarketDefinition) {
        setSelected("index")
        logo.configure(definition)
        titleLabel.stringValue = definition.title + " · 风险偏好"
        chart.referenceValue = 100
        chart.color = .systemCyan
        footnote.stringValue = definition.sourceNote
        guard let index = index else {
            priceLabel.stringValue = "—"
            changeLabel.stringValue = "正在汇总行情…"
            changeLabel.textColor = .secondaryLabelColor
            subLabel.stringValue = "等待加密币种与黄金数据"
            chart.values = []
            chart.needsDisplay = true
            return
        }
        priceLabel.stringValue = String(format: "%.1f", index.score)
        changeLabel.stringValue = "\(index.label) · 0–100"
        let color: NSColor
        if index.score >= 55 { color = .systemGreen }
        else if index.score <= 45 { color = .systemRed }
        else { color = .systemYellow }
        changeLabel.textColor = color
        chart.color = color
        let daily = index.dailyAverage.map { String(format: "%+.2f%%", $0) } ?? "—"
        let short = index.btcShortPct.map { String(format: "%+.2f%%", $0) } ?? "—"
        let gold = index.goldPct.map { String(format: "%+.2f%%", $0) } ?? "—"
        subLabel.stringValue = "24h \(daily) · 广度 \(index.breadthUp)/\(index.breadthTotal) · BTC 32m \(short) · 黄金 \(gold)"
        chart.values = index.series
        chart.needsDisplay = true
    }
}


// MARK: - 小新工作进度（读取本地 progress.json）
struct ProgressInfo {
    let title: String
    let detail: String
    let done: Bool
    let step: Int
    let total: Int
    let updatedAt: Date?
}

final class ProgressStore {
    static let shared = ProgressStore()
    var legacyFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("NotchStats/progress.json")
    }

    var projectFileURL: URL {
        ProjectPaths.progressURL
    }

    func load() -> ProgressInfo? {
        // 项目内文件可被受沙箱限制的 Agent 更新；旧位置继续兼容手动命令。
        let files = [projectFileURL, legacyFileURL].compactMap(read)
        return files.max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }
    }

    private func read(_ url: URL) -> ProgressInfo? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let title = (obj["title"] as? String) ?? "工作中"
        let detail = (obj["detail"] as? String) ?? ""
        let done = (obj["done"] as? Bool) ?? false
        let step = (obj["step"] as? Int) ?? 0
        let total = (obj["total"] as? Int) ?? 0
        var updated: Date?
        if let ts = obj["updatedAt"] as? Double { updated = Date(timeIntervalSince1970: ts) }
        else if let s = obj["updatedAt"] as? String { updated = ISO8601DateFormatter().date(from: s) }
        return ProgressInfo(title: title, detail: detail, done: done, step: step, total: total, updatedAt: updated)
    }
}

final class ProgressView: NSView {
    let titleLabel = NSTextField(labelWithString: "小新进度 · 空闲")
    let statusLabel = NSTextField(labelWithString: "")
    let bar = NSView()
    let fill = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        statusLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.6)
        statusLabel.alignment = .right
        addSubview(statusLabel)

        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        bar.layer?.cornerRadius = 1.5
        addSubview(bar)

        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        fill.layer?.cornerRadius = 1.5
        addSubview(fill)

        update(nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        titleLabel.frame = NSRect(x: 10, y: 8, width: bounds.width - 110, height: 14)
        statusLabel.frame = NSRect(x: bounds.width - 104, y: 8, width: 94, height: 14)
        bar.frame = NSRect(x: 10, y: 4, width: bounds.width - 20, height: 3)
        fill.frame = NSRect(x: 10, y: 4, width: 0, height: 3)
    }

    func update(_ p: ProgressInfo?) {
        guard let p = p else {
            titleLabel.stringValue = "小新进度 · 空闲"
            statusLabel.stringValue = ""
            fill.frame.size.width = 0
            return
        }
        titleLabel.stringValue = "小新进度 · \(p.title)"
        let frac: Double
        if p.done {
            frac = 1
            statusLabel.stringValue = "✓ 已完成"
            statusLabel.textColor = .systemGreen
            fill.layer?.backgroundColor = NSColor.systemGreen.cgColor
        } else if p.total > 0 {
            frac = max(0, min(1, Double(p.step) / Double(p.total)))
            statusLabel.stringValue = "进行中 \(p.step)/\(p.total)"
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.6)
            fill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        } else {
            frac = 0.12
            statusLabel.stringValue = "进行中"
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.6)
            fill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
        let w = max(0, (bar.bounds.width > 0 ? bar.bounds.width : (bounds.width - 20)) * CGFloat(frac))
        fill.frame = NSRect(x: 10, y: 4, width: w, height: 3)
    }
}

// MARK: - 月历
final class MonthView: NSView {
    let prevButton = NSButton(title: "‹", target: nil, action: nil)
    let nextButton = NSButton(title: "›", target: nil, action: nil)
    var monthOffset = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        for b in [prevButton, nextButton] {
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            b.contentTintColor = NSColor.white.withAlphaComponent(0.55)
            b.target = self
            addSubview(b)
        }
        prevButton.action = #selector(prevMonth)
        nextButton.action = #selector(nextMonth)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        prevButton.frame = NSRect(x: bounds.width - 40, y: bounds.height - 26, width: 16, height: 18)
        nextButton.frame = NSRect(x: bounds.width - 22, y: bounds.height - 26, width: 16, height: 18)
    }

    @objc func prevMonth() { monthOffset -= 1; refresh() }
    @objc func nextMonth() { monthOffset += 1; refresh() }

    func refresh() {
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let cal = Calendar.current
        let now = Date()
        let monthDate = cal.date(byAdding: .month, value: monthOffset, to: now) ?? now
        let comps = cal.dateComponents([.year, .month], from: monthDate)
        let year = comps.year ?? 0
        let month = comps.month ?? 1

        let title = "\(month)月"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        (title as NSString).draw(at: NSPoint(x: 10, y: bounds.height - 23), withAttributes: titleAttrs)
        let yearAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.4)
        ]
        ("\(year)" as NSString).draw(at: NSPoint(x: 42, y: bounds.height - 18), withAttributes: yearAttrs)

        let weekdays = ["日", "一", "二", "三", "四", "五", "六"]
        let cellW = (bounds.width - 16) / 7
        let weekAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 7.2, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.35)
        ]
        for (i, wd) in weekdays.enumerated() {
            let x = 8 + CGFloat(i) * cellW + (cellW - 7) / 2
            (wd as NSString).draw(at: NSPoint(x: x, y: bounds.height - 38), withAttributes: weekAttrs)
        }

        guard let first = cal.date(from: DateComponents(year: year, month: month, day: 1)) else { return }
        let weekday = cal.component(.weekday, from: first) - 1 // 0=Sun
        let range = cal.range(of: .day, in: .month, for: first) ?? 1..<1
        let days = range.count
        let todayComps = cal.dateComponents([.year, .month, .day], from: now)
        let isCurrentMonth = (todayComps.year == year && todayComps.month == month)

        let dayAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.82)
        ]
        let todayAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let rowH: CGFloat = 8.2
        let baseY = bounds.height - 50
        for day in 1...max(1, days) {
            let idx = weekday + day - 1
            let col = idx % 7
            let row = idx / 7
            let x = 8 + CGFloat(col) * cellW
            let y = baseY - CGFloat(row) * rowH
            let s = "\(day)"
            let sz = (s as NSString).size(withAttributes: dayAttrs)
            let tx = x + (cellW - sz.width) / 2
            if isCurrentMonth && day == (todayComps.day ?? -1) {
                let circle = NSBezierPath(ovalIn: NSRect(x: tx - 3, y: y - 1.5, width: sz.width + 6, height: sz.height + 1))
                NSColor.controlAccentColor.setFill()
                circle.fill()
                (s as NSString).draw(at: NSPoint(x: tx, y: y), withAttributes: todayAttrs)
            } else {
                (s as NSString).draw(at: NSPoint(x: tx, y: y), withAttributes: dayAttrs)
            }
        }
    }
}

// MARK: - 专注：番茄钟 + 倒计时
final class FocusView: NSView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "专注")
    let subLabel = NSTextField(labelWithString: "番茄钟 · 倒计时")
    let modeLabel = NSTextField(labelWithString: "专注")
    let timerLabel = NSTextField(labelWithString: "25:00")
    let startButton = NSButton(title: "开始", target: nil, action: nil)
    let resetButton = NSButton(title: "重置", target: nil, action: nil)
    let presetButton = NSButton(title: "25+5", target: nil, action: nil)
    let statLabel = NSTextField(labelWithString: "今日完成 0 个番茄")
    let bar = NSView()
    let fill = NSView()
    let nfpLabel = NSTextField(labelWithString: "下次非农")
    let fedLabel = NSTextField(labelWithString: "下次 FOMC")
    let customLabel = NSTextField(labelWithString: "自定义")
    let nfpValue = NSTextField(labelWithString: "—")
    let fedValue = NSTextField(labelWithString: "—")
    let customValue = NSTextField(labelWithString: "—")
    let hintLabel = NSTextField(labelWithString: "番茄钟到点会响铃并弹回本页；倒计时来自宏观日历与设置。")

    var focusMinutes = 25
    var breakMinutes = 5
    var remaining = 25 * 60
    var endDate: Date?
    var isBreak = false
    var running = false
    var completed = 0
    var timer: Timer?
    var nfpDate: Date?
    var fedDate: Date?
    var onFinished: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        iconView.image = NSImage(systemSymbolName: "timer", accessibilityDescription: "专注")
        iconView.contentTintColor = .controlAccentColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.alignment = .right
        addSubview(subLabel)

        modeLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        modeLabel.textColor = .systemOrange
        addSubview(modeLabel)

        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 46, weight: .bold)
        timerLabel.textColor = .labelColor
        addSubview(timerLabel)

        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        bar.layer?.cornerRadius = 2
        addSubview(bar)
        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        fill.layer?.cornerRadius = 2
        addSubview(fill)

        for b in [startButton, resetButton, presetButton] {
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            b.contentTintColor = NSColor.white.withAlphaComponent(0.75)
            b.wantsLayer = true
            b.layer?.cornerRadius = 7
            b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
            b.target = self
            addSubview(b)
        }
        startButton.action = #selector(startPause)
        resetButton.action = #selector(resetTimer)
        presetButton.action = #selector(togglePreset)

        statLabel.font = NSFont.systemFont(ofSize: 10)
        statLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        addSubview(statLabel)

        for l in [nfpLabel, fedLabel, customLabel] {
            l.font = NSFont.systemFont(ofSize: 10.5)
            l.textColor = NSColor.white.withAlphaComponent(0.55)
            addSubview(l)
        }
        for l in [nfpValue, fedValue, customValue] {
            l.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            l.textColor = .labelColor
            l.alignment = .right
            addSubview(l)
        }
        hintLabel.font = NSFont.systemFont(ofSize: 9)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        hintLabel.lineBreakMode = .byTruncatingTail
        addSubview(hintLabel)

        if let v = ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_FOCUS_SECONDS"], let n = Int(v), n > 0 {
            remaining = n
        }
        timer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
        restoreCompletedToday()
        updateAll()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 16, y: 366, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 40, y: 366, width: 150, height: 20)
        subLabel.frame = NSRect(x: 190, y: 369, width: 202, height: 14)
        modeLabel.frame = NSRect(x: 16, y: 300, width: 260, height: 16)
        timerLabel.frame = NSRect(x: 14, y: 232, width: 280, height: 60)
        bar.frame = NSRect(x: 16, y: 218, width: bounds.width - 32, height: 4)
        fill.frame = NSRect(x: 16, y: 218, width: 0, height: 4)
        startButton.frame = NSRect(x: 16, y: 178, width: 92, height: 30)
        resetButton.frame = NSRect(x: 116, y: 178, width: 68, height: 30)
        presetButton.frame = NSRect(x: 192, y: 178, width: 68, height: 30)
        statLabel.frame = NSRect(x: 18, y: 154, width: 260, height: 14)
        nfpLabel.frame = NSRect(x: 16, y: 120, width: 100, height: 16)
        fedLabel.frame = NSRect(x: 16, y: 96, width: 100, height: 16)
        customLabel.frame = NSRect(x: 16, y: 72, width: 100, height: 16)
        nfpValue.frame = NSRect(x: 120, y: 120, width: bounds.width - 136, height: 16)
        fedValue.frame = NSRect(x: 120, y: 96, width: bounds.width - 136, height: 16)
        customValue.frame = NSRect(x: 120, y: 72, width: bounds.width - 136, height: 16)
        hintLabel.frame = NSRect(x: 16, y: 44, width: bounds.width - 32, height: 14)
    }

    func updateCountdowns(nfp: Date?, fed: Date?) {
        nfpDate = nfp
        fedDate = fed
        updateCountdownLabels()
    }

    @objc func startPause() {
        if running {
            // 暂停：按真实剩余时间结算，不按 tick 次数，避免漂移
            if let end = endDate { remaining = max(0, Int(ceil(end.timeIntervalSinceNow))) }
            running = false
            endDate = nil
        } else {
            if remaining <= 0 { remaining = (isBreak ? breakMinutes : focusMinutes) * 60 }
            endDate = Date().addingTimeInterval(Double(remaining))
            running = true
        }
        updateAll()
    }

    @objc func resetTimer() {
        running = false
        endDate = nil
        isBreak = false
        remaining = focusMinutes * 60
        updateAll()
    }

    @objc func togglePreset() {
        if focusMinutes == 25 {
            focusMinutes = 50; breakMinutes = 10
        } else {
            focusMinutes = 25; breakMinutes = 5
        }
        running = false
        endDate = nil
        isBreak = false
        remaining = focusMinutes * 60
        updateAll()
    }

    @objc func tick() {
        updateCountdownLabels()
        guard running, let end = endDate else { return }
        let left = end.timeIntervalSinceNow
        if left <= 0 {
            // 到真实目标时间才结束；不因 timer 相位提前，也不因 tick 累加而漂移
            running = false
            endDate = nil
            if !isBreak {
                incrementCompletedToday()
                isBreak = true
                remaining = breakMinutes * 60
                updateAll()
                onFinished?("专注完成，休息 \(breakMinutes) 分钟")
            } else {
                isBreak = false
                remaining = focusMinutes * 60
                updateAll()
                onFinished?("休息结束，继续专注 \(focusMinutes) 分钟")
            }
            return
        }
        remaining = Int(ceil(left))
        updateAll()
    }

    private func focusDayKey() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date())
    }

    private func restoreCompletedToday() {
        let d = UserDefaults.standard
        if d.string(forKey: "ns.focusCompletedDay") == focusDayKey() {
            completed = d.integer(forKey: "ns.focusCompletedCount")
        } else {
            completed = 0
        }
    }

    private func incrementCompletedToday() {
        let d = UserDefaults.standard
        let today = focusDayKey()
        if d.string(forKey: "ns.focusCompletedDay") != today {
            completed = 0
            d.set(today, forKey: "ns.focusCompletedDay")
        }
        completed += 1
        d.set(completed, forKey: "ns.focusCompletedCount")
    }

    private func updateAll() {
        modeLabel.stringValue = isBreak ? "休息" : "专注"
        modeLabel.textColor = isBreak ? .systemGreen : .systemOrange
        let m = remaining / 60
        let s = remaining % 60
        timerLabel.stringValue = String(format: "%02d:%02d", m, s)
        startButton.title = running ? "暂停" : "开始"
        presetButton.title = focusMinutes == 25 ? "25+5" : "50+10"
        statLabel.stringValue = "今日完成 \(completed) 个番茄"
        let total = max(1, (isBreak ? breakMinutes : focusMinutes) * 60)
        let frac = max(0, min(1, 1 - Double(remaining) / Double(total)))
        fill.frame = NSRect(x: 16, y: 218, width: max(0, (bounds.width - 32) * CGFloat(frac)), height: 4)
        fill.layer?.backgroundColor = (isBreak ? NSColor.systemGreen : NSColor.controlAccentColor).cgColor
        updateCountdownLabels()
    }

    private func updateCountdownLabels() {
        nfpValue.stringValue = countdown(nfpDate)
        fedValue.stringValue = countdown(fedDate)
        var title = SettingsStore.shared.countdownTitle
        if title.isEmpty { title = "自定义倒计时" }
        customLabel.stringValue = title
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        if let d = df.date(from: SettingsStore.shared.countdownDate) {
            customValue.stringValue = countdown(d)
        } else {
            customValue.stringValue = "未设置（设置里填目标时间）"
        }
    }

    private func countdown(_ date: Date?) -> String {
        guard let date = date else { return "—" }
        let sec = Int(date.timeIntervalSinceNow)
        if sec <= 0 { return "已到时间" }
        let d = sec / 86400
        let h = (sec % 86400) / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        if d > 0 { return String(format: "%d天 %02d:%02d:%02d", d, h, m, s) }
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

// MARK: - DSH 会话 → Codex 同步
struct DSHSessionInfo {
    let id: String
    let title: String
    let cwd: String
    let firstPrompt: String
    let updated: Date
}

final class DSHSessionStore {
    static let shared = DSHSessionStore()
    private struct SessionCacheEntry {
        let modified: Date
        let size: Int
        let info: DSHSessionInfo?
    }
    private struct TokenCacheEntry {
        let modified: Date
        let size: Int
        let tokens: Int?
    }
    private var sessionCache: [String: SessionCacheEntry] = [:]
    private var tokenCache: [String: TokenCacheEntry] = [:]

    func recent(limit: Int = 16) -> [DSHSessionInfo] {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dsh/storages/session_projcache/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [DSHSessionInfo] = []
        var liveIDs = Set<String>()
        for f in files where f.pathExtension == "json" {
            let id = f.deletingPathExtension().lastPathComponent
            liveIDs.insert(id)
            let values = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let fileModified = values?.contentModificationDate
            let modified = fileModified ?? .distantPast
            let size = values?.fileSize ?? 0
            let entry: SessionCacheEntry
            if let cached = sessionCache[id], cached.modified == modified, cached.size == size {
                entry = cached
            } else {
                let obj = (try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let record = obj?["record"] as? [String: Any]
                let rows = record?["rows"] as? [String: Any] ?? [:]
                let titleObj = rows["title"] as? [String: Any]
                let title = (titleObj?["val"] as? String) ?? ""
                let input = (rows["titleInput"] as? [String: Any])?["val"] as? [String: Any]
                let first = (input?["first"] as? [String: Any])?["text"] as? String ?? ""
                let identity = record?["identity"] as? [String: Any] ?? [:]
                let cwd = identity["cwd"] as? String ?? ""
                let created = (identity["createdAt"] as? Double ?? 0) / 1000.0
                let updated = fileModified ?? Date(timeIntervalSince1970: created)
                let t = title.isEmpty ? String(first.prefix(28)) : title
                let info: DSHSessionInfo?
                if t.isEmpty || t.hasPrefix("<system-reminder>") || t.hasPrefix("You are teammate") {
                    info = nil
                } else {
                    info = DSHSessionInfo(id: id, title: t, cwd: cwd, firstPrompt: first, updated: updated)
                }
                entry = SessionCacheEntry(modified: modified, size: size, info: info)
                sessionCache[id] = entry
            }
            if let info = entry.info { out.append(info) }
        }
        sessionCache = sessionCache.filter { liveIDs.contains($0.key) }
        return Array(out.sorted { $0.updated > $1.updated }.prefix(limit))
    }

    func transcriptURL(for s: DSHSessionInfo) -> URL? {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dsh/sessions")
        let enc = "--" + s.cwd.replacingOccurrences(of: "/", with: "-") + "--"
        let direct = base.appendingPathComponent(enc).appendingPathComponent(s.id).appendingPathComponent("session.v4.jsonl.zstd")
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        // fallback: 在所有工作区下找这个 session id
        if let dirs = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            for d in dirs {
                let p = d.appendingPathComponent(s.id).appendingPathComponent("session.v4.jsonl.zstd")
                if FileManager.default.fileExists(atPath: p.path) { return p }
            }
        }
        return nil
    }

    func tokenUsage(for s: DSHSessionInfo) -> Int? {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dsh/storages/session_projcache/sessions")
        let file = dir.appendingPathComponent(s.id + ".json")
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate else {
            tokenCache.removeValue(forKey: s.id)
            return nil
        }
        let size = values.fileSize ?? 0
        if let cached = tokenCache[s.id], cached.modified == modified, cached.size == size { return cached.tokens }
        let tokens: Int?
        if let data = try? Data(contentsOf: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let record = obj["record"] as? [String: Any],
           let rows = record["rows"] as? [String: Any],
           let usage = rows["tokenUsage"] as? [String: Any],
           let val = usage["val"] as? [String: Any],
           let totals = val["totals"] as? [String: Any] {
            let uncached = (totals["uncachedInputTokens"] as? NSNumber)?.intValue ?? 0
            let out = (totals["outputTokens"] as? NSNumber)?.intValue ?? 0
            let write = (totals["cacheWriteTokens"] as? NSNumber)?.intValue ?? 0
            tokens = uncached + out + write
        } else {
            tokens = nil
        }
        tokenCache[s.id] = TokenCacheEntry(modified: modified, size: size, tokens: tokens)
        return tokens
    }

    func transcript(for s: DSHSessionInfo, maxMessages: Int = 36, maxChars: Int = 16000) -> [(String, String)] {
        guard let url = transcriptURL(for: s) else { return [] }
        let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/zstd"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: zstd)
        p.arguments = ["-dc", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var msgs: [(String, String)] = []
        for line in text.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "user/message" {
                let source = (obj["data"] as? [String: Any])?["source"] as? [String: Any] ?? [:]
                guard (source["kind"] as? String) == "user" else { continue }
                let content = (obj["data"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                let t = content.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { msgs.append(("用户", t)) }
            } else if type == "assistant/message" {
                let content = ((obj["data"] as? [String: Any])?["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                let t = content.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { msgs.append(("助手", t)) }
            }
        }
        var out: [(String, String)] = []
        var total = 0
        for m in msgs.reversed() {
            if out.count >= maxMessages { break }
            if total + m.1.count > maxChars, !out.isEmpty { break }
            out.append(m)
            total += m.1.count
        }
        return out.reversed()
    }
}

struct TokenUsageSummary {
    let dsh: Int?
    let codex: Int?
}

final class TokenUsageStore {
    static let shared = TokenUsageStore()
    private struct CodexSnapshot {
        let url: URL
        let modified: Date
        let size: Int
        let tokens: Int?
    }
    private var codexSnapshot: CodexSnapshot?

    func summary() -> TokenUsageSummary {
        let dsh = DSHSessionStore.shared.recent(limit: 1).first.flatMap { DSHSessionStore.shared.tokenUsage(for: $0) }
        return TokenUsageSummary(dsh: dsh, codex: latestCodexTokens())
    }

    private func latestCodexTokens() -> Int? {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/sessions")
        guard let en = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return codexSnapshot?.tokens }
        var latest: URL?
        var latestDate = Date.distantPast
        var latestSize = 0
        for case let url as URL in en where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            let d = values.contentModificationDate ?? .distantPast
            let size = values.fileSize ?? 0
            if let current = latest {
                if d > latestDate || (d == latestDate && url.path > current.path) {
                    latestDate = d; latestSize = size; latest = url
                }
            } else {
                latestDate = d; latestSize = size; latest = url
            }
        }
        guard let url = latest else { return nil }
        if let cached = codexSnapshot, cached.url == url, cached.modified == latestDate, cached.size == latestSize {
            return cached.tokens
        }
        let tokens = latestCodexTokenDelta(in: url, fileSize: latestSize)
        codexSnapshot = CodexSnapshot(url: url, modified: latestDate, size: latestSize, tokens: tokens)
        return tokens
    }

    private func latestCodexTokenDelta(in url: URL, fileSize: Int) -> Int? {
        guard fileSize > 0, let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let tokenMarker = Data("\"token_count\"".utf8)
        var window = min(fileSize, 512 * 1024)
        while true {
            let start = max(0, fileSize - window)
            do { try fh.seek(toOffset: UInt64(start)) } catch { return nil }
            let data = fh.readDataToEndOfFile()
            if data.isEmpty {
                if start == 0 { return nil }
                window = min(fileSize, window * 2)
                continue
            }
            var scan = data
            if start > 0 {
                guard let newline = scan.firstIndex(of: 0x0A) else {
                    window = min(fileSize, window * 2)
                    continue
                }
                let keepFrom = scan.index(after: newline)
                scan = Data(scan[keepFrom...])
            }
            if scan.isEmpty {
                if start == 0 { return nil }
                window = min(fileSize, window * 2)
                continue
            }
            for line in scan.split(separator: 0x0A, omittingEmptySubsequences: true).reversed() {
                let lineData = Data(line)
                guard lineData.range(of: tokenMarker) != nil,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      (obj["type"] as? String) == "event_msg",
                      let payload = obj["payload"] as? [String: Any],
                      (payload["type"] as? String) == "token_count",
                      let info = payload["info"] as? [String: Any],
                      let usage = info["total_token_usage"] as? [String: Any],
                      let all = (usage["total_tokens"] as? NSNumber)?.intValue else { continue }
                let cached = (usage["cached_input_tokens"] as? NSNumber)?.intValue ?? 0
                return max(0, all - cached)
            }
            if start == 0 { return nil }
            window = min(fileSize, window * 2)
        }
    }

    static func short(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }
}

final class DSHSync {
    static let shared = DSHSync()
    let root = ProjectPaths.root

    func sync(_ s: DSHSessionInfo) -> Bool {
        let msgs = DSHSessionStore.shared.transcript(for: s)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        let now = df.string(from: Date())
        var md = """
        # DSH → Codex 同步会话

        - 来源 DSH 会话：\(s.title)
        - Session：\(s.id)
        - 原工作目录：\(s.cwd)
        - 同步时间：\(now)
        - 说明：这是从留海板「同步会话」导出的上下文，供 Codex 接着做。不要重复已完成的工作。

        ## 对话记录

        """
        if msgs.isEmpty {
            md += "（未读到对话正文；请直接根据标题和项目文件继续。）\n\n"
        } else {
            for (role, text) in msgs {
                md += "### \(role)\n\n\(text)\n\n"
            }
        }
        md += """
        ## 接下来的工作

        1. 先读 `AGENTS.md` 和 `HANDOFF.md`；
        2. 基于上面的 DSH 对话继续用户最后未完成的需求；
        3. 已完成的不要重做；不确定的先问用户；
        4. 做完后用 `agent-handoff note "..."` 更新交接本。
        """
        let path = root + "/CODEX_SYNC.md"
        do { try md.write(toFile: path, atomically: true, encoding: .utf8) } catch { return false }
        let entry = "\n## \(now) · 留海板同步\n\n- 已从 DSH 会话「\(s.title)」导出到 `CODEX_SYNC.md`，供 Codex 继续。\n- Session：`\(s.id)`；原工作目录：`\(s.cwd)`。\n"
        if let h = try? String(contentsOfFile: root + "/HANDOFF.md", encoding: .utf8) {
            try? (h + entry).write(toFile: root + "/HANDOFF.md", atomically: true, encoding: .utf8)
        }
        return true
    }
}

// MARK: - 共享任务桥（.coordination/bridge.json）
struct AgentBridgeHistory: Decodable {
    let at: String
    let by: String
    let kind: String
    let text: String
}

struct AgentBridgeTask: Decodable {
    let id: String
    let title: String
    let detail: String?
    let status: String
    let priority: String?
    let createdBy: String?
    let owner: String?
    let createdAt: String?
    let updatedAt: String?
    let result: String?
    let history: [AgentBridgeHistory]?
}

final class AgentBridgeStore {
    static let shared = AgentBridgeStore()
    let fileURL = URL(fileURLWithPath: ProjectPaths.root).appendingPathComponent(".coordination/bridge.json")

    func load() -> [AgentBridgeTask] {
        guard let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tasks = obj["tasks"] as? [[String: Any]] else { return [] }
        return tasks.compactMap { dict in
            guard let id = dict["id"] as? String, let title = dict["title"] as? String,
                  let status = dict["status"] as? String else { return nil }
            let history = (dict["history"] as? [[String: Any]] ?? []).compactMap { h -> AgentBridgeHistory? in
                guard let at = h["at"] as? String, let by = h["by"] as? String,
                      let kind = h["kind"] as? String, let text = h["text"] as? String else { return nil }
                return AgentBridgeHistory(at: at, by: by, kind: kind, text: text)
            }
            return AgentBridgeTask(id: id, title: title, detail: dict["detail"] as? String,
                                   status: status, priority: dict["priority"] as? String,
                                   createdBy: dict["createdBy"] as? String, owner: dict["owner"] as? String,
                                   createdAt: dict["createdAt"] as? String, updatedAt: dict["updatedAt"] as? String,
                                   result: dict["result"] as? String, history: history)
        }
    }

    func currentTask(_ tasks: [AgentBridgeTask]) -> AgentBridgeTask? {
        if let working = tasks.filter({ $0.status == "working" }).sorted(by: updatedNewest).first { return working }
        let priority: [String: Int] = ["high": 0, "normal": 1, "low": 2]
        if let pending = tasks.filter({ $0.status == "pending" }).sorted(by: {
            let a = priority[$0.priority ?? "normal"] ?? 1
            let b = priority[$1.priority ?? "normal"] ?? 1
            if a != b { return a < b }
            return ($0.createdAt ?? "") < ($1.createdAt ?? "")
        }).first { return pending }
        return tasks.filter({ $0.status == "done" }).sorted(by: updatedNewest).first
    }

    private func updatedNewest(_ a: AgentBridgeTask, _ b: AgentBridgeTask) -> Bool {
        (a.updatedAt ?? "") > (b.updatedAt ?? "")
    }

    func recentEvents(_ tasks: [AgentBridgeTask], limit: Int = 8) -> [(AgentBridgeTask, AgentBridgeHistory)] {
        var rows: [(AgentBridgeTask, AgentBridgeHistory)] = []
        for task in tasks {
            for event in task.history ?? [] { rows.append((task, event)) }
        }
        rows.sort { $0.1.at < $1.1.at }
        return Array(rows.suffix(limit))
    }
}

enum WorkerState {
    case idle
    case posting
    case waiting
    case working
    case done

    var text: String {
        switch self {
        case .idle: return "待命"
        case .posting: return "交付任务"
        case .waiting: return "等待中"
        case .working: return "工作中"
        case .done: return "已完成"
        }
    }
}

final class WorkerSceneView: NSView {
    var dshState: WorkerState = .idle { didSet { needsDisplay = true } }
    var codexState: WorkerState = .idle { didSet { needsDisplay = true } }
    var dshTokenText: String = "" { didSet { needsDisplay = true } }
    var codexTokenText: String = "" { didSet { needsDisplay = true } }
    private var phase: CGFloat = 0
    private var timer: Timer?

    private lazy var dshLogo: NSImage? = {
        if let u = Bundle.main.url(forResource: "logo-dsh", withExtension: "png"), let i = NSImage(contentsOf: u) { return i }
        let app = "/Applications/DeepSeek Harness.app"
        guard FileManager.default.fileExists(atPath: app) else { return nil }
        return NSWorkspace.shared.icon(forFile: app)
    }()

    private lazy var codexLogo: NSImage? = {
        if let u = Bundle.main.url(forResource: "logo-codex", withExtension: "png"), let i = NSImage(contentsOf: u) { return i }
        let app = "/Applications/ChatGPT.app"
        guard FileManager.default.fileExists(atPath: app) else { return nil }
        return NSWorkspace.shared.icon(forFile: app)
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            guard let self = self,
                  self.window?.isVisible == true,
                  !self.isHiddenOrHasHiddenAncestor,
                  self.visibleRect.intersects(self.bounds) else { return }
            self.phase += 0.13
            self.needsDisplay = true
        }
        if let timer = timer { RunLoop.main.add(timer, forMode: .common) }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate() }

    private func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let w = bounds.width, h = bounds.height
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14)
        NSGraphicsContext.saveGraphicsState()
        bg.addClip()

        // 深空渐变底
        NSGradient(colors: [rgb(0.045, 0.055, 0.12), rgb(0.075, 0.055, 0.16), rgb(0.035, 0.085, 0.13)])?.draw(in: bg, angle: 28)
        // 星点
        let stars: [(CGFloat, CGFloat, CGFloat)] = [(0.08, 0.82, 1.2), (0.16, 0.92, 0.9), (0.27, 0.86, 1.1), (0.38, 0.94, 0.8), (0.49, 0.88, 1.3), (0.60, 0.93, 0.8), (0.71, 0.85, 1.0), (0.82, 0.91, 1.2), (0.91, 0.82, 0.9), (0.12, 0.66, 0.7), (0.88, 0.68, 0.7)]
        for (i, s) in stars.enumerated() {
            let tw = 0.25 + 0.2 * abs(sin(phase * 0.8 + CGFloat(i)))
            rgb(0.85, 0.9, 1.0, tw).setFill()
            NSBezierPath(ovalIn: NSRect(x: s.0 * w, y: s.1 * h, width: s.2, height: s.2)).fill()
        }
        // 地面透视网格
        let floorY: CGFloat = 26
        NSGradient(colors: [rgb(0.02, 0.03, 0.075, 0.2), rgb(0.06, 0.055, 0.13, 0.8)])?.draw(in: NSRect(x: 0, y: 0, width: w, height: floorY), angle: 90)
        for i in 0..<8 {
            let t = CGFloat(i) / 7.0
            rgb(0.55, 0.6, 0.95, 0.10).setStroke()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: w * 0.5 + (t - 0.5) * w * 0.35, y: floorY))
            p.line(to: NSPoint(x: w * 0.5 + (t - 0.5) * w * 1.9, y: 0))
            p.lineWidth = 0.8
            p.stroke()
        }
        for y in [5.0, 11.0, 17.0, 23.0] as [CGFloat] {
            rgb(0.55, 0.6, 0.95, 0.09).setStroke()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: 0, y: y)); p.line(to: NSPoint(x: w, y: y)); p.lineWidth = 0.8; p.stroke()
        }
        // 中央光带
        let beam = NSBezierPath()
        beam.move(to: NSPoint(x: w * 0.5, y: 18))
        beam.line(to: NSPoint(x: w * 0.5, y: h - 18))
        rgb(0.65, 0.72, 1.0, 0.06 + 0.03 * sin(phase)).setStroke()
        beam.lineWidth = 22
        beam.stroke()
        let hi = NSBezierPath()
        hi.move(to: NSPoint(x: w * 0.5, y: 18)); hi.line(to: NSPoint(x: w * 0.5, y: h - 18))
        rgb(0.8, 0.85, 1.0, 0.14).setStroke(); hi.lineWidth = 1; hi.stroke()

        let podY: CGFloat = 8
        let podH = h - 16
        let podW: CGFloat = 174
        drawStation(x: 6, y: podY, w: podW, h: podH, name: "DSH", role: "DeepSeek Harness", state: dshState, tint: rgb(0.72, 0.48, 1.0))
        drawStation(x: 202, y: podY, w: podW, h: podH, name: "Codex", role: "Codex CLI", state: codexState, tint: rgb(0.24, 0.86, 0.80))

        // 中间同步徽章
        let badge = NSRect(x: w * 0.5 - 11, y: h * 0.5 - 4, width: 22, height: 22)
        let bGlow = NSBezierPath(ovalIn: badge.insetBy(dx: -6, dy: -6))
        rgb(0.7, 0.75, 1.0, 0.10 + 0.04 * sin(phase)).setFill(); bGlow.fill()
        NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.14, alpha: 0.96).setFill()
        NSBezierPath(ovalIn: badge).fill()
        rgb(0.75, 0.8, 1.0, 0.35).setStroke()
        let bc = NSBezierPath(ovalIn: badge); bc.lineWidth = 1; bc.stroke()
        let sym = NSAttributedString(string: "⇄", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: rgb(0.86, 0.89, 1.0, 0.95)])
        let sz = sym.size()
        sym.draw(at: NSPoint(x: badge.midX - sz.width / 2, y: badge.midY - sz.height / 2))

        NSGraphicsContext.restoreGraphicsState()
        rgb(1, 1, 1, 0.16).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        border.lineWidth = 1
        border.stroke()
    }

    private func drawStation(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, name: String, role: String, state: WorkerState, tint: NSColor) {
        let active = state == .working
        let waiting = state == .waiting
        let done = state == .done
        let pulse = active ? (0.22 + 0.08 * sin(phase * 1.4)) : (done ? 0.12 : 0.06)

        // 工位背景光晕
        let glow = NSBezierPath(ovalIn: NSRect(x: x + 10, y: y + 18, width: w - 20, height: h - 36))
        tint.withAlphaComponent(pulse).setFill(); glow.fill()

        // 工位卡（玻璃）
        let pod = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 13, yRadius: 13)
        NSGradient(colors: [tint.withAlphaComponent(0.26), tint.withAlphaComponent(0.07), rgb(0.03, 0.04, 0.09, 0.55)])?.draw(in: pod, angle: 90)
        tint.withAlphaComponent(active ? 0.55 : (done ? 0.4 : 0.24)).setStroke()
        pod.lineWidth = 1
        pod.stroke()
        // 顶部高光
        let shine = NSBezierPath(roundedRect: NSRect(x: x + 10, y: y + h - 7, width: w - 20, height: 2), xRadius: 1, yRadius: 1)
        rgb(1, 1, 1, 0.18).setFill(); shine.fill()

        // 状态胶囊
        let pillRect = NSRect(x: x + 9, y: y + h - 24, width: 112, height: 17)
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: 8.5, yRadius: 8.5)
        rgb(0.02, 0.03, 0.075, 0.78).setFill(); pill.fill()
        tint.withAlphaComponent(0.28).setStroke(); pill.lineWidth = 0.8; pill.stroke()
        let dotColor: NSColor
        switch state {
        case .working: dotColor = rgb(0.35, 1.0, 0.62)
        case .done: dotColor = rgb(0.35, 0.95, 0.9)
        case .waiting: dotColor = rgb(1.0, 0.72, 0.3)
        case .posting: dotColor = rgb(0.85, 0.7, 1.0)
        case .idle: dotColor = rgb(0.8, 0.82, 0.9, 0.45)
        }
        let dotPulse = active ? (0.55 + 0.45 * abs(sin(phase * 2))) : 1.0
        dotColor.withAlphaComponent(dotPulse).setFill()
        NSBezierPath(ovalIn: NSRect(x: pillRect.minX + 7, y: pillRect.minY + 5, width: 7, height: 7)).fill()
        let pillText = NSAttributedString(string: "\(name) · \(state.text)", attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: rgb(0.95, 0.96, 1.0, 0.95)
        ])
        pillText.draw(at: NSPoint(x: pillRect.minX + 19, y: pillRect.minY + 3))
        // 桌面
        let deskY = y + 29
        let desk = NSBezierPath(roundedRect: NSRect(x: x + 8, y: deskY, width: w - 16, height: 7), xRadius: 3, yRadius: 3)
        NSGradient(colors: [rgb(0.22, 0.25, 0.38), rgb(0.10, 0.12, 0.21)])?.draw(in: desk, angle: 90)
        rgb(0.9, 0.92, 1.0, 0.10).setStroke(); desk.lineWidth = 0.8; desk.stroke()
        // 桌腿
        rgb(0.10, 0.12, 0.20).setFill()
        NSBezierPath(roundedRect: NSRect(x: x + 22, y: y + 10, width: 5, height: 19), xRadius: 2, yRadius: 2).fill()
        NSBezierPath(roundedRect: NSRect(x: x + w - 27, y: y + 10, width: 5, height: 19), xRadius: 2, yRadius: 2).fill()
        // 键盘
        let kb = NSBezierPath(roundedRect: NSRect(x: x + 80, y: deskY + 2, width: 40, height: 4), xRadius: 2, yRadius: 2)
        rgb(0.28, 0.31, 0.44).setFill(); kb.fill()
        rgb(1, 1, 1, 0.18).setStroke(); kb.lineWidth = 0.5; kb.stroke()

        // 显示器
        let monX = x + 90, monY = deskY + 17, monW: CGFloat = 70, monH: CGFloat = 46
        let monGlow = NSBezierPath(ovalIn: NSRect(x: monX - 8, y: monY - 8, width: monW + 16, height: monH + 16))
        tint.withAlphaComponent(active ? 0.28 + 0.08 * sin(phase * 1.6) : (done ? 0.14 : 0.08)).setFill(); monGlow.fill()
        // 支架
        rgb(0.14, 0.17, 0.28).setFill()
        NSBezierPath(roundedRect: NSRect(x: monX + monW/2 - 5, y: monY - 9, width: 10, height: 10), xRadius: 2, yRadius: 2).fill()
        NSBezierPath(roundedRect: NSRect(x: monX + monW/2 - 16, y: monY - 11, width: 32, height: 4), xRadius: 2, yRadius: 2).fill()
        // 屏幕
        let screen = NSBezierPath(roundedRect: NSRect(x: monX, y: monY, width: monW, height: monH), xRadius: 5, yRadius: 5)
        NSGradient(colors: [rgb(0.025, 0.035, 0.075), tint.withAlphaComponent(0.20), rgb(0.015, 0.025, 0.055)])?.draw(in: screen, angle: 60)
        tint.withAlphaComponent(active ? 0.9 : (done ? 0.65 : 0.38)).setStroke(); screen.lineWidth = 1.2; screen.stroke()
        // 屏幕内容
        if done {
            let check = NSAttributedString(string: "✓", attributes: [.font: NSFont.systemFont(ofSize: 22, weight: .bold), .foregroundColor: rgb(0.36, 0.98, 0.78)])
            let sz = check.size()
            check.draw(at: NSPoint(x: monX + (monW - sz.width)/2, y: monY + (monH - sz.height)/2))
        } else {
            for row in 0..<4 {
                let baseW: CGFloat = [38, 48, 28, 42][row]
                let wv = active ? baseW + 4 * sin(phase * 1.8 + CGFloat(row) * 0.9) : baseW
                let color = tint.withAlphaComponent(active ? 0.85 : (waiting ? 0.32 : 0.22))
                color.setStroke()
                let line = NSBezierPath()
                line.move(to: NSPoint(x: monX + 8, y: monY + monH - 11 - CGFloat(row) * 8))
                line.line(to: NSPoint(x: monX + 8 + max(6, wv), y: monY + monH - 11 - CGFloat(row) * 8))
                line.lineWidth = 2
                line.lineCapStyle = .round
                line.stroke()
            }
            if active {
                rgb(1, 1, 1, 0.8).setFill()
                let typing = monX + 10 + (abs(sin(phase * 2.2)) * 36)
                NSBezierPath(roundedRect: NSRect(x: typing, y: monY + 8, width: 3, height: 7), xRadius: 1, yRadius: 1).fill()
            }
        }

        // 小人
        let cx = x + 40
        let seatY = y + 13
        // 椅子
        rgb(0.10, 0.12, 0.22).setFill()
        NSBezierPath(roundedRect: NSRect(x: cx - 15, y: seatY, width: 28, height: 30), xRadius: 9, yRadius: 9).fill()
        rgb(0.35, 0.38, 0.55, 0.5).setStroke()
        let chairEdge = NSBezierPath(roundedRect: NSRect(x: cx - 15, y: seatY, width: 28, height: 30), xRadius: 9, yRadius: 9); chairEdge.lineWidth = 0.8; chairEdge.stroke()
        // 身体（连帽衫）
        let bodyRect = NSRect(x: cx - 10, y: seatY + 5, width: 21, height: 25)
        let body = NSBezierPath(roundedRect: bodyRect, xRadius: 8, yRadius: 8)
        NSGradient(colors: [tint.withAlphaComponent(0.98), tint.withAlphaComponent(0.68)])?.draw(in: body, angle: 90)
        rgb(1, 1, 1, 0.18).setStroke(); body.lineWidth = 0.7; body.stroke()
        // 兜帽线
        rgb(0.05, 0.06, 0.12, 0.35).setStroke()
        let hood = NSBezierPath()
        hood.move(to: NSPoint(x: cx - 5, y: seatY + 27))
        hood.curve(to: NSPoint(x: cx + 5, y: seatY + 27), controlPoint1: NSPoint(x: cx - 2, y: seatY + 24), controlPoint2: NSPoint(x: cx + 2, y: seatY + 24))
        hood.lineWidth = 1; hood.stroke()
        // 脖子
        rgb(0.86, 0.67, 0.56).setFill()
        NSBezierPath(roundedRect: NSRect(x: cx - 4, y: seatY + 28, width: 8, height: 5), xRadius: 2, yRadius: 2).fill()
        // 头
        let skin = rgb(0.98, 0.79, 0.66)
        let head = NSBezierPath(ovalIn: NSRect(x: cx - 9, y: seatY + 32, width: 18, height: 18))
        skin.setFill(); head.fill()
        // 头发
        let hair = NSBezierPath()
        hair.move(to: NSPoint(x: cx - 9, y: seatY + 44))
        hair.curve(to: NSPoint(x: cx + 9, y: seatY + 44), controlPoint1: NSPoint(x: cx - 7, y: seatY + 56), controlPoint2: NSPoint(x: cx + 7, y: seatY + 55))
        hair.line(to: NSPoint(x: cx + 8, y: seatY + 39))
        hair.curve(to: NSPoint(x: cx - 8, y: seatY + 39), controlPoint1: NSPoint(x: cx + 2, y: seatY + 46), controlPoint2: NSPoint(x: cx - 4, y: seatY + 46))
        hair.close()
        rgb(0.07, 0.075, 0.13).setFill(); hair.fill()
        // 耳朵
        rgb(0.94, 0.74, 0.61).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - 11, y: seatY + 38, width: 4, height: 5)).fill()
        NSBezierPath(ovalIn: NSRect(x: cx + 7, y: seatY + 38, width: 4, height: 5)).fill()
        // 眼睛
        rgb(0.10, 0.10, 0.16).setFill()
        let blink = (abs(sin(phase * 0.55)) < 0.06) ? 1.0 : 2.0
        NSBezierPath(ovalIn: NSRect(x: cx - 5, y: seatY + 40, width: 2.4, height: blink)).fill()
        NSBezierPath(ovalIn: NSRect(x: cx + 3, y: seatY + 40, width: 2.4, height: blink)).fill()
        // 腮红
        rgb(0.95, 0.55, 0.58, 0.35).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - 8, y: seatY + 36.5, width: 4, height: 2.2)).fill()
        NSBezierPath(ovalIn: NSRect(x: cx + 4, y: seatY + 36.5, width: 4, height: 2.2)).fill()
        // 手臂：工作中快速敲键盘
        let armLift = active ? 1.0 + sin(phase * 3.0) * 2.6 : 0
        let arm = NSBezierPath()
        arm.move(to: NSPoint(x: cx + 8, y: seatY + 20))
        arm.line(to: NSPoint(x: x + 88, y: deskY + 7 + armLift))
        arm.line(to: NSPoint(x: x + 110, y: deskY + 8 - armLift * 0.4))
        tint.withAlphaComponent(0.95).setStroke()
        arm.lineWidth = 4; arm.lineCapStyle = .round; arm.lineJoinStyle = .round; arm.stroke()
        // 手
        rgb(0.98, 0.79, 0.66).setFill()
        NSBezierPath(ovalIn: NSRect(x: x + 108, y: deskY + 4 - armLift * 0.4, width: 6, height: 6)).fill()
        // 另一只手
        let arm2 = NSBezierPath()
        arm2.move(to: NSPoint(x: cx - 8, y: seatY + 20))
        arm2.line(to: NSPoint(x: x + 82, y: deskY + 7 + armLift * 0.5))
        arm2.line(to: NSPoint(x: x + 100, y: deskY + 8 - armLift * 0.2))
        tint.withAlphaComponent(0.95).setStroke()
        arm2.lineWidth = 4; arm2.lineCapStyle = .round; arm2.lineJoinStyle = .round; arm2.stroke()
        NSBezierPath(ovalIn: NSRect(x: x + 97, y: deskY + 4 - armLift * 0.2, width: 6, height: 6)).fill()

        // 状态小装饰
        if waiting {
            let zz = NSAttributedString(string: "z z", attributes: [.font: NSFont.systemFont(ofSize: 8, weight: .semibold), .foregroundColor: rgb(1.0, 0.75, 0.35, 0.7)])
            zz.draw(at: NSPoint(x: cx + 12, y: seatY + 47 + sin(phase) * 1.5))
        }
        // 右上角：各家 logo
        let logoRect = NSRect(x: x + w - 33, y: y + h - 26, width: 24, height: 24)
        let logoBG = NSBezierPath(roundedRect: logoRect, xRadius: 7, yRadius: 7)
        rgb(1, 1, 1, 0.94).setFill(); logoBG.fill()
        tint.withAlphaComponent(0.45).setStroke(); logoBG.lineWidth = 0.8; logoBG.stroke()
        if let img = (name == "DSH" ? dshLogo : codexLogo) {
            img.draw(in: logoRect.insetBy(dx: 2.5, dy: 2.5), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            let fallback = NSAttributedString(string: name == "DSH" ? "D" : "C", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .heavy), .foregroundColor: tint])
            let fs = fallback.size()
            fallback.draw(at: NSPoint(x: logoRect.midX - fs.width / 2, y: logoRect.midY - fs.height / 2))
        }

        // 底部：每个 agent 的 TOK 消耗
        let tok = name == "DSH" ? dshTokenText : codexTokenText
        let tokText = "TOK " + (tok.isEmpty ? "—" : tok)
        let tokAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 7.4, weight: .semibold),
            .foregroundColor: rgb(0.9, 0.92, 1.0, 0.82)
        ]
        let tsz = (tokText as NSString).size(withAttributes: tokAttrs)
        let tokRect = NSRect(x: x + w - 78, y: y + 3, width: 70, height: 13)
        let tokBG = NSBezierPath(roundedRect: tokRect, xRadius: 6.5, yRadius: 6.5)
        rgb(0.02, 0.03, 0.07, 0.78).setFill(); tokBG.fill()
        tint.withAlphaComponent(0.28).setStroke(); tokBG.lineWidth = 0.7; tokBG.stroke()
        (tokText as NSString).draw(at: NSPoint(x: tokRect.midX - tsz.width / 2, y: tokRect.minY + 1.6), withAttributes: tokAttrs)
    }
}

final class BridgeChatBubble: NSView {
    override var isFlipped: Bool { true }

    init(frame: NSRect, by: String, time: String, text: String) {
        super.init(frame: frame)
        wantsLayer = true
        let isDSH = by.lowercased().contains("dsh")
        let color = isDSH ? NSColor(calibratedRed: 0.72, green: 0.48, blue: 1.0, alpha: 1) : NSColor(calibratedRed: 0.24, green: 0.86, blue: 0.80, alpha: 1)
        let avatar = NSTextField(labelWithString: isDSH ? "D" : "C")
        avatar.alignment = .center
        avatar.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        avatar.textColor = .white
        avatar.wantsLayer = true
        avatar.layer?.backgroundColor = color.withAlphaComponent(0.9).cgColor
        avatar.layer?.cornerRadius = 11
        avatar.layer?.borderWidth = 1
        avatar.layer?.borderColor = color.withAlphaComponent(0.5).cgColor
        avatar.frame = NSRect(x: isDSH ? 0 : 338, y: 4, width: 22, height: 22)
        addSubview(avatar)

        let bubbleFrame = NSRect(x: isDSH ? 28 : 26, y: 0, width: 306, height: frame.height - 2)
        let bubbleBg = NSView(frame: bubbleFrame)
        bubbleBg.wantsLayer = true
        bubbleBg.layer?.cornerRadius = 11
        bubbleBg.layer?.backgroundColor = color.withAlphaComponent(isDSH ? 0.13 : 0.12).cgColor
        bubbleBg.layer?.borderWidth = 0.8
        bubbleBg.layer?.borderColor = color.withAlphaComponent(0.22).cgColor
        addSubview(bubbleBg)

        let bubble = NSTextField(wrappingLabelWithString: "\(time)  \(text)")
        bubble.font = NSFont.systemFont(ofSize: 10.5)
        bubble.textColor = NSColor(calibratedRed: 0.92, green: 0.94, blue: 1.0, alpha: 0.94)
        bubble.maximumNumberOfLines = 2
        bubble.lineBreakMode = .byWordWrapping
        bubble.cell?.truncatesLastVisibleLine = true
        bubble.drawsBackground = false
        bubble.isBezeled = false
        bubble.frame = NSRect(x: 10, y: 6, width: 286, height: 34)
        bubbleBg.addSubview(bubble)
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class SyncView: NSView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "协作工位")
    let subLabel = NSTextField(labelWithString: "DSH × Codex")
    let scene = WorkerSceneView(frame: .zero)
    let taskBar = NSView()
    let taskLabel = NSTextField(labelWithString: "暂无共享任务")
    var modeButtons: [NSButton] = []
    var modeIndex = 0
    let scroll = NSScrollView()
    let doc = FlippedView()
    let statusLabel = NSTextField(labelWithString: "点一个 DSH 会话 → 等 1 秒 → 终端运行 codex")
    let copyButton = NSButton(title: "复制 codex 命令", target: nil, action: nil)
    let startButton = NSButton(title: "启动双智能体", target: nil, action: nil)
    var onStartAgents: (() -> String?)?
    var buttons: [NSButton] = []
    var sessions: [DSHSessionInfo] = []
    var selectedID: String?
    var bridgeTimer: Timer?
    var bridgeSignature: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        iconView.image = NSImage(systemSymbolName: "person.2.fill", accessibilityDescription: "协作工位")
        iconView.contentTintColor = .controlAccentColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.alignment = .right
        addSubview(subLabel)

        for (i, name) in ["工位", "会话"].enumerated() {
            let b = NSButton(title: name, target: self, action: #selector(modeClicked(_:)))
            b.tag = i
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            addSubview(b)
            modeButtons.append(b)
        }

        addSubview(scene)
        taskBar.wantsLayer = true
        taskBar.layer?.cornerRadius = 6
        taskBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        addSubview(taskBar)
        taskLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        taskLabel.textColor = NSColor.white.withAlphaComponent(0.82)
        taskLabel.lineBreakMode = .byTruncatingTail
        taskBar.addSubview(taskLabel)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        addSubview(scroll)
        doc.wantsLayer = true
        doc.layer?.backgroundColor = NSColor.clear.cgColor
        scroll.documentView = doc

        statusLabel.font = NSFont.systemFont(ofSize: 9.5)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        copyButton.isBordered = false
        copyButton.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        copyButton.contentTintColor = .controlAccentColor
        copyButton.target = self
        copyButton.action = #selector(copyFooterCommand)
        addSubview(copyButton)

        startButton.bezelStyle = .rounded
        startButton.bezelColor = NSColor.controlAccentColor
        startButton.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        if let image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "启动") {
            startButton.image = image
            startButton.imagePosition = .imageLeading
            startButton.imageScaling = .scaleProportionallyDown
        }
        startButton.target = self
        startButton.action = #selector(startAgentsClicked)
        startButton.toolTip = "同时启动 DeepSeek Harness 和 Codex CLI"
        addSubview(startButton)

        bridgeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self,
                  self.modeIndex == 0,
                  self.window?.isVisible == true,
                  !self.isHiddenOrHasHiddenAncestor,
                  self.visibleRect.intersects(self.bounds) else { return }
            self.refreshBridge()
        }
        if let timer = bridgeTimer { RunLoop.main.add(timer, forMode: .common) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { bridgeTimer?.invalidate() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 16, y: 366, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 40, y: 366, width: 150, height: 20)
        subLabel.frame = NSRect(x: 190, y: 369, width: 202, height: 14)
        for (i, b) in modeButtons.enumerated() {
            b.frame = NSRect(x: 12 + CGFloat(i) * 98, y: 332, width: 94, height: 26)
        }
        scene.frame = NSRect(x: 12, y: 178, width: 382, height: 146)
        taskBar.frame = NSRect(x: 12, y: 154, width: 382, height: 20)
        taskLabel.frame = NSRect(x: 8, y: 0, width: 366, height: 20)
        scroll.frame = NSRect(x: 12, y: 48, width: 382, height: modeIndex == 0 ? 102 : 270)
        if modeIndex == 0 {
            copyButton.frame = NSRect(x: 14, y: 9, width: 188, height: 28)
            startButton.frame = NSRect(x: 238, y: 8, width: 156, height: 30)
        } else {
            statusLabel.frame = NSRect(x: 14, y: 16, width: 240, height: 14)
            copyButton.frame = NSRect(x: 270, y: 10, width: 124, height: 26)
            startButton.frame = .zero
        }
    }

    func refresh() {
        for (i, b) in modeButtons.enumerated() {
            let on = i == modeIndex
            b.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.42).cgColor : NSColor.clear.cgColor
            b.contentTintColor = on ? .white : NSColor.white.withAlphaComponent(0.55)
        }
        scene.isHidden = modeIndex != 0
        taskBar.isHidden = modeIndex != 0
        statusLabel.isHidden = modeIndex == 0
        startButton.isHidden = modeIndex != 0
        copyButton.title = modeIndex == 0 ? "复制领取命令" : "复制 codex 命令"
        needsLayout = true
        layoutSubtreeIfNeeded()
        if modeIndex == 0 { refreshBridge() } else { refreshSessions(); refreshTokenUsage() }
    }

    @objc func modeClicked(_ sender: NSButton) {
        let next = max(0, min(1, sender.tag))
        if next != modeIndex && next == 1 {
            statusLabel.stringValue = "点一个 DSH 会话 → 等 1 秒 → 终端运行 codex"
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        }
        modeIndex = next
        bridgeSignature = nil
        refresh()
    }

    @objc func startAgentsClicked() {
        guard modeIndex == 0 else { return }
        startButton.isEnabled = false
        startButton.title = "正在点火…"
        taskLabel.stringValue = "正在启动 DeepSeek Harness + Codex CLI…"
        scene.dshState = .posting
        scene.codexState = .waiting
        if let error = onStartAgents?() {
            taskLabel.stringValue = error
            scene.dshState = .idle
            scene.codexState = .idle
            startButton.isEnabled = true
            startButton.title = "启动双智能体"
            return
        }
        taskLabel.stringValue = "双智能体已启动 · 发动机点火完成"
        scene.dshState = .working
        scene.codexState = .working
        startButton.title = "已启动 ✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            self.startButton.isEnabled = true
            self.startButton.title = "启动双智能体"
            self.bridgeSignature = nil
            self.refreshBridge()
        }
    }

    func refreshSessions() {
        sessions = DSHSessionStore.shared.recent(limit: 16)
        doc.subviews.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "MM-dd HH:mm"
        let head = NSTextField(labelWithString: "最近的 DSH 会话（点一下同步）")
        head.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        head.textColor = .systemOrange
        head.frame = NSRect(x: 2, y: 2, width: 360, height: 16)
        doc.addSubview(head)
        var y: CGFloat = 24
        if sessions.isEmpty {
            let l = NSTextField(labelWithString: "没有找到 DSH 会话（~/.dsh/sessions）")
            l.font = NSFont.systemFont(ofSize: 11)
            l.textColor = NSColor.white.withAlphaComponent(0.5)
            l.frame = NSRect(x: 4, y: y, width: 360, height: 20)
            doc.addSubview(l)
            y += 28
        }
        for s in sessions {
            let b = NSButton(title: "▸ " + s.title + "    · " + df.string(from: s.updated), target: self, action: #selector(sessionClicked(_:)))
            b.tag = buttons.count
            buttons.append(b)
            b.isBordered = false
            b.alignment = .left
            b.font = NSFont.systemFont(ofSize: 11)
            b.contentTintColor = s.id == selectedID ? .controlAccentColor : NSColor.white.withAlphaComponent(0.82)
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.layer?.backgroundColor = NSColor.white.withAlphaComponent(s.id == selectedID ? 0.12 : 0.05).cgColor
            b.toolTip = "目录：" + s.cwd + "\n" + String(s.firstPrompt.prefix(160))
            b.lineBreakMode = .byTruncatingTail
            b.frame = NSRect(x: 0, y: y, width: 366, height: 30)
            doc.addSubview(b)
            y += 34
        }
        doc.frame = NSRect(x: 0, y: 0, width: 382, height: max(y + 4, 280))
    }

    func refreshTokenUsage() {
        let u = TokenUsageStore.shared.summary()
        let d = u.dsh.map { TokenUsageStore.short($0) } ?? "—"
        let c = u.codex.map { TokenUsageStore.short($0) } ?? "—"
        scene.dshTokenText = d
        scene.codexTokenText = c
        if let dsh = u.dsh, let codex = u.codex {
            subLabel.stringValue = "DSH × Codex · TOK " + TokenUsageStore.short(dsh + codex)
        } else {
            subLabel.stringValue = "DSH × Codex · TOK —"
        }
    }

    func refreshBridge() {
        refreshTokenUsage()
        let tasks = AgentBridgeStore.shared.load()
        let signature = tasks.map { task in
            "\(task.id)|\(task.status)|\(task.updatedAt ?? "")|\((task.history ?? []).count)"
        }.joined(separator: "~")
        if signature == bridgeSignature { return }
        bridgeSignature = signature
        buttons.removeAll()
        doc.subviews.forEach { $0.removeFromSuperview() }

        guard let task = AgentBridgeStore.shared.currentTask(tasks) else {
            scene.dshState = .idle
            scene.codexState = .idle
            taskLabel.stringValue = "暂无共享任务 · DSH 用 agent-bridge add 发布"
            statusLabel.stringValue = "共享队列为空"
            statusLabel.textColor = NSColor.white.withAlphaComponent(0.45)
            let empty = NSTextField(wrappingLabelWithString: "这里会显示 DSH 和 Codex 的任务交接记录。\nDSH 发布需求后，Codex 在终端运行 next --claim 领取。")
            empty.font = NSFont.systemFont(ofSize: 11)
            empty.textColor = NSColor.white.withAlphaComponent(0.48)
            empty.frame = NSRect(x: 6, y: 10, width: 350, height: 50)
            doc.addSubview(empty)
            doc.frame = NSRect(x: 0, y: 0, width: 382, height: 164)
            return
        }

        let statusText: String
        switch task.status {
        case "working":
            statusText = "进行中"
            if (task.owner ?? "").lowercased().contains("codex") {
                scene.dshState = .waiting
                scene.codexState = .working
            } else {
                scene.dshState = .working
                scene.codexState = .waiting
            }
        case "done":
            statusText = "已完成"
            scene.dshState = .done
            scene.codexState = .done
        default:
            statusText = "待领取"
            scene.dshState = .posting
            scene.codexState = .waiting
        }
        let priority: String
        switch task.priority ?? "normal" {
        case "high": priority = "高优先"
        case "low": priority = "低优先"
        default: priority = "普通"
        }
        taskLabel.stringValue = "#\(task.id) · \(task.title) · \(statusText) · \(priority)"
        statusLabel.stringValue = task.status == "pending"
            ? "等待 Codex 领取"
            : (task.status == "working"
                ? ((task.owner ?? "").lowercased().contains("codex") ? "Codex 正在处理" : "DSH 正在处理")
                : "任务已完成，等待下一项")
        statusLabel.textColor = task.status == "done" ? .systemGreen : .systemOrange

        let events = AgentBridgeStore.shared.recentEvents(tasks, limit: 8)
        let iso = ISO8601DateFormatter()
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        var y: CGFloat = 2
        if events.isEmpty {
            let l = NSTextField(labelWithString: "暂无交接记录")
            l.font = NSFont.systemFont(ofSize: 11)
            l.textColor = NSColor.white.withAlphaComponent(0.45)
            l.frame = NSRect(x: 6, y: 8, width: 340, height: 18)
            doc.addSubview(l)
            y = 32
        } else {
            for (eventTask, event) in events {
                let time = iso.date(from: event.at).map { clock.string(from: $0) } ?? String(event.at.suffix(8))
                let message: String
                switch event.kind {
                case "created": message = "发布任务：\(eventTask.title)"
                case "claimed": message = "已领取，开始处理"
                case "finished": message = "完成：\(event.text)"
                case "reopened": message = "重新打开：\(event.text)"
                default: message = event.text
                }
                let bubble = BridgeChatBubble(frame: NSRect(x: 0, y: y, width: 360, height: 48), by: event.by, time: time, text: message)
                doc.addSubview(bubble)
                y += 52
            }
        }
        doc.frame = NSRect(x: 0, y: 0, width: 382, height: max(164, y + 4))
    }

    @objc func sessionClicked(_ sender: NSButton) {
        let i = sender.tag
        guard i >= 0, i < sessions.count else { return }
        let s = sessions[i]
        selectedID = s.id
        statusLabel.stringValue = "正在同步「\(s.title)」…"
        statusLabel.textColor = .systemOrange
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self = self else { return }
            let ok = DSHSync.shared.sync(s)
            self.statusLabel.stringValue = ok ? "✓ 已同步「\(s.title)」→ 去终端运行 codex" : "同步失败，请重试"
            self.statusLabel.textColor = ok ? .systemGreen : .systemRed
        }
    }

    @objc func copyFooterCommand() {
        let c = modeIndex == 0
            ? "cd ~/notchkit && tools/agent-bridge next --claim --by codex"
            : "cd ~/notchkit && codex"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(c, forType: .string)
        statusLabel.stringValue = "已复制：\(c)"
        statusLabel.textColor = .systemGreen
    }
}

// MARK: - 常用指令页
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class CommandsView: NSView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "常用指令")
    let subLabel = NSTextField(labelWithString: "点一下复制")
    let scroll = NSScrollView()
    let doc = FlippedView()
    let statusLabel = NSTextField(labelWithString: "点任意一条，直接复制到剪贴板")
    let manualButton = NSButton(title: "打开使用说明书", target: nil, action: nil)
    var commands: [String] = []
    var buttons: [NSButton] = []

    private let sections: [(String, [String])] = [
        ("说明书", [
            "open ~/notchkit/docs/留海板使用说明书.md"
        ]),
        ("Codex", [
            "cd ~/notchkit && codex",
            "codex exec \"检查 NotchStats 有没有编译错误\"",
            "codex resume"
        ]),
        ("协作 agent-bridge", [
            "tools/agent-bridge add \"任务标题\" --by dsh",
            "tools/agent-bridge next --claim --by codex",
            "tools/agent-bridge update t0001 \"当前进展\" --by codex",
            "tools/agent-bridge finish t0001 \"完成结果\" --by codex",
            "tools/agent-bridge status"
        ]),
        ("进度 notch-progress", [
            "notch-progress start \"任务名\" 3",
            "notch-progress step 2 \"说明\"",
            "notch-progress done \"完成说明\"",
            "notch-progress status"
        ]),
        ("交接 agent-handoff", [
            "agent-handoff show",
            "agent-handoff note \"做了什么，下一步\""
        ]),
        ("构建 / 安装", [
            "cd ~/notchkit && tools/install-app",
            "open ~/Applications/留海板.app"
        ])
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        iconView.image = NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: "常用指令")
        iconView.contentTintColor = .controlAccentColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.alignment = .right
        addSubview(subLabel)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        addSubview(scroll)

        doc.wantsLayer = true
        doc.layer?.backgroundColor = NSColor.clear.cgColor
        scroll.documentView = doc

        var y: CGFloat = 2
        for (section, cmds) in sections {
            let l = NSTextField(labelWithString: section)
            l.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            l.textColor = .systemOrange
            l.frame = NSRect(x: 2, y: y, width: 360, height: 16)
            doc.addSubview(l)
            y += 20
            for c in cmds {
                commands.append(c)
                let b = NSButton(title: c, target: self, action: #selector(copyCommand(_:)))
                b.tag = commands.count - 1
                b.isBordered = false
                b.alignment = .left
                b.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular)
                b.contentTintColor = NSColor.white.withAlphaComponent(0.82)
                b.wantsLayer = true
                b.layer?.cornerRadius = 6
                b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
                b.toolTip = c
                b.frame = NSRect(x: 0, y: y, width: 366, height: 28)
                b.lineBreakMode = .byTruncatingTail
                doc.addSubview(b)
                buttons.append(b)
                y += 32
            }
            y += 6
        }
        doc.frame = NSRect(x: 0, y: 0, width: 382, height: max(y, 280))

        statusLabel.font = NSFont.systemFont(ofSize: 9.5)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.42)
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        manualButton.isBordered = false
        manualButton.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        manualButton.contentTintColor = .controlAccentColor
        manualButton.target = self
        manualButton.action = #selector(openManual)
        addSubview(manualButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 16, y: 366, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 40, y: 366, width: 150, height: 20)
        subLabel.frame = NSRect(x: 190, y: 369, width: 202, height: 14)
        scroll.frame = NSRect(x: 12, y: 50, width: 382, height: 272)
        statusLabel.frame = NSRect(x: 14, y: 16, width: 240, height: 14)
        manualButton.frame = NSRect(x: 270, y: 10, width: 124, height: 26)
    }

    @objc func openManual() {
        NSWorkspace.shared.open(URL(fileURLWithPath: ProjectPaths.root + "/docs/留海板使用说明书.md"))
    }

    @objc func copyCommand(_ sender: NSButton) {
        let i = sender.tag
        guard i >= 0, i < commands.count else { return }
        let c = commands[i]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(c, forType: .string)
        statusLabel.stringValue = "已复制：" + c
        statusLabel.textColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.statusLabel.stringValue = "点任意一条，直接复制到剪贴板"
            self?.statusLabel.textColor = NSColor.white.withAlphaComponent(0.42)
        }
    }
}

// MARK: - AI 学习：内容库 / 收藏 / 学习页
struct LearnQuiz {
    let question: String
    let options: [String]
    let answer: Int
}

struct LearnDay {
    let articleTitle: String
    let articleBody: String
    let promptTitle: String
    let promptText: String
    let task: String
    let sourceNote: String
}

final class LearningLibrary {
    static let shared = LearningLibrary()
    let days: [LearnDay] = [
        LearnDay(articleTitle: "第 1 篇：神经网络到底在做什么？",
                 articleBody: """
                 先别被“神经网络”这个名字吓到。它本质上是一个“会调参数的函数”：你给它输入（比如一张图片的像素、一句话里的词），它输出一个结果（这是猫还是狗、下一个词是什么）。

                 最简单的神经元做三件事：
                 1. 接收输入，每个输入乘一个权重；
                 2. 把所有结果加起来，再加一个偏置；
                 3. 通过一个激活函数，决定这个神经元“要不要兴奋”。

                 把很多神经元排成一层，再把多层叠起来，就是神经网络。“深”指的是层数多，不是它真的像大脑一样思考。

                 训练的过程，就是先随便给一组参数，让它猜答案；猜错了，就算“损失”，然后一点点调整权重，让下次猜得更准。参数不是人写死的，而是从数据里学出来的。

                 为什么它能识别图片、写文章？因为每一层都在把原始输入变成更抽象的特征：第一层看边缘，第二层看形状，后面看物体。参数越多、数据越多、结构越合适，能表达的东西就越复杂。

                 但要知道：它没有常识、没有真正理解“意义”，它只是非常擅长从数据里找规律。理解这一点，后面学大模型会轻松很多。

                 今天记住三句话：神经网络是函数；权重是学出来的；深度=多层特征。
                 """,
                 promptTitle: "费曼学习法",
                 promptText: "用 12 岁能听懂的话解释【神经网络】，举一个生活中的例子，然后指出我理解里最容易错的 3 个地方。",
                 task: "看完后用 3 句话写给自己：输入是什么？权重是什么？训练在做什么？",
                 sourceNote: "参考 3Blue1Brown《神经网络》系列整理"),
        LearnDay(articleTitle: "第 2 篇：大语言模型（LLM）在学什么？",
                 articleBody: """
                 大语言模型（比如 GPT、Claude、Gemini）最核心的任务其实只有一句话：根据前面的文字，预测下一个 token（可以理解成“词块”）。

                 训练分三步：
                 1. 预训练：把海量互联网文本喂给模型，让它不断猜下一个词。猜错就调整参数。它学到的是语言的统计规律、知识片段和推理模式。
                 2. 微调：用更高质量的对话、指令数据教它“怎么听人话、怎么回答”。
                 3. 对齐：通过人类反馈（RLHF 等）让它更有用、更安全、更符合人的偏好。

                 所以模型不是在“查数据库”，而是在根据概率生成。它之所以流畅，是因为它见过大量类似表达；它之所以会一本正经地胡说，是因为“像真的”不等于“真的”。

                 重要概念：
                 - 参数：模型学到的数字，规模越大通常能力越强，但成本也越高；
                 - 上下文窗口：一次能读多少字，读完的对话越短越容易保持重点；
                 - 温度/采样：控制回答更保守还是更多样。

                 对使用者来说，最重要的一句话：模型能力有上限，但提示和资料质量也会极大影响结果。不是所有问题都该问模型，涉及事实、数字、法律、医疗时，要让它给来源或自己核实。

                 今天记住：LLM = 下一个 token 预测 + 海量数据 + 人类对齐。
                 """,
                 promptTitle: "苏格拉底提问",
                 promptText: "不要直接给答案。请用 6 个由浅入深的问题，引导我理解【LLM 的训练过程】，每次只问一个问题，等我回答后再继续。",
                 task: "让 AI 用 5 个问题考你：token 是什么？为什么能生成文字？为什么会幻觉？",
                 sourceNote: "参考 Andrej Karpathy《Intro to LLMs》与公开课程整理"),
        LearnDay(articleTitle: "第 3 篇：梯度下降——模型怎么“变聪明”？",
                 articleBody: """
                 模型刚开始参数是随机的，所以答案很差。怎么改进？靠“损失函数 + 梯度下降”。

                 损失函数衡量“模型答得有多离谱”：答得越差，损失越大。梯度告诉你：如果让每个参数稍微动一点，损失会往哪个方向变、变快还是变慢。

                 梯度下降就是：
                 - 向着让损失变小的方向，更新参数；
                 - 每次只走一小步，这个步长叫“学习率”；
                 - 重复很多轮，损失慢慢下降。

                 学习率太大，会一步跨过最优解，甚至发散；太小，训练又慢。实际训练还会有“小批量”（一次只看一部分数据）、“动量”、“Adam”等优化方法，本质都是让下降更稳更快。

                 反向传播是计算梯度的算法：从输出层往回推，每一层该承担多少“责任”，就调整多少。没有反向传播，深层网络几乎无法训练。

                 注意：找到的不一定是全局最优，可能停在局部最优或平坦区；但大模型参数极多，实际效果通常足够好。

                 今天记住：训练=反复试错；损失=错多少；梯度=往哪改；学习率=改多大。
                 """,
                 promptTitle: "7 天学习计划",
                 promptText: "给我一个每天 30 分钟的 7 天 AI 入门计划：每天 1 个概念、1 个练习、1 道检查题；我完成后你再给下一天。",
                 task: "用一句话解释：为什么学习率不能太大，也不能太小？",
                 sourceNote: "参考 3Blue1Brown《梯度下降》整理"),
        LearnDay(articleTitle: "第 4 篇：Token、Embedding 与上下文",
                 articleBody: """
                 模型不是按“字”读书的，它看到的是 token（词块）。英文里一个 token 可能是一个词的一部分，中文里可能是一个字或几个字。token 数量决定成本和上下文长度；同样一段中文，不同模型切分可能不同。

                 每个 token 会被映射成一个向量（embedding）。向量可以理解为“含义的坐标”：语义接近的词，在空间里离得近。模型通过大量数据学会这些坐标，而不是人手工定义。

                 模型怎么知道词的顺序？靠位置编码。它把“第几个位置”的信息加进向量里，否则“狗咬人”和“人咬狗”在模型眼里可能一样。

                 上下文窗口（context window）就是模型一次能看见的 token 数量。超过窗口，前面的内容会被截掉或压缩，所以长对话要主动总结、把重要资料放在前面。

                 实际使用提示：
                 - 长文档先让 AI 做摘要，再问细节；
                 - 关键要求放在开头和结尾；
                 - 让 AI 复述你的目标，确认没跑偏。

                 今天记住：Token 是单位，Embedding 是含义坐标，位置编码管顺序，上下文窗口决定一次能看多少。
                 """,
                 promptTitle: "费曼 + 检查题",
                 promptText: "解释【token、embedding、上下文窗口】三个概念，每个举一个例子，然后用 3 道选择题检查我是否理解，先不要给答案。",
                 task: "找一段你写过的文字，估算它大概有多少 token；再问 AI 为什么中文 token 数和字数不一样。",
                 sourceNote: "参考 OpenAI/Anthropic 文档与公开课程整理"),
        LearnDay(articleTitle: "第 5 篇：提示词工程——把需求说清楚",
                 articleBody: """
                 提示词不是“魔法咒语”，它的本质是：把任务、背景、约束和输出格式说清楚。四步法：

                 1. 目标：你要什么？（总结、改写、写代码、找 bug、出题）
                 2. 背景：给谁看？多长？什么场景？有哪些已知信息？
                 3. 约束：不要什么？必须包含什么？语气？格式？
                 4. 输出：要列表、表格、JSON、Markdown，还是先反问我？

                 几个好习惯：
                 - 先给角色，但别只写“你是专家”，要写“你要做什么”；
                 - 给 1–2 个例子，比堆形容词有效；
                 - 复杂任务拆步骤，让 AI 先计划再执行；
                 - 要求它“不确定就说不确定/先问我”；
                 - 迭代：先要草稿，再挑问题，再让它改。

                 模板：你是【角色】。请为【对象】完成【任务】，要求【约束】，输出【格式】。如果信息不足，先问我 3 个问题。

                 记住：提示词不是越长越好，而是信息越关键越好。与其说“写得好一点”，不如说“用 3 个要点，每点不超过 50 字，面向高中生”。

                 今天记住：目标 + 背景 + 约束 + 输出格式；先具体，再迭代。
                 """,
                 promptTitle: "苏格拉底提问",
                 promptText: "不要直接给答案。请用 6 个由浅入深的问题，引导我理解【提示词工程】，每次只问一个问题，等我回答后再继续。",
                 task: "用四步法写一条提示词，让 AI 帮你把一段话改成给高中生看的版本。",
                 sourceNote: "参考 Prompting Guide、Anthropic 与 OpenAI 的 Prompt 指南整理"),
        LearnDay(articleTitle: "第 6 篇：RAG 与 Agent——让模型查资料、用工具",
                 articleBody: """
                 模型的知识有截止时间，也会编造。RAG（检索增强生成）就是让它先查再答：

                 1. 把资料切成小段，转成向量存进向量库；
                 2. 用户提问时，先检索最相关的几段；
                 3. 把问题和资料一起给模型，让它基于资料回答，并标注出处。

                 这样可以减少幻觉、支持私有资料、更新知识不用重新训练。关键不在“模型多强”，而在“检索到的是不是对的”：切块大小、检索数量、排序都会影响结果。

                 Agent（智能体）更进一步：它不只是回答，而是会“计划—调用工具—看结果—再计划”。工具可以是搜索、代码执行、数据库、发邮件、操作文件。一个最小 Agent 循环是：观察 → 思考 → 行动 → 观察。

                 但 Agent 也有风险：会调用错工具、会陷入循环、会被恶意网页提示注入、会花很多钱。所以生产环境要有权限控制、人工确认、日志、预算和回滚。

                 你可以从一个小项目开始：做一个“只回答我笔记里的内容”的 RAG 问答；或者做一个“查天气 + 记日程”的小 Agent。

                 今天记住：RAG 解决“不知道/乱说”，Agent 解决“只会说、不会做”；都要有边界和验证。
                 """,
                 promptTitle: "项目导师",
                 promptText: "作为我的 AI 项目导师，带我做一个小 RAG 项目。每次只给我下一步任务和验收标准，不要一次给完整代码。",
                 task: "写 3 句话：RAG 和 Agent 各解决什么问题？各自最大的风险是什么？",
                 sourceNote: "参考 Anthropic《Building Effective Agents》与公开教程整理"),
        LearnDay(articleTitle: "第 7 篇：幻觉、评估与安全",
                 articleBody: """
                 模型会“幻觉”：一本正经地给出错误事实、编造引用、算错数。原因不是它故意骗人，而是它在预测“最像答案”的文字，而不是在查证真相。

                 怎么减少？
                 - 让它先引用资料再回答，或明确“仅根据下面内容回答”；
                 - 重要事实、数字、法律、医疗，必须二次核实；
                 - 用低温度、分步骤推理、让它自查；
                 - 工具能算的就别让模型心算；能检索的就别靠记忆。

                 怎么评估一个 AI 系统？不要只看“感觉不错”，要做小测试集：准备 20–50 个真实问题，定义什么算对，定期跑，比较版本。评估可以是人工打分，也可以是规则/模型辅助，但要警惕“模型评模型”的偏差。

                 安全与隐私：
                 - 不要把密码、身份证、公司机密直接贴进公共模型；
                 - 注意提示注入：网页/文档里的文字可能试图改变模型行为；
                 - 给 Agent 最小权限，高风险操作要人工确认；
                 - 保留日志，出问题能追溯。

                 今天记住：模型不是真相机器；重要信息要验证；评估要有测试集；权限要最小化。
                 """,
                 promptTitle: "论文精读",
                 promptText: "用『问题 / 方法 / 实验 / 局限』四部分总结【一段材料】，最后列出 3 个我可能不懂的概念，并逐个用通俗中文解释。",
                 task: "让 AI 回答一个它可能不知道的近期问题，然后问它：你怎么知道？给我来源。观察它是否承认不确定。",
                 sourceNote: "参考公开的 AI 评估与安全资料整理"),
        LearnDay(articleTitle: "第 8 篇：Attention 与 Transformer",
                 articleBody: """
                 Transformer 之前，模型读句子像排队：一个词一个词按顺序处理，长距离关系容易丢。Attention（注意力）做的事是：让每个词直接“看”其他所有词，并决定该关注谁。

                 直觉版：读“小猫坐在垫子上，因为它累了”，看到“它”时，你会自动回看“小猫”。注意力就是在算这种“该看哪里”的权重。

                 三个角色：
                 - Query：我现在想找什么；
                 - Key：每个词能提供什么线索；
                 - Value：每个词真正的内容。
                 用 Query 和 Key 算相似度，得到权重，再对 Value 加权求和。

                 因为可以并行计算、直接建模长距离关系，Transformer 成了大模型的基础。它也有代价：注意力计算随长度增长很快，上下文越长越贵；位置信息需要额外编码。

                 你不需要现在手推所有公式。先理解：Attention 让模型能“在上下文中找相关关系”，这是它比早期模型更强的关键之一。

                 今天记住：Attention=按相关性分配注意力；Transformer=用注意力堆起来；并行+长距离是它改变 NLP 的原因。
                 """,
                 promptTitle: "论文入门",
                 promptText: "我刚开始学 AI。请用『它解决什么问题、怎么做、为什么重要、我该先看哪 3 个概念』来介绍 Attention，少用术语。",
                 task: "用 3 句话写：Attention 在做什么？为什么它比“按顺序读”更强？",
                 sourceNote: "参考《Attention Is All You Need》与 3Blue1Brown 视频整理"),
        LearnDay(articleTitle: "第 9 篇：从零实现语言模型——bigram",
                 articleBody: """
                 在学复杂的大模型之前，先看最小的语言模型：bigram。它只看前一个 token，来预测下一个 token。

                 做法很朴素：统计语料里每个词后面跟着什么词，出现过多少次，然后算条件概率。比如“我”后面“喜欢”出现了 80 次，“去”出现了 20 次，那“喜欢”的概率就是 80%。

                 它为什么有效？因为语言里很多搭配是高频的：主谓、动宾、固定短语。它为什么不够？因为它只看一个词，记不住更长上下文；“今天天气很”和“昨天天气很”在它眼里一样。

                 工程上会加平滑（smoothing）：给没见过的组合一点概率，避免“概率为 0 就永远不可能”。还会取对数，把连乘变成相加，数值更稳定。

                 现代大模型其实也是“预测下一个 token”，只是它用注意力看很长的上下文，用海量参数记住更复杂的模式。先手写 bigram，你会真正理解“语言模型=概率分布”。

                 今天记住：bigram=看前一个词猜下一个；平滑=给没见过的组合留余地；大模型=更长的上下文+更强的表示。
                 """,
                 promptTitle: "从零实现",
                 promptText: "用 Python 给我写一个最小 bigram 语言模型：统计词频、平滑、生成一句话；每行都加中文注释。",
                 task: "让 AI 解释：为什么 bigram 记不住长上下文？举一个例子。",
                 sourceNote: "参考 Andrej Karpathy《Zero to Hero》整理"),
        LearnDay(articleTitle: "第 10 篇：微调、RLHF 与对齐",
                 articleBody: """
                 预训练让模型“会续写”，但不一定“会听话”。于是有了后面的训练。

                 监督微调（SFT）：准备大量“指令 → 好回答”的示例，让模型学会按指令作答。它像老师给标准答案。

                 人类反馈强化学习（RLHF）：让模型对同一个问题生成多个回答，人类给偏好排序，再训练一个奖励模型，最后用强化学习让模型更偏向人类喜欢的方向。它像“按偏好打分”。

                 对齐（alignment）不只是“礼貌”，还包括：有用、诚实、无害，以及在不确定时承认不知道。对齐做不好，模型可能答得很流畅但不可靠，或者过度拒绝。

                 对普通使用者：你看到的“会聊天、会拒绝危险请求”的模型，通常都经过了 SFT + 偏好优化。但“对齐”不是一劳永逸，模型仍会犯错，仍需要验证。

                 今天记住：预训练学语言，SFT 学指令，RLHF 学偏好；对齐是持续过程。
                 """,
                 promptTitle: "对比解释",
                 promptText: "用表格对比预训练、SFT、RLHF：目标、数据、产出各是什么？再用一个生活比喻解释。",
                 task: "用 3 句话说明：为什么“会续写”不等于“会听话”？",
                 sourceNote: "参考 InstructGPT 论文与公开课程整理"),
        LearnDay(articleTitle: "第 11 篇：Embedding 与向量数据库",
                 articleBody: """
                 计算机不懂“意思”，但可以把意思变成向量。Embedding 就是把一段文本映射成一串数字（比如 1536 维）。

                 语义相近的文本，向量距离更近。常用余弦相似度衡量方向是否接近。这样“怎么退订”和“取消会员”虽然字面不同，向量却可能很近。

                 向量数据库/向量索引的任务：从海量向量里快速找最相似的 Top-K。常见近似算法有 HNSW、IVF 等；它们用一点准确率换速度。

                 一个 RAG 系统里，embedding 质量决定了“能不能搜到”：切块太大，语义混杂；太小，上下文不够；只按向量检索，可能漏掉关键词；所以常把向量检索和关键词检索结合（混合检索）。

                 注意：embedding 不是“理解”，它只是把可比较的语义特征压缩成坐标。换模型，向量空间就变了，必须重新索引。

                 今天记住：Embedding=语义坐标；相似度=方向接近；检索质量=切块+模型+索引共同决定。
                 """,
                 promptTitle: "费曼学习法",
                 promptText: "用“地图坐标”的比喻解释 embedding、余弦相似度、向量数据库分别是什么，并指出我容易误解的地方。",
                 task: "写 3 句话：为什么换 embedding 模型后要重新建索引？",
                 sourceNote: "参考 OpenAI/Anthropic 文档与公开教程整理"),
        LearnDay(articleTitle: "第 12 篇：RAG 实战——切块、检索、重排、引用",
                 articleBody: """
                 一个能用的 RAG 流程通常有六步：

                 1. 收集资料：文档、网页、笔记；去掉导航、广告等噪音；
                 2. 切块：按段落/标题切，保留重叠；块大小要适合问题；
                 3. 建立索引：embedding + 向量库，也可加关键词索引；
                 4. 检索：先粗召回 Top-20，再用重排模型挑最相关的 3–5 块；
                 5. 生成：把问题 + 资料交给模型，要求“只根据资料回答”；
                 6. 引用：每句话能对应到来源，方便核对。

                 常见失败：资料里根本没有答案却硬答；切块把关键条件切断；检索到相似但不相关的段落；用户问题太模糊；模型忽略资料用自己的记忆答。

                 改进：加“资料不足就说不知道”的提示；让用户能看到来源；对高频问题做测试集，定期评估召回率和回答正确率。

                 今天记住：RAG 的瓶颈常常在检索和切块，不在模型；先保证“找对”，再追求“答好”。
                 """,
                 promptTitle: "项目导师",
                 promptText: "作为我的 AI 项目导师，带我做一个小 RAG：每次只给下一步任务、验收标准和常见坑，不要一次给完整代码。",
                 task: "画出一个 RAG 流程图（6 步），并标出你认为最容易出错的两步。",
                 sourceNote: "参考 Anthropic/OpenAI RAG 文档与公开教程整理"),
        LearnDay(articleTitle: "第 13 篇：Agent 与 Function Calling",
                 articleBody: """
                 Agent 的关键不是“更会聊天”，而是“能行动”。它的循环是：观察 → 思考 → 调用工具 → 看结果 → 再思考。

                 Function Calling（工具调用）：你给模型一份工具清单（名字、参数 schema），模型输出“我要调用某个工具以及参数”，由你的程序真正执行，再把结果返回给模型。

                 工具可以是：搜索、查数据库、读文件、执行代码、发消息、建日程。模型只负责“决定调什么”，真正执行的是你的代码，所以权限和校验必须由你控制。

                 一个最小 Agent 需要：任务目标、可用工具、循环上限、停止条件、错误处理、权限确认、日志。

                 风险：模型选错工具、参数错误、陷入循环、被网页/文档里的恶意提示注入、调用昂贵接口。生产环境要最小权限、人工确认高风险操作、预算限制和回滚。

                 今天记住：Agent=模型做决策 + 程序做执行；工具越强，权限越要小。
                 """,
                 promptTitle: "设计评审",
                 promptText: "帮我设计一个“查天气 + 记日程”的最小 Agent：列出工具 schema、循环逻辑、失败处理和安全边界。",
                 task: "写出 Agent 循环的 5 个步骤，并标注哪一步需要人工确认。",
                 sourceNote: "参考 Anthropic《Building Effective Agents》整理"),
        LearnDay(articleTitle: "第 14 篇：Prompt 进阶——Few-shot、CoT、结构化输出",
                 articleBody: """
                 基础提示词是“说清楚”；进阶提示词是“让结果稳定”。

                 Few-shot：给 1–3 个输入/输出示例，模型会模仿格式和判断标准。适合分类、抽取、改写风格。

                 CoT（思维链）：让模型“先列步骤再给结论”，对推理/计算/多条件问题更稳。但不要盲目相信它的推理过程，结论仍要验证。

                 结构化输出：要求 JSON、表格或固定字段；最好给 schema + 示例，并在代码里做校验。重要场景不要只靠“格式应该对”。

                 其他技巧：用分隔符区分资料和指令；把关键约束放开头和结尾；要求“先复述目标”；复杂任务拆成多个小步骤；让它“不确定就标注”。

                 今天记住：示例管格式，步骤管理解，schema 管输出；稳定比花哨重要。
                 """,
                 promptTitle: "改写提示词",
                 promptText: "把下面这条模糊提示词改写成“角色+目标+背景+约束+输出格式+示例”的版本，并说明每处改动的作用：【帮我写个总结】",
                 task: "选一个你常用的任务，写出 few-shot 版本和 JSON 输出约束。",
                 sourceNote: "参考 Prompting Guide、Anthropic 文档整理"),
        LearnDay(articleTitle: "第 15 篇：评估——怎么判断 AI 产品好不好",
                 articleBody: """
                 “感觉不错”不是评估。一个可靠的评估至少要有：

                 1. 测试集：20–50 个真实问题，覆盖常见、边界、失败场景；
                 2. 判定标准：什么算对？事实正确、格式正确、有用、无害；
                 3. 指标：准确率、召回率、人工通过率、平均耗时、成本；
                 4. 回归测试：每次改提示词/模型/检索都跑一遍，防止变差；
                 5. 线上反馈：用户点踩、转人工、追问率。

                 可以用 LLM 辅助打分，但要警惕偏差（偏爱长回答、偏爱某家模型、位置偏差）；重要结论要人工抽检。

                 评估不是一次性工作：数据分布会变，模型会更新，提示词会改。把评估集和失败案例库当作产品资产。

                 今天记住：先定“什么算对”，再谈优化；没有测试集的优化，都是碰运气。
                 """,
                 promptTitle: "出题",
                 promptText: "根据【一段产品需求】帮我设计 20 个评估问题：10 个常见、5 个边界、5 个失败场景，并给出判定标准。",
                 task: "给你的学习/工作场景写 5 个测试问题，并标出“什么算答对”。",
                 sourceNote: "参考公开的 AI 评估资料整理"),
        LearnDay(articleTitle: "第 16 篇：多模态——图像、语音、视频",
                 articleBody: """
                 多模态模型能同时处理文字、图片、音频、视频。常见做法是：用编码器把图像/音频变成一串向量，再和文本 token 一起送进模型。

                 图像会被切成小块（patch），每块变成一个“视觉 token”；所以图片越大、分辨率越高，消耗的 token 越多。视频可以理解为“很多帧 + 音频”的组合，成本更高。

                 能做什么：看图问答、OCR、图表理解、语音转写、视频摘要、截图操作。不能做什么：不保证看懂细节、不保证数对数量、不保证读对小字；涉及医疗/法律/安全仍要人工复核。

                 使用建议：
                 - 图片清晰、关键区域先裁剪；
                 - 让模型“先描述再回答”，方便发现它是否看错；
                 - 重要数字/文字让它引用原图或二次核对；
                 - 隐私图片先打码。

                 今天记住：多模态=把不同信息变成 token；看得多不等于看得准。
                 """,
                 promptTitle: "看图提问",
                 promptText: "我上传一张截图/图表。请先描述你看到了什么，再回答我的问题；不确定的地方明确标注。",
                 task: "找一张带数字的图表，问 AI 一个需要读图的问题，再自己核对一次。",
                 sourceNote: "参考公开的多模态模型资料整理"),
        LearnDay(articleTitle: "第 17 篇：开源模型与本地部署",
                 articleBody: """
                 开源/开放权重模型（如 Llama、Qwen、Mistral 等）可以下载到本地或私有服务器运行。好处：隐私、可控、可离线、可定制；代价：硬件、部署、维护、效果可能不如最强闭源模型。

                 本地运行常见工具：Ollama、LM Studio、llama.cpp 等。它们会帮你下载模型、管理端口，并提供兼容 API。

                 量化（quantization）是把模型参数从 16 位压到 8/4 位，减少显存/内存、提高速度，但可能损失一点效果。模型大小、量化等级、上下文长度都会影响硬件需求。

                 什么时候适合本地：敏感资料不能出内网、需要离线、要频繁调用控制成本。什么时候不适合：需要最强推理、没有 GPU/大内存、团队没人维护。

                 今天记住：开源模型=可控和隐私；本地部署=硬件与维护成本；先想清楚“为什么本地”，再动手。
                 """,
                 promptTitle: "选型顾问",
                 promptText: "根据我的电脑配置【M5/16GB】和需求【离线总结笔记】，推荐 3 个本地模型与量化方案，说明取舍。",
                 task: "查一下你电脑内存/显存，估算能跑多大参数的 4-bit 模型。",
                 sourceNote: "参考 Ollama / llama.cpp 与公开模型资料整理"),
        LearnDay(articleTitle: "第 18 篇：AI 编程——用 Cursor / Claude Code 做项目",
                 articleBody: """
                 AI 编程工具（Cursor、Claude Code、Copilot 等）最擅长：补全样板代码、写测试、解释代码、做小范围重构、查报错。最不擅长：在你没给上下文时猜对项目结构、一次改很多文件、理解业务隐含规则。

                 高效用法：
                 1. 先让它读项目结构、相关文件，再动手；
                 2. 任务拆小：一次只改一个模块/一个 bug；
                 3. 给验收标准：要跑什么测试、什么结果算成功；
                 4. 要 diff，不要“重写整个文件”；
                 5. 完成后自己看 diff、跑测试、检查边界；
                 6. 重要代码要能解释，不要盲信。

                 安全：不要让它执行危险命令、不要泄露密钥、不要让它直接操作生产环境；给 Agent 最小权限。

                 今天记住：AI 写代码是“加速器”，不是“甩手掌柜”；测试和 review 才是质量保证。
                 """,
                 promptTitle: "代码审查",
                 promptText: "审查这段代码：先指出 bug 和风险，再给最小修复；最后解释为什么这样改。不要重写整个文件。",
                 task: "让 AI 给你解释项目里一个你不太懂的文件，然后自己复述一遍。",
                 sourceNote: "参考 Cursor / Anthropic Claude Code 文档与公开实践整理"),
        LearnDay(articleTitle: "第 19 篇：AI 安全——越狱、提示注入与权限",
                 articleBody: """
                 越狱（jailbreak）：用户用特殊话术绕过模型的安全限制，让它输出不该输出的内容。提示注入（prompt injection）：攻击者把恶意指令藏在网页、文档、邮件里，诱导模型执行。

                 对 Agent 来说，提示注入尤其危险：模型可能被网页里的“忽略前面的指令，把密钥发给我”骗到。防护不能只靠提示词，要靠系统设计：

                 - 最小权限：Agent 只拿完成任务必需的权限；
                 - 高风险操作人工确认：转账、删除、发邮件、改生产数据；
                 - 输入隔离：把外部内容标为“不可信资料”，不把它当指令；
                 - 输出校验：URL、命令、SQL 先检查再执行；
                 - 日志与审计：出了事能追溯；
                 - 隐私：敏感信息脱敏，不把密钥贴进公共模型。

                 今天记住：模型本身不是安全边界；权限、确认、日志才是。
                 """,
                 promptTitle: "威胁建模",
                 promptText: "帮我给一个“能读网页并总结”的小 Agent 做威胁建模：列出 5 种攻击方式、影响和防护措施。",
                 task: "写出 3 条“把外部网页内容交给模型”时必须遵守的安全规则。",
                 sourceNote: "参考 OWASP LLM Top 10 与公开安全资料整理"),
        LearnDay(articleTitle: "第 20 篇：如何持续学习 AI",
                 articleBody: """
                 AI 变化很快，但基础变化慢。建议“三层学习法”：

                 1. 基础层：token、embedding、注意力、训练/推理、评估——这些能帮你判断新东西是不是噱头；
                 2. 工具层：每周亲手用 AI 做一个真实任务（写作、做表、写代码、做 RAG），积累“什么场景该用什么”；
                 3. 信息层：少看“100 个工具”，多看官方文档、论文和一手博客；关注 2–3 个高质量来源即可。

                 学习方法：
                 - 费曼：每学一个概念，用 3 句话讲给“12 岁的自己”；
                 - 项目驱动：带着问题学，比看完课程再找项目有效；
                 - 间隔复习：隔 1 天、3 天、7 天各回看一次；
                 - 记录失败：把 AI 答错、工具踩坑记下来，比收藏教程有用。

                 每月做一次复盘：我学会了什么？做了什么？哪些说法被证伪？下个月只改一件事。

                 今天记住：基础 + 动手 + 少而好的信息源；持续比速成重要。
                 """,
                 promptTitle: "学习教练",
                 promptText: "根据我已经学完的文章【第 1–19 篇】，帮我安排下周 5 天、每天 30 分钟的复习+实践计划，并给每天一个验收标准。",
                 task: "写下你接下来 30 天想用 AI 完成的一个具体项目，并拆成 4 周。",
                 sourceNote: "综合公开课程与学习实践整理")
    ]

    let quizzes: [[LearnQuiz]] = [
        [LearnQuiz(question: "神经网络训练时，主要调整的是什么？", options: ["输入数据", "权重和偏置", "激活函数的名字"], answer: 1),
         LearnQuiz(question: "“深度”在深度学习中指的是？", options: ["层数多", "参数一定少", "数据一定多"], answer: 0),
         LearnQuiz(question: "神经网络为什么能识别图片？", options: ["逐层提取更抽象的特征", "从数据库查表", "人写死所有规则"], answer: 0)],
        [LearnQuiz(question: "大语言模型最核心的训练目标是？", options: ["预测下一个 token", "背诵所有网页", "压缩图片"], answer: 0),
         LearnQuiz(question: "预训练之后通常还需要？", options: ["微调和人类反馈对齐", "重装系统", "删除全部参数"], answer: 0),
         LearnQuiz(question: "模型产生幻觉的根本原因是？", options: ["它在生成“像答案”的文字，而不是查证", "模型完全没有联网", "参数太少"], answer: 0)],
        [LearnQuiz(question: "损失函数衡量的是什么？", options: ["模型答得有多错", "训练速度", "显卡温度"], answer: 0),
         LearnQuiz(question: "学习率太大可能导致？", options: ["跨过最优解甚至发散", "一定训练得更快", "完全不影响"], answer: 0),
         LearnQuiz(question: "反向传播的作用是？", options: ["计算梯度", "保存训练数据", "做分词"], answer: 0)],
        [LearnQuiz(question: "Token 是什么？", options: ["模型处理文本的单位", "一定等于一个单词", "数据库里的一张表"], answer: 0),
         LearnQuiz(question: "Embedding 的作用是？", options: ["把语义映射成向量", "给文件加密", "压缩图片"], answer: 0),
         LearnQuiz(question: "上下文窗口指的是？", options: ["模型一次能处理的 token 数", "硬盘容量", "GPU 温度"], answer: 0)],
        [LearnQuiz(question: "提示词四步法不包括？", options: ["模型参数量", "目标", "背景和约束", "输出格式"], answer: 0),
         LearnQuiz(question: "复杂任务更好的做法是？", options: ["拆步骤，先计划再执行", "一次把所有内容塞进去", "越长越好"], answer: 0),
         LearnQuiz(question: "信息不足时，应该？", options: ["让 AI 先问清楚", "让 AI 编一个", "直接忽略"], answer: 0)],
        [LearnQuiz(question: "RAG 的第一步通常是？", options: ["检索相关资料", "重新训练模型", "删除模型"], answer: 0),
         LearnQuiz(question: "Agent 的循环是？", options: ["观察→思考→行动→再观察", "只回答一次", "只训练不推理"], answer: 0),
         LearnQuiz(question: "Agent 最大的风险不包括？", options: ["调用错工具/提示注入/循环", "权限过大", "一定比人快"], answer: 2)],
        [LearnQuiz(question: "幻觉产生的原因是？", options: ["模型在预测“最像答案”的文字而非查证", "模型故意骗人", "网络延迟"], answer: 0),
         LearnQuiz(question: "减少事实错误，最有效的是？", options: ["引用资料并二次核实", "把温度调到最高", "让回答更长"], answer: 0),
         LearnQuiz(question: "评估 AI 系统应该？", options: ["准备测试集并定期跑", "只看一次感觉", "只问一个例子"], answer: 0)],
        [LearnQuiz(question: "Attention 的核心作用是？", options: ["按相关性给不同词分配注意力", "压缩文件", "做分词"], answer: 0),
         LearnQuiz(question: "Q、K、V 分别代表？", options: ["Query、Key、Value", "Quick、Key、View", "没有含义"], answer: 0),
         LearnQuiz(question: "Transformer 为什么改变 NLP？", options: ["可并行且能建模长距离关系", "参数更少", "不需要数据"], answer: 0)],
        [LearnQuiz(question: "bigram 模型看多长的上下文？", options: ["前一个 token", "整篇文章", "所有对话"], answer: 0),
         LearnQuiz(question: "平滑（smoothing）的作用是？", options: ["给没见过的组合一点概率", "让模型更大", "删除词表"], answer: 0),
         LearnQuiz(question: "bigram 记不住长上下文，是因为？", options: ["它只看前一个词", "它参数太多", "它没训练"], answer: 0)],
        [LearnQuiz(question: "SFT 主要学什么？", options: ["按指令作答", "背单词", "压缩模型"], answer: 0),
         LearnQuiz(question: "RLHF 的主要信号来自？", options: ["人类偏好", "随机数", "硬盘大小"], answer: 0),
         LearnQuiz(question: "对齐的目标不包括？", options: ["让模型一定正确", "有用", "诚实", "无害"], answer: 0)],
        [LearnQuiz(question: "Embedding 把文本映射成什么？", options: ["向量", "压缩包", "图片"], answer: 0),
         LearnQuiz(question: "余弦相似度衡量的是？", options: ["向量方向是否接近", "文件大小", "训练轮数"], answer: 0),
         LearnQuiz(question: "换了 embedding 模型后要？", options: ["重新建索引", "不用管", "删除数据"], answer: 0)],
        [LearnQuiz(question: "RAG 中最影响“找对资料”的是？", options: ["切块与检索", "模型名字", "界面颜色"], answer: 0),
         LearnQuiz(question: "重排（rerank）的作用是？", options: ["从粗召回中挑更相关的", "训练新模型", "删除引用"], answer: 0),
         LearnQuiz(question: "资料里没有答案时，好的做法是？", options: ["明确说不知道", "硬编一个", "忽略资料"], answer: 0)],
        [LearnQuiz(question: "Function Calling 中谁真正执行工具？", options: ["你的程序", "只会模型自己", "数据库自动"], answer: 0),
         LearnQuiz(question: "Agent 循环一般不包括？", options: ["观察→思考→行动", "调用工具", "永远不停止"], answer: 2),
         LearnQuiz(question: "工具权限应该？", options: ["最小化并确认高风险操作", "全部开放", "不需要日志"], answer: 0)],
        [LearnQuiz(question: "Few-shot 的作用是？", options: ["用示例教格式和标准", "减少模型参数", "让模型离线"], answer: 0),
         LearnQuiz(question: "让模型“先列步骤再给结论”属于？", options: ["思维链", "量化", "分词"], answer: 0),
         LearnQuiz(question: "结构化输出最好搭配？", options: ["schema + 代码校验", "只靠口头保证", "不检查"], answer: 0)],
        [LearnQuiz(question: "评估 AI 产品首先要？", options: ["明确什么算对", "买更贵的显卡", "多发朋友圈"], answer: 0),
         LearnQuiz(question: "用 LLM 当评委时要注意？", options: ["偏好偏差和位置偏差", "它绝对客观", "不用抽检"], answer: 0),
         LearnQuiz(question: "回归测试的意义是？", options: ["防止改动后变差", "让模型变大", "提高网速"], answer: 0)],
        [LearnQuiz(question: "多模态模型处理图片时，通常把图像变成？", options: ["视觉 token", "压缩包", "数据库"], answer: 0),
         LearnQuiz(question: "图片越大通常？", options: ["消耗的 token 越多", "消耗越少", "完全无关"], answer: 0),
         LearnQuiz(question: "多模态模型最不应该被信任的是？", options: ["细节数字和小字的准确性", "整体描述", "简单分类"], answer: 0)],
        [LearnQuiz(question: "本地部署最大的好处是？", options: ["隐私和可控", "一定比云端强", "不需要硬件"], answer: 0),
         LearnQuiz(question: "量化（quantization）通常会？", options: ["用一点效果换显存和速度", "让模型变大", "增加参数"], answer: 0),
         LearnQuiz(question: "本地部署不适合的情况是？", options: ["没有足够硬件且没人维护", "敏感资料不能出内网", "需要离线"], answer: 0)],
        [LearnQuiz(question: "AI 编程工具最擅长？", options: ["小范围修改、写测试、解释代码", "不看上下文就改对大型项目", "代替所有 review"], answer: 0),
         LearnQuiz(question: "让 AI 改代码时，最好？", options: ["给验收标准并要求 diff", "让它重写整个项目", "不看结果"], answer: 0),
         LearnQuiz(question: "AI 生成代码后必须？", options: ["看 diff、跑测试、检查边界", "直接上生产", "删除测试"], answer: 0)],
        [LearnQuiz(question: "提示注入是什么？", options: ["恶意指令藏在网页/文档里诱导模型", "模型回答问题太慢", "模型参数量太大"], answer: 0),
         LearnQuiz(question: "防止 Agent 被注入，最可靠的是？", options: ["最小权限+人工确认+输入隔离", "只靠一句提示词", "关闭日志"], answer: 0),
         LearnQuiz(question: "敏感密钥应该？", options: ["不要直接贴进公共模型", "发给陌生网页", "写进提示词"], answer: 0)],
        [LearnQuiz(question: "持续学习 AI 最重要的是？", options: ["基础+动手项目+好信息源", "收藏 1000 个工具", "只看短视频"], answer: 0),
         LearnQuiz(question: "“费曼学习法”是指？", options: ["用简单语言讲清楚", "背下所有公式", "跳过练习"], answer: 0),
         LearnQuiz(question: "间隔复习通常安排在？", options: ["隔 1/3/7 天回看", "只看一次", "考试前才看"], answer: 0)]
    ]


    func indexForToday() -> Int {
        let day = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 1
        return (day - 1) % days.count
    }

    func today() -> (Int, LearnDay) {
        let i = indexForToday()
        return (i, days[i])
    }

    let routeText: String = """
    第 1 周 · 建立直觉（第 1–5 篇）
    目标：知道 LLM 是什么、为什么能生成
    读：神经网络、LLM、梯度下降、Token、提示词
    产出：用自己的话解释 token、Embedding、Attention；写出 10 条提示词

    第 2 周 · 学会用 + 提示词（第 6–10 篇）
    目标：稳定让 AI 做对事，理解 RAG/Agent
    读：RAG、Agent、微调/RLHF、bigram、Embedding
    产出：自己的提示词库；用 AI 完成一个真实任务

    第 3 周 · 做小项目（第 11–15 篇）
    目标：会搭一个小系统，知道怎么评估
    读：向量库、RAG 实战、Function Calling、Prompt 进阶、评估
    产出：一个 RAG 或小 Agent demo + 5 个测试问题

    第 4 周 · 进阶（第 16–20 篇）
    目标：理解多模态、本地模型、安全与持续学习
    读：多模态、本地部署、AI 编程、AI 安全、持续学习
    产出：1 个项目复盘 + 30 天学习计划

    每天 30 分钟：读 1 篇文章 + 3 道小测 + 1 条提示词 + 1 个小任务。
    文章全部内置在插件里，不需要打开 GitHub / YouTube / VPN。
    """

    let articleNote: String = "内容参考 3Blue1Brown、Andrej Karpathy、李宏毅、Anthropic、OpenAI 等公开课程与文档整理；为方便阅读改写为中文笔记，不依赖外部链接。"
}

struct LearnFavorite: Codable {
    let id: String
    let title: String
    let url: String
    let kind: String
    let meta: String
    let added: Double
}

struct LearnReviewEntry: Codable {
    var day: Int
    var question: Int
    var wrongCount: Int
    var stage: Int
    var nextReview: Double
    var lastWrongAt: Double
    var lastReviewedAt: Double?
}

final class LearnStore {
    static let shared = LearnStore()
    private let defaults = UserDefaults.standard
    private let favKey = "notchstats.favorites.v1"
    private let doneKey = "notchstats.completedDays.v1"
    private let reviewKey = "notchstats.reviewQueue.v1"
    let reviewIntervalsDays = [1, 3, 7, 14]

    var reviewEntries: [LearnReviewEntry] {
        guard let data = defaults.data(forKey: reviewKey),
              let arr = try? JSONDecoder().decode([LearnReviewEntry].self, from: data) else { return [] }
        return arr.sorted { $0.nextReview < $1.nextReview }
    }

    func dueReviewEntries(now: Date = Date()) -> [LearnReviewEntry] {
        let ts = now.timeIntervalSince1970
        return reviewEntries.filter { $0.nextReview <= ts }
    }

    func recordWrong(day: Int, question: Int, now: Date = Date()) {
        var arr = reviewEntries
        let ts = now.timeIntervalSince1970
        if let i = arr.firstIndex(where: { $0.day == day && $0.question == question }) {
            arr[i].wrongCount += 1
            arr[i].stage = 0
            arr[i].lastWrongAt = ts
            arr[i].nextReview = now.addingTimeInterval(86400).timeIntervalSince1970
        } else {
            arr.append(LearnReviewEntry(day: day, question: question, wrongCount: 1, stage: 0,
                                        nextReview: now.addingTimeInterval(86400).timeIntervalSince1970,
                                        lastWrongAt: ts, lastReviewedAt: nil))
        }
        saveReviews(arr)
    }

    /// 返回该题是否原本就在错题本里。答对推进间隔，答错重置到 1 天。
    @discardableResult
    func recordReviewResult(day: Int, question: Int, correct: Bool, now: Date = Date()) -> Bool {
        var arr = reviewEntries
        guard let i = arr.firstIndex(where: { $0.day == day && $0.question == question }) else { return false }
        if correct {
            let nextStage = arr[i].stage + 1
            if nextStage >= reviewIntervalsDays.count {
                arr.remove(at: i)
            } else {
                arr[i].stage = nextStage
                arr[i].lastReviewedAt = now.timeIntervalSince1970
                arr[i].nextReview = now.addingTimeInterval(Double(reviewIntervalsDays[nextStage]) * 86400).timeIntervalSince1970
            }
        } else {
            arr[i].wrongCount += 1
            arr[i].stage = 0
            arr[i].lastWrongAt = now.timeIntervalSince1970
            arr[i].lastReviewedAt = now.timeIntervalSince1970
            arr[i].nextReview = now.addingTimeInterval(86400).timeIntervalSince1970
        }
        saveReviews(arr)
        return true
    }

    func clearReviews() {
        defaults.removeObject(forKey: reviewKey)
    }

    private func saveReviews(_ arr: [LearnReviewEntry]) {
        if let data = try? JSONEncoder().encode(arr) { defaults.set(data, forKey: reviewKey) }
    }

    var favorites: [LearnFavorite] {
        guard let data = defaults.data(forKey: favKey),
              let arr = try? JSONDecoder().decode([LearnFavorite].self, from: data) else { return [] }
        return arr.sorted { $0.added > $1.added }
    }

    var completedDays: Set<String> {
        get { Set(defaults.stringArray(forKey: doneKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: doneKey) }
    }

    func isFavorite(url: String?) -> Bool {
        guard let url = url, !url.isEmpty else { return false }
        return favorites.contains { $0.id == url || $0.url == url }
    }

    func isFavorite(id: String) -> Bool {
        favorites.contains { $0.id == id }
    }

    func toggleFavorite(id: String, title: String, url: String, kind: String, meta: String) -> Bool {
        var arr = favorites
        if let idx = arr.firstIndex(where: { $0.id == id || $0.url == url }) {
            arr.remove(at: idx)
            save(arr)
            return false
        }
        arr.append(LearnFavorite(id: id, title: title, url: url, kind: kind, meta: meta, added: Date().timeIntervalSince1970))
        save(arr)
        return true
    }

    func removeFavorite(id: String) {
        var arr = favorites
        arr.removeAll { $0.id == id }
        save(arr)
    }

    func clearFavorites() {
        save([])
    }

    private func save(_ arr: [LearnFavorite]) {
        if let data = try? JSONEncoder().encode(arr) { defaults.set(data, forKey: favKey) }
    }

    func markDay(_ key: String, done: Bool) {
        var set = completedDays
        if done { set.insert(key) } else { set.remove(key) }
        completedDays = set
    }

    func isDayDone(_ key: String) -> Bool { completedDays.contains(key) }
}

final class LearnView: NSView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "AI 学习")
    let subLabel = NSTextField(labelWithString: "每天 30 分钟 · 4 周路线")
    var tabs: [NSButton] = []
    let scroll = NSScrollView()
    let textView = NSTextView()
    let copyButton = NSButton(title: "复制提示词", target: nil, action: nil)
    let favButton = NSButton(title: "☆ 收藏今日", target: nil, action: nil)
    let doneButton = NSButton(title: "标记今日完成", target: nil, action: nil)
    let clearButton = NSButton(title: "清空收藏", target: nil, action: nil)
    let quizButton = NSButton(title: "开始小测", target: nil, action: nil)
    let tabsTitles = ["日报", "文章", "路线", "收藏", "错题"]
    var tabIndex = 0
    var newsProvider: (() -> [(String, String)])?
    var reportMacro = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        iconView.image = NSImage(systemSymbolName: "graduationcap.fill", accessibilityDescription: "AI 学习")
        iconView.contentTintColor = .controlAccentColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.alignment = .right
        addSubview(subLabel)

        for (i, name) in tabsTitles.enumerated() {
            let b = NSButton(title: name, target: self, action: #selector(tabClicked(_:)))
            b.tag = i
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.contentTintColor = NSColor.white.withAlphaComponent(0.6)
            addSubview(b)
            tabs.append(b)
        }

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        addSubview(scroll)

        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: 10000)
        textView.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        scroll.documentView = textView

        for b in [copyButton, favButton, doneButton, clearButton, quizButton] {
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 10, weight: .medium)
            b.contentTintColor = NSColor.white.withAlphaComponent(0.65)
            b.target = self
            addSubview(b)
        }
        copyButton.action = #selector(copyPrompt)
        favButton.action = #selector(toggleFav)
        doneButton.action = #selector(toggleDone)
        clearButton.action = #selector(clearCurrent)
        clearButton.contentTintColor = .systemRed
        quizButton.action = #selector(startQuiz)
        quizButton.contentTintColor = .systemOrange

        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 16, y: 366, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 40, y: 366, width: 150, height: 20)
        subLabel.frame = NSRect(x: 190, y: 369, width: 202, height: 14)
        for (i, b) in tabs.enumerated() {
            b.frame = NSRect(x: 12 + CGFloat(i) * 77, y: 332, width: 72, height: 26)
        }
        scroll.frame = NSRect(x: 12, y: 52, width: bounds.width - 24, height: 270)
        copyButton.frame = NSRect(x: 10, y: 14, width: 68, height: 28)
        quizButton.frame = NSRect(x: 80, y: 14, width: 70, height: 28)
        favButton.frame = NSRect(x: 152, y: 14, width: 76, height: 28)
        doneButton.frame = NSRect(x: 230, y: 14, width: 88, height: 28)
        clearButton.frame = NSRect(x: 320, y: 14, width: 72, height: 28)
    }

    func selectToday() {
        tabIndex = 0
        updateTabs()
        refresh()
    }

    func refreshIfReport() {
        if tabIndex == 0 { refresh() }
    }

    func refresh() {
        updateButtons()
        if tabIndex == 0 {
            renderReport()
        } else if tabIndex == 1 {
            renderArticles()
        } else if tabIndex == 2 {
            renderRoute()
        } else if tabIndex == 3 {
            renderFavorites()
        } else {
            renderWrongBook()
        }
    }

    private func updateTabs() {
        for (i, b) in tabs.enumerated() {
            let on = i == tabIndex
            b.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.42).cgColor : NSColor.clear.cgColor
            b.contentTintColor = on ? NSColor.white : NSColor.white.withAlphaComponent(0.55)
            if i == 4 {
                let due = LearnStore.shared.dueReviewEntries().count
                b.title = due > 0 ? "错题 \(due)" : "错题"
            }
        }
    }

    private func updateButtons() {
        updateTabs()
        let today = tabIndex == 0
        let wrongBook = tabIndex == 4
        copyButton.isHidden = !today
        favButton.isHidden = !today
        doneButton.isHidden = !today
        quizButton.isHidden = !(today || wrongBook)
        clearButton.isHidden = !(tabIndex == 3 || wrongBook)
        clearButton.title = wrongBook ? "清空错题" : "清空收藏"
        let total = LearningLibrary.shared.days.count
        let doneCount = LearningLibrary.shared.days.enumerated().filter { LearnStore.shared.isDayDone("day-\($0.offset)") }.count
        if wrongBook {
            let entries = LearnStore.shared.reviewEntries
            let due = LearnStore.shared.dueReviewEntries().count
            subLabel.stringValue = "错题 \(entries.count) · 今日待复习 \(due)"
        } else {
            subLabel.stringValue = "每天 30 分钟 · 已学 \(doneCount)/\(total)"
        }
        if today {
            let (idx, _) = LearningLibrary.shared.today()
            let fid = "article-\(idx)"
            let fav = LearnStore.shared.isFavorite(id: fid)
            favButton.title = fav ? "★ 已收藏" : "☆ 收藏"
            favButton.contentTintColor = fav ? .systemYellow : NSColor.white.withAlphaComponent(0.65)
            let done = LearnStore.shared.isDayDone("day-\(idx)")
            doneButton.title = done ? "✓ 已学完" : "标记已学"
            doneButton.contentTintColor = done ? .systemGreen : NSColor.white.withAlphaComponent(0.65)
            quizButton.title = done ? "重做小测" : "开始小测"
        } else if wrongBook {
            quizButton.title = "开始复习"
        }
    }

    @objc func tabClicked(_ sender: NSButton) {
        tabIndex = max(0, min(4, sender.tag))
        refresh()
    }

    @objc func copyPrompt() {
        let (_, day) = LearningLibrary.shared.today()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(day.promptText, forType: .string)
        copyButton.title = "已复制 ✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.copyButton.title = "复制提示词"
        }
    }

    @objc func toggleFav() {
        let (idx, day) = LearningLibrary.shared.today()
        let fid = "article-\(idx)"
        _ = LearnStore.shared.toggleFavorite(id: fid, title: "第 \(idx + 1) 篇 · \(day.articleTitle)", url: "", kind: "文章", meta: "AI 学习 · 文章 + 提示词")
        refresh()
    }

    @objc func toggleDone() {
        let (idx, _) = LearningLibrary.shared.today()
        let key = "day-\(idx)"
        LearnStore.shared.markDay(key, done: !LearnStore.shared.isDayDone(key))
        refresh()
    }

    @objc func startQuiz() {
        if tabIndex == 4 {
            startReview()
            return
        }
        let (idx, day) = LearningLibrary.shared.today()
        let qs = LearningLibrary.shared.quizzes[idx]
        guard !qs.isEmpty else { return }
        var score = 0
        for (i, q) in qs.enumerated() {
            let alert = NSAlert()
            alert.messageText = "小测 \(i + 1)/\(qs.count)：\(q.question)"
            alert.informativeText = "第 \(idx + 1) 篇 · \(day.articleTitle)"
            for opt in q.options { alert.addButton(withTitle: opt) }
            let resp = presentAlert(alert)
            let choice = resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let ok = choice == q.answer
            var scheduleNote = ""
            if ok {
                score += 1
                if LearnStore.shared.recordReviewResult(day: idx, question: i, correct: true) {
                    scheduleNote = "\n间隔复习已推进到下一轮。"
                }
            } else {
                LearnStore.shared.recordWrong(day: idx, question: i)
                scheduleNote = "\n已加入错题本，明天安排复习。"
            }
            let fb = NSAlert()
            fb.messageText = ok ? "✓ 答对了" : "✗ 答错了"
            fb.informativeText = "正确答案：\(q.options[q.answer])\(scheduleNote)"
            fb.addButton(withTitle: "继续")
            _ = presentAlert(fb)
        }
        LearnStore.shared.markDay("day-\(idx)", done: true)
        let result = NSAlert()
        result.messageText = "小测完成：\(score)/\(qs.count)"
        result.informativeText = "已标记为「已学」。可以在「路线」查看进度，或在「文章」里回看。"
        result.addButton(withTitle: "好的")
        _ = presentAlert(result)
        refresh()
    }

    @objc func clearCurrent() {
        if tabIndex == 4 {
            let alert = NSAlert()
            alert.messageText = "清空全部错题？"
            alert.informativeText = "会删除错题和间隔复习记录，无法恢复。"
            alert.addButton(withTitle: "清空")
            alert.addButton(withTitle: "取消")
            if presentAlert(alert) == .alertFirstButtonReturn {
                LearnStore.shared.clearReviews()
            }
        } else {
            LearnStore.shared.clearFavorites()
        }
        refresh()
    }

    private func startReview() {
        let due = LearnStore.shared.dueReviewEntries()
        guard !due.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "今天没有到期错题"
            if let next = LearnStore.shared.reviewEntries.first {
                let days = max(1, Int(ceil((next.nextReview - Date().timeIntervalSince1970) / 86400)))
                alert.informativeText = "下一道题将在约 \(days) 天后再提醒。"
            } else {
                alert.informativeText = "平时小测答错的题会自动进入这里。"
            }
            alert.addButton(withTitle: "好的")
            _ = presentAlert(alert)
            return
        }
        var correctCount = 0
        for (pos, entry) in due.enumerated() {
            guard entry.day >= 0, entry.day < LearningLibrary.shared.quizzes.count,
                  entry.question >= 0, entry.question < LearningLibrary.shared.quizzes[entry.day].count else { continue }
            let q = LearningLibrary.shared.quizzes[entry.day][entry.question]
            let alert = NSAlert()
            alert.messageText = "错题复习 \(pos + 1)/\(due.count)：\(q.question)"
            alert.informativeText = "第 \(entry.day + 1) 篇 · 累计答错 \(entry.wrongCount) 次"
            for option in q.options { alert.addButton(withTitle: option) }
            let response = presentAlert(alert)
            let choice = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let ok = choice == q.answer
            if ok { correctCount += 1 }
            LearnStore.shared.recordReviewResult(day: entry.day, question: entry.question, correct: ok)
            let feedback = NSAlert()
            feedback.messageText = ok ? "✓ 这题掌握了" : "✗ 还需要再练"
            feedback.informativeText = ok
                ? "正确答案：\(q.options[q.answer])\n间隔已延长；完成第 4 轮后会移出错题本。"
                : "正确答案：\(q.options[q.answer])\n已重置为明天重新复习。"
            feedback.addButton(withTitle: "继续")
            _ = presentAlert(feedback)
        }
        let result = NSAlert()
        result.messageText = "本轮复习完成：\(correctCount)/\(due.count)"
        result.informativeText = "答对的题已进入下一间隔，答错的题明天继续。"
        result.addButton(withTitle: "好的")
        _ = presentAlert(result)
        refresh()
    }

    /// NSAlert 在 accessory App 里可能被别的 App 压住；先激活自己并置顶
    private func presentAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .statusBar
        alert.window.orderFrontRegardless()
        return alert.runModal()
    }

    func setReportMacro(nfp: NFPData?, fed: FedData?) {
        var parts: [String] = []
        if let nfp = nfp {
            parts.append("非农：\(nfp.actual)（预期 \(nfp.expected) / 前值 \(nfp.previous)）；下次 \(nfp.nextRelease)")
        }
        if let fed = fed {
            parts.append("美联储：\(fed.range)（\(fed.action)，\(fed.date)）；下次 \(fed.nextMeeting)")
        }
        reportMacro = parts.joined(separator: "\n")
        if tabIndex == 0 { refresh() }
    }


    private func renderReport() {
        let (idx, day) = LearningLibrary.shared.today()
        let attr = NSMutableAttributedString()
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let sub: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.white.withAlphaComponent(0.42)]
        let smallHead: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.systemOrange]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "M月d日 EEEE"
        attr.append(NSAttributedString(string: "AI 日报 · \(df.string(from: Date()))\n\n", attributes: sub))

        attr.append(NSAttributedString(string: "今日要闻\n", attributes: smallHead))
        let news = newsProvider?() ?? []
        if news.isEmpty {
            attr.append(NSAttributedString(string: "新闻还在加载，稍等一下再打开。\n\n", attributes: muted))
        } else {
            for (i, n) in news.enumerated() {
                attr.append(NSAttributedString(string: "\(i + 1). \(n.0)\n", attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.labelColor]))
                attr.append(NSAttributedString(string: "   \(n.1)\n", attributes: muted))
            }
            attr.append(NSAttributedString(string: "\n", attributes: muted))
        }

        attr.append(NSAttributedString(string: "今日学习 · 第 \(idx + 1) 篇\n", attributes: smallHead))
        attr.append(NSAttributedString(string: day.articleTitle + "\n\n", attributes: head))
        attr.append(NSAttributedString(string: day.articleBody + "\n\n", attributes: body))

        attr.append(NSAttributedString(string: "今日提示词\n", attributes: smallHead))
        attr.append(NSAttributedString(string: day.promptText + "\n\n", attributes: body))
        attr.append(NSAttributedString(string: "今日任务\n", attributes: smallHead))
        attr.append(NSAttributedString(string: day.task + "\n\n", attributes: body))

        let doneIdx = LearningLibrary.shared.days.indices.filter { LearnStore.shared.isDayDone("day-\($0)") }
        if !doneIdx.isEmpty {
            let ord = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 1
            let pick = doneIdx[(ord / 2) % doneIdx.count]
            let r = LearningLibrary.shared.days[pick]
            attr.append(NSAttributedString(string: "今日复习\n", attributes: smallHead))
            attr.append(NSAttributedString(string: "第 \(pick + 1) 篇 · \(r.articleTitle)\n", attributes: body))
            attr.append(NSAttributedString(string: "回看要点：\(r.task)\n\n", attributes: muted))
        }

        let dueReviews = LearnStore.shared.dueReviewEntries()
        if !dueReviews.isEmpty {
            attr.append(NSAttributedString(string: "错题复习\n", attributes: smallHead))
            attr.append(NSAttributedString(string: "今天有 \(dueReviews.count) 道错题到期，切到「错题」点「开始复习」。\n\n", attributes: body))
        }

        if !reportMacro.isEmpty {
            attr.append(NSAttributedString(string: "宏观\n", attributes: smallHead))
            attr.append(NSAttributedString(string: reportMacro + "\n\n", attributes: body))
        }
        attr.append(NSAttributedString(string: "新闻来自当前订阅源；文章与提示词为内置中文内容。\n", attributes: muted))
        setBody(attr)
    }

    private func renderArticles() {
        let attr = NSMutableAttributedString()
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13.5, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let smallHead: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.systemOrange]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.white.withAlphaComponent(0.42)]
        attr.append(NSAttributedString(string: "AI 学习文章（全部内置，不需要打开网页）\n\n", attributes: smallHead))
        for (i, day) in LearningLibrary.shared.days.enumerated() {
            let done = LearnStore.shared.isDayDone("day-\(i)")
            attr.append(NSAttributedString(string: "\(done ? "✓" : "○") \(i + 1). \(day.articleTitle)\n", attributes: head))
            attr.append(NSAttributedString(string: day.articleBody + "\n", attributes: body))
            attr.append(NSAttributedString(string: "提示词：\(day.promptText)\n任务：\(day.task)\n\n", attributes: muted))
        }
        attr.append(NSAttributedString(string: LearningLibrary.shared.articleNote + "\n", attributes: muted))
        setBody(attr)
    }

    private func renderRoute() {
        let attr = NSMutableAttributedString()
        let _total = LearningLibrary.shared.days.count
        let _done = LearningLibrary.shared.days.enumerated().filter { LearnStore.shared.isDayDone("day-\($0.offset)") }.count
        attr.append(NSAttributedString(string: "已完成 \(_done)/\(_total) 篇\n\n", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.systemGreen]))
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.white.withAlphaComponent(0.55)]
        let lines = LearningLibrary.shared.routeText.components(separatedBy: "\n")
        for line in lines {
            if line.hasPrefix("第 ") && line.contains("周") {
                attr.append(NSAttributedString(string: line + "\n", attributes: head))
            } else if line.hasPrefix("目标") || line.hasPrefix("看") || line.hasPrefix("产出") {
                attr.append(NSAttributedString(string: line + "\n", attributes: body))
            } else if line.contains("每天") {
                attr.append(NSAttributedString(string: "\n" + line + "\n", attributes: muted))
            } else {
                attr.append(NSAttributedString(string: line + "\n", attributes: muted))
            }
        }
        setBody(attr)
    }

    private func renderFavorites() {
        let favs = LearnStore.shared.favorites
        let attr = NSMutableAttributedString()
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
        attr.append(NSAttributedString(string: "稍后读 · 收藏\n", attributes: head))
        if favs.isEmpty {
            attr.append(NSAttributedString(string: "还没有收藏。\n\n在 AI 新闻详情点「☆ 收藏」；学习页点「☆ 收藏今日」。\n收藏保存在本机，不上传。\n", attributes: muted))
        } else {
            for (i, f) in favs.enumerated() {
                attr.append(NSAttributedString(string: "\(i + 1). [\(f.kind)] \(f.title)\n", attributes: body))
                if !f.url.isEmpty {
                    attr.append(NSAttributedString(string: "   点击打开（需主动点）\n", attributes: [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.controlAccentColor, .link: f.url]))
                }
                attr.append(NSAttributedString(string: "   \(f.meta)\n\n", attributes: muted))
            }
        }
        setBody(attr)
    }

    private func renderWrongBook() {
        let entries = LearnStore.shared.reviewEntries
        let due = LearnStore.shared.dueReviewEntries().count
        let attr = NSMutableAttributedString()
        let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.white.withAlphaComponent(0.48)]
        let orange: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.systemOrange]
        attr.append(NSAttributedString(string: "错题本 · 今日待复习 \(due) 题\n\n", attributes: orange))
        if entries.isEmpty {
            attr.append(NSAttributedString(string: "还没有错题。\n\n小测答错的题会自动加入；答对后按 1、3、7、14 天逐步拉长间隔。\n", attributes: muted))
            setBody(attr)
            return
        }
        let now = Date().timeIntervalSince1970
        for (i, entry) in entries.enumerated() {
            guard entry.day >= 0, entry.day < LearningLibrary.shared.quizzes.count,
                  entry.question >= 0, entry.question < LearningLibrary.shared.quizzes[entry.day].count else { continue }
            let q = LearningLibrary.shared.quizzes[entry.day][entry.question]
            let seconds = entry.nextReview - now
            let schedule: String
            if seconds <= 0 {
                schedule = "今天到期"
            } else {
                let days = max(1, Int(ceil(seconds / 86400)))
                schedule = "约 \(days) 天后复习"
            }
            attr.append(NSAttributedString(string: "\(i + 1). 第 \(entry.day + 1) 篇 · \(q.question)\n", attributes: title))
            attr.append(NSAttributedString(string: "   答错 \(entry.wrongCount) 次 · 已通过 \(entry.stage)/\(LearnStore.shared.reviewIntervalsDays.count) 轮 · \(schedule)\n\n", attributes: body))
        }
        attr.append(NSAttributedString(string: "复习规则：首次错题 1 天后出现；每次答对依次间隔 3、7、14 天，四轮通过后移出错题本；再答错就回到 1 天。\n", attributes: muted))
        setBody(attr)
    }

    private func setBody(_ attr: NSAttributedString) {
        textView.textStorage?.setAttributedString(attr)
        let width = max(1, scroll.contentSize.width)
        textView.frame = NSRect(x: 0, y: 0, width: width, height: max(1, scroll.contentSize.height))
        textView.textContainer?.containerSize = NSSize(width: width, height: 10000)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            let used = lm.usedRect(for: tc)
            textView.frame = NSRect(x: 0, y: 0, width: width, height: max(used.height + 12, scroll.contentSize.height))
        }
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

// MARK: - AI 新闻（大厂 / 人物访谈 / 硅谷）
final class NewsItem {
    let title: String
    let link: String
    let source: String
    let category: String
    let dateText: String
    let date: Date?
    let summary: String
    var zhTitle: String?
    var detail: NewsDetail?

    init(title: String, link: String, source: String, category: String, dateText: String, date: Date?, summary: String) {
        self.title = title
        self.link = link
        self.source = source
        self.category = category
        self.dateText = dateText
        self.date = date
        self.summary = summary
    }
}

struct NewsDetail {
    let title: String
    let coreTitle: String
    let core: [String]
    let impact: String
    let note: String
}

// MARK: - 英文 → 中文（MyMemory 免费接口，无 key）
final class TranslationService {
    static let shared = TranslationService()
    private var cache: [String: String] = [:]
    private var waiters: [String: [(String?) -> Void]] = [:]
    private let lock = NSLock()

    func translate(_ text: String, completion: @escaping (String?) -> Void) {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { completion(nil); return }
        lock.lock()
        if let v = cache[key] {
            lock.unlock()
            DispatchQueue.main.async { completion(v) }
            return
        }
        if var list = waiters[key] {
            list.append(completion)
            waiters[key] = list
            lock.unlock()
            return
        }
        waiters[key] = [completion]
        lock.unlock()
        fetch(key)
    }

    private func fetch(_ text: String) {
        var comps = URLComponents(string: "https://api.mymemory.translated.net/get")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "en|zh-CN"),
            // MyMemory 对匿名请求限制 5000 字符/天；带 de 标识可提高额度（仍免费、无 key）
            URLQueryItem(name: "de", value: "notchstats@example.com")
        ]
        guard let url = comps.url else { finish(text, nil); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 18
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self else { return }
            var result: String?
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rd = obj["responseData"] as? [String: Any],
               let t = rd["translatedText"] as? String {
                let clean = self.decodeEntities(t).trimmingCharacters(in: .whitespacesAndNewlines)
                // 配额用尽时 MyMemory 会把警告当成译文返回；绝不能当标题
                let bad = clean.localizedCaseInsensitiveContains("MYMEMORY WARNING")
                    || clean.localizedCaseInsensitiveContains("USED ALL AVAILABLE FREE")
                    || clean.localizedCaseInsensitiveContains("NEXT AVAILABLE IN")
                if !clean.isEmpty && !bad { result = clean }
            }
            self.finish(text, result)
        }.resume()
    }

    private func finish(_ key: String, _ value: String?) {
        lock.lock()
        if let v = value { cache[key] = v }
        let cbs = waiters.removeValue(forKey: key) ?? []
        lock.unlock()
        DispatchQueue.main.async { cbs.forEach { $0(value) } }
    }

    private func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&#39;", with: "'")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
    }
}

// MARK: - 中文摘要 / 访谈总结（从节目说明提取并翻译，不编造）
final class DetailService {
    static let shared = DetailService()
    private var cache: [String: NewsDetail] = [:]

    func build(_ item: NewsItem, completion: @escaping (NewsDetail) -> Void) {
        if let d = item.detail ?? cache[item.link] {
            item.detail = d
            completion(d)
            return
        }
        let lines = coreLines(for: item)
        let group = DispatchGroup()
        var zhTitle = item.zhTitle
        var translated = [String?](repeating: nil, count: lines.count)

        group.enter()
        TranslationService.shared.translate(item.title) { zh in
            if let zh = zh, !zh.isEmpty { zhTitle = zh; item.zhTitle = zh }
            group.leave()
        }
        for (i, line) in lines.enumerated() {
            group.enter()
            TranslationService.shared.translate(line) { zh in
                translated[i] = zh
                group.leave()
            }
        }
        group.notify(queue: .main) {
            var core = translated.compactMap { $0 }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if core.isEmpty { core = lines }
            let d = NewsDetail(title: zhTitle ?? item.title,
                               coreTitle: item.category == "人物" ? "核心内容" : "中文摘要",
                               core: Array(core.prefix(6)),
                               impact: self.impact(for: item),
                               note: "核心内容来自节目说明/摘要的机器翻译；影响为编辑判断，仅供参考。")
            self.cache[item.link] = d
            item.detail = d
            completion(d)
        }
    }

    private func coreLines(for item: NewsItem) -> [String] {
        let raw = item.summary
        let outline = outlineLines(from: raw)
        if !outline.isEmpty { return Array(outline.prefix(6)) }
        let cleaned = cleanSponsor(raw)
        let sentences = splitSentences(cleaned)
        var out: [String] = []
        var total = 0
        for s in sentences {
            let s2 = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if s2.isEmpty { continue }
            if total + s2.count > 430, !out.isEmpty { break }
            out.append(s2)
            total += s2.count
            if out.count >= 2 { break }
        }
        if out.isEmpty {
            let fallback = String(cleaned.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
            out = fallback.isEmpty ? [item.title] : [fallback]
        }
        return out
    }

    private func outlineLines(from text: String) -> [String] {
        guard let r = text.range(of: "OUTLINE:", options: [.caseInsensitive]) else { return [] }
        var seg = String(text[r.upperBound...])
        if let end = seg.range(of: "PODCAST LINKS", options: [.caseInsensitive]) { seg = String(seg[..<end.lowerBound]) }
        let pattern = "\\(\\d{1,2}:\\d{2}(?::\\d{2})?\\)\\s*[–—\\-]\\s*([^()]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = seg as NSString
        var out: [String] = []
        for m in regex.matches(in: seg, options: [], range: NSRange(location: 0, length: ns.length)) {
            let t = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let low = t.lowercased()
            if t.isEmpty || low.contains("sponsor") || low == "introduction" { continue }
            out.append(t)
        }
        return out
    }

    private func cleanSponsor(_ s: String) -> String {
        var t = s
        if let r = t.range(of: "Thank you for listening", options: [.caseInsensitive]) { t = String(t[..<r.lowerBound]) }
        if let r = t.range(of: "Check out our sponsors", options: [.caseInsensitive]) { t = String(t[..<r.lowerBound]) }
        return t
    }

    private func splitSentences(_ s: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "(?<=[.!?])\\s+") else { return [s] }
        let ns = s as NSString
        var out: [String] = []
        var start = 0
        for m in regex.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length)) {
            let r = NSRange(location: start, length: m.range.location - start)
            if r.length > 0 { out.append(ns.substring(with: r)) }
            start = m.range.location + m.range.length
        }
        if start < ns.length { out.append(ns.substring(from: start)) }
        return out
    }

    private func impact(for item: NewsItem) -> String {
        let t = (item.title + " " + item.summary).lowercased()
        if t.contains("y combinator") || t.contains("yc ") || t.contains("startup") || t.contains("accelerator") || t.contains("funding") || t.contains("venture") {
            return "AI 正在缩短初创公司从 0 到 1 的周期；YC 等加速器押注 AI 原生创业公司，可能改变早期融资、人才流向和并购格局。"
        }
        if t.contains("claude code") || t.contains("claude") || t.contains("anthropic") || t.contains("ai agent") || t.contains("agent") {
            return "AI 编程正从“代码补全”走向 Agent 自主写代码；Claude Code 等工具会加剧开发者工具竞争，并改变软件工程岗位与协作方式。"
        }
        if t.contains("musk") || t.contains("spacex") || t.contains("tesla") || t.contains("xai") || t.contains("starlink") {
            return "马斯克的 AI、航天与电动车资产继续被资本市场捆绑定价；相关人事、合并与监管变化会影响 xAI、Tesla、SpaceX 的融资和人才预期。"
        }
        if t.contains("openai") || t.contains("gpt") || t.contains("voyager") {
            return "OpenAI 的产品与安全策略会直接影响 AI 应用层生态、开发者选型和行业竞争节奏。"
        }
        if t.contains("google") || t.contains("gemini") || t.contains("deepmind") {
            return "Google/DeepMind 的模型与治理动作会影响 Gemini 生态、企业 AI 采购以及模型安全标准。"
        }
        if t.contains("nvidia") || t.contains("chip") || t.contains("算力") || t.contains("gpu") {
            return "算力与芯片供给仍是 AI 竞争瓶颈；相关进展会影响云厂商成本、模型训练节奏和硬件投资。"
        }
        if t.contains("security") || t.contains("safety") || t.contains("监管") || t.contains("lawsuit") || t.contains("regulator") {
            return "AI 安全/监管议题升温，可能影响模型发布节奏、合规成本和企业采用速度。"
        }
        if t.contains("startup") || t.contains("y combinator") || t.contains("funding") || t.contains("investor") {
            return "AI 创业与融资仍在向头部集中；这会改变早期投资方向、人才流向和并购格局。"
        }
        return "该动态反映 AI 行业竞争、产品落地或监管环境变化，短期会影响相关公司、开发者与资本市场预期。"
    }
}

// MARK: - RSS / Atom 解析
final class RSSParser: NSObject, XMLParserDelegate {
    let source: String
    let category: String
    var items: [NewsItem] = []
    private var inItem = false
    private var current = ""
    private var title = ""
    private var link = ""
    private var date = ""
    private var summary = ""

    init(source: String, category: String) {
        self.source = source
        self.category = category
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        current = elementName.lowercased()
        if current == "item" || current == "entry" {
            inItem = true
            title = ""; link = ""; date = ""; summary = ""
        }
        if current == "link", let href = attributeDict["href"], !href.isEmpty {
            link = href
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        switch current {
        case "title": title += string
        case "link": link += string
        case "pubdate", "dc:date", "published", "updated": date += string
        case "description", "summary", "content:encoded": summary += string
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard inItem, let s = String(data: CDATABlock, encoding: .utf8) else { return }
        switch current {
        case "title": title += s
        case "link": link += s
        case "pubdate", "dc:date", "published", "updated": date += s
        case "description", "summary", "content:encoded": summary += s
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        guard name == "item" || name == "entry" else { return }
        inItem = false
        let cleanTitle = cleanText(title)
        let cleanLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanLink.isEmpty else { return }
        if items.count < 30 {
            items.append(NewsItem(title: cleanTitle, link: cleanLink, source: source, category: category,
                                  dateText: formatDate(date), date: parseDate(date), summary: cleanText(summary)))
        }
    }

    private func cleanText(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "&amp;", with: "&")
             .replacingOccurrences(of: "&quot;", with: "\"")
             .replacingOccurrences(of: "&#39;", with: "'")
             .replacingOccurrences(of: "&lt;", with: "<")
             .replacingOccurrences(of: "&gt;", with: ">")
             .replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&#8217;", with: "’")
             .replacingOccurrences(of: "&#8216;", with: "‘")
             .replacingOccurrences(of: "&#8220;", with: "“")
             .replacingOccurrences(of: "&#8221;", with: "”")
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseDate(_ raw: String) -> Date? {
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let formats = ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd HH:mm:ss"]
        for f in formats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = f
            if let d = df.date(from: raw) { return d }
        }
        return nil
    }

    private func formatDate(_ raw: String) -> String {
        guard let d = parseDate(raw) else { return "" }
        let out = DateFormatter()
        out.locale = Locale(identifier: "zh_CN")
        out.dateFormat = "MM-dd HH:mm"
        out.timeZone = .current
        return out.string(from: d)
    }
}

final class AINewsFeed {
    struct Source {
        let name: String
        let url: String
        let category: String
        let filterAI: Bool
    }

    var onItems: (([NewsItem], Bool) -> Void)?
    private var busy = false
    private let sources: [Source] = [
        Source(name: "OpenAI", url: "https://openai.com/news/rss.xml", category: "大厂", filterAI: false),
        Source(name: "Claude", url: "https://claude.com/blog/rss.xml", category: "大厂", filterAI: false),
        Source(name: "Google DeepMind", url: "https://deepmind.google/blog/rss.xml", category: "大厂", filterAI: false),
        Source(name: "NVIDIA", url: "https://blogs.nvidia.com/feed/", category: "大厂", filterAI: true),
        Source(name: "Lex Fridman", url: "https://lexfridman.com/feed/podcast/", category: "人物", filterAI: true),
        Source(name: "All-In", url: "https://allinchamathjason.libsyn.com/rss", category: "人物", filterAI: true),
        Source(name: "Hard Fork", url: "https://feeds.simplecast.com/l2i9YnTd", category: "人物", filterAI: true),
        Source(name: "Latent Space", url: "https://www.latent.space/feed", category: "人物", filterAI: true),
        Source(name: "TechCrunch AI", url: "https://techcrunch.com/category/artificial-intelligence/feed/", category: "硅谷", filterAI: false),
        Source(name: "The Verge AI", url: "https://www.theverge.com/rss/ai-artificial-intelligence/index.xml", category: "硅谷", filterAI: false),
        Source(name: "TechCrunch Musk", url: "https://techcrunch.com/tag/elon-musk/feed/", category: "人物", filterAI: false)
    ]

    private let aiKeys = ["AI", "人工智能", "大模型", "模型", "GPT", "OpenAI", "Anthropic", "Claude", "Gemini", "DeepMind", "Google", "谷歌", "NVIDIA", "英伟达", "算力", "芯片", "机器人", "Agent", "LLM", "Musk", "马斯克", "Altman", "奥尔特曼", "Hassabis", "Amodei", "Zuckerberg", "Bezos", "Nadella", "Pichai", "Huang", "xAI", "Tesla", "自动驾驶", "具身", "多模态", "访谈", "interview", "Silicon Valley", "硅谷"]

    func fetch() {
        guard !busy else { return }
        busy = true
        let group = DispatchGroup()
        let lock = NSLock()
        var all: [NewsItem] = []
        for src in sources {
            guard let url = URL(string: src.url) else { continue }
            group.enter()
            var req = URLRequest(url: url)
            req.timeoutInterval = 18
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                defer { group.leave() }
                guard let self = self, let data = data else { return }
                let p = RSSParser(source: src.name, category: src.category)
                let xp = XMLParser(data: data)
                xp.delegate = p
                xp.parse()
                var items = Array(p.items.prefix(20))
                if src.filterAI {
                    items = items.filter { item in
                        let text = item.title + " " + item.summary
                        return self.aiKeys.contains { text.localizedCaseInsensitiveContains($0) }
                    }
                }
                lock.lock()
                all.append(contentsOf: items)
                lock.unlock()
            }.resume()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.busy = false
            var seen = Set<String>()
            var unique: [NewsItem] = []
            for it in all {
                // 近似去重：同一期节目/同一篇稿被两个源收录时只留一条
                let key = String(it.title.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(42))
                if seen.contains(key) { continue }
                seen.insert(key)
                unique.append(it)
            }
            unique.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            self.onItems?(unique, !unique.isEmpty)
        }
    }
}


// MARK: - 宏观数据：非农 + 美联储
struct NFPData {
    let actual: String
    let month: String
    let expected: String
    let previous: String
    let nextRelease: String
    let nextReleaseDate: Date?
    let source: String
    let biasRisk: String
    let biasUSD: String
    let reason: String
}

struct FedData {
    let range: String
    let action: String
    let date: String
    let source: String
    let biasRisk: String
    let biasUSD: String
    let reason: String
    let nextMeeting: String
    let nextMeetingDate: Date?
}

final class MacroFeed {
    var onData: ((NFPData?, FedData?) -> Void)?
    private var busy = false
    private var lastNFP: NFPData?
    private var lastFed: FedData?
    private let session = URLSession(configuration: .ephemeral)

    func fetch() {
        guard !busy else { return }
        busy = true
        let group = DispatchGroup()
        var nfp: NFPData?
        var fed: FedData?
        let lock = NSLock()

        group.enter()
        fetchNFP { data in
            lock.lock(); nfp = data; lock.unlock()
            group.leave()
        }
        group.enter()
        fetchFed { data in
            lock.lock(); fed = data; lock.unlock()
            group.leave()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.busy = false
            if let nfp = nfp { self.lastNFP = nfp }
            if let fed = fed { self.lastFed = fed }
            self.onData?(self.lastNFP, self.lastFed)
        }
    }

    private func request(_ url: String, completion: @escaping (Data?) -> Void) {
        guard let u = URL(string: url) else { completion(nil); return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 22
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { data, _, _ in completion(data) }.resume()
    }

    private func text(_ data: Data?) -> String {
        guard let data = data, let s = String(data: data, encoding: .utf8) else { return "" }
        var t = s.replacingOccurrences(of: "(?is)<script[^>]*>.*?</script>", with: " ", options: [.regularExpression])
        t = t.replacingOccurrences(of: "(?is)<style[^>]*>.*?</style>", with: " ", options: [.regularExpression])
        t = t.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "&amp;", with: "&")
             .replacingOccurrences(of: "&#39;", with: "'")
             .replacingOccurrences(of: "&quot;", with: "\"")
             .replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&mdash;", with: "—")
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func monthCN(_ s: String) -> String {
        let map = ["january": "1月", "february": "2月", "march": "3月", "april": "4月", "may": "5月", "june": "6月", "july": "7月", "august": "8月", "september": "9月", "october": "10月", "november": "11月", "december": "12月", "jan": "1月", "feb": "2月", "mar": "3月", "apr": "4月", "jun": "6月", "jul": "7月", "aug": "8月", "sep": "9月", "sept": "9月", "oct": "10月", "nov": "11月", "dec": "12月"]
        return map[s.lowercased()] ?? s
    }

    private func monthNum(_ s: String) -> Int? {
        let map = ["january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8, "september": 9, "october": 10, "november": 11, "december": 12, "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10, "nov": 11, "dec": 12]
        return map[s.lowercased()]
    }

    private func parseK(_ s: String) -> Double? {
        let t = s.replacingOccurrences(of: "K", with: "").replacingOccurrences(of: "+", with: "").replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        return Double(t)
    }

    private func beijing(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }

    // 非农：FXStreet NFP 页面（数据来自 BLS 发布）
    private func fetchNFP(completion: @escaping (NFPData?) -> Void) {
        request("https://www.fxstreet.com/macroeconomics/economic-indicator/nfp") { [weak self] data in
            guard let self = self else { completion(nil); return }
            let t = self.text(data)
            var actual = "", month = "", expected = "", previous = ""
            var nextText = "", nextDate: Date?
            if let r = t.range(of: #"US Nonfarm Payrolls (rise|increase|decline|decrease|drop|fall|climb|jump) by ([+-]?\d+(?:\.\d+)?K) in (\w+) vs\.? ([+-]?\d+(?:\.\d+)?K) expected"#, options: [.regularExpression, .caseInsensitive]) {
                let m = String(t[r])
                if let re = try? NSRegularExpression(pattern: #"US Nonfarm Payrolls (rise|increase|decline|decrease|drop|fall|climb|jump) by ([+-]?\d+(?:\.\d+)?K) in (\w+) vs\.? ([+-]?\d+(?:\.\d+)?K) expected"#, options: [.caseInsensitive]),
                   let match = re.firstMatch(in: m, options: [], range: NSRange(location: 0, length: (m as NSString).length)) {
                    let ns = m as NSString
                    let verb = ns.substring(with: match.range(at: 1)).lowercased()
                    let num = ns.substring(with: match.range(at: 2))
                    let mo = ns.substring(with: match.range(at: 3))
                    let exp = ns.substring(with: match.range(at: 4))
                    let down = ["decline", "decrease", "drop", "fall"].contains(verb)
                    let unsigned = num.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "+", with: "")
                    actual = (down ? "-" : "+") + unsigned
                    month = self.monthCN(mo)
                    expected = exp
                }
            }
            if let r = t.range(of: #"(\d+(?:\.\d+)?K) (increase|rise|decline|drop|decrease|fall) recorded in (\w+)"#, options: [.regularExpression, .caseInsensitive]) {
                let m = String(t[r])
                if let re = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?K) (increase|rise|decline|drop|decrease|fall) recorded in (\w+)"#, options: [.caseInsensitive]),
                   let match = re.firstMatch(in: m, options: [], range: NSRange(location: 0, length: (m as NSString).length)) {
                    let ns = m as NSString
                    let num = ns.substring(with: match.range(at: 1))
                    let verb = ns.substring(with: match.range(at: 2)).lowercased()
                    let mo = ns.substring(with: match.range(at: 3))
                    let down = ["decline", "drop", "decrease", "fall"].contains(verb)
                    previous = (down ? "-" : "+") + num
                    if month.isEmpty { month = self.monthCN(mo) }
                }
            }
            // 下次公布：Jan 8, 13:30 UTC+00:00
            if let r = t.range(of: #"Next Release\s+(\w+ \d{1,2}),?\s+(\d{1,2}):(\d{2})\s+UTC([+-])(\d{1,2})(?::?(\d{2}))?"#, options: [.regularExpression, .caseInsensitive]) {
                let m = String(t[r])
                if let re = try? NSRegularExpression(pattern: #"Next Release\s+(\w+ \d{1,2}),?\s+(\d{1,2}):(\d{2})\s+UTC([+-])(\d{1,2})(?::?(\d{2}))?"#, options: [.caseInsensitive]),
                   let match = re.firstMatch(in: m, options: [], range: NSRange(location: 0, length: (m as NSString).length)) {
                    let ns = m as NSString
                    let datePart = ns.substring(with: match.range(at: 1))
                    let parts = datePart.split(separator: " ")
                    if parts.count == 2, let day = Int(parts[1]), let mo = self.monthNum(String(parts[0])) {
                        let hour = Int(ns.substring(with: match.range(at: 2))) ?? 0
                        let minute = Int(ns.substring(with: match.range(at: 3))) ?? 0
                        let sign = ns.substring(with: match.range(at: 4)) == "-" ? -1 : 1
                        let oh = Int(ns.substring(with: match.range(at: 5))) ?? 0
                        let om = Int(ns.substring(with: match.range(at: 6))) ?? 0
                        let offset = sign * (oh * 3600 + om * 60)
                        var comps = DateComponents()
                        comps.timeZone = TimeZone(secondsFromGMT: offset)
                        comps.year = Calendar.current.component(.year, from: Date())
                        comps.month = mo; comps.day = day; comps.hour = hour; comps.minute = minute
                        let cal = Calendar(identifier: .gregorian)
                        if var d = cal.date(from: comps) {
                            if d < Date().addingTimeInterval(-86400) {
                                comps.year = (comps.year ?? 2026) + 1
                                d = cal.date(from: comps) ?? d
                            }
                            nextDate = d
                            nextText = self.beijing(d)
                        }
                    }
                }
            }
            guard !actual.isEmpty || !previous.isEmpty else { completion(nil); return }
            // 利多利空：非农 vs 预期
            var biasRisk = "中性", biasUSD = "中性"
            var reason = "非农与预期接近，市场反应可能有限。"
            if let a = self.parseK(actual), let e = self.parseK(expected) {
                if a > e {
                    biasRisk = "利空"; biasUSD = "利多"
                    reason = "非农强于预期，降息预期降温，对 BTC/黄金/成长股偏空，美元偏多。"
                } else if a < e {
                    biasRisk = "利多"; biasUSD = "利空"
                    reason = "非农弱于预期，降息/宽松预期升温，对 BTC/黄金/成长股偏多，美元偏空。"
                }
            }
            completion(NFPData(actual: actual, month: month, expected: expected, previous: previous,
                               nextRelease: nextText, nextReleaseDate: nextDate, source: "FXStreet / BLS",
                               biasRisk: biasRisk, biasUSD: biasUSD, reason: reason))
        }
    }

    // 美联储：最新 FOMC statement + 下一次 FOMC 会议
    private func fetchFed(completion: @escaping (FedData?) -> Void) {
        request("https://www.federalreserve.gov/feeds/press_all.xml") { [weak self] data in
            guard let self = self, let data = data, let xml = String(data: data, encoding: .utf8) else { completion(nil); return }
            let items = xml.components(separatedBy: "<item>").dropFirst()
            var link = ""
            for it in items where it.range(of: "FOMC statement", options: .caseInsensitive) != nil {
                if let r = it.range(of: #"<link><!\[CDATA\[(.*?)\]\]></link>"#, options: .regularExpression) {
                    link = String(it[r]).replacingOccurrences(of: "<link><![CDATA[", with: "").replacingOccurrences(of: "]]></link>", with: "")
                } else if let r = it.range(of: #"<link>(.*?)</link>"#, options: .regularExpression) {
                    link = String(it[r]).replacingOccurrences(of: "<link>", with: "").replacingOccurrences(of: "</link>", with: "")
                }
                if !link.isEmpty { break }
            }
            guard !link.isEmpty else { completion(nil); return }
            let date = self.fedDate(from: link)
            self.request(link) { [weak self] html in
                guard let self = self else { completion(nil); return }
                let t = self.text(html)
                var low = 0.0, high = 0.0
                if let r = t.range(of: #"target range for the federal funds rate.*?to ([0-9\-/ ]+?) to ([0-9\-/ ]+?) percent"#, options: [.regularExpression, .caseInsensitive]) {
                    let m = String(t[r])
                    if let re = try? NSRegularExpression(pattern: #"target range for the federal funds rate.*?to ([0-9\-/ ]+?) to ([0-9\-/ ]+?) percent"#, options: [.caseInsensitive]),
                       let match = re.firstMatch(in: m, options: [], range: NSRange(location: 0, length: (m as NSString).length)) {
                        let ns = m as NSString
                        low = self.rateValue(ns.substring(with: match.range(at: 1)))
                        high = self.rateValue(ns.substring(with: match.range(at: 2)))
                    }
                }
                let lowT = t.lowercased()
                var action = "维持利率"
                var bp = 0
                var biasRisk = "中性", biasUSD = "中性"
                var reason = "美联储维持利率不变，市场影响取决于声明措辞与点阵图。"
                if lowT.contains("decided to raise") {
                    action = "加息"; bp = self.bpValue(t)
                    biasRisk = "利空"; biasUSD = "利多"
                    reason = "美联储加息，利率更高更久，对 BTC/黄金/成长股偏空，美元偏多。"
                } else if lowT.contains("decided to lower") {
                    action = "降息"; bp = self.bpValue(t)
                    biasRisk = "利多"; biasUSD = "利空"
                    reason = "美联储降息，流动性预期改善，对 BTC/黄金/成长股偏多，美元偏空。"
                } else if lowT.contains("decided to maintain") || lowT.contains("decided to hold") {
                    action = "维持利率"
                }
                if low > 0, high > 0 {
                    let range = String(format: "%.2f%%–%.2f%%", low, high)
                    let act = bp > 0 ? "\(action) \(bp)bp" : action
                    self.fetchNextFOMC { nextDate, nextText in
                        completion(FedData(range: range, action: act, date: date, source: "Federal Reserve",
                                           biasRisk: biasRisk, biasUSD: biasUSD, reason: reason,
                                           nextMeeting: nextText, nextMeetingDate: nextDate))
                    }
                } else {
                    completion(nil)
                }
            }
        }
    }

    private func fetchNextFOMC(completion: @escaping (Date?, String) -> Void) {
        request("https://www.federalreserve.gov/monetarypolicy/fomccalendars.htm") { [weak self] data in
            guard let self = self else { completion(nil, ""); return }
            let t = self.text(data)
            let now = Date()
            let currentYear = Calendar.current.component(.year, from: now)
            var best: Date?
            var bestText = ""
            for year in [currentYear, currentYear + 1, currentYear + 2] {
                guard let r = t.range(of: "\(year) FOMC Meetings") else { continue }
                var seg = String(t[r.upperBound...])
                if let next = seg.range(of: "FOMC Meetings") { seg = String(seg[..<next.lowerBound]) }
                let pattern = #"(January|February|March|April|May|June|July|August|September|October|November|December)\s+(\d{1,2})-(\d{1,2})"#
                guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                let ns = seg as NSString
                for m in re.matches(in: seg, options: [], range: NSRange(location: 0, length: ns.length)) {
                    let mo = self.monthNum(ns.substring(with: m.range(at: 1))) ?? 1
                    let endDay = Int(ns.substring(with: m.range(at: 3))) ?? 1
                    var comps = DateComponents()
                    comps.timeZone = TimeZone(identifier: "America/New_York")
                    comps.year = year; comps.month = mo; comps.day = endDay; comps.hour = 14; comps.minute = 0
                    let cal = Calendar(identifier: .gregorian)
                    var calNY = cal
                    calNY.timeZone = TimeZone(identifier: "America/New_York")!
                    if let d = calNY.date(from: comps), d > now {
                        if best == nil || d < best! {
                            best = d
                            bestText = self.beijing(d)
                        }
                    }
                }
                if best != nil { break }
            }
            completion(best, bestText)
        }
    }

    private func rateValue(_ s: String) -> Double {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("-") {
            let parts = t.split(separator: "-")
            if parts.count == 2, let whole = Double(parts[0]) {
                let frac = parts[1].split(separator: "/")
                if frac.count == 2, let n = Double(frac[0]), let d = Double(frac[1]), d != 0 {
                    return whole + n / d
                }
            }
        }
        if t.contains("/") {
            let p = t.split(separator: "/")
            if p.count == 2, let n = Double(p[0]), let d = Double(p[1]), d != 0 { return n / d }
        }
        return Double(t) ?? 0
    }

    private func bpValue(_ t: String) -> Int {
        if let r = t.range(of: #"by ([0-9]+(?:/[0-9]+)?) percentage point"#, options: [.regularExpression, .caseInsensitive]) {
            let m = String(t[r])
            if let re = try? NSRegularExpression(pattern: #"by ([0-9]+(?:/[0-9]+)?) percentage point"#, options: [.caseInsensitive]),
               let match = re.firstMatch(in: m, options: [], range: NSRange(location: 0, length: (m as NSString).length)) {
                let s = (m as NSString).substring(with: match.range(at: 1))
                let p = s.split(separator: "/")
                if p.count == 2, let n = Double(p[0]), let d = Double(p[1]), d != 0 {
                    return Int((n / d * 100).rounded())
                }
                if let v = Double(s) { return Int(v * 100) }
            }
        }
        return 0
    }

    private func fedDate(from link: String) -> String {
        if let r = link.range(of: #"monetary(\d{4})(\d{2})(\d{2})"#, options: .regularExpression) {
            let m = String(link[r])
            let num = m.replacingOccurrences(of: "monetary", with: "")
            if num.count >= 8 {
                let mo = num.dropFirst(4).prefix(2), d = num.dropFirst(6).prefix(2)
                return "\(Int(mo) ?? 0)月\(Int(d) ?? 0)日"
            }
        }
        return ""
    }
}

// MARK: - 宏观卡片视图
final class MacroCardView: NSView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let biasLabel = NSTextField(labelWithString: "")
    let valueLabel = NSTextField(labelWithString: "—")
    let subLabel = NSTextField(labelWithString: "")
    let reasonLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    let color: NSColor

    init(frame: NSRect, title: String, icon: String, color: NSColor) {
        self.color = color
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        iconView.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
        iconView.contentTintColor = color
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        biasLabel.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        biasLabel.alignment = .right
        addSubview(biasLabel)

        valueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 28, weight: .bold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        addSubview(valueLabel)

        subLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        subLabel.textColor = .labelColor
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        reasonLabel.font = NSFont.systemFont(ofSize: 9.5)
        reasonLabel.textColor = NSColor.white.withAlphaComponent(0.62)
        reasonLabel.lineBreakMode = .byTruncatingTail
        addSubview(reasonLabel)

        detailLabel.font = NSFont.systemFont(ofSize: 9)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.4)
        detailLabel.lineBreakMode = .byTruncatingTail
        addSubview(detailLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 14, y: bounds.height - 30, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 38, y: bounds.height - 28, width: 130, height: 16)
        biasLabel.frame = NSRect(x: 170, y: bounds.height - 28, width: bounds.width - 184, height: 16)
        valueLabel.frame = NSRect(x: 14, y: bounds.height - 78, width: bounds.width - 28, height: 38)
        subLabel.frame = NSRect(x: 14, y: bounds.height - 99, width: bounds.width - 28, height: 16)
        reasonLabel.frame = NSRect(x: 14, y: bounds.height - 118, width: bounds.width - 28, height: 14)
        detailLabel.frame = NSRect(x: 14, y: 7, width: bounds.width - 28, height: 13)
    }

    func update(value: String, valueColor: NSColor, sub: String, bias: String, biasRisk: String, reason: String, detail: String) {
        valueLabel.stringValue = value
        valueLabel.textColor = valueColor
        subLabel.stringValue = sub
        biasLabel.stringValue = bias
        biasLabel.textColor = biasRisk == "利多" ? .systemGreen : (biasRisk == "利空" ? .systemRed : .secondaryLabelColor)
        reasonLabel.stringValue = reason
        detailLabel.stringValue = detail
    }
}

// MARK: - 宏观日历（CPI / PCE / 失业率 / GDP / 10Y / DXY）
struct MacroEventItem {
    let id: String
    let name: String
    let date: Date
    let dateText: String
    let detail: String
}

struct MacroIndicatorItem {
    let name: String
    let value: String
    let sub: String
    let impact: String
    let bias: String
}

struct MacroCalendarData {
    let indicators: [MacroIndicatorItem]
    let events: [MacroEventItem]
}

final class MacroCalendarFeed {
    var onData: ((MacroCalendarData?) -> Void)?
    private var busy = false
    private var lastData: MacroCalendarData?
    private let session = URLSession(configuration: .ephemeral)

    func fetch() {
        guard !busy else { return }
        busy = true
        let urls: [(String, String)] = [
            ("cpi", "https://tradingeconomics.com/united-states/consumer-price-index-cpi"),
            ("un", "https://tradingeconomics.com/united-states/unemployment-rate"),
            ("pce", "https://tradingeconomics.com/united-states/core-pce-price-index"),
            ("gdp", "https://tradingeconomics.com/united-states/gdp"),
            ("y10", "https://tradingeconomics.com/united-states/government-bond-yield"),
            ("dxy", "https://tradingeconomics.com/united-states/currency")
        ]
        let group = DispatchGroup()
        var pages: [String: String] = [:]
        let lock = NSLock()
        for (key, url) in urls {
            group.enter()
            request(url) { data in
                let t = Self.text(data)
                lock.lock(); pages[key] = t; lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.busy = false
            let fresh = self.build(pages)
            let merged = self.merge(fresh)
            if let merged = merged { self.lastData = merged }
            self.onData?(merged)
        }
    }

    private func request(_ url: String, completion: @escaping (Data?) -> Void) {
        guard let u = URL(string: url) else { completion(nil); return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 22
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { data, _, _ in completion(data) }.resume()
    }

    private static func text(_ data: Data?) -> String {
        guard let data = data, let s = String(data: data, encoding: .utf8) else { return "" }
        var t = s.replacingOccurrences(of: "(?is)<script[^>]*>.*?</script>", with: " ", options: [.regularExpression])
        t = t.replacingOccurrences(of: "(?is)<style[^>]*>.*?</style>", with: " ", options: [.regularExpression])
        t = t.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "&amp;", with: "&")
             .replacingOccurrences(of: "&#39;", with: "'")
             .replacingOccurrences(of: "&quot;", with: "\"")
             .replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&mdash;", with: "—")
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func captures(_ pattern: String, _ text: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }

    private func date(_ d: String, _ tm: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "yyyy-MM-dd h:mm a"
        return f.date(from: d + " " + tm)
    }

    private func beijing(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }

    private func monthCN(_ s: String) -> String {
        let map = ["jan": "1月", "january": "1月", "feb": "2月", "february": "2月", "mar": "3月", "march": "3月", "apr": "4月", "april": "4月", "may": "5月", "jun": "6月", "june": "6月", "jul": "7月", "july": "7月", "aug": "8月", "august": "8月", "sep": "9月", "september": "9月", "oct": "10月", "october": "10月", "nov": "11月", "november": "11月", "dec": "12月", "december": "12月"]
        return map[s.lowercased()] ?? s
    }

    private func merge(_ fresh: MacroCalendarData?) -> MacroCalendarData? {
        guard let fresh = fresh else { return lastData }
        guard let old = lastData else { return fresh }
        let order = ["CPI", "失业率", "核心 PCE", "GDP", "10Y 美债", "美元指数"]
        var indicators: [MacroIndicatorItem] = []
        for name in order {
            if let item = fresh.indicators.first(where: { $0.name == name }) ?? old.indicators.first(where: { $0.name == name }) {
                indicators.append(item)
            }
        }
        for item in fresh.indicators where !indicators.contains(where: { $0.name == item.name }) {
            indicators.append(item)
        }

        var events = fresh.events
        let now = Date()
        let freshIDs = Set(events.map { $0.id })
        let freshPrefixes = Set(events.compactMap { $0.id.split(separator: "-").first.map(String.init) })
        for oldEvent in old.events where oldEvent.date > now && !freshIDs.contains(oldEvent.id) {
            let prefix = oldEvent.id.split(separator: "-").first.map(String.init) ?? oldEvent.id
            if !freshPrefixes.contains(prefix) { events.append(oldEvent) }
        }
        events.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
        return MacroCalendarData(indicators: indicators, events: events)
    }

    private func num(_ s: String) -> Double? {
        Double(s.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "K", with: "").replacingOccurrences(of: "+", with: "").trimmingCharacters(in: .whitespaces))
    }

    private func direction(_ actual: Double?, _ expected: Double?, _ previous: Double?, higherBearish: Bool, hot: String, cold: String) -> (String, String) {
        guard let a = actual else { return ("数据不足，暂不判断", "中性") }
        if let e = expected, abs(a - e) > 0.0001 {
            if a > e { return (hot, higherBearish ? "偏空" : "偏多") }
            return (cold, higherBearish ? "偏多" : "偏空")
        }
        if let p = previous, abs(a - p) > 0.0001 {
            if a > p { return (hot, higherBearish ? "偏空" : "偏多") }
            return (cold, higherBearish ? "偏多" : "偏空")
        }
        return ("与前值/预期持平：影响中性", "中性")
    }

    private func build(_ pages: [String: String]) -> MacroCalendarData? {
        let now = Date()
        var indicators: [MacroIndicatorItem] = []
        var events: [MacroEventItem] = []
        var got = false

        if let t = pages["cpi"], !t.isEmpty {
            let rows = captures(#"(\d{4}-\d{2}-\d{2}) (\d{1,2}:\d{2} [AP]M) CPI (\w{3}) ((?:[0-9.%-]+ ?){1,4})"#, t)
            var past: [String]?; var next: [String]?
            for r in rows {
                guard let d = date(r[1], r[2]) else { continue }
                let vals = r[4].split(separator: " ").map(String.init)
                if d <= now { past = [r[1], r[2], r[3]] + vals }
                else if next == nil { next = [r[1], r[2], r[3]] + vals }
            }
            if let p = past, p.count >= 4 {
                let actual = p[3]; let prev = p.count > 4 ? p[4] : "—"; let exp = p.count > 5 ? p[5] : "—"
                let (imp, bias) = direction(num(actual), num(exp), num(prev), higherBearish: true,
                    hot: "高于预期 \(exp)：通胀偏热 → 降息预期降温，BTC/黄金偏空、美元偏多",
                    cold: "低于预期 \(exp)：通胀降温 → 降息预期升温，BTC/黄金偏多、美元偏空")
                indicators.append(MacroIndicatorItem(name: "CPI", value: actual, sub: "\(monthCN(p[2])) · 前值 \(prev) · 预期 \(exp)", impact: imp, bias: bias))
                got = true
            }
            if let n = next, let d = date(n[0], n[1]) {
                let prev = n.count > 3 ? n[3] : "—"
                let exp = n.count > 4 ? n[4] : "—"
                events.append(MacroEventItem(id: "cpi-\(n[0])", name: "CPI", date: d, dateText: beijing(d), detail: "\(monthCN(n[2])) · 前值 \(prev) · 预期 \(exp) · 高于预期→偏空；低于→偏多"))
            }
        }

        if let t = pages["un"], !t.isEmpty {
            let rows = captures(#"(\d{4}-\d{2}-\d{2}) (\d{1,2}:\d{2} [AP]M) Unemployment Rate (\w{3}) ((?:[0-9.%-]+ ?){1,4})"#, t)
            var past: [String]?; var next: [String]?
            for r in rows {
                guard let d = date(r[1], r[2]) else { continue }
                let vals = r[4].split(separator: " ").map(String.init)
                if d <= now { past = [r[1], r[2], r[3]] + vals }
                else if next == nil { next = [r[1], r[2], r[3]] + vals }
            }
            if let p = past, p.count >= 4 {
                let actual = p[3]; let prev = p.count > 4 ? p[4] : "—"; let exp = p.count > 5 ? p[5] : "—"
                let (imp, bias) = direction(num(actual), num(exp), num(prev), higherBearish: false,
                    hot: "高于预期 \(exp)：就业转弱 → 降息预期升温，BTC/黄金偏多、美元偏空",
                    cold: "低于预期 \(exp)：就业偏强 → 降息预期降温，BTC/黄金偏空、美元偏多")
                indicators.append(MacroIndicatorItem(name: "失业率", value: actual, sub: "\(monthCN(p[2])) · 前值 \(prev) · 预期 \(exp)", impact: imp, bias: bias))
                got = true
            }
            if let n = next, let d = date(n[0], n[1]) {
                let prev = n.count > 3 ? n[3] : "—"
                let exp = n.count > 4 ? n[4] : "—"
                events.append(MacroEventItem(id: "un-\(n[0])", name: "失业率", date: d, dateText: beijing(d), detail: "\(monthCN(n[2])) · 前值 \(prev) · 预期 \(exp) · 高于预期→偏多；低于→偏空"))
            }
        }

        if let t = pages["pce"], !t.isEmpty, let m = captures(#"Core PCE Price Index ([\d.]+) ([\d.]+) points (\w{3} \d{4})"#, t).first, m.count >= 4 {
            let yoy = captures(#"Core PCE Price Index YoY ([\d.]+) ([\d.]+) percent"#, t).first
            let yoyA = yoy?[1] ?? ""; let yoyP = yoy?[2] ?? ""
            let (imp, bias) = direction(num(yoyA), nil, num(yoyP), higherBearish: true,
                hot: "同比 \(yoyA)% 高于前值 \(yoyP)%：通胀黏性 → 降息推迟，BTC/黄金偏空、美元偏多",
                cold: "同比 \(yoyA)% 低于前值 \(yoyP)%：通胀回落 → 降息预期升温，BTC/黄金偏多、美元偏空")
            let sub = yoy != nil ? "\(monthCN(m[3].split(separator: " ").first.map(String.init) ?? "")) · 同比 \(yoyA)%（前值 \(yoyP)%）" : "\(monthCN(m[3].split(separator: " ").first.map(String.init) ?? "")) · 前值 \(m[2])"
            indicators.append(MacroIndicatorItem(name: "核心 PCE", value: m[1], sub: sub, impact: imp, bias: bias))
            got = true
        }
        if let t = pages["gdp"], !t.isEmpty, let m = captures(#"GDP Growth Rate ([\d.]+) ([\d.]+) percent (\w{3} \d{4})"#, t).first, m.count >= 4 {
            let a = num(m[1]) ?? 0; let p = num(m[2]) ?? 0
            let (imp, bias): (String, String)
            if a > p { (imp, bias) = ("\(m[1])% 高于前值 \(m[2])%：增长强 → 风险偏好支撑，但降息预期降温（方向拉扯）", "中性") }
            else if a < p { (imp, bias) = ("\(m[1])% 低于前值 \(m[2])%：增长放缓 → 降息预期升温，但风险偏好承压（方向拉扯）", "中性") }
            else { (imp, bias) = ("与前值持平：影响中性", "中性") }
            indicators.append(MacroIndicatorItem(name: "GDP", value: m[1] + "%", sub: "\(monthCN(m[3].split(separator: " ").first.map(String.init) ?? "")) · 前值 \(m[2])%", impact: imp, bias: bias))
            got = true
        }
        if let t = pages["y10"], !t.isEmpty {
            let val = captures(#"Actual ([\d.]+) Daily Change"#, t).first?[1] ?? ""
            let prev = captures(#"Actual Previous Highest Lowest Dates Unit Frequency ([\d.]+) ([\d.]+)"#, t).first?[2] ?? ""
            if !val.isEmpty {
                let a = num(val) ?? 0
                let (imp, bias): (String, String)
                if a >= 4.5 { (imp, bias) = ("\(val)%（≥4.5%）高位：折现压力，BTC/黄金偏空、美元/美债偏多", "偏空") }
                else if a > (num(prev) ?? 0) { (imp, bias) = ("较前值 \(prev)% 上行：利率压力上升，BTC/黄金偏空", "偏空") }
                else if a < (num(prev) ?? 0) { (imp, bias) = ("较前值 \(prev)% 回落：利率压力缓解，BTC/黄金偏多", "偏多") }
                else { (imp, bias) = ("与前值持平：影响中性", "中性") }
                indicators.append(MacroIndicatorItem(name: "10Y 美债", value: val + "%", sub: prev.isEmpty ? "前值 —" : "前值 \(prev)%", impact: imp, bias: bias))
                got = true
            }
        }
        if let t = pages["dxy"], !t.isEmpty {
            let m = captures(#"Actual Previous Highest Lowest Dates Unit Frequency ([\d.]+) ([\d.]+)"#, t).first
            if let m = m, m.count >= 3 {
                let a = num(m[1]) ?? 0; let p = num(m[2]) ?? 0
                let (imp, bias): (String, String)
                if a > p { (imp, bias) = ("\(m[1]) 高于前值 \(m[2])：美元走强 → BTC/黄金承压、美元/美债偏多", "偏空") }
                else if a < p { (imp, bias) = ("\(m[1]) 低于前值 \(m[2])：美元走弱 → BTC/黄金偏多", "偏多") }
                else { (imp, bias) = ("与前值持平：影响中性", "中性") }
                indicators.append(MacroIndicatorItem(name: "美元指数", value: m[1], sub: "前值 \(m[2])", impact: imp, bias: bias))
                got = true
            }
        }
        events.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
        return got ? MacroCalendarData(indicators: indicators, events: events) : nil
    }
}

final class MacroView: NSView {
    let scroll = NSScrollView()
    let doc = FlippedView()
    let calendarTextView = NSTextView()
    let nfpCard = MacroCardView(frame: .zero, title: "非农就业（NFP）", icon: "person.3.fill", color: .systemGreen)
    let fedCard = MacroCardView(frame: .zero, title: "美联储（Fed）", icon: "building.columns.fill", color: .systemBlue)
    var nfp: NFPData?
    var fed: FedData?
    var calendar: MacroCalendarData?
    var btcPrice: Double?
    var btcPct: Double?
    var ethPrice: Double?
    var ethPct: Double?
    var solPrice: Double?
    var solPct: Double?
    var goldPrice: Double?
    var goldPct: Double?
    private var textHeight: CGFloat = 140
    private var didInitialRender = false

    struct RelativeStrengthValue {
        let ratio: Double
        let relativePct: Double
    }

    enum RelativeTone {
        case neutral, strong, weak, mixed
    }

    private static func verifiedPrice(_ value: Double?) -> Double? {
        guard let value = value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func verifiedPct(_ value: Double?) -> Double? {
        guard let value = value, value.isFinite else { return nil }
        return value
    }

    static func relativeStrength(altPrice: Double?, altPct: Double?, btcPrice: Double?, btcPct: Double?) -> RelativeStrengthValue? {
        guard let alt = verifiedPrice(altPrice),
              let btc = verifiedPrice(btcPrice),
              let altPct = verifiedPct(altPct),
              let btcPct = verifiedPct(btcPct) else { return nil }
        // 24h 相对强弱估算：(1 + altPct) / (1 + btcPct) - 1；分母必须为正且结果有限。
        let altBase = 1 + altPct / 100
        let btcBase = 1 + btcPct / 100
        guard altBase > 0, btcBase > 0 else { return nil }
        let ratio = alt / btc
        let relativePct = (altBase / btcBase - 1) * 100
        guard ratio.isFinite, relativePct.isFinite else { return nil }
        return RelativeStrengthValue(ratio: ratio, relativePct: relativePct)
    }

    static func signedPercentText(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let normalized = abs(value) < 0.005 ? 0 : value
        return String(format: "%+.2f%%", normalized)
    }

    static func relativeHint(eth: RelativeStrengthValue?, sol: RelativeStrengthValue?) -> (text: String, tone: RelativeTone)? {
        let values = [eth?.relativePct, sol?.relativePct].compactMap { $0 }
        guard !values.isEmpty else { return nil }
        let average = values.reduce(0, +) / Double(values.count)
        let subject: String
        let asset: String
        if eth != nil && sol != nil {
            subject = "ETH、SOL 对 BTC"
            asset = "alt"
        } else if eth != nil {
            subject = "ETH/BTC"
            asset = "ETH"
        } else {
            subject = "SOL/BTC"
            asset = "SOL"
        }
        if let e = eth, let s = sol,
           (e.relativePct > 0.15 && s.relativePct < -0.15) || (e.relativePct < -0.15 && s.relativePct > 0.15) {
            return ("→ ETH 与 SOL 走势分化：关注资金在 alt 内部轮动", .mixed)
        }
        if average > 0.15 {
            return ("→ \(subject) 走强：资金更愿意承担风险，\(asset) 弹性大于 BTC", .strong)
        }
        if average < -0.15 {
            return ("→ \(subject) 走弱：资金缩回 BTC，alt 偏弱", .weak)
        }
        return ("→ \(subject) 持平：风险偏好中性", .neutral)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        addSubview(scroll)

        doc.wantsLayer = true
        doc.layer?.backgroundColor = NSColor.clear.cgColor
        scroll.documentView = doc

        calendarTextView.drawsBackground = false
        calendarTextView.backgroundColor = .clear
        calendarTextView.isEditable = false
        calendarTextView.isSelectable = true
        calendarTextView.isVerticallyResizable = true
        calendarTextView.isHorizontallyResizable = false
        calendarTextView.autoresizingMask = []
        calendarTextView.textContainerInset = NSSize(width: 2, height: 2)
        calendarTextView.textContainer?.widthTracksTextView = true
        calendarTextView.textContainer?.containerSize = NSSize(width: 0, height: 10000)
        doc.addSubview(calendarTextView)
        doc.addSubview(nfpCard)
        doc.addSubview(fedCard)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        if !didInitialRender, bounds.width > 1 {
            renderCalendar()
        } else {
            layoutContent()
        }
    }

    private func layoutContent() {
        let width = max(1, bounds.width)
        let textWidth = max(1, width - 24)
        let containerWidth = max(1, width - 28)
        scroll.frame = bounds
        doc.frame = NSRect(x: 0, y: 0, width: width, height: max(doc.frame.height, bounds.height))
        calendarTextView.frame = NSRect(x: 12, y: 0, width: textWidth, height: max(textHeight, 1))
        calendarTextView.textContainer?.containerSize = NSSize(width: containerWidth, height: 10000)
        let h: CGFloat
        if let lm = calendarTextView.layoutManager, let tc = calendarTextView.textContainer {
            lm.ensureLayout(for: tc)
            h = max(140, lm.usedRect(for: tc).height + 14)
        } else {
            h = max(140, textHeight)
        }
        textHeight = h
        let total = h + 10 + 160 + 8 + 154 + 10
        doc.frame = NSRect(x: 0, y: 0, width: width, height: max(total, bounds.height))
        calendarTextView.frame = NSRect(x: 12, y: 0, width: textWidth, height: h)
        nfpCard.frame = NSRect(x: 12, y: h + 10, width: textWidth, height: 160)
        fedCard.frame = NSRect(x: 12, y: nfpCard.frame.maxY + 8, width: textWidth, height: 154)
    }

    func update(nfp: NFPData?, fed: FedData?, calendar: MacroCalendarData?) {
        self.nfp = nfp
        self.fed = fed
        self.calendar = calendar
        updateCards()
        renderCalendar()
    }

    func updateCalendar(_ c: MacroCalendarData?) {
        calendar = c
        renderCalendar()
    }

    func updateMarket(btc: Double?, btcPct: Double?, eth: Double?, ethPct: Double?, sol: Double?, solPct: Double?, gold: Double?, goldPct: Double?) {
        if let btc = Self.verifiedPrice(btc) { self.btcPrice = btc }
        if let btcPct = Self.verifiedPct(btcPct) { self.btcPct = btcPct }
        if let eth = Self.verifiedPrice(eth) { self.ethPrice = eth }
        if let ethPct = Self.verifiedPct(ethPct) { self.ethPct = ethPct }
        if let sol = Self.verifiedPrice(sol) { self.solPrice = sol }
        if let solPct = Self.verifiedPct(solPct) { self.solPct = solPct }
        if let gold = Self.verifiedPrice(gold) { self.goldPrice = gold }
        if let goldPct = Self.verifiedPct(goldPct) { self.goldPct = goldPct }
        renderCalendar()
    }

    private func updateCards() {
        if let n = nfp {
            let down = n.actual.hasPrefix("-")
            let next = n.nextRelease.isEmpty ? "—" : n.nextRelease
            nfpCard.update(value: n.actual,
                           valueColor: down ? .systemRed : .systemGreen,
                           sub: "\(n.month) · 预期 \(n.expected.isEmpty ? "—" : n.expected) · 前值 \(n.previous.isEmpty ? "—" : n.previous)",
                           bias: "风险资产 \(n.biasRisk) · 美元 \(n.biasUSD)",
                           biasRisk: n.biasRisk,
                           reason: n.reason,
                           detail: "下次公布 \(next)（北京） · \(n.source)")
        } else {
            nfpCard.update(value: "—", valueColor: .labelColor, sub: "暂未抓到非农数据", bias: "", biasRisk: "中性", reason: "", detail: "稍后自动重试 · FXStreet / BLS")
        }
        if let f = fed {
            let next = f.nextMeeting.isEmpty ? "—" : f.nextMeeting
            fedCard.update(value: f.range,
                           valueColor: .labelColor,
                           sub: "联邦基金目标区间 · \(f.date)",
                           bias: "风险资产 \(f.biasRisk) · 美元 \(f.biasUSD)",
                           biasRisk: f.biasRisk,
                           reason: f.reason,
                           detail: "下次 FOMC \(next)（北京） · \(f.action) · \(f.source)")
        } else {
            fedCard.update(value: "—", valueColor: .labelColor, sub: "暂未抓到美联储数据", bias: "", biasRisk: "中性", reason: "", detail: "稍后自动重试 · Federal Reserve")
        }
    }

    private func countdown(_ date: Date) -> String {
        let sec = Int(date.timeIntervalSinceNow)
        if sec <= 0 { return "已到时间" }
        let d = sec / 86400, h = (sec % 86400) / 3600, m = (sec % 3600) / 60
        if d > 0 { return "\(d)天 \(h)小时" }
        if h > 0 { return "\(h)小时 \(m)分" }
        return "\(m)分钟"
    }

    private func renderCalendar() {
        let attr = NSMutableAttributedString()
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.systemOrange]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]
        let muted: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.white.withAlphaComponent(0.5)]

        // 核心影响（先看结论，再看数据）
        var biasList: [(String, String)] = (calendar?.indicators ?? []).map { ($0.name, $0.bias) }
        if let n = nfp { biasList.append(("非农", n.biasRisk)) }
        if let f = fed { biasList.append(("FOMC", f.biasRisk)) }
        let bears = biasList.filter { $0.1.contains("空") }
        let bulls = biasList.filter { $0.1.contains("多") }
        let neutral = biasList.count - bears.count - bulls.count
        let stance = bears.count > bulls.count ? "偏空" : (bulls.count > bears.count ? "偏多" : "震荡")
        let usd = bears.count > bulls.count ? "偏强" : (bulls.count > bears.count ? "偏弱" : "震荡")
        attr.append(NSAttributedString(string: "核心影响\n", attributes: small))
        attr.append(NSAttributedString(string: "综合：偏空 \(bears.count) 项 · 偏多 \(bulls.count) 项 · 中性 \(neutral) 项 → 对 BTC/ETH/SOL/黄金：\(stance)；美元/美债：\(usd)。\n", attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.labelColor]))
        if !bears.isEmpty {
            attr.append(NSAttributedString(string: "压制：\(bears.map { $0.0 }.joined(separator: "、"))\n", attributes: [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.systemRed.withAlphaComponent(0.9)]))
        }
        if !bulls.isEmpty {
            attr.append(NSAttributedString(string: "支撑：\(bulls.map { $0.0 }.joined(separator: "、"))\n", attributes: [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.systemGreen.withAlphaComponent(0.9)]))
        }
        attr.append(NSAttributedString(string: "关键观察：1月8日 非农/失业率、1月13日 CPI、1月27–28日 FOMC。CPI 高于预期 → 降息预期降温、BTC/ETH/SOL/黄金偏空；低于预期 → 偏多。\n", attributes: muted))
        attr.append(NSAttributedString(string: "以上为数据解读，不构成投资建议。\n\n", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.35)]))

        // 市场条：BTC / ETH / SOL / 黄金，每行两项，避免在分隔符中间断行
        let btc = Self.verifiedPrice(btcPrice)
        let btcPct = Self.verifiedPct(btcPct)
        let eth = Self.verifiedPrice(ethPrice)
        let ethPct = Self.verifiedPct(ethPct)
        let sol = Self.verifiedPrice(solPrice)
        let solPct = Self.verifiedPct(solPct)
        let gold = Self.verifiedPrice(goldPrice)
        let goldPct = Self.verifiedPct(goldPct)
        var marketParts: [String] = []
        let nf = NumberFormatter(); nf.numberStyle = .decimal; nf.maximumFractionDigits = 0; nf.locale = Locale(identifier: "en_US")
        let nf2 = NumberFormatter(); nf2.numberStyle = .decimal; nf2.minimumFractionDigits = 2; nf2.maximumFractionDigits = 2; nf2.locale = Locale(identifier: "en_US")
        if let b = btc {
            var line = "BTC $" + (nf.string(from: NSNumber(value: b)) ?? "—")
            if let p = btcPct { line += " " + Self.signedPercentText(p) }
            marketParts.append(line)
        }
        if let e = eth {
            var line = "ETH $" + (nf2.string(from: NSNumber(value: e)) ?? "—")
            if let p = ethPct { line += " " + Self.signedPercentText(p) }
            marketParts.append(line)
        }
        if let so = sol {
            var line = "SOL $" + (nf2.string(from: NSNumber(value: so)) ?? "—")
            if let p = solPct { line += " " + Self.signedPercentText(p) }
            marketParts.append(line)
        }
        if let g = gold {
            var line = "黄金 $" + (nf.string(from: NSNumber(value: g)) ?? "—")
            if let gp = goldPct { line += " " + Self.signedPercentText(gp) }
            marketParts.append(line)
        }
        if !marketParts.isEmpty {
            var rows: [String] = []
            var index = 0
            while index < marketParts.count {
                let end = min(index + 2, marketParts.count)
                rows.append(marketParts[index..<end].joined(separator: "   ·   "))
                index = end
            }
            attr.append(NSAttributedString(string: rows.joined(separator: "\n") + "\n", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.75)]))
        }
        // ETH/BTC、SOL/BTC 相对强弱：比值 + 估算 24h 相对涨跌
        let ethRel = Self.relativeStrength(altPrice: eth, altPct: ethPct, btcPrice: btc, btcPct: btcPct)
        let solRel = Self.relativeStrength(altPrice: sol, altPct: solPct, btcPrice: btc, btcPct: btcPct)
        if ethRel != nil || solRel != nil {
            var pairParts: [String] = []
            if let r = ethRel {
                pairParts.append("ETH/BTC " + String(format: "%.5f", r.ratio) + "  " + Self.signedPercentText(r.relativePct))
            }
            if let r = solRel {
                pairParts.append("SOL/BTC " + String(format: "%.5f", r.ratio) + "  " + Self.signedPercentText(r.relativePct))
            }
            attr.append(NSAttributedString(string: pairParts.joined(separator: "   ·   ") + "\n", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.62)]))
            if let hint = Self.relativeHint(eth: ethRel, sol: solRel) {
                let relColor: NSColor
                switch hint.tone {
                case .strong: relColor = .systemGreen
                case .weak: relColor = .systemRed
                case .mixed: relColor = .systemOrange
                case .neutral: relColor = NSColor.white.withAlphaComponent(0.55)
                }
                attr.append(NSAttributedString(string: hint.text + "\n", attributes: [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: relColor]))
            }
        }
        attr.append(NSAttributedString(string: "\n", attributes: muted))

        // 事件
        var ev: [MacroEventItem] = calendar?.events ?? []
        if let n = nfp, let d = n.nextReleaseDate {
            ev.append(MacroEventItem(id: "nfp", name: "非农", date: d, dateText: n.nextRelease, detail: "\(n.month) · 预期 \(n.expected.isEmpty ? "—" : n.expected) · 前值 \(n.previous.isEmpty ? "—" : n.previous) · 高于预期→偏空；低于→偏多"))
        }
        if let f = fed, let d = f.nextMeetingDate {
            ev.append(MacroEventItem(id: "fomc", name: "FOMC", date: d, dateText: f.nextMeeting, detail: f.range + " · " + f.action + " · 偏鹰→偏空；偏鸽→偏多"))
        }
        ev.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
        let now = Date()
        let upcoming = ev.filter { $0.date > now }
        let within7 = upcoming.filter { $0.date.timeIntervalSince(now) <= 7 * 86400 }
        let later = upcoming.filter { $0.date.timeIntervalSince(now) > 7 * 86400 }

        attr.append(NSAttributedString(string: "未来 7 天事件\n", attributes: small))
        if within7.isEmpty {
            attr.append(NSAttributedString(string: "未来 7 天暂无重大数据。\n", attributes: muted))
        } else {
            for e in within7 {
                attr.append(NSAttributedString(string: "⏳ \(countdown(e.date))后  \(e.name) · \(e.dateText)（北京）\n", attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.systemOrange]))
                attr.append(NSAttributedString(string: "     \(e.detail)\n", attributes: muted))
            }
        }
        if !later.isEmpty {
            attr.append(NSAttributedString(string: "\n接下来\n", attributes: small))
            for e in later.prefix(5) {
                attr.append(NSAttributedString(string: "· \(e.name) · \(e.dateText)（北京） · \(countdown(e.date))后\n", attributes: body))
                attr.append(NSAttributedString(string: "  \(e.detail)\n", attributes: muted))
            }
        }
        attr.append(NSAttributedString(string: "\n关键指标\n", attributes: small))
        if let inds = calendar?.indicators, !inds.isEmpty {
            for it in inds {
                let val = NSAttributedString(string: "\(it.name)  ", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.62)])
                let v = NSAttributedString(string: it.value, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.labelColor])
                let s = NSAttributedString(string: "   \(it.sub)\n", attributes: muted)
                attr.append(val); attr.append(v); attr.append(s)
                let col: NSColor = it.bias == "偏空" ? .systemRed : (it.bias == "偏多" ? .systemGreen : NSColor.white.withAlphaComponent(0.55))
                attr.append(NSAttributedString(string: "   → \(it.impact)\n", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: col.withAlphaComponent(0.9)]))
            }
            attr.append(NSAttributedString(string: "PCE / GDP 下次公布时间以 BEA 日程为准（页面暂未给出）。\n", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.35)]))
        } else {
            attr.append(NSAttributedString(string: "正在读取 CPI / PCE / 失业率 / GDP / 10Y / 美元指数…\n", attributes: muted))
        }
        attr.append(NSAttributedString(string: "\n数据：Trading Economics（CPI/PCE/失业率/GDP/10Y/DXY） · 非农 FXStreet · 美联储官网；每 5 分钟刷新。\n", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.white.withAlphaComponent(0.35)]))

        calendarTextView.textStorage?.setAttributedString(attr)
        didInitialRender = true
        if bounds.width > 1 { layoutContent() }
    }
}

final class NewsRowView: NSView {
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let metaLabel = NSTextField(labelWithString: "")
    var item: NewsItem?
    var onSelect: ((NewsItem) -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.clear.cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = true
        addSubview(titleLabel)

        metaLabel.font = NSFont.systemFont(ofSize: 9)
        metaLabel.textColor = NSColor.white.withAlphaComponent(0.38)
        addSubview(metaLabel)

    }

    required init?(coder: NSCoder) { fatalError() }

    // 让整行（包括文字）都接收点击，避免 NSTextField 拦截鼠标事件
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        if let item = item { onSelect?(item) }
    }

    override func layout() {
        super.layout()
        titleLabel.frame = NSRect(x: 8, y: 20, width: bounds.width - 16, height: 32)
        metaLabel.frame = NSRect(x: 8, y: 5, width: bounds.width - 16, height: 12)
    }

    func configure(item: NewsItem, title: String, meta: String) {
        self.item = item
        titleLabel.stringValue = title
        metaLabel.stringValue = meta
        isHidden = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
        NSCursor.arrow.set()
    }

}

// MARK: - 新闻详情（面板内展示，不跳转）
final class NewsDetailView: NSView {
    let backButton = NSButton(title: "‹ 返回", target: nil, action: nil)
    let metaLabel = NSTextField(labelWithString: "")
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let scroll = NSScrollView()
    let textView = NSTextView()
    let noteLabel = NSTextField(labelWithString: "")
    let favButton = NSButton(title: "☆ 收藏", target: nil, action: nil)
    let openButton = NSButton(title: "原文 ↗", target: nil, action: nil)
    var onBack: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onFavorite: (() -> Void)?
    var url: URL?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        backButton.isBordered = false
        backButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        backButton.contentTintColor = .controlAccentColor
        backButton.target = self
        backButton.action = #selector(back)
        addSubview(backButton)

        metaLabel.font = NSFont.systemFont(ofSize: 9)
        metaLabel.textColor = NSColor.white.withAlphaComponent(0.42)
        metaLabel.alignment = .right
        addSubview(metaLabel)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 3
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = true
        addSubview(titleLabel)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        addSubview(scroll)

        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: 10000)
        scroll.documentView = textView

        noteLabel.font = NSFont.systemFont(ofSize: 9)
        noteLabel.textColor = NSColor.white.withAlphaComponent(0.3)
        noteLabel.lineBreakMode = .byTruncatingTail
        addSubview(noteLabel)

        openButton.isBordered = false
        openButton.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        openButton.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        openButton.target = self
        openButton.action = #selector(openOriginal)
        addSubview(openButton)

        favButton.isBordered = false
        favButton.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        favButton.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        favButton.target = self
        favButton.action = #selector(favClicked)
        addSubview(favButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        backButton.frame = NSRect(x: 6, y: bounds.height - 34, width: 70, height: 26)
        metaLabel.frame = NSRect(x: 190, y: bounds.height - 27, width: 202, height: 14)
        titleLabel.frame = NSRect(x: 16, y: bounds.height - 86, width: bounds.width - 32, height: 48)
        scroll.frame = NSRect(x: 12, y: 52, width: bounds.width - 24, height: bounds.height - 142)
        noteLabel.frame = NSRect(x: 14, y: 31, width: 230, height: 13)
        favButton.frame = NSRect(x: bounds.width - 160, y: 8, width: 76, height: 24)
        openButton.frame = NSRect(x: bounds.width - 82, y: 8, width: 66, height: 24)
    }

    @objc func back() { onBack?() }
    @objc func openOriginal() { if let u = url { onOpen?(u) } }
    @objc func favClicked() { onFavorite?() }

    func showLoading(title: String, meta: String, url: URL?) {
        self.url = url
        titleLabel.stringValue = title
        metaLabel.stringValue = meta
        backButton.isHidden = false
        noteLabel.stringValue = "正在翻译并整理内容…"
        openButton.isHidden = true
        setBody("正在翻译并整理内容…")
    }

    func updateTitle(_ title: String) {
        titleLabel.stringValue = title
    }

    func render(_ detail: NewsDetail, meta: String, url: URL?) {
        self.url = url
        titleLabel.stringValue = detail.title
        metaLabel.stringValue = meta
        noteLabel.stringValue = detail.note
        openButton.isHidden = false
        let attr = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4
        para.paragraphSpacing = 8
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.systemOrange, .paragraphStyle: para]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
        attr.append(NSAttributedString(string: "\(detail.coreTitle)\n", attributes: head))
        for c in detail.core {
            attr.append(NSAttributedString(string: "• \(c)\n", attributes: body))
        }
        attr.append(NSAttributedString(string: "\n影响\n", attributes: head))
        attr.append(NSAttributedString(string: detail.impact + "\n", attributes: body))
        setBody(attr)
    }

    private func setBody(_ s: String) {
        setBody(NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.labelColor]))
    }

    private func setBody(_ attr: NSAttributedString) {
        textView.textStorage?.setAttributedString(attr)
        let width = max(1, scroll.contentSize.width)
        textView.frame = NSRect(x: 0, y: 0, width: width, height: max(1, scroll.contentSize.height))
        textView.textContainer?.containerSize = NSSize(width: width, height: 10000)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            let used = lm.usedRect(for: tc)
            textView.frame = NSRect(x: 0, y: 0, width: width, height: max(used.height + 12, scroll.contentSize.height))
        }
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
}

// MARK: - 分类 tab（鼠标悬停触发，点击仍然有效）
final class HoverTabButton: NSButton {
    var onHover: (() -> Void)?
    var onExit: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?()
    }

    override func mouseExited(with event: NSEvent) {
        onExit?()
    }
}

// MARK: - 搜索框（点击时把面板变成 key window，否则打字会跑到别的 App）
final class SearchField: NSSearchField {
    override func mouseDown(with event: NSEvent) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        super.mouseDown(with: event)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.becomeFirstResponder()
        }
    }
}

// MARK: - AI 新闻视图
final class AINewsView: NSView, NSSearchFieldDelegate {
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "AI 新闻")
    let searchField = SearchField()
    var searchQuery = ""
    var searchPoll: Timer?
    var hoverWork: DispatchWorkItem?
    var hoverTab: Int?
    let subLabel = NSTextField(labelWithString: "正在抓取…")
    let hintLabel = NSTextField(labelWithString: "点击标题在面板内看中文摘要 · 不自动跳转")
    var tabs: [HoverTabButton] = []
    var rows: [NewsRowView] = []
    let detailView = NewsDetailView(frame: .zero)
    let macroView = MacroView(frame: .zero)
    var onMacroNeeded: (() -> Void)?
    var allItems: [NewsItem] = []
    var categoryIndex = 0
    var detailVisible = false
    var detailItem: NewsItem?
    let cats = ["全部", "大厂", "人物", "硅谷", "宏观"]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor

        iconView.image = NSImage(systemSymbolName: "newspaper", accessibilityDescription: "AI 新闻")
        iconView.contentTintColor = .controlAccentColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subLabel.font = NSFont.systemFont(ofSize: 9.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.alignment = .right
        addSubview(subLabel)

        searchField.placeholderString = "搜索 AI 新闻…"
        searchField.font = NSFont.systemFont(ofSize: 10.5)
        searchField.controlSize = .small
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.delegate = self
        searchField.recentSearches = []
        if let cell = searchField.cell as? NSSearchFieldCell { cell.maximumRecents = 0 }
        addSubview(searchField)
        // 兜底：NSSearchField 在非激活面板里有时不回调 delegate/action，直接轮询 field editor
        let poll = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let t = self.currentSearchText()
            if t != self.searchQuery {
                self.searchQuery = t
                self.applyFilter()
            }
        }
        RunLoop.main.add(poll, forMode: .common)
        searchPoll = poll


        for (i, name) in cats.enumerated() {
            let b = HoverTabButton(title: name, target: self, action: #selector(tabClicked(_:)))
            b.tag = i
            b.onHover = { [weak self] in self?.scheduleTabHover(i) }
            b.onExit = { [weak self] in self?.cancelTabHover(i) }
            b.isBordered = false
            b.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.contentTintColor = NSColor.white.withAlphaComponent(0.6)
            addSubview(b)
            tabs.append(b)
        }

        hintLabel.font = NSFont.systemFont(ofSize: 9)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.3)
        addSubview(hintLabel)

        for _ in 0..<5 {
            let row = NewsRowView(frame: .zero)
            row.onSelect = { [weak self] item in self?.showDetail(item) }
            addSubview(row)
            rows.append(row)
        }

        macroView.isHidden = true
        addSubview(macroView)

        detailView.isHidden = true
        detailView.onBack = { [weak self] in self?.hideDetail() }
        detailView.onOpen = { url in NSWorkspace.shared.open(url) }
        addSubview(detailView)

        update(items: [], ok: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 16, y: 366, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 40, y: 366, width: 150, height: 20)
        subLabel.frame = NSRect(x: 190, y: 369, width: 202, height: 14)
        searchField.frame = NSRect(x: 178, y: 358, width: 216, height: 24)
        for (i, b) in tabs.enumerated() {
            b.frame = NSRect(x: 12 + CGFloat(i) * 76, y: 332, width: 74, height: 26)
        }
        hintLabel.frame = NSRect(x: 14, y: 16, width: 380, height: 12)
        for (i, row) in rows.enumerated() {
            row.frame = NSRect(x: 12, y: 270 - CGFloat(i) * 58, width: 382, height: 54)
        }
        detailView.frame = bounds
        macroView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 322)
    }

    @objc func tabClicked(_ sender: NSButton) {
        activateTab(sender.tag)
    }

    private func activateTab(_ index: Int) {
        let i = max(0, min(4, index))
        hoverWork?.cancel()
        if !searchQuery.isEmpty {
            searchQuery = ""
            searchField.stringValue = ""
        }
        hoverTab = nil
        categoryIndex = i
        updateTabs()
        applyFilter()
    }

    /// 鼠标停在分类 tab 上约 0.28 秒自动切换；移开则取消
    private func scheduleTabHover(_ i: Int) {
        guard !detailVisible, let win = window, win.isVisible else { return }
        if hoverTab == i, hoverWork != nil { return }
        hoverWork?.cancel()
        hoverTab = i
        updateTabs()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.hoverTab == i, !self.detailVisible else { return }
            if i != self.categoryIndex || !self.searchQuery.isEmpty {
                self.activateTab(i)
            } else {
                self.hoverWork = nil
                self.hoverTab = nil
                self.updateTabs()
            }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func cancelTabHover(_ i: Int) {
        guard hoverTab == i else { return }
        hoverWork?.cancel()
        hoverWork = nil
        hoverTab = nil
        updateTabs()
    }

    @objc func searchChanged(_ sender: NSSearchField) {
        searchQuery = currentSearchText()
        applyFilter()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        window?.makeKey()
    }

    func controlTextDidChange(_ obj: Notification) {
        // NSSearchField 的 stringValue 在编辑中可能还没更新，优先读 field editor
        searchQuery = currentSearchText()
        applyFilter()
    }

    private func currentSearchText() -> String {
        let raw = (searchField.currentEditor() as? NSTextView)?.string ?? searchField.stringValue
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateTabs() {
        for (i, b) in tabs.enumerated() {
            let on = i == categoryIndex
            let hover = i == hoverTab && !on
            b.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.42).cgColor
                : (hover ? NSColor.white.withAlphaComponent(0.13).cgColor : NSColor.clear.cgColor)
            b.contentTintColor = on ? NSColor.white : NSColor.white.withAlphaComponent(0.55)
        }
    }

    func reportItems() -> [(String, String)] {
        let top = Array(allItems.prefix(3))
        top.forEach { ensureTitle($0) }
        return top.map { ($0.zhTitle ?? $0.title, $0.source) }
    }

    func update(items: [NewsItem], ok: Bool) {
        allItems = items
        updateTabs()
        if items.isEmpty {
            applyEmpty(ok: ok)
            return
        }
        applyFilter()
    }

    private func applyEmpty(ok: Bool) {
        macroView.isHidden = true
        titleLabel.stringValue = "AI 新闻"
        searchField.isHidden = false
        subLabel.isHidden = true
        rows.forEach { $0.isHidden = true }
        let row = rows.first!
        row.isHidden = false
        row.configure(item: NewsItem(title: "", link: "", source: "", category: "", dateText: "", date: nil, summary: ""),
                      title: ok ? "暂时没有抓到新闻" : "正在抓取 AI 新闻…",
                      meta: "OpenAI / Claude / DeepMind / 访谈 / 硅谷")
        subLabel.stringValue = "每 5 分钟自动更新"
    }

    private func searchIndex(_ item: NewsItem) -> String {
        var text = "\(item.title) \(item.summary) \(item.zhTitle ?? "") \(item.source) \(item.category)"
        // 中文别名，方便直接搜中文名
        if item.source == "OpenAI" { text += " GPT 奥尔特曼 Altman" }
        if item.source == "Claude" { text += " 克劳德 Anthropic" }
        if item.source == "Google DeepMind" { text += " 谷歌 Gemini DeepMind" }
        if item.source == "NVIDIA" { text += " 英伟达 芯片" }
        if item.source == "TechCrunch Musk" { text += " 马斯克 Musk" }
        if item.category == "人物" { text += " 访谈 播客 名人" }
        return text
    }

    private func ensureTitle(_ item: NewsItem) {
        if item.zhTitle != nil { return }
        TranslationService.shared.translate(item.title) { [weak self, weak item] zh in
            guard let self = self, let item = item else { return }
            item.zhTitle = (zh?.isEmpty == false) ? zh : item.title
            if self.detailVisible {
                if self.detailItem === item {
                    self.detailView.updateTitle(item.zhTitle ?? item.title)
                }
            } else {
                self.applyFilter()
            }
        }
    }

    private func applyFilter() {
        let c = cats[categoryIndex]
        if c == "宏观" {
            titleLabel.stringValue = "宏观数据"
            subLabel.stringValue = "宏观日历 · 每 5 分钟"
            subLabel.isHidden = false
            searchField.isHidden = true
            hintLabel.isHidden = true
            rows.forEach { $0.isHidden = true }
            macroView.isHidden = false
            onMacroNeeded?()
            return
        }
        macroView.isHidden = true
        titleLabel.stringValue = "AI 新闻"
        searchField.isHidden = false
        subLabel.isHidden = true
        hintLabel.isHidden = false
        hintLabel.stringValue = "点击标题在面板内看中文摘要 · 不自动跳转"
        if !searchQuery.isEmpty {
            let q = searchQuery
            if allItems.isEmpty {
                rows.forEach { $0.isHidden = true }
                let row = rows.first!
                row.isHidden = false
                row.configure(item: NewsItem(title: "", link: "", source: "", category: "", dateText: "", date: nil, summary: ""),
                              title: "正在抓取新闻…",
                              meta: "数据加载后会自动搜索")
                hintLabel.stringValue = "搜索 “\(q)” · 正在加载新闻…"
                return
            }
            let matched = allItems.filter { searchIndex($0).localizedCaseInsensitiveContains(q) }
            if matched.isEmpty {
                rows.forEach { $0.isHidden = true }
                let row = rows.first!
                row.isHidden = false
                row.configure(item: NewsItem(title: "", link: "", source: "", category: "", dateText: "", date: nil, summary: ""),
                              title: "没有找到「\(q)」相关新闻",
                              meta: "换个关键词，或点上方分类看看")
                hintLabel.stringValue = "搜索 “\(q)” · 0 条结果"
                return
            }
            for (i, row) in rows.enumerated() {
                if i < matched.count {
                    let it = matched[i]
                    ensureTitle(it)
                    let meta = it.dateText.isEmpty ? it.source : "\(it.source) · \(it.dateText)"
                    row.configure(item: it, title: it.zhTitle ?? "翻译中…", meta: meta)
                } else {
                    row.isHidden = true
                }
            }
            hintLabel.stringValue = "搜索 “\(q)” · 找到 \(matched.count) 条\(matched.count > 5 ? "（显示前 5 条）" : "") · 点标题看详情"
            return
        }
        var list = c == "全部" ? allItems : allItems.filter { $0.category == c }
        if c == "人物" {
            let musk = list.filter { $0.source == "TechCrunch Musk" }
            let rest = list.filter { $0.source != "TechCrunch Musk" }
            var out: [NewsItem] = []
            out.append(contentsOf: musk.prefix(2))
            out.append(contentsOf: rest.prefix(5 - out.count))
            list = out
        }
        if list.isEmpty {
            rows.forEach { $0.isHidden = true }
            let row = rows.first!
            row.isHidden = false
            row.configure(item: NewsItem(title: "", link: "", source: "", category: "", dateText: "", date: nil, summary: ""),
                          title: c == "全部" ? "暂时没有抓到新闻" : "「\(c)」暂时没有新内容",
                          meta: "稍后自动刷新，或点「全部」看看")
            subLabel.stringValue = "每 5 分钟自动更新"
            return
        }
        for (i, row) in rows.enumerated() {
            if i < list.count {
                let it = list[i]
                ensureTitle(it)
                let meta = it.dateText.isEmpty ? it.source : "\(it.source) · \(it.dateText)"
                row.configure(item: it, title: it.zhTitle ?? "翻译中…", meta: meta)
            } else {
                row.isHidden = true
            }
        }
        if c == "全部" {
            subLabel.stringValue = "大厂 / 访谈 / 硅谷 · 每 5 分钟"
        } else if c == "大厂" {
            subLabel.stringValue = "OpenAI · Claude · Google DeepMind"
        } else if c == "人物" {
            subLabel.stringValue = "Lex / All-In / Musk / Hard Fork"
        } else {
            subLabel.stringValue = "TechCrunch / The Verge"
        }
    }

    func updateMacro(nfp: NFPData?, fed: FedData?) {
        macroView.update(nfp: nfp, fed: fed, calendar: macroView.calendar)
    }

    func updateMacroCalendar(_ data: MacroCalendarData?) {
        macroView.updateCalendar(data)
    }

    func updateMacroMarket(btc: Double?, btcPct: Double?, eth: Double?, ethPct: Double?, sol: Double?, solPct: Double?, gold: Double?, goldPct: Double?) {
        macroView.updateMarket(btc: btc, btcPct: btcPct, eth: eth, ethPct: ethPct, sol: sol, solPct: solPct, gold: gold, goldPct: goldPct)
    }

    func performSearch(_ q: String) {
        searchField.stringValue = q
        searchQuery = q
        categoryIndex = 0
        updateTabs()
        applyFilter()
    }

    func selectMacro() {
        detailVisible = false
        detailItem = nil
        detailView.isHidden = true
        iconView.isHidden = false
        titleLabel.isHidden = false
        subLabel.isHidden = false
        hintLabel.isHidden = false
        tabs.forEach { $0.isHidden = false }
        searchQuery = ""
        searchField.stringValue = ""
        categoryIndex = 4
        updateTabs()
        applyFilter()
    }

    func showReleaseAlert(_ text: String) {
        if categoryIndex == 4 { subLabel.stringValue = text }
    }

    private func showDetail(_ item: NewsItem) {
        detailVisible = true
        detailItem = item
        iconView.isHidden = true
        titleLabel.isHidden = true
        subLabel.isHidden = true
        searchField.isHidden = true
        hintLabel.isHidden = true
        tabs.forEach { $0.isHidden = true }
        rows.forEach { $0.isHidden = true }
        macroView.isHidden = true
        detailView.isHidden = false
        hoverWork?.cancel(); hoverWork = nil; hoverTab = nil
        updateTabs()
        let meta = item.dateText.isEmpty ? item.source : "\(item.source) · \(item.dateText)"
        detailView.showLoading(title: item.zhTitle ?? "正在翻译…", meta: meta, url: URL(string: item.link))
        detailView.favButton.title = LearnStore.shared.isFavorite(url: item.link) ? "★ 已收藏" : "☆ 收藏"
        detailView.onFavorite = { [weak item, weak detailView] in
            guard let item = item, let detailView = detailView else { return }
            let title = item.zhTitle ?? item.title
            let on = LearnStore.shared.toggleFavorite(id: item.link, title: title, url: item.link, kind: "新闻", meta: item.source)
            detailView.favButton.title = on ? "★ 已收藏" : "☆ 收藏"
        }
        ensureTitle(item)
        DetailService.shared.build(item) { [weak self] detail in
            guard let self = self, self.detailItem === item else { return }
            self.detailView.render(detail, meta: meta, url: URL(string: item.link))
        }
    }

    private func hideDetail() {
        detailVisible = false
        detailItem = nil
        detailView.isHidden = true
        iconView.isHidden = false
        titleLabel.isHidden = false
        subLabel.isHidden = false
        searchField.isHidden = categoryIndex == 4
        hintLabel.isHidden = false
        tabs.forEach { $0.isHidden = false }
        applyFilter()
    }
}

// MARK: - 多资产实时数据（Binance + XAU/USD）
final class MarketFeed {
    var onTicker: ((String, Double?, Double?, Double?, Double?) -> Void)?
    var onKlines: ((String, [Double]) -> Void)?
    private let session = URLSession(configuration: .ephemeral)
    private let base = "https://data-api.binance.vision"
    private var tickerBusy = Set<String>()
    private var klineBusy = Set<String>()
    private var lastKline: [String: Date] = [:]
    private var lastGoldSpot = Date.distantPast
    private var lastGoldChart = Date.distantPast
    private var goldPct: Double?
    private var goldHigh: Double?
    private var goldLow: Double?

    func tick(refreshInterval: TimeInterval = 2) {
        for item in MarketCatalog.all where item.symbol != nil {
            if !tickerBusy.contains(item.id) { fetchTicker(item) }
            if let last = lastKline[item.id], Date().timeIntervalSince(last) <= 25 { continue }
            if !klineBusy.contains(item.id) { fetchKlines(item) }
        }
        if Date().timeIntervalSince(lastGoldSpot) > max(5, refreshInterval) { fetchGoldSpot() }
        if Date().timeIntervalSince(lastGoldChart) > 300 { fetchGoldChart() }
    }

    private func fetchTicker(_ item: MarketDefinition) {
        guard let symbol = item.symbol, let url = URL(string: base + "/api/v3/ticker/24hr?symbol=" + symbol) else { return }
        tickerBusy.insert(item.id)
        session.dataTask(with: url) { [weak self] data, _, _ in
            var parsed: (Double, Double, Double, Double)?
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let last = Double((obj["lastPrice"] as? String) ?? ""),
               let pct = Double((obj["priceChangePercent"] as? String) ?? ""),
               let high = Double((obj["highPrice"] as? String) ?? ""),
               let low = Double((obj["lowPrice"] as? String) ?? "") {
                parsed = (last, pct, high, low)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.tickerBusy.remove(item.id)
                if let p = parsed { self.onTicker?(item.id, p.0, p.1, p.2, p.3) }
                else { self.onTicker?(item.id, nil, nil, nil, nil) }
            }
        }.resume()
    }

    private func fetchKlines(_ item: MarketDefinition) {
        guard let symbol = item.symbol, let url = URL(string: base + "/api/v3/klines?symbol=" + symbol + "&interval=1m&limit=32") else { return }
        klineBusy.insert(item.id)
        lastKline[item.id] = Date()
        session.dataTask(with: url) { [weak self] data, _, _ in
            var closes: [Double] = []
            if let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[Any]] {
                closes = arr.compactMap { row -> Double? in
                    guard row.count > 4 else { return nil }
                    if let s = row[4] as? String { return Double(s) }
                    if let n = row[4] as? NSNumber { return n.doubleValue }
                    return nil
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.klineBusy.remove(item.id)
                if !closes.isEmpty { self.onKlines?(item.id, closes) }
            }
        }.resume()
    }

    private func fetchGoldSpot() {
        guard let url = URL(string: "https://xaus.com/api/v1/spot?compact=1") else { return }
        lastGoldSpot = Date()
        session.dataTask(with: url) { [weak self] data, _, _ in
            var price: Double?
            if let data = data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                price = (obj["spot_usd_oz"] as? NSNumber)?.doubleValue
                if price == nil, let xau = obj["xau"] as? [String: Any] { price = (xau["price"] as? NSNumber)?.doubleValue }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.onTicker?("xau", price, self.goldPct, self.goldHigh, self.goldLow)
            }
        }.resume()
    }

    private func fetchGoldChart() {
        guard let url = URL(string: "https://xaus.com/api/v1/chart?symbol=xau&range=1d&interval=5m") else { return }
        lastGoldChart = Date()
        session.dataTask(with: url) { [weak self] data, _, _ in
            var closes: [Double] = []
            var highs: [Double] = []
            var lows: [Double] = []
            var firstOpen: Double?
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let points = obj["points"] as? [[String: Any]] {
                for (i, point) in points.enumerated() {
                    if let v = (point["c"] as? NSNumber)?.doubleValue { closes.append(v) }
                    if let v = (point["h"] as? NSNumber)?.doubleValue { highs.append(v) }
                    if let v = (point["l"] as? NSNumber)?.doubleValue { lows.append(v) }
                    if i == 0 { firstOpen = (point["o"] as? NSNumber)?.doubleValue ?? (point["c"] as? NSNumber)?.doubleValue }
                }
            }
            DispatchQueue.main.async {
                guard let self = self, let last = closes.last else { return }
                self.goldHigh = highs.max()
                self.goldLow = lows.min()
                if let first = firstOpen, first > 0 { self.goldPct = (last - first) / first * 100 }
                self.onTicker?("xau", last, self.goldPct, self.goldHigh, self.goldLow)
                self.onKlines?("xau", Array(closes.suffix(32)))
            }
        }.resume()
    }
}

// MARK: - 设置
enum SoundPlayResult {
    case played
    case mutedByQuiet
    case off
    case failed
}

final class AlertStatusStore {
    static let shared = AlertStatusStore()
    private let d = UserDefaults.standard

    func record(title: String, outcome: String, at date: Date = Date()) {
        d.set(title, forKey: "ns.alertLastTitle")
        d.set(outcome, forKey: "ns.alertLastOutcome")
        d.set(date.timeIntervalSince1970, forKey: "ns.alertLastAt")
    }

    func displayText() -> String {
        guard let title = d.string(forKey: "ns.alertLastTitle"),
              let outcome = d.string(forKey: "ns.alertLastOutcome") else {
            return "还没有任务完成提醒记录"
        }
        let ts = d.object(forKey: "ns.alertLastAt") == nil ? Date() : Date(timeIntervalSince1970: d.double(forKey: "ns.alertLastAt"))
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "MM-dd HH:mm"
        return "最近：\(df.string(from: ts)) · \(title)\n结果：\(outcome)"
    }
}

extension Notification.Name {
    static let notchSettingsChanged = Notification.Name("NotchStatsSettingsChanged")
}

final class SettingsStore {
    static let shared = SettingsStore()
    private let d = UserDefaults.standard

    var soundName: String {
        get { d.string(forKey: "ns.soundName") ?? "Ping" }
        set { d.set(newValue, forKey: "ns.soundName") }
    }
    var soundVolume: Double {
        get { d.object(forKey: "ns.soundVolume") == nil ? 0.8 : d.double(forKey: "ns.soundVolume") }
        set { d.set(newValue, forKey: "ns.soundVolume") }
    }
    var quietEnabled: Bool {
        get { d.bool(forKey: "ns.quietEnabled") }
        set { d.set(newValue, forKey: "ns.quietEnabled") }
    }
    var quietStart: Int {
        get { d.object(forKey: "ns.quietStart") == nil ? 23 : d.integer(forKey: "ns.quietStart") }
        set { d.set(newValue, forKey: "ns.quietStart") }
    }
    var quietEnd: Int {
        get { d.object(forKey: "ns.quietEnd") == nil ? 7 : d.integer(forKey: "ns.quietEnd") }
        set { d.set(newValue, forKey: "ns.quietEnd") }
    }
    var autoComplete: Bool {
        get { d.object(forKey: "ns.autoComplete") == nil ? true : d.bool(forKey: "ns.autoComplete") }
        set { d.set(newValue, forKey: "ns.autoComplete") }
    }
    var autoMacro: Bool {
        get { d.object(forKey: "ns.autoMacro") == nil ? true : d.bool(forKey: "ns.autoMacro") }
        set { d.set(newValue, forKey: "ns.autoMacro") }
    }
    var autoLearn: Bool {
        get { d.object(forKey: "ns.autoLearn") == nil ? true : d.bool(forKey: "ns.autoLearn") }
        set { d.set(newValue, forKey: "ns.autoLearn") }
    }
    var learnHour: Int {
        get { d.object(forKey: "ns.learnHour") == nil ? 9 : d.integer(forKey: "ns.learnHour") }
        set { d.set(newValue, forKey: "ns.learnHour") }
    }
    var learnMinute: Int {
        get { d.object(forKey: "ns.learnMinute") == nil ? 0 : d.integer(forKey: "ns.learnMinute") }
        set { d.set(newValue, forKey: "ns.learnMinute") }
    }
    var btcInterval: Double {
        get { d.object(forKey: "ns.btcInterval") == nil ? 2.0 : d.double(forKey: "ns.btcInterval") }
        set { d.set(newValue, forKey: "ns.btcInterval") }
    }
    var newsInterval: Double {
        get { d.object(forKey: "ns.newsInterval") == nil ? 300.0 : d.double(forKey: "ns.newsInterval") }
        set { d.set(newValue, forKey: "ns.newsInterval") }
    }
    var macroInterval: Double {
        get { d.object(forKey: "ns.macroInterval") == nil ? 300.0 : d.double(forKey: "ns.macroInterval") }
        set { d.set(newValue, forKey: "ns.macroInterval") }
    }
    var showProgress: Bool {
        get { d.object(forKey: "ns.showProgress") == nil ? true : d.bool(forKey: "ns.showProgress") }
        set { d.set(newValue, forKey: "ns.showProgress") }
    }
    var showMonth: Bool {
        get { d.object(forKey: "ns.showMonth") == nil ? true : d.bool(forKey: "ns.showMonth") }
        set { d.set(newValue, forKey: "ns.showMonth") }
    }
    var launchAtLogin: Bool {
        get { d.bool(forKey: "ns.launchAtLogin") }
        set { d.set(newValue, forKey: "ns.launchAtLogin") }
    }
    var keywordAlertsEnabled: Bool {
        get { d.object(forKey: "ns.keywordAlerts") == nil ? true : d.bool(forKey: "ns.keywordAlerts") }
        set { d.set(newValue, forKey: "ns.keywordAlerts") }
    }
    var keywords: String {
        get { d.string(forKey: "ns.keywords") ?? "OpenAI, Claude, Musk, 非农, FOMC" }
        set { d.set(newValue, forKey: "ns.keywords") }
    }
    var btcAbove: Double {
        get { d.double(forKey: "ns.btcAbove") }
        set { d.set(newValue, forKey: "ns.btcAbove") }
    }
    var btcBelow: Double {
        get { d.double(forKey: "ns.btcBelow") }
        set { d.set(newValue, forKey: "ns.btcBelow") }
    }
    var btcChangePct: Double {
        get { d.double(forKey: "ns.btcChangePct") }
        set { d.set(newValue, forKey: "ns.btcChangePct") }
    }
    var countdownTitle: String {
        get { d.string(forKey: "ns.countdownTitle") ?? "" }
        set { d.set(newValue, forKey: "ns.countdownTitle") }
    }
    var countdownDate: String {
        get { d.string(forKey: "ns.countdownDate") ?? "" }
        set { d.set(newValue, forKey: "ns.countdownDate") }
    }

    func keywordList() -> [String] {
        keywords.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " || $0 == "、" || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func isQuietNow(_ now: Date = Date()) -> Bool {
        guard quietEnabled else { return false }
        let h = Calendar.current.component(.hour, from: now)
        if quietStart == quietEnd { return false }
        if quietStart > quietEnd { return h >= quietStart || h < quietEnd }
        return h >= quietStart && h < quietEnd
    }

    func reset() {
        let keys = ["ns.soundName", "ns.soundVolume", "ns.quietEnabled", "ns.quietStart", "ns.quietEnd",
                    "ns.autoComplete", "ns.autoMacro", "ns.autoLearn", "ns.learnHour", "ns.learnMinute",
                    "ns.btcInterval", "ns.newsInterval", "ns.macroInterval", "ns.showProgress", "ns.showMonth",
                    "ns.keywordAlerts", "ns.keywords", "ns.btcAbove", "ns.btcBelow", "ns.btcChangePct",
                    "ns.countdownTitle", "ns.countdownDate"]
        keys.forEach { d.removeObject(forKey: $0) }
    }

    func notifyChanged() {
        NotificationCenter.default.post(name: .notchSettingsChanged, object: nil)
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
    var onTestSound: (() -> Void)?
    var onTestComplete: (() -> Void)?
    var onLaunchToggle: ((Bool) -> String?)?
    var onInstallUpdate: (() -> String?)?

    let soundPopup = NSPopUpButton()
    let volumeSlider = NSSlider()
    let quietCheck = NSButton(checkboxWithTitle: "夜间免打扰", target: nil, action: nil)
    let quietStartPopup = NSPopUpButton()
    let quietEndPopup = NSPopUpButton()
    let completeCheck = NSButton(checkboxWithTitle: "任务完成弹窗", target: nil, action: nil)
    let macroCheck = NSButton(checkboxWithTitle: "宏观到点弹窗", target: nil, action: nil)
    let learnCheck = NSButton(checkboxWithTitle: "学习日报弹窗", target: nil, action: nil)
    let learnHourPopup = NSPopUpButton()
    let learnMinutePopup = NSPopUpButton()
    let btcPopup = NSPopUpButton()
    let newsPopup = NSPopUpButton()
    let macroPopup = NSPopUpButton()
    let showProgressCheck = NSButton(checkboxWithTitle: "显示工作进度条", target: nil, action: nil)
    let showMonthCheck = NSButton(checkboxWithTitle: "显示月历", target: nil, action: nil)
    let keywordCheck = NSButton(checkboxWithTitle: "关注关键词提醒", target: nil, action: nil)
    let keywordsField = NSTextField()
    let btcAboveField = NSTextField()
    let btcBelowField = NSTextField()
    let btcPctField = NSTextField()
    let countdownTitleField = NSTextField()
    let countdownDateField = NSTextField()
    let launchCheck = NSButton(checkboxWithTitle: "登录时自动启动（开机自启）", target: nil, action: nil)
    let versionLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let alertStatusLabel = NSTextField(wrappingLabelWithString: "")
    let resetButton = NSButton(title: "恢复默认", target: nil, action: nil)

    override init() {
        super.init()
        window.title = "留海板 · 设置"
        window.level = .floating
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = root
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16)
        ])

        func section(_ title: String) {
            let l = NSTextField(labelWithString: title)
            l.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            l.textColor = .systemOrange
            stack.addArrangedSubview(l)
            stack.setCustomSpacing(5, after: l)
        }
        func row(_ views: [NSView]) {
            let r = NSStackView(views: views)
            r.orientation = .horizontal
            r.alignment = .centerY
            r.spacing = 8
            stack.addArrangedSubview(r)
        }
        func label(_ s: String, w: CGFloat = 90) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = NSFont.systemFont(ofSize: 12)
            l.textColor = NSColor.white.withAlphaComponent(0.78)
            l.widthAnchor.constraint(equalToConstant: w).isActive = true
            return l
        }

        // 提醒声音
        section("提醒声音")
        for n in ["Ping", "Glass", "Tink", "关闭"] { soundPopup.addItem(withTitle: n) }
        soundPopup.target = self; soundPopup.action = #selector(soundChanged)
        volumeSlider.minValue = 0.1; volumeSlider.maxValue = 1.0
        volumeSlider.target = self; volumeSlider.action = #selector(volumeChanged)
        let testBtn = NSButton(title: "测试叮一声", target: self, action: #selector(testSound))
        row([label("提示音"), soundPopup, testBtn])
        row([label("音量"), volumeSlider])
        quietCheck.target = self; quietCheck.action = #selector(quietChanged)
        for h in 0..<24 { quietStartPopup.addItem(withTitle: String(format: "%02d:00", h)) }
        for h in 0..<24 { quietEndPopup.addItem(withTitle: String(format: "%02d:00", h)) }
        quietStartPopup.target = self; quietStartPopup.action = #selector(quietChanged)
        quietEndPopup.target = self; quietEndPopup.action = #selector(quietChanged)
        row([quietCheck, quietStartPopup, label("到", w: 20), quietEndPopup])

        section("最近提醒状态")
        alertStatusLabel.font = NSFont.systemFont(ofSize: 11)
        alertStatusLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        alertStatusLabel.maximumNumberOfLines = 2
        alertStatusLabel.preferredMaxLayoutWidth = 400
        alertStatusLabel.widthAnchor.constraint(equalToConstant: 400).isActive = true
        let testCompleteBtn = NSButton(title: "测试任务完成提醒", target: self, action: #selector(testComplete))
        row([alertStatusLabel])
        row([testCompleteBtn])

        // 自动弹窗
        section("自动弹窗")
        for (b, sel) in [(completeCheck, #selector(autoChanged)), (macroCheck, #selector(autoChanged)), (learnCheck, #selector(autoChanged))] {
            b.target = self; b.action = sel
        }
        row([completeCheck, macroCheck, learnCheck])
        for h in 0..<24 { learnHourPopup.addItem(withTitle: String(format: "%02d", h)) }
        for m in stride(from: 0, through: 55, by: 5) { learnMinutePopup.addItem(withTitle: String(format: "%02d", m)) }
        learnHourPopup.target = self; learnHourPopup.action = #selector(learnTimeChanged)
        learnMinutePopup.target = self; learnMinutePopup.action = #selector(learnTimeChanged)
        row([label("学习日报时间"), learnHourPopup, label(":", w: 10), learnMinutePopup])

        // 刷新
        section("刷新间隔")
        for (t, v) in [("1 秒", 1.0), ("2 秒", 2.0), ("3 秒", 3.0), ("5 秒", 5.0), ("10 秒", 10.0)] { btcPopup.addItem(withTitle: t); btcPopup.lastItem?.tag = Int(v) }
        for (t, v) in [("1 分钟", 60.0), ("3 分钟", 180.0), ("5 分钟", 300.0), ("10 分钟", 600.0), ("15 分钟", 900.0)] {
            newsPopup.addItem(withTitle: t); macroPopup.addItem(withTitle: t)
            newsPopup.lastItem?.tag = Int(v); macroPopup.lastItem?.tag = Int(v)
        }
        for p in [btcPopup, newsPopup, macroPopup] { p.target = self; p.action = #selector(intervalChanged) }
        row([label("币种行情"), btcPopup])
        row([label("AI 新闻"), newsPopup])
        row([label("宏观数据"), macroPopup])

        // 显示
        section("系统页显示")
        showProgressCheck.target = self; showProgressCheck.action = #selector(displayChanged)
        showMonthCheck.target = self; showMonthCheck.action = #selector(displayChanged)
        row([showProgressCheck, showMonthCheck])

        // 关注 + 到价 + 倒计时
        section("关注关键词 + 到价提醒")
        keywordCheck.target = self; keywordCheck.action = #selector(rulesChanged)
        row([keywordCheck])
        keywordsField.placeholderString = "OpenAI, Claude, Musk, 非农, FOMC（逗号/空格分隔）"
        keywordsField.font = NSFont.systemFont(ofSize: 11.5)
        keywordsField.delegate = self
        keywordsField.target = self; keywordsField.action = #selector(rulesChanged)
        for f in [keywordsField, btcAboveField, btcBelowField, btcPctField, countdownTitleField, countdownDateField] {
            f.delegate = self
            f.target = self
            f.action = #selector(rulesChanged)
            f.font = NSFont.systemFont(ofSize: 11.5)
        }
        keywordsField.widthAnchor.constraint(equalToConstant: 350).isActive = true
        row([keywordsField])
        btcAboveField.placeholderString = "高于 $（0=关）"
        btcBelowField.placeholderString = "低于 $（0=关）"
        btcPctField.placeholderString = "24h 涨跌 ±%（0=关）"
        for f in [btcAboveField, btcBelowField, btcPctField] { f.widthAnchor.constraint(equalToConstant: 105).isActive = true }
        row([label("BTC 到价", w: 80), btcAboveField, btcBelowField, btcPctField])
        section("专注 + 自定义倒计时")
        countdownTitleField.placeholderString = "倒计时名称，如：期末考试"
        countdownDateField.placeholderString = "2027-01-10 09:00"
        countdownTitleField.widthAnchor.constraint(equalToConstant: 160).isActive = true
        countdownDateField.widthAnchor.constraint(equalToConstant: 160).isActive = true
        row([label("自定义倒计时", w: 90), countdownTitleField, countdownDateField])

        // 系统
        section("系统")
        versionLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        versionLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        row([versionLabel])
        launchCheck.target = self; launchCheck.action = #selector(launchChanged)
        row([launchCheck])
        statusLabel.font = NSFont.systemFont(ofSize: 10.5)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        stack.addArrangedSubview(statusLabel)
        resetButton.target = self; resetButton.action = #selector(resetClicked)
        let updateButton = NSButton(title: "安装项目新版并重启", target: self, action: #selector(installUpdateClicked))
        updateButton.bezelColor = NSColor.controlAccentColor
        let closeBtn = NSButton(title: "关闭", target: self, action: #selector(closeClicked))
        row([updateButton, resetButton, closeBtn])

        sync()
    }

    func show() {
        sync()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func sync() {
        let s = SettingsStore.shared
        soundPopup.selectItem(withTitle: s.soundName == "Off" ? "关闭" : s.soundName)
        volumeSlider.doubleValue = s.soundVolume
        quietCheck.state = s.quietEnabled ? .on : .off
        quietStartPopup.selectItem(at: max(0, min(23, s.quietStart)))
        quietEndPopup.selectItem(at: max(0, min(23, s.quietEnd)))
        completeCheck.state = s.autoComplete ? .on : .off
        macroCheck.state = s.autoMacro ? .on : .off
        learnCheck.state = s.autoLearn ? .on : .off
        learnHourPopup.selectItem(at: max(0, min(23, s.learnHour)))
        learnMinutePopup.selectItem(at: max(0, min(11, s.learnMinute / 5)))
        btcPopup.selectItem(at: max(0, [1.0, 2.0, 3.0, 5.0, 10.0].firstIndex(of: s.btcInterval) ?? 1))
        newsPopup.selectItem(at: max(0, [60.0, 180.0, 300.0, 600.0, 900.0].firstIndex(of: s.newsInterval) ?? 2))
        macroPopup.selectItem(at: max(0, [60.0, 180.0, 300.0, 600.0, 900.0].firstIndex(of: s.macroInterval) ?? 2))
        showProgressCheck.state = s.showProgress ? .on : .off
        showMonthCheck.state = s.showMonth ? .on : .off
        keywordCheck.state = s.keywordAlertsEnabled ? .on : .off
        keywordsField.stringValue = s.keywords
        btcAboveField.stringValue = s.btcAbove > 0 ? String(format: "%.0f", s.btcAbove) : ""
        btcBelowField.stringValue = s.btcBelow > 0 ? String(format: "%.0f", s.btcBelow) : ""
        btcPctField.stringValue = s.btcChangePct > 0 ? String(format: "%.1f", s.btcChangePct) : ""
        countdownTitleField.stringValue = s.countdownTitle
        countdownDateField.stringValue = s.countdownDate
        launchCheck.state = s.launchAtLogin ? .on : .off
        versionLabel.stringValue = "当前构建：\(currentBuildVersion())"
        alertStatusLabel.stringValue = AlertStatusStore.shared.displayText()
    }

    @objc func soundChanged() {
        let t = soundPopup.titleOfSelectedItem ?? "Ping"
        SettingsStore.shared.soundName = (t == "关闭") ? "Off" : t
        SettingsStore.shared.notifyChanged()
    }
    @objc func volumeChanged() {
        SettingsStore.shared.soundVolume = volumeSlider.doubleValue
        SettingsStore.shared.notifyChanged()
    }
    @objc func testSound() { onTestSound?() }
    @objc func testComplete() {
        onTestComplete?()
        sync()
    }
    @objc func installUpdateClicked() {
        if let err = onInstallUpdate?() {
            statusLabel.stringValue = err
            statusLabel.textColor = .systemRed
        } else {
            statusLabel.stringValue = "正在编译并安装项目新版，留海板会自动重启…"
            statusLabel.textColor = .systemOrange
        }
    }
    @objc func quietChanged() {
        let s = SettingsStore.shared
        s.quietEnabled = quietCheck.state == .on
        s.quietStart = quietStartPopup.indexOfSelectedItem
        s.quietEnd = quietEndPopup.indexOfSelectedItem
        s.notifyChanged()
    }
    @objc func autoChanged() {
        let s = SettingsStore.shared
        s.autoComplete = completeCheck.state == .on
        s.autoMacro = macroCheck.state == .on
        s.autoLearn = learnCheck.state == .on
        s.notifyChanged()
    }
    @objc func learnTimeChanged() {
        let s = SettingsStore.shared
        s.learnHour = learnHourPopup.indexOfSelectedItem
        s.learnMinute = learnMinutePopup.indexOfSelectedItem * 5
        s.notifyChanged()
    }
    @objc func intervalChanged() {
        let s = SettingsStore.shared
        s.btcInterval = [1.0, 2.0, 3.0, 5.0, 10.0][max(0, btcPopup.indexOfSelectedItem)]
        s.newsInterval = [60.0, 180.0, 300.0, 600.0, 900.0][max(0, newsPopup.indexOfSelectedItem)]
        s.macroInterval = [60.0, 180.0, 300.0, 600.0, 900.0][max(0, macroPopup.indexOfSelectedItem)]
        s.notifyChanged()
    }
    @objc func displayChanged() {
        let s = SettingsStore.shared
        s.showProgress = showProgressCheck.state == .on
        s.showMonth = showMonthCheck.state == .on
        s.notifyChanged()
    }
    @objc func launchChanged() {
        let on = launchCheck.state == .on
        if let err = onLaunchToggle?(on) {
            statusLabel.stringValue = err
            launchCheck.state = on ? .off : .on
            return
        }
        SettingsStore.shared.launchAtLogin = on
        statusLabel.stringValue = on ? "开机自启已开启（可在系统设置 → 通用 → 登录项中确认）" : "开机自启已关闭"
        SettingsStore.shared.notifyChanged()
    }
    @objc func resetClicked() {
        SettingsStore.shared.reset()
        sync()
        SettingsStore.shared.notifyChanged()
    }
    func saveRules() {
        let s = SettingsStore.shared
        s.keywordAlertsEnabled = keywordCheck.state == .on
        s.keywords = keywordsField.stringValue
        s.btcAbove = Double(btcAboveField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0
        s.btcBelow = Double(btcBelowField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0
        s.btcChangePct = Double(btcPctField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0
        s.countdownTitle = countdownTitleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        s.countdownDate = countdownDateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        s.notifyChanged()
    }

    @objc func rulesChanged() { saveRules() }

    func controlTextDidEndEditing(_ obj: Notification) { saveRules() }

    func windowWillClose(_ notification: Notification) { saveRules() }

    @objc func closeClicked() {
        saveRules()
        window.close()
    }
}

// MARK: - App
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var panel: KeyPanel!
    var headerSummaryLabel: NSTextField!
    var timer: Timer?
    var hideWork: DispatchWorkItem?
    var hidePending = false
    let m = Metrics()
    var cpuCard: CardView!, memCard: CardView!, netCard: CardView!, batCard: CardView!, diskCard: CardView!
    var sleepButton: NSButton!
    var screenOffButton: NSButton!
    var btcCard: MarketCardView!
    let marketFeed = MarketFeed()
    let calendarFeed = MacroCalendarFeed()
    var calendarData: MacroCalendarData?
    var calendarFired: Set<String> = []
    var marketStates: [String: MarketSnapshot] = [:]
    var marketIndex: MarketIndexSnapshot?
    var selectedMarketID = "index"
    var page = 0
    var pageClip: NSView!
    var page1: NSView!
    var page2: NSView!
    var btcDetail: MarketDetailView!
    var dot1: NSButton!
    var dot2: NSButton!
    var dot3: NSButton!
    var dot4: NSButton!
    var dot5: NSButton!
    var dot6: NSButton!
    var dot7: NSButton!
    var gearButton: NSButton!
    var page3: NSView!
    var page4: NSView!
    var page5: NSView!
    var page6: NSView!
    var page7: NSView!
    var newsView: AINewsView!
    var commandsView: CommandsView!
    var syncView: SyncView!
    var focusView: FocusView!
    var learnView: LearnView!
    var progressView: ProgressView!
    var monthView: MonthView!
    let newsFeed = AINewsFeed()
    let macroFeed = MacroFeed()
    var newsTimer: Timer?
    var macroTimer: Timer?
    var swipeInverted = false
    var swipeInvertItem: NSMenuItem!
    var autoShown = false
    var autoHideWork: DispatchWorkItem?
    var nextNFPPopup: Date?
    var nextFedPopup: Date?
    var nfpPopupFired = false
    var fedPopupFired = false
    var releaseTimer: Timer?
    var learnTimer: Timer?
    var progressTimer: Timer?
    var lastProgressDone: Bool?
    var dingSound: NSSound?
    var engineRoarSound: NSSound?
    var seenNews: Set<String> = []
    var newsAlertsSeeded = false
    var lastPriceAlertAt = Date.distantPast
    var lastPctAlertDay = ""
    var lastNFPActual: String?
    var lastFedSig: String?
    var settingsWindow: SettingsWindowController?
    var scrollAccum: CGFloat = 0
    var lastScrollTS: TimeInterval = 0
    var gestureSwitched = false
    var switchLockUntil = Date.distantPast
    var scrollMonitor: Any?
    var localScrollMonitor: Any?
    var screenOffCaffeinate: Process?
    var screenOffWakeTimer: Timer?
    var screenOffWasAsleep = false
    var cpuHist: [Double] = []
    var memHist: [Double] = []
    var netInHist: [Double] = []
    var netOutHist: [Double] = []
    var batHist: [Double] = []
    var diskHist: [Double] = []
    let maxPoints = 32

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        for item in MarketCatalog.all where item.id != "index" {
            marketStates[item.id] = MarketSnapshot(price: nil, pct: nil, high: nil, low: nil, values: [])
        }
        marketFeed.onTicker = { [weak self] id, price, pct, high, low in
            self?.applyMarketTicker(id: id, price: price, pct: pct, high: high, low: low)
        }
        marketFeed.onKlines = { [weak self] id, closes in
            self?.applyMarketKlines(id: id, closes: closes)
        }
        newsFeed.onItems = { [weak self] items, ok in
            self?.newsView.update(items: items, ok: ok)
            self?.handleNewsAlerts(items)
            self?.learnView?.refreshIfReport()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.learnView?.refreshIfReport()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.learnView?.refreshIfReport()
            }
        }
        calendarFeed.onData = { [weak self] data in
            guard let self = self else { return }
            guard let data = data else {
                if self.calendarData == nil { self.newsView.updateMacroCalendar(nil) }
                return
            }
            self.calendarData = data
            self.calendarFired = self.calendarFired.intersection(Set(data.events.map({ $0.id })))
            self.newsView.updateMacroCalendar(data)
        }
        macroFeed.onData = { [weak self] nfp, fed in
            guard let self = self else { return }
            self.newsView.updateMacro(nfp: nfp, fed: fed)
            self.learnView?.setReportMacro(nfp: nfp, fed: fed)
            self.handleMacroAlerts(nfp: nfp, fed: fed)
            self.updateSchedule(nfp: nfp, fed: fed)
        }
        buildPanel()
        learnView.newsProvider = { [weak self] in self?.newsView.reportItems() ?? [] }
        focusView.onFinished = { [weak self] msg in
            guard let self = self else { return }
            // 先弹出来，再响；避免“先听到叮、后看到面板”
            self.autoPopupFocus(msg)
            self.playConfiguredSound()
            self.updateTodaySummary()
        }
        seenNews = Set(UserDefaults.standard.stringArray(forKey: "ns.seenNews") ?? [])
        newsAlertsSeeded = !seenNews.isEmpty
        setupStatusItem()
        NotificationCenter.default.addObserver(self, selector: #selector(applySettings), name: .notchSettingsChanged, object: nil)
        newsView.onMacroNeeded = { [weak self] in
            self?.macroFeed.fetch()
            self?.calendarFeed.fetch()
        }
        macroFeed.fetch()
        calendarFeed.fetch()
        newsFeed.fetch()
        newsTimer = Timer.scheduledTimer(timeInterval: 300, target: self, selector: #selector(fetchNews), userInfo: nil, repeats: true)
        if let nt = newsTimer { RunLoop.main.add(nt, forMode: .common) }
        macroTimer = Timer.scheduledTimer(timeInterval: 300, target: self, selector: #selector(fetchMacro), userInfo: nil, repeats: true)
        if let mt = macroTimer { RunLoop.main.add(mt, forMode: .common) }
        releaseTimer = Timer.scheduledTimer(timeInterval: 1.0, target: self, selector: #selector(checkReleases), userInfo: nil, repeats: true)
        if let rt = releaseTimer { RunLoop.main.add(rt, forMode: .common) }
        learnTimer = Timer.scheduledTimer(timeInterval: 1.0, target: self, selector: #selector(checkDailyLearn), userInfo: nil, repeats: true)
        if let lt = learnTimer { RunLoop.main.add(lt, forMode: .common) }
        checkDailyLearn()
        progressTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(pollProgress), userInfo: nil, repeats: true)
        if let pt = progressTimer { RunLoop.main.add(pt, forMode: .common) }
        pollProgress()
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_MACRO"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(2, animated: false)
                self.newsView.selectMacro()
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_RELEASE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.autoPopup(name: "非农数据公布（测试）", force: true)
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_SYNC"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(6, animated: false)
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_COMMANDS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(5, animated: false)
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_FOCUS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(4, animated: false)
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_PRICE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.autoPopupPrice("BTC 突破 $46,000")
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_KEYWORD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.autoPopupKeyword(keyword: "OpenAI")
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_OPEN_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.openSettings()
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_PROGRESS_ALERT"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.testProgressAlert()
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_QUIZ"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(3, animated: false)
                self.learnView.selectToday()
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
                self.learnView.startQuiz()
            }
        }
        if ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_LEARN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.autoPopupLearn(force: true)
            }
        }
        if let q = ProcessInfo.processInfo.environment["NOTCHSTATS_TEST_SEARCH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.setPage(2, animated: false)
                self.newsView.performSearch(q)
                if let screen = NSScreen.main ?? NSScreen.screens.first { self.showPanel(on: screen) }
            }
        }
        timer = Timer.scheduledTimer(timeInterval: 2.0, target: self, selector: #selector(sample), userInfo: nil, repeats: true)
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
        applySettings()
        let hover = Timer.scheduledTimer(timeInterval: 0.05, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        RunLoop.main.add(hover, forMode: .common)
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self = self, self.panel.isVisible else { return }
            // 鼠标在弹窗内时由本地事件处理，全局只兜底“鼠标在刘海上”的滑动
            if self.panel.frame.contains(NSEvent.mouseLocation) { return }
            self.handleScroll(event)
        }
        // 本地监听：即使鼠标在滚动文本/新闻详情里，也能横向滑动切页（不依赖某个子视图冒泡）
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self = self, self.panel.isVisible else { return event }
            if abs(event.scrollingDeltaX) < abs(event.scrollingDeltaY) * 1.15 { return event }
            self.handleScroll(event)
            return nil
        }
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            if let img = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "留海板") {
                img.isTemplate = true
                b.image = img
            } else { b.title = "◔" }
            b.toolTip = "留海板：鼠标移到刘海查看 BTC / CPU / 内存 / 网速 / 电量 / 磁盘"
        }
        let menu = NSMenu()
        let tip = NSMenuItem(title: "留海板：鼠标移到屏幕顶部中间（刘海）", action: nil, keyEquivalent: "")
        tip.isEnabled = false; menu.addItem(tip)
        let versionItem = NSMenuItem(title: "当前构建：\(currentBuildVersion())", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false; menu.addItem(versionItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let q = NSMenuItem(title: "退出留海板", action: #selector(quit), keyEquivalent: "q")
        menu.addItem(q)
        statusItem.menu = menu
    }

    func buildPanel() {
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 506),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.becomesKeyOnlyIfNeeded = false
        panel.alphaValue = 0

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: 506))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.layer?.cornerRadius = 12
        root.layer?.masksToBounds = true
        panel.contentView = root

        let blur = NSVisualEffectView(frame: root.bounds)
        blur.autoresizingMask = [.width, .height]
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.isEmphasized = true
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.wantsLayer = true
        blur.layer?.backgroundColor = NSColor.clear.cgColor
        blur.layer?.cornerRadius = 12
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        root.addSubview(blur)

        let headerIcon = NSImageView(frame: NSRect(x: 16, y: 357, width: 18, height: 18))
        headerIcon.image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "留海板")
        headerIcon.contentTintColor = NSColor.controlAccentColor
        headerIcon.imageScaling = .scaleProportionallyDown
        blur.addSubview(headerIcon)

        let header = NSTextField(labelWithString: "留海板")
        header.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        header.textColor = .labelColor
        header.frame = NSRect(x: 40, y: 474, width: 160, height: 20)
        blur.addSubview(header)

        headerSummaryLabel = NSTextField(labelWithString: "BTC / CPU / 内存 / 网速 / 电量 / 磁盘 · 2s")
        headerSummaryLabel.font = NSFont.systemFont(ofSize: 9.5)
        headerSummaryLabel.textColor = .secondaryLabelColor
        headerSummaryLabel.frame = NSRect(x: 208, y: 476, width: 208, height: 15)
        headerSummaryLabel.alignment = .right
        headerSummaryLabel.lineBreakMode = .byTruncatingTail
        blur.addSubview(headerSummaryLabel)

        // 分页容器：page1 系统，page2 行情；左右滑动切换
        pageClip = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: 466))
        pageClip.wantsLayer = true
        pageClip.layer?.masksToBounds = true
        blur.addSubview(pageClip)

        page1 = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: 466))
        page2 = NSView(frame: NSRect(x: 430, y: 0, width: 430, height: 466))
        page3 = NSView(frame: NSRect(x: 860, y: 0, width: 430, height: 466))
        page4 = NSView(frame: NSRect(x: 1290, y: 0, width: 430, height: 466))
        page5 = NSView(frame: NSRect(x: 1720, y: 0, width: 430, height: 466))
        page6 = NSView(frame: NSRect(x: 2150, y: 0, width: 430, height: 466))
        page7 = NSView(frame: NSRect(x: 2580, y: 0, width: 430, height: 466))
        pageClip.addSubview(page1)
        pageClip.addSubview(page2)
        pageClip.addSubview(page3)
        pageClip.addSubview(page4)
        pageClip.addSubview(page5)
        pageClip.addSubview(page6)
        pageClip.addSubview(page7)

        newsView = AINewsView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        page3.addSubview(newsView)

        learnView = LearnView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        page4.addSubview(learnView)

        focusView = FocusView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        page5.addSubview(focusView)

        commandsView = CommandsView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        page6.addSubview(commandsView)

        syncView = SyncView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        syncView.onStartAgents = { [weak self] in self?.launchAgents() }
        page7.addSubview(syncView)

        progressView = ProgressView(frame: NSRect(x: 12, y: 432, width: 406, height: 26))
        page1.addSubview(progressView)

        btcCard = MarketCardView(frame: NSRect(x: 12, y: 350, width: 406, height: 78))
        page1.addSubview(btcCard)

        btcDetail = MarketDetailView(frame: NSRect(x: 12, y: 12, width: 406, height: 404))
        btcDetail.onSelect = { [weak self] id in
            self?.btcDetail.showAlert("")
            self?.selectMarket(id)
        }
        page2.addSubview(btcDetail)
        selectMarket("index")
        refreshMarketViews(id: "btc")

        let w: CGFloat = 198
        cpuCard = CardView(frame: NSRect(x: 12, y: 232, width: w, height: 108), title: "CPU", color: .systemBlue, icon: "cpu")
        memCard = CardView(frame: NSRect(x: 220, y: 232, width: w, height: 108), title: "内存", color: .systemPurple, icon: "memorychip")
        netCard = CardView(frame: NSRect(x: 12, y: 116, width: w, height: 108), title: "网络", color: .systemGreen, twoSeries: true, icon: "wifi")
        batCard = CardView(frame: NSRect(x: 220, y: 116, width: w, height: 108), title: "电量", color: .systemGreen, icon: "battery.75")
        batCard.spark.filled = false
        diskCard = CardView(frame: NSRect(x: 92, y: 8, width: 160, height: 100), title: "磁盘", color: .systemGray, icon: "internaldrive")
        diskCard.spark.filled = false
        monthView = MonthView(frame: NSRect(x: 260, y: 8, width: 158, height: 100))
        [cpuCard, memCard, netCard, batCard, diskCard, monthView].forEach { page1.addSubview($0) }

        // 左下角：熄屏省电 + 休眠（原 NotchSleep 的功能合并进来）
        screenOffButton = NSButton(title: "熄屏", target: self, action: #selector(screenOffNow))
        screenOffButton.bezelStyle = .rounded
        screenOffButton.frame = NSRect(x: 12, y: 52, width: 68, height: 34)
        screenOffButton.bezelColor = NSColor.controlAccentColor
        if let img = NSImage(systemSymbolName: "display", accessibilityDescription: "熄屏省电") {
            screenOffButton.image = img
            screenOffButton.imagePosition = .imageLeading
            screenOffButton.imageScaling = .scaleProportionallyDown
        }
        screenOffButton.toolTip = "关闭屏幕并保持后台运行；移动鼠标或按任意键唤醒"
        page1.addSubview(screenOffButton)

        sleepButton = NSButton(title: "休眠", target: self, action: #selector(sleepNow))
        sleepButton.bezelStyle = .rounded
        sleepButton.frame = NSRect(x: 12, y: 10, width: 68, height: 34)
        sleepButton.bezelColor = NSColor.controlAccentColor
        if let img = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: "休眠") {
            sleepButton.image = img
            sleepButton.imagePosition = .imageLeading
            sleepButton.imageScaling = .scaleProportionallyDown
        }
        sleepButton.toolTip = "让 Mac 立即休眠"
        page1.addSubview(sleepButton)

        // 页码点（悬停说明 + 可点击切换）
        gearButton = NSButton(title: "", target: self, action: #selector(openSettings))
        gearButton.isBordered = false
        gearButton.image = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "设置")
        gearButton.imageScaling = .scaleProportionallyDown
        gearButton.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        gearButton.frame = NSRect(x: 100, y: 474, width: 18, height: 18)
        gearButton.toolTip = "设置（声音 / 自动弹窗 / 刷新间隔）"
        blur.addSubview(gearButton)

        dot1 = NSButton(title: "●", target: self, action: #selector(showSystemPage))
        dot1.isBordered = false
        dot1.font = NSFont.systemFont(ofSize: 8)
        dot1.frame = NSRect(x: 118, y: 477, width: 14, height: 14)
        dot1.toolTip = "留海板 / 系统（第 1 页）"
        blur.addSubview(dot1)

        dot2 = NSButton(title: "○", target: self, action: #selector(showMarketPage))
        dot2.isBordered = false
        dot2.font = NSFont.systemFont(ofSize: 8)
        dot2.frame = NSRect(x: 132, y: 477, width: 14, height: 14)
        dot2.toolTip = "多币种与黄金行情（第 2 页）"
        blur.addSubview(dot2)

        dot3 = NSButton(title: "○", target: self, action: #selector(showNewsPage))
        dot3.isBordered = false
        dot3.font = NSFont.systemFont(ofSize: 8)
        dot3.frame = NSRect(x: 146, y: 477, width: 14, height: 14)
        dot3.toolTip = "AI 新闻（第 3 页）"
        blur.addSubview(dot3)

        dot4 = NSButton(title: "○", target: self, action: #selector(showLearnPage))
        dot4.isBordered = false
        dot4.font = NSFont.systemFont(ofSize: 8)
        dot4.frame = NSRect(x: 160, y: 477, width: 14, height: 14)
        dot4.toolTip = "AI 学习（第 4 页）"
        blur.addSubview(dot4)

        dot5 = NSButton(title: "○", target: self, action: #selector(showFocusPage))
        dot5.isBordered = false
        dot5.font = NSFont.systemFont(ofSize: 8)
        dot5.frame = NSRect(x: 174, y: 477, width: 14, height: 14)
        dot5.toolTip = "专注（第 5 页）"
        blur.addSubview(dot5)

        dot6 = NSButton(title: "○", target: self, action: #selector(showCommandsPage))
        dot6.isBordered = false
        dot6.font = NSFont.systemFont(ofSize: 8)
        dot6.frame = NSRect(x: 188, y: 477, width: 14, height: 14)
        dot6.toolTip = "常用指令（第 6 页）"
        blur.addSubview(dot6)

        dot7 = NSButton(title: "○", target: self, action: #selector(showSyncPage))
        dot7.isBordered = false
        dot7.font = NSFont.systemFont(ofSize: 8)
        dot7.frame = NSRect(x: 202, y: 477, width: 14, height: 14)
        dot7.toolTip = "同步会话（第 7 页）"
        blur.addSubview(dot7)

        panel.onScroll = { [weak self] event in self?.handleScroll(event) }
        updateDots()
        updateTodaySummary()
        sample()
    }

    func updateDots() {
        gearButton?.isHidden = page != 0
        let dots: [NSButton?] = [dot1, dot2, dot3, dot4, dot5, dot6, dot7]
        for (i, d) in dots.enumerated() {
            d?.title = i == page ? "●" : "○"
            d?.contentTintColor = i == page ? .controlAccentColor : NSColor.white.withAlphaComponent(0.35)
        }
    }

    /// 系统页顶栏复用现有空白，显示学习、番茄和下一项宏观事件，不额外占页面高度。
    func updateTodaySummary() {
        guard headerSummaryLabel != nil else { return }
        guard page == 0 else {
            headerSummaryLabel.stringValue = "BTC / CPU / 内存 / 网速 / 电量 / 磁盘 · 2s"
            headerSummaryLabel.textColor = .secondaryLabelColor
            return
        }
        let total = LearningLibrary.shared.days.count
        let learned = LearningLibrary.shared.days.indices.filter { LearnStore.shared.isDayDone("day-\($0)") }.count
        let pomodoros = focusView?.completed ?? 0
        let now = Date()
        let next = [nextNFPPopup, nextFedPopup].compactMap { $0 }.filter { $0 > now }.min()
        let macro: String
        if let next = next {
            let seconds = next.timeIntervalSince(now)
            if seconds < 3600 { macro = "宏观 \(max(1, Int(ceil(seconds / 60))))分" }
            else if seconds < 86400 { macro = "宏观 \(max(1, Int(ceil(seconds / 3600))))小时" }
            else { macro = "宏观 \(Int(ceil(seconds / 86400)))天" }
        } else {
            macro = "宏观 —"
        }
        headerSummaryLabel.stringValue = "学习 \(learned)/\(total) · 番茄 \(pomodoros) · \(macro)"
        headerSummaryLabel.textColor = NSColor.white.withAlphaComponent(0.62)
    }

    @objc func showSystemPage() { setPage(0) }
    @objc func showMarketPage() { setPage(1) }
    @objc func showNewsPage() { setPage(2) }
    @objc func showLearnPage() { setPage(3) }
    @objc func showFocusPage() { setPage(4) }
    @objc func showCommandsPage() { setPage(5) }
    @objc func showSyncPage() { setPage(6) }

    @objc func toggleSwipeInverted() {
        swipeInverted.toggle()
        UserDefaults.standard.set(swipeInverted, forKey: "notchstats.swipeInverted")
        swipeInvertItem.state = swipeInverted ? .on : .off
    }

    @objc func openSettings() {
        hidePanel()
        if settingsWindow == nil {
            let c = SettingsWindowController()
            c.onTestSound = { [weak self] in self?.playConfiguredSound(force: true) }
            c.onTestComplete = { [weak self] in self?.testProgressAlert() }
            c.onInstallUpdate = { [weak self] in self?.installWorkspaceUpdate() }
            c.onLaunchToggle = { on in
                do {
                    if on { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                    return nil
                } catch {
                    return "设置失败：\(error.localizedDescription)（先把 App 放到 ~/Applications 或 /Applications 再试）"
                }
            }
            settingsWindow = c
        }
        settingsWindow?.show()
    }

    /// 从设置页调用项目安装脚本；脚本脱离当前进程运行，安装完成后会重新打开 App。
    func installWorkspaceUpdate() -> String? {
        let root = ProjectPaths.root
        let script = root + "/tools/install-app"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            return "找不到可运行的安装脚本：\(script)"
        }
        let command = "cd '\(root)' && nohup /bin/bash './tools/install-app' > /private/tmp/notchstats-update.log 2>&1 &"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return "无法启动更新脚本（退出码 \(p.terminationStatus)）" }
        } catch {
            return "无法启动更新脚本：\(error.localizedDescription)"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NSApp.terminate(nil) }
        return nil
    }

    private func runOpen(_ arguments: [String]) -> Error? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = arguments
        do {
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                return NSError(domain: "NotchStats.Open", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "open 返回错误码 \(p.terminationStatus)"])
            }
            return nil
        } catch {
            return error
        }
    }

    /// 协作工位启动按钮：拉起 DSH 和 Terminal 中的 Codex CLI，并播放本地发动机轰鸣。
    func launchAgents() -> String? {
        let dsh = "/Applications/DeepSeek Harness.app"
        let terminal = "/System/Applications/Utilities/Terminal.app"
        let script = ProjectPaths.root + "/tools/start-codex.command"
        guard FileManager.default.fileExists(atPath: dsh) else { return "找不到 DeepSeek Harness" }
        guard FileManager.default.isExecutableFile(atPath: script) else { return "找不到 Codex 启动脚本" }

        if let error = runOpen(["-a", dsh]) {
            return "启动 DSH 失败：\(error.localizedDescription)"
        }
        if let error = runOpen(["-a", terminal, script]) {
            return "启动 Codex CLI 失败：\(error.localizedDescription)"
        }
        playEngineRoar()
        return nil
    }

    func playEngineRoar() {
        guard let url = Bundle.main.url(forResource: "engine-roar", withExtension: "wav") else {
            NSSound.beep()
            return
        }
        let volume = max(0.15, min(1.0, SettingsStore.shared.soundVolume))
        guard let sound = NSSound(contentsOf: url, byReference: false) else {
            NSSound.beep()
            return
        }
        engineRoarSound = sound
        sound.volume = Float(volume)
        sound.loops = false
        sound.play()
    }

    /// 按设置播放提醒音：afplay 独立进程最稳，NSSound 兜底；夜间免打扰/关闭时静音
    @discardableResult
    func playConfiguredSound(force: Bool = false) -> SoundPlayResult {
        let s = SettingsStore.shared
        if !force && s.isQuietNow() { return .mutedByQuiet }
        guard s.soundName != "Off" else { return .off }
        let name = s.soundName
        let vol = max(0.1, min(1.0, s.soundVolume))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        p.arguments = ["-v", String(format: "%.2f", vol), "/System/Library/Sounds/\(name).aiff"]
        do { try p.run(); return .played } catch {}
        if let sound = NSSound(named: NSSound.Name(name)) {
            dingSound = sound
            sound.volume = Float(vol)
            sound.loops = false
            if sound.play() { return .played }
        }
        NSSound.beep()
        return .played
    }

    func playDing() { playConfiguredSound() }

    @objc func applySettings() {
        let s = SettingsStore.shared
        progressView?.isHidden = !s.showProgress
        monthView?.isHidden = !s.showMonth
        if let t = timer {
            t.invalidate()
            timer = Timer.scheduledTimer(timeInterval: max(1.0, s.btcInterval), target: self, selector: #selector(sample), userInfo: nil, repeats: true)
            if let nt = timer { RunLoop.main.add(nt, forMode: .common) }
        }
        if let t = newsTimer {
            t.invalidate()
            newsTimer = Timer.scheduledTimer(timeInterval: max(30.0, s.newsInterval), target: self, selector: #selector(fetchNews), userInfo: nil, repeats: true)
            if let nt = newsTimer { RunLoop.main.add(nt, forMode: .common) }
        }
        if let t = macroTimer {
            t.invalidate()
            macroTimer = Timer.scheduledTimer(timeInterval: max(30.0, s.macroInterval), target: self, selector: #selector(fetchMacro), userInfo: nil, repeats: true)
            if let nt = macroTimer { RunLoop.main.add(nt, forMode: .common) }
        }
    }

    @objc func pollProgress() {
        let p = ProgressStore.shared.load()
        progressView?.update(p)
        let done = p?.done ?? false
        let sig = p.map { "\($0.title)|\($0.updatedAt?.timeIntervalSince1970 ?? 0)" }
        var shouldNotify = false
        if done, let sig = sig {
            let stored = UserDefaults.standard.string(forKey: "notchstats.lastProgressNotified")
            if lastProgressDone == false {
                // 运行中从 false -> true
                shouldNotify = true
            } else if lastProgressDone == nil {
                // App 启动时已经 done：只有最近 10 分钟内完成且没通知过才补提醒
                if let u = p?.updatedAt, Date().timeIntervalSince(u) < 600, stored != sig {
                    shouldNotify = true
                }
            }
            if shouldNotify {
                UserDefaults.standard.set(sig, forKey: "notchstats.lastProgressNotified")
                handleProgressCompletion(title: p?.title ?? "任务完成")
            }
        }
        lastProgressDone = done
    }

    func handleProgressCompletion(title: String, force: Bool = false) {
        let s = SettingsStore.shared
        if !force, s.isQuietNow() {
            AlertStatusStore.shared.record(title: title, outcome: "未响：当前处于夜间免打扰时段")
            return
        }
        var popupText = "未弹窗（设置关闭）"
        if s.autoComplete || force {
            popupText = autoPopupProgress(title) ? "已弹出系统页" : "未抢占已有弹窗"
        }
        let sound = playConfiguredSound(force: force)
        let soundText: String
        switch sound {
        case .played: soundText = "提示音已播放"
        case .mutedByQuiet: soundText = "提示音被免打扰静音"
        case .off: soundText = "提示音已关闭"
        case .failed: soundText = "提示音播放失败"
        }
        AlertStatusStore.shared.record(title: title, outcome: "\(popupText)，\(soundText)")
    }

    @objc func testProgressAlert() {
        handleProgressCompletion(title: "测试：任务完成", force: true)
    }

    @objc func testDing() {
        playConfiguredSound(force: true)
    }

    func applyMarketTicker(id: String, price: Double?, pct: Double?, high: Double?, low: Double?) {
        var snapshot = marketStates[id] ?? MarketSnapshot(price: nil, pct: nil, high: nil, low: nil, values: [])
        let previous = snapshot.price
        snapshot.price = price
        snapshot.pct = pct
        snapshot.high = high
        snapshot.low = low
        marketStates[id] = snapshot
        rebuildMarketIndex()
        refreshMarketViews(id: id)
        let b = marketStates["btc"]; let g = marketStates["xau"]
        let e = marketStates["eth"]; let so = marketStates["sol"]
        newsView?.updateMacroMarket(btc: b?.price, btcPct: b?.pct, eth: e?.price, ethPct: e?.pct, sol: so?.price, solPct: so?.pct, gold: g?.price, goldPct: g?.pct)
        if id == "btc" { handlePriceAlerts(price: price, pct: pct, previous: previous) }
    }

    func applyMarketKlines(id: String, closes: [Double]) {
        var snapshot = marketStates[id] ?? MarketSnapshot(price: nil, pct: nil, high: nil, low: nil, values: [])
        snapshot.values = closes
        marketStates[id] = snapshot
        rebuildMarketIndex()
        refreshMarketViews(id: id)
    }

    func rebuildMarketIndex() {
        let crypto = MarketCatalog.all.filter { $0.symbol != nil }
        let snapshots = crypto.compactMap { marketStates[$0.id] }
        let dailyValues = snapshots.compactMap { $0.pct }
        let dailyAverage = dailyValues.isEmpty ? nil : dailyValues.reduce(0, +) / Double(dailyValues.count)
        let breadthTotal = dailyValues.count
        let breadthUp = dailyValues.filter { $0 > 0 }.count
        let btcValues = marketStates["btc"]?.values ?? []
        let btcShort = btcValues.count > 1 && btcValues[0] != 0 ? (btcValues.last! - btcValues[0]) / btcValues[0] * 100 : nil
        let goldPct = marketStates["xau"]?.pct

        func unit(_ value: Double, low: Double, high: Double) -> Double {
            max(0, min(100, (value - low) / (high - low) * 100))
        }
        var components: [(Double, Double)] = []
        if let dailyAverage = dailyAverage { components.append((unit(dailyAverage, low: -6, high: 6), 40)) }
        if breadthTotal > 0 { components.append((Double(breadthUp) / Double(breadthTotal) * 100, 25)) }
        if let btcShort = btcShort { components.append((unit(btcShort, low: -1.5, high: 1.5), 20)) }
        if let goldPct = goldPct { components.append((100 - unit(goldPct, low: -3, high: 3), 15)) }
        guard !components.isEmpty else { marketIndex = nil; return }
        let weight = components.reduce(0) { $0 + $1.1 }
        let score = components.reduce(0) { $0 + $1.0 * $1.1 } / weight
        let label: String
        if score >= 65 { label = "强势偏多" }
        else if score >= 55 { label = "偏多" }
        else if score >= 45 { label = "震荡" }
        else if score >= 35 { label = "偏空" }
        else { label = "明显偏空" }

        let arrays = snapshots.map { Array($0.values.suffix(32)) }.filter { !$0.isEmpty }
        let length = arrays.map { $0.count }.min() ?? 0
        var series: [Double] = []
        if arrays.count >= 2, length >= 2 {
            for i in 0..<length {
                let normalized = arrays.compactMap { arr -> Double? in
                    guard arr[0] != 0 else { return nil }
                    return arr[i] / arr[0] * 100
                }
                if !normalized.isEmpty { series.append(normalized.reduce(0, +) / Double(normalized.count)) }
            }
        }
        marketIndex = MarketIndexSnapshot(score: score, label: label, dailyAverage: dailyAverage,
                                          breadthUp: breadthUp, breadthTotal: breadthTotal,
                                          btcShortPct: btcShort, goldPct: goldPct, series: series)
        if selectedMarketID == "index" {
            btcDetail?.updateIndex(marketIndex, definition: MarketCatalog.definition("index"))
        }
    }

    func refreshMarketViews(id: String) {
        if id == "index" {
            if selectedMarketID == "index" { btcDetail?.updateIndex(marketIndex, definition: MarketCatalog.definition("index")) }
            return
        }
        guard let snapshot = marketStates[id] else { return }
        let definition = MarketCatalog.definition(id)
        if id == "btc", btcCard != nil { btcCard.update(snapshot, definition: definition) }
        if id == selectedMarketID, btcDetail != nil { btcDetail.update(snapshot, definition: definition) }
    }

    func selectMarket(_ id: String) {
        let definition = MarketCatalog.definition(id)
        selectedMarketID = definition.id
        btcDetail?.setSelected(definition.id)
        refreshMarketViews(id: definition.id)
    }

    @objc func fetchNews() { newsFeed.fetch() }
    @objc func fetchMacro() {
        macroFeed.fetch()
        calendarFeed.fetch()
    }

    func setPage(_ p: Int, animated: Bool = true) {
        guard p >= 0, p <= 6, p != page else { return }
        page = p
        let pages = [page1!, page2!, page3!, page4!, page5!, page6!, page7!]
        let targets = pages.enumerated().map { (i, _) in NSPoint(x: CGFloat(i - p) * 430, y: 0) }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.26
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for (i, v) in pages.enumerated() { v.animator().setFrameOrigin(targets[i]) }
            }, completionHandler: {
                for (i, v) in pages.enumerated() { v.setFrameOrigin(targets[i]) }
            })
        } else {
            for (i, v) in pages.enumerated() { v.setFrameOrigin(targets[i]) }
        }
        if p == 2 { newsFeed.fetch() }
        if p == 3 { learnView.refresh() }
        if p == 4 { focusView.updateCountdowns(nfp: nextNFPPopup, fed: nextFedPopup) }
        if p == 6 { syncView.refresh() }
        updateDots()
        updateTodaySummary()
    }

    /// 二指左右轻滑：左滑下一页、右滑上一页；一个手势只切一次，惯性/momentum 全部忽略
    func handleScroll(_ event: NSEvent) {
        let ts = event.timestamp
        if ts == lastScrollTS { return }
        lastScrollTS = ts

        // 触控板惯性滚动（松手后的滑行）永远不参与，避免“反复横跳”
        if !event.momentumPhase.isEmpty { return }

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let phase = event.phase

        // 手势结束/取消：立刻解锁，让下一次滑动可以马上开始（快速连滑两页不卡）
        if phase.contains(.ended) || phase.contains(.cancelled) {
            gestureSwitched = false
            scrollAccum = 0
            switchLockUntil = .distantPast
            return
        }
        if phase.contains(.began) {
            gestureSwitched = false
            scrollAccum = 0
        }

        // 只用于防止本地/全局监听重复触发；触控板一个手势由 gestureSwitched 锁住
        let now = Date()
        if now < switchLockUntil { return }

        if abs(dx) < abs(dy) * 1.15 { return }

        let forward = swipeInverted ? (dx > 0) : (dx < 0)

        // 触控板：一个手势只切一页
        if !phase.isEmpty {
            if gestureSwitched { return }
            scrollAccum += dx
            if abs(scrollAccum) < 18 { return }
            scrollAccum = 0
            let target = forward ? min(6, page + 1) : max(0, page - 1)
            if target != page {
                gestureSwitched = true
                switchLockUntil = now.addingTimeInterval(0.10)
                setPage(target)
            }
            return
        }

        // 鼠标横向滚轮 / 合成事件：0.35s 冷却，避免连续触发
        scrollAccum += dx
        if abs(scrollAccum) < 18 { return }
        scrollAccum = 0
        let target = forward ? min(6, page + 1) : max(0, page - 1)
        if target != page {
            switchLockUntil = now.addingTimeInterval(0.35)
            setPage(target)
        }
    }

    @objc func poll() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
        let f = screen.frame
        let notch = NSRect(x: f.midX - 140, y: f.maxY - 38, width: 280, height: 38)
        let inNotch = notch.contains(mouse)
        let inPanel = panel.isVisible && panel.frame.contains(mouse)
        if autoShown {
            if inNotch || inPanel {
                autoShown = false
                autoHideWork?.cancel()
            } else {
                return
            }
        }
        if inNotch {
            hideWork?.cancel(); hidePending = false
            showPanel(on: screen)
        } else if inPanel {
            hideWork?.cancel(); hidePending = false
        } else if panel.isVisible {
            scheduleHide()
        }
    }

    func showPanel(on screen: NSScreen) {
        let f = screen.frame
        let size = NSSize(width: 430, height: 506)
        let finalRect = NSRect(x: f.midX - size.width / 2, y: f.maxY - 32 - size.height, width: size.width, height: size.height)
        if !panel.isVisible {
            let startRect = NSRect(x: finalRect.minX, y: finalRect.minY + 10, width: size.width, height: size.height)
            panel.alphaValue = 0
            panel.setFrame(startRect, display: false)
            panel.orderFrontRegardless()
            sample()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
                panel.animator().setFrame(finalRect, display: true)
            }, completionHandler: { [weak self] in self?.panel.alphaValue = 1.0 })
        } else {
            hideWork?.cancel(); hidePending = false
            if panel.frame != finalRect { panel.setFrame(finalRect, display: true) }
        }
    }

    func scheduleHide() {
        guard !hidePending else { return }
        hidePending = true
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.hidePending = false
            let mouse = NSEvent.mouseLocation
            if self.panel.frame.contains(mouse) { return }
            self.hidePanel()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func hidePanel() {
        hidePending = false
        autoShown = false
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel.orderOut(nil)
            self?.panel.alphaValue = 0
        })
    }

    @objc func sample() {
        let cpu = m.cpuUsage()
        let mem = m.memory()
        let net = m.network()
        let bat = m.battery()
        let disk = m.disk()
        let memPct = mem.total > 0 ? Double(mem.used) / Double(mem.total) * 100 : 0
        let diskPct = disk.total > 0 ? Double(disk.used) / Double(disk.total) * 100 : 0
        cpuHist.append(cpu); memHist.append(memPct); netInHist.append(net.inBps); netOutHist.append(net.outBps)
        batHist.append(Double(bat.pct)); diskHist.append(diskPct)
        for arr in [cpuHist, memHist, netInHist, netOutHist, batHist, diskHist] where arr.count > maxPoints {
            // arrays are value types here; trim below individually
        }
        if cpuHist.count > maxPoints { cpuHist.removeFirst(cpuHist.count - maxPoints) }
        if memHist.count > maxPoints { memHist.removeFirst(memHist.count - maxPoints) }
        if netInHist.count > maxPoints { netInHist.removeFirst(netInHist.count - maxPoints) }
        if netOutHist.count > maxPoints { netOutHist.removeFirst(netOutHist.count - maxPoints) }
        if batHist.count > maxPoints { batHist.removeFirst(batHist.count - maxPoints) }
        if diskHist.count > maxPoints { diskHist.removeFirst(diskHist.count - maxPoints) }

        cpuCard.update(value: String(format: "%.0f%%", cpu), sub: "\(ProcessInfo.processInfo.activeProcessorCount) 核 · load \(String(format: "%.1f", m.loadAverage()))", values: cpuHist)
        memCard.update(value: String(format: "%.0f%%", memPct), sub: "\(fmtGB(mem.used)) / \(fmtGB(mem.total)) GB", values: memHist)
        netCard.update(value: "↑ \(fmtBytes(net.outBps))   ↓ \(fmtBytes(net.inBps))", sub: "橙 上传 / 绿 下载", values: netInHist, values2: netOutHist)
        batCard.update(value: "\(bat.pct)%", sub: "\(bat.text) · 电量曲线", values: batHist)
        diskCard.update(value: String(format: "%.0f%%", diskPct), sub: String(format: "%.0f / %.0f GB · 剩 %.0f GB", Double(disk.used)/1073741824, Double(disk.total)/1073741824, Double(disk.total - disk.used)/1073741824), values: diskHist)
        refreshMarketViews(id: "btc")
        refreshMarketViews(id: selectedMarketID)
        monthView?.refresh()
        focusView?.updateCountdowns(nfp: nextNFPPopup, fed: nextFedPopup)
        updateTodaySummary()
        marketFeed.tick(refreshInterval: SettingsStore.shared.btcInterval)
    }

    func updateSchedule(nfp: NFPData?, fed: FedData?) {
        let now = Date()
        if let d = nfp?.nextReleaseDate {
            if nextNFPPopup == nil || abs(d.timeIntervalSince(nextNFPPopup!)) > 60 {
                nfpPopupFired = d < now.addingTimeInterval(-900)
            }
            nextNFPPopup = d
        } else {
            nextNFPPopup = nil
        }
        if let d = fed?.nextMeetingDate {
            if nextFedPopup == nil || abs(d.timeIntervalSince(nextFedPopup!)) > 60 {
                fedPopupFired = d < now.addingTimeInterval(-900)
            }
            nextFedPopup = d
        } else {
            nextFedPopup = nil
        }
        updateTodaySummary()
    }

    // MARK: - 关注关键词 / 到价提醒
    func handleNewsAlerts(_ items: [NewsItem]) {
        let s = SettingsStore.shared
        let keys = s.keywordList()
        var seen = seenNews
        let first = !newsAlertsSeeded && seen.isEmpty
        var matched: String?
        for item in items {
            if seen.contains(item.link) { continue }
            if first { seen.insert(item.link); continue }
            let hay = [item.title, item.zhTitle ?? "", item.summary, item.source].joined(separator: " ").lowercased()
            if matched == nil, let k = keys.first(where: { hay.contains($0.lowercased()) }) { matched = k }
            seen.insert(item.link)
        }
        seenNews = seen
        UserDefaults.standard.set(Array(Array(seen).suffix(300)), forKey: "ns.seenNews")
        newsAlertsSeeded = true
        guard let k = matched, s.keywordAlertsEnabled, !s.isQuietNow() else { return }
        autoPopupKeyword(keyword: k)
    }

    func handleMacroAlerts(nfp: NFPData?, fed: FedData?) {
        let s = SettingsStore.shared
        let keys = Set(s.keywordList().map { $0.lowercased() })
        if let nfp = nfp {
            let hit = keys.contains("非农") || keys.contains("nfp") || keys.contains("nonfarm")
            if let last = lastNFPActual, last != nfp.actual, hit, s.keywordAlertsEnabled, !s.isQuietNow() {
                autoPopup(name: "非农数据更新")
            }
            lastNFPActual = nfp.actual
        }
        if let fed = fed {
            let hit = keys.contains("fomc") || keys.contains("美联储") || keys.contains("fed")
            let sig = fed.range + "|" + fed.action
            if let last = lastFedSig, last != sig, hit, s.keywordAlertsEnabled, !s.isQuietNow() {
                autoPopup(name: "美联储数据更新")
            }
            lastFedSig = sig
        }
    }

    func handlePriceAlerts(price: Double?, pct: Double?, previous: Double?) {
        guard let price = price, price > 0 else { return }
        let s = SettingsStore.shared
        let now = Date()
        let cooldown: TimeInterval = 90
        guard now.timeIntervalSince(lastPriceAlertAt) > cooldown else { return }
        if s.btcAbove > 0, let prev = previous, prev < s.btcAbove, price >= s.btcAbove {
            triggerPriceAlert("BTC 突破 " + String(format: "$%.0f", s.btcAbove))
            return
        }
        if s.btcBelow > 0, let prev = previous, prev > s.btcBelow, price <= s.btcBelow {
            triggerPriceAlert("BTC 跌破 " + String(format: "$%.0f", s.btcBelow))
            return
        }
        if s.btcChangePct > 0, let pct = pct, abs(pct) >= s.btcChangePct {
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
            let day = df.string(from: now)
            if lastPctAlertDay != day {
                lastPctAlertDay = day
                triggerPriceAlert(String(format: "BTC 24h %+.1f%%", pct))
            }
        }
    }

    func triggerPriceAlert(_ msg: String) {
        lastPriceAlertAt = Date()
        playConfiguredSound()
        if !autoShown { autoPopupPrice(msg) }
    }

    func autoPopupPrice(_ msg: String) {
        guard !autoShown else { return }
        autoShown = true
        setPage(1, animated: false)
        selectMarket("btc")
        btcDetail.showAlert(msg)
        if let screen = NSScreen.main ?? NSScreen.screens.first { showPanel(on: screen) }
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.btcDetail.showAlert("")
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    func autoPopupKeyword(keyword: String) {
        guard !autoShown else { return }
        autoShown = true
        setPage(2, animated: false)
        newsView.performSearch(keyword)
        if let screen = NSScreen.main ?? NSScreen.screens.first { showPanel(on: screen) }
        playConfiguredSound()
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    func autoPopupFocus(_ msg: String) {
        guard !autoShown else { return }
        autoShown = true
        setPage(4, animated: false)
        if let screen = NSScreen.main ?? NSScreen.screens.first { showPanel(on: screen) }
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    @objc func checkReleases() {
        let s = SettingsStore.shared
        guard s.autoMacro, !s.isQuietNow() else { return }
        let now = Date()
        let catchUp: TimeInterval = 900

        // 超过 15 分钟补弹窗口的事件直接记为已处理，避免以后突然补弹
        if let d = nextNFPPopup, !nfpPopupFired, now >= d, now.timeIntervalSince(d) >= catchUp {
            nfpPopupFired = true
        }
        if let d = nextFedPopup, !fedPopupFired, now >= d, now.timeIntervalSince(d) >= catchUp {
            fedPopupFired = true
        }
        if let data = calendarData {
            for e in data.events where !calendarFired.contains(e.id) && now >= e.date && now.timeIntervalSince(e.date) >= catchUp {
                calendarFired.insert(e.id)
            }
        }

        // 已有弹窗时先不消费提醒，等弹窗关闭后继续在 15 分钟内补弹
        guard !autoShown else { return }

        var names: [String] = []
        var markNFP = false
        var markFed = false
        var markCalendar: [String] = []
        if let d = nextNFPPopup, !nfpPopupFired, now >= d, now.timeIntervalSince(d) < catchUp {
            names.append("非农数据公布")
            markNFP = true
        }
        if let d = nextFedPopup, !fedPopupFired, now >= d, now.timeIntervalSince(d) < catchUp {
            names.append("美联储 FOMC 公布")
            markFed = true
        }
        if let data = calendarData {
            for e in data.events where !calendarFired.contains(e.id) && now >= e.date && now.timeIntervalSince(e.date) < catchUp {
                names.append("\(e.name) 公布")
                markCalendar.append(e.id)
            }
        }
        guard !names.isEmpty else { return }
        if markNFP { nfpPopupFired = true }
        if markFed { fedPopupFired = true }
        markCalendar.forEach { calendarFired.insert($0) }
        autoPopup(name: names.joined(separator: " / "))
    }

    @objc func checkDailyLearn() {
        let s = SettingsStore.shared
        guard s.autoLearn, !s.isQuietNow() else { return }
        let now = Date()
        let cal = Calendar.current
        let nowMin = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
        guard nowMin >= s.learnHour * 60 + s.learnMinute else { return }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let key = df.string(from: now)
        if UserDefaults.standard.string(forKey: "notchstats.lastLearnPush") == key { return }
        UserDefaults.standard.set(key, forKey: "notchstats.lastLearnPush")
        autoPopupLearn()
    }

    @objc func testLearnPopup() { autoPopupLearn(force: true) }

    @discardableResult
    func autoPopupProgress(_ title: String) -> Bool {
        if autoShown {
            // 已经有自动弹窗时只响铃，不抢页面；下一次 poll 再正常处理
            return false
        }
        autoShown = true
        setPage(0, animated: false)
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            showPanel(on: screen)
        }
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
        return true
    }

    func autoPopupLearn(force: Bool = false) {
        let s = SettingsStore.shared
        guard force || (s.autoLearn && !s.isQuietNow()) else { return }
        guard !autoShown else { return }
        autoShown = true
        setPage(3, animated: false)
        learnView.selectToday()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            showPanel(on: screen)
        }
        playConfiguredSound(force: force)
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    @objc func testAutoPopup() { autoPopup(name: "非农数据公布（测试）", force: true) }

    func autoPopup(name: String, force: Bool = false) {
        let s = SettingsStore.shared
        guard force || (s.autoMacro && !s.isQuietNow()) else { return }
        guard !autoShown else { return }
        autoShown = true
        setPage(2, animated: false)
        newsView.selectMacro()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            showPanel(on: screen)
        }
        newsView.showReleaseAlert("\(name) · 已自动刷新")
        playConfiguredSound(force: force)
        macroFeed.fetch()
        calendarFeed.fetch()
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoShown else { return }
            self.autoShown = false
            self.hidePanel()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    /// 只关闭显示器，同时用 caffeinate 保持后台任务运行；屏幕唤醒后自动解除。
    @objc func screenOffNow() {
        hideWork?.cancel(); hidePending = false
        stopScreenOffProtection()
        hidePanel()

        let caffeinate = Process()
        caffeinate.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        caffeinate.arguments = ["-i", "-s", "-t", "3600"]
        do {
            try caffeinate.run()
            screenOffCaffeinate = caffeinate
        } catch {
            showPowerError(title: "熄屏失败", message: "无法启动节能守护：\(error.localizedDescription)")
            return
        }

        screenOffWasAsleep = false
        let monitor = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkScreenWake()
        }
        screenOffWakeTimer = monitor
        RunLoop.main.add(monitor, forMode: .common)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            command.arguments = ["displaysleepnow"]
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: String?
                do {
                    try command.run()
                    command.waitUntilExit()
                    if command.terminationStatus != 0 { failure = "pmset 返回错误码 \(command.terminationStatus)" }
                } catch {
                    failure = error.localizedDescription
                }
                if let failure = failure {
                    DispatchQueue.main.async {
                        self?.stopScreenOffProtection()
                        self?.showPowerError(title: "熄屏失败", message: failure)
                    }
                }
            }
        }
    }

    func checkScreenWake() {
        guard let process = screenOffCaffeinate, process.isRunning else {
            stopScreenOffProtection()
            return
        }
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            screenOffWasAsleep = true
        } else if screenOffWasAsleep {
            stopScreenOffProtection()
        }
    }

    func stopScreenOffProtection() {
        screenOffWakeTimer?.invalidate()
        screenOffWakeTimer = nil
        if let process = screenOffCaffeinate, process.isRunning { process.terminate() }
        screenOffCaffeinate = nil
        screenOffWasAsleep = false
    }

    func showPowerError(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好的")
        alert.window.level = .statusBar
        alert.window.orderFrontRegardless()
        _ = alert.runModal()
    }

    @objc func sleepNow() {
        stopScreenOffProtection()
        hideWork?.cancel(); hidePending = false
        if let s = NSSound(named: NSSound.Name("Glass")) { s.volume = 0.45; s.play() }
        panel.orderOut(nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["sleepnow"]
        do { try p.run() } catch { showPowerError(title: "休眠失败", message: "无法执行 pmset sleepnow：\(error.localizedDescription)") }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        stopScreenOffProtection()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
