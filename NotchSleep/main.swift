import Cocoa

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 系统风旋转环：用系统强调色，不自定义橙色/暖光
final class RingView: NSView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let moon = NSTextField(labelWithString: "☾")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        track.fillColor = NSColor.clear.cgColor
        track.strokeColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        track.lineWidth = 3
        track.lineCap = .round
        layer?.addSublayer(track)

        arc.fillColor = NSColor.clear.cgColor
        arc.strokeColor = NSColor.controlAccentColor.cgColor
        arc.lineWidth = 3.2
        arc.lineCap = .round
        arc.strokeStart = 0.04
        arc.strokeEnd = 0.72
        arc.shadowColor = NSColor.controlAccentColor.cgColor
        arc.shadowOpacity = 0.5
        arc.shadowRadius = 4
        arc.shadowOffset = .zero
        layer?.addSublayer(arc)

        moon.font = NSFont.systemFont(ofSize: 20, weight: .medium)
        moon.textColor = NSColor.controlAccentColor
        moon.alignment = .center
        moon.frame = NSRect(x: 0, y: 0, width: 46, height: 26)
        addSubview(moon)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let b = bounds
        // 关键：子层 frame 必须等于整个圆环；否则旋转锚点不在环心，
        // 蓝色弧会围着月亮/左上角转，而不是沿轨道转。
        track.frame = b
        arc.frame = b
        track.position = CGPoint(x: b.midX, y: b.midY)
        arc.position = CGPoint(x: b.midX, y: b.midY)
        track.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        arc.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        let path = CGPath(ellipseIn: b.insetBy(dx: 5, dy: 5), transform: nil)
        track.path = path
        arc.path = path
        moon.frame = NSRect(x: 0, y: (b.height - 26) / 2, width: b.width, height: 26)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = 1.15
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        arc.add(spin, forKey: "spin")

        let pulse = CABasicAnimation(keyPath: "shadowOpacity")
        pulse.fromValue = 0.2
        pulse.toValue = 0.75
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        arc.add(pulse, forKey: "glowPulse")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var panel: KeyPanel!
    var ring: RingView!
    var timer: Timer?
    var hideWork: DispatchWorkItem?
    var hidePending = false
    var soundItem: NSMenuItem!
    var soundOn: Bool = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if UserDefaults.standard.object(forKey: "notchsleep.sound") != nil {
            soundOn = UserDefaults.standard.bool(forKey: "notchsleep.sound")
        }
        buildPanel()
        setupStatusItem()
        timer = Timer.scheduledTimer(timeInterval: 0.05, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            if let img = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: "刘海休眠") {
                img.isTemplate = true
                b.image = img
            } else {
                b.title = "☾"
            }
            b.toolTip = "刘海休眠：鼠标移到刘海，出现休眠按钮"
        }
        let menu = NSMenu()
        let tip = NSMenuItem(title: "鼠标移到屏幕顶部中间（刘海）", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        menu.addItem(tip)
        soundItem = NSMenuItem(title: "提示音：" + (soundOn ? "开" : "关"), action: #selector(toggleSound), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = soundOn ? .on : .off
        menu.addItem(soundItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出刘海休眠", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    func buildPanel() {
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 318, height: 112),
                         styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.becomesKeyOnlyIfNeeded = false
        panel.alphaValue = 0

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 318, height: 112))
        root.wantsLayer = true
        root.layer?.cornerRadius = 12
        root.layer?.masksToBounds = true
        panel.contentView = root

        let blur = NSVisualEffectView(frame: root.bounds)
        blur.autoresizingMask = [.width, .height]
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 12
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        root.addSubview(blur)

        ring = RingView(frame: NSRect(x: 16, y: 33, width: 46, height: 46))
        blur.addSubview(ring)

        let title = NSTextField(labelWithString: "要休眠吗？")
        title.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 76, y: 64, width: 226, height: 22)
        blur.addSubview(title)

        let sub = NSTextField(labelWithString: "Mac 将进入睡眠")
        sub.font = NSFont.systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.frame = NSRect(x: 76, y: 44, width: 226, height: 17)
        blur.addSubview(sub)

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelSleep))
        cancel.bezelStyle = .rounded
        cancel.frame = NSRect(x: 142, y: 12, width: 72, height: 28)
        cancel.keyEquivalent = "\u{1b}"
        blur.addSubview(cancel)

        let sleep = NSButton(title: "休眠", target: self, action: #selector(sleepNow))
        sleep.bezelStyle = .rounded
        sleep.frame = NSRect(x: 222, y: 12, width: 78, height: 28)
        sleep.keyEquivalent = "\r"
        sleep.bezelColor = NSColor.controlAccentColor
        blur.addSubview(sleep)
    }

    @objc func poll() {
        let m = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? NSScreen.main else { return }
        let f = screen.frame
        let notch = NSRect(x: f.midX - 140, y: f.maxY - 38, width: 280, height: 38)
        let inNotch = notch.contains(m)
        let inPanel = panel.isVisible && panel.frame.contains(m)
        if inNotch {
            hideWork?.cancel(); hidePending = false
            showPanel(on: screen)
        } else if inPanel {
            hideWork?.cancel(); hidePending = false
        } else if panel.isVisible {
            scheduleHide()
        }
    }

    func playSound(_ name: String) {
        guard soundOn else { return }
        if let s = NSSound(named: NSSound.Name(name)) {
            s.volume = 0.45
            s.play()
        } else {
            NSSound.beep()
        }
    }

    func showPanel(on screen: NSScreen) {
        let f = screen.frame
        let size = NSSize(width: 318, height: 112)
        let finalRect = NSRect(x: f.midX - size.width / 2, y: f.maxY - 32 - size.height, width: size.width, height: size.height)
        if !panel.isVisible {
            let startRect = NSRect(x: finalRect.minX, y: finalRect.minY + 8, width: size.width, height: size.height)
            panel.alphaValue = 0
            panel.setFrame(startRect, display: false)
            panel.orderFrontRegardless()
            playSound("Pop")
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
                panel.animator().setFrame(finalRect, display: true)
            }, completionHandler: { [weak self] in
                self?.panel.alphaValue = 1.0
            })
        } else {
            hideWork?.cancel(); hidePending = false
            if panel.frame != finalRect { panel.setFrame(finalRect, display: true) }
        }
    }

    func scheduleHide() {
        // 关键：已经在等隐藏时不要重置计时器，否则鼠标离开后永远不会触发
        guard !hidePending else { return }
        hidePending = true
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.hidePending = false
            // 鼠标已经离开「刘海 + 弹窗」区域 → 关闭
            let m = NSEvent.mouseLocation
            if self.panel.frame.contains(m) { return }
            self.hidePanel()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func hidePanel() {
        hidePending = false
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel.orderOut(nil)
            self?.panel.alphaValue = 0
        })
    }

    @objc func cancelSleep() {
        hideWork?.cancel(); hidePending = false
        playSound("Tink")
        hidePanel()
    }

    @objc func sleepNow() {
        hideWork?.cancel(); hidePending = false
        playSound("Glass")
        panel.orderOut(nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["sleepnow"]
        do { try p.run() } catch {
            let alert = NSAlert()
            alert.messageText = "休眠失败"
            alert.informativeText = "无法执行 pmset sleepnow：\(error.localizedDescription)"
            alert.runModal()
        }
    }

    @objc func toggleSound() {
        soundOn.toggle()
        UserDefaults.standard.set(soundOn, forKey: "notchsleep.sound")
        soundItem.state = soundOn ? .on : .off
        soundItem.title = "提示音：" + (soundOn ? "开" : "关")
        if soundOn { playSound("Pop") }
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
