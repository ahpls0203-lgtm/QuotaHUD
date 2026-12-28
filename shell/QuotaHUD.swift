// 算力额度 · 反重力和 Codex 共用一个原生双卡弹窗。
import Cocoa
import QuartzCore

let kHost = "127.0.0.1"
// 同一份二进制可通过隔离包的 Info.plist 指定本地服务端口。
let kPort = (Bundle.main.object(forInfoDictionaryKey: "QHPort") as? Int) ?? 8148
let kHealthURL = URL(string: "http://\(kHost):\(kPort)/health")!
let kAPIURL = URL(string: "http://\(kHost):\(kPort)/api/quota.json")!
let kRefreshURL = URL(string: "http://\(kHost):\(kPort)/api/refresh")!

let kPanelWidth: CGFloat = 340
let kPanelDefaultHeight: CGFloat = 410
let kPanelMinHeight: CGFloat = 120
let kPanelMaxHeight: CGFloat = 540
let kPollInterval: TimeInterval = 15
let kPollTolerance: TimeInterval = 3.0
let kMaxLogBytes: UInt64 = 512 * 1024

let kDefaultsPinnedKey = "QuotaHUD.isPinned"
let kDefaultsPinnedOriginX = "QuotaHUD.pinnedOriginX"
let kDefaultsPinnedOriginY = "QuotaHUD.pinnedOriginY"

final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var panelAnchor = NSRect.zero
    #if QUOTA_PERF_TEST
    var verifiedPresentations = 0
    var openTime = 0.0
    #endif
    var session: PanelSession?
    var panel: PopoverPanel!
    var detail: QuotaPanelView!
    var statusItem: NSStatusItem!

    var hubProcess: Process?
    var lastHubLaunch: Date?
    let hubQueue = DispatchQueue(label: "local.legion.quotahud.hub", qos: .utility)

    var timer: Timer?
    var isSystemAsleep: Bool = false
    var currentPanelHeight: CGFloat = kPanelDefaultHeight
    var isPinned: Bool = false
    var isPanelShown: Bool = false
    var animToken: UInt64 = 0
    var latest: [String: Any]?
    var isRefreshing = false
    var isOffline = false

    var globalMouseMonitor: Any?
    var localKeyMonitor: Any?

    // 菜单栏双行数据（nil 表示暂未读到）
    var gWeek: Double? = nil
    var gH5: Double? = nil
    var cWeek: Double?
    var cH5: Double?
    var staleSources: Set<String> = []

    let root: String = {
        // 优先使用封装在 .app/Contents/Resources 内的独立资源，实现单包自包含运行
        if let res = Bundle.main.resourcePath {
            let bundledHub = (res as NSString).appendingPathComponent("hub/server.py")
            if FileManager.default.fileExists(atPath: bundledHub) {
                return res
            }
        }
        return (Bundle.main.object(forInfoDictionaryKey: "QHRoot") as? String) ?? FileManager.default.currentDirectoryPath
    }()

    // MARK: 生命周期
    func applicationDidFinishLaunching(_ note: Notification) {
        if PanelSession.renderer {
            NSApp.setActivationPolicy(.accessory)
            registerSystemObservers()
            PanelSession.listen(self)
            return
        }
        // 单实例保护：避免误双开出现重复菜单栏图标
        if let bid = Bundle.main.bundleIdentifier {
            let me = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != me && !$0.isTerminated }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)
        isPinned = UserDefaults.standard.bool(forKey: kDefaultsPinnedKey)

        ensureHubAsync()
        buildStatusItem()
        registerSystemObservers()

        // 后台只更新菜单栏，按需创建原生弹窗。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.poll()
        }
        startPollTimer()
        #if QUOTA_PERF_TEST
        if CommandLine.arguments.contains("--test-panel-cycle") {
            runPanelCycle()
            return
        }
        #endif
        if CommandLine.arguments.contains("--show-panel") {
            openDetail()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.finish()
        stopPollTimer()
        removePanelMonitors()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        detail?.setVisible(false)
        if let p = hubProcess, p.isRunning {
            p.terminate()
        }
    }

    func registerSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(accessibilityOptionsChanged(_:)),
                       name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        ws.addObserver(self, selector: #selector(systemWillSleep(_:)),
                       name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(systemDidWake(_:)),
                       name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(systemWillSleep(_:)),
                       name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(systemDidWake(_:)),
                       name: NSWorkspace.screensDidWakeNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc func systemWillSleep(_ note: Notification) {
        isSystemAsleep = true
        stopPollTimer()
    }

    @objc func systemDidWake(_ note: Notification) {
        isSystemAsleep = false
        if PanelSession.renderer { return }
        startPollTimer()
        // 唤醒后稍作缓冲立即补拉最新数据，避免看到休眠前的过期额度
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.ensureHubAsync()
            self?.poll()
        }
    }

    @objc func screenParametersChanged(_ note: Notification) {
        session?.push()
        guard isPanelShown else { return }
        if isPinned {
            clampPanelToVisibleScreen(animated: true)
        } else {
            positionPanelUnderStatusItem(animated: true)
        }
    }

    func startPollTimer() {
        stopPollTimer()
        guard !isSystemAsleep else { return }
        let t = Timer(timeInterval: kPollInterval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        t.tolerance = kPollTolerance
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopPollTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: 原生玻璃容器工厂
    func makeGlassContainer(frame: NSRect, cornerRadius: CGFloat, child: NSView) -> (NSView, Bool) {
        let useHud = ProcessInfo.processInfo.environment["QUOTA_GLASS"] == "hud"
        if #available(macOS 26.0, *), !useHud {
            // 玻璃本身的圆角不会裁掉合成时落在四角的阴影。由外层统一裁切，保留窗口投影。
            let clipView = NSView(frame: frame)
            clipView.wantsLayer = true
            clipView.layer?.cornerRadius = cornerRadius
            clipView.layer?.masksToBounds = true
            let glass = NSGlassEffectView(frame: clipView.bounds)
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            glass.tintColor = nil
            if #available(macOS 27.0, *) { glass.effectIsInteractive = false }
            let container = NSView(frame: glass.bounds)
            container.autoresizingMask = [.width, .height]
            child.frame = container.bounds
            child.autoresizingMask = [.width, .height]
            container.addSubview(child)
            glass.contentView = container
            glass.autoresizingMask = [.width, .height]
            clipView.addSubview(glass)
            return (clipView, true)
        } else {
            let fx = NSVisualEffectView(frame: frame)
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.isEmphasized = false
            fx.wantsLayer = true
            fx.layer?.cornerRadius = cornerRadius
            fx.layer?.masksToBounds = true
            let container = NSView(frame: fx.bounds)
            container.autoresizingMask = [.width, .height]
            child.frame = container.bounds
            child.autoresizingMask = [.width, .height]
            container.addSubview(child)
            fx.addSubview(container)
            return (fx, false)
        }
    }

    // MARK: 极简玻璃详情弹窗
    func buildPanel() {
        detail = QuotaPanelView(owner: self)
        let initRect = NSRect(x: 0, y: 0, width: kPanelWidth, height: kPanelDefaultHeight)
        panel = PopoverPanel(
            contentRect: initRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel?.isMovableByWindowBackground = isPinned
        panel?.isMovable = isPinned

        let (rootView, _) = makeGlassContainer(frame: initRect, cornerRadius: 16, child: detail)
        panel.contentView = rootView
    }

    func activeScreenForStatusItem() -> NSScreen {
        if !panelAnchor.isEmpty, let s = NSScreen.screens.first(where: {$0.frame.intersects(panelAnchor)}) {return s}
        if let s = statusItem?.button?.window?.screen {
            return s
        }
        if let s = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            return s
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    func targetRectUnderStatusItem(height: CGFloat) -> NSRect {
        let h = max(kPanelMinHeight, min(kPanelMaxHeight, ceil(height)))
        let scr = activeScreenForStatusItem()
        let vf = scr.visibleFrame
        var x = vf.maxX - kPanelWidth - 10
        var y = vf.maxY - h - 6
        let bf = statusItem?.button?.window?.frame ?? panelAnchor
        if !bf.isEmpty {
            x = bf.midX - kPanelWidth / 2
            x = max(vf.minX + 8, min(x, vf.maxX - kPanelWidth - 8))
            y = max(vf.minY + 8, bf.minY - h - 6)
        }
        return NSRect(x: round(x), y: round(y), width: kPanelWidth, height: h)
    }

    func targetRectForPinned(height: CGFloat) -> NSRect {
        let h = max(kPanelMinHeight, min(kPanelMaxHeight, ceil(height)))
        let ud = UserDefaults.standard
        if ud.object(forKey: kDefaultsPinnedOriginX) != nil,
           ud.object(forKey: kDefaultsPinnedOriginY) != nil {
            let savedX = CGFloat(ud.double(forKey: kDefaultsPinnedOriginX))
            let savedTopY = CGFloat(ud.double(forKey: kDefaultsPinnedOriginY))
            // 按顶边记忆位置，避免高度变化时顶边上下漂移
            let raw = NSRect(x: savedX, y: savedTopY - h, width: kPanelWidth, height: h)
            return clampedRect(raw)
        }
        return targetRectUnderStatusItem(height: h)
    }

    func clampedRect(_ rect: NSRect) -> NSRect {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let scr = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? activeScreenForStatusItem()
        let vf = scr.visibleFrame
        let x = max(vf.minX + 8, min(rect.origin.x, vf.maxX - rect.width - 8))
        let y = max(vf.minY + 8, min(rect.origin.y, vf.maxY - rect.height - 6))
        return NSRect(x: round(x), y: round(y), width: rect.width, height: rect.height)
    }

    func clampPanelToVisibleScreen(animated: Bool) {
        let r = clampedRect(panel.frame)
        applyPanelFrame(r, animated: animated)
    }

    func positionPanelUnderStatusItem(height: CGFloat? = nil, animated: Bool = false) {
        if let h = height {
            currentPanelHeight = max(kPanelMinHeight, min(kPanelMaxHeight, ceil(h)))
        }
        let target = isPinned && isPanelShown
            ? clampedRect(NSRect(x: panel.frame.origin.x, y: panel.frame.maxY - currentPanelHeight, width: kPanelWidth, height: currentPanelHeight))
            : targetRectUnderStatusItem(height: currentPanelHeight)
        applyPanelFrame(target, animated: animated)
    }

    func applyPanelFrame(_ target: NSRect, animated: Bool) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion || !panel.isVisible {
            panel.setFrame(target, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel, isPinned, isPanelShown else { return }
        UserDefaults.standard.set(Double(panel.frame.origin.x), forKey: kDefaultsPinnedOriginX)
        UserDefaults.standard.set(Double(panel.frame.maxY), forKey: kDefaultsPinnedOriginY)
    }

    // MARK: 无障碍和内容同步
    @objc func accessibilityOptionsChanged(_ note: Notification) {
        if isPanelShown { updateDetail() }
    }

    func updateDetail() {
        guard let detail else { return }
        detail.offline = isOffline
        detail.refreshing = isRefreshing
        detail.setPinned(isPinned)
        detail.show(latest.map(HUDSnapshot.init))
        if currentPanelHeight != detail.panelHeight {
            currentPanelHeight = detail.panelHeight
            if isPanelShown { positionPanelUnderStatusItem(animated:true) }
        }
    }

    // MARK: 面板事件监听（避免与菜单栏图标点击竞争双闪）
    func installPanelMonitors() {
        removePanelMonitors()
        if !isPinned {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.isPanelShown, !self.isPinned else { return }
                    // 若点击落在菜单栏按钮自身，交由 statusClicked 正常切换，防止双闪重开
                    let pt = NSEvent.mouseLocation
                    if (self.statusItem?.button?.window?.frame ?? self.panelAnchor).contains(pt) {
                        return
                    }
                    self.hidePanel()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isPanelShown else { return event }
            if event.keyCode == 53 { // Esc
                if !self.isPinned {
                    self.hidePanel()
                    return nil
                }
            }
            if event.modifierFlags.contains(.command),
               let ch = event.charactersIgnoringModifiers?.lowercased() {
                if ch == "r" { self.forceRefresh(); return nil }
                if ch == "p" { self.togglePinned(); return nil }
                if ch == "w" { self.hidePanel(); return nil }
                if ch == "q" { self.quit(); return nil }
            }
            return event
        }
    }

    func removePanelMonitors() {
        if let m = globalMouseMonitor {
            NSEvent.removeMonitor(m)
            globalMouseMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }

    // MARK: 可中断流体进出场动效
    func showPanel() {
        if panel == nil { buildPanel() }
        animToken &+= 1
        let myToken = animToken
        updateDetail()
        isPanelShown = true
        detail.setVisible(true)

        let target = isPinned
            ? targetRectForPinned(height: currentPanelHeight)
            : targetRectUnderStatusItem(height: currentPanelHeight)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !panel.isVisible {
            var startFrame = target
            if !reduceMotion && !isPinned {
                startFrame.origin.y += 6
            }
            panel.alphaValue = 0.0
            panel.setFrame(startFrame, display: false)
            panel.orderFrontRegardless()
        } else {
            panel.orderFrontRegardless()
        }

        panel.makeKey()
        panel.makeFirstResponder(nil)
        #if QUOTA_PERF_TEST
        if PanelSession.renderer {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible,
                      self.detail.panelHeight == self.panel.frame.height,
                      let obj = self.latest, !HUDSnapshot(obj).windows.isEmpty else {return}
                self.panel.displayIfNeeded()
                PanelSession.notify(6)
            }
        }
        #endif
        statusItem?.button?.highlight(true)
        installPanelMonitors()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.12 : 0.22
            ctx.timingFunction = reduceMotion
                ? CAMediaTimingFunction(name: .easeOut)
                : CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            panel.animator().alphaValue = 1.0
            panel.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.animToken == myToken else { return }
            self.panel.alphaValue = 1.0
        })
    }

    func hidePanel() {
        guard isPanelShown || panel?.isVisible == true else { return }
        animToken &+= 1
        let myToken = animToken
        isPanelShown = false
        if PanelSession.renderer {PanelSession.notify(1)}
        removePanelMonitors()
        statusItem?.button?.highlight(false)
        detail.setVisible(false)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var endFrame = panel.frame
        if !reduceMotion && !isPinned {
            endFrame.origin.y += 5
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.10 : 0.15
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            ctx.allowsImplicitAnimation = true
            panel.animator().alphaValue = 0.0
            panel.animator().setFrame(endFrame, display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.animToken == myToken else { return }
            self.panel.orderOut(nil)
            if PanelSession.renderer {NSApp.terminate(nil); return}
            self.panel.alphaValue = 1.0
            // 快速重开时复用面板，闲置后释放绘图表面与原生控件。
            DispatchQueue.main.asyncAfter(deadline: .now()+1) { [weak self] in
                guard let self, self.animToken == myToken, !self.isPanelShown else { return }
                self.panel.delegate = nil
                self.panel.contentView = nil
                self.panel.close()
                self.detail = nil
                self.panel = nil
            }
        })
    }

    @objc func togglePinned() {
        if PanelSession.renderer { PanelSession.notify(2); return }
        applyPinned(!isPinned)
        session?.push()
    }

    func applyPinned(_ value: Bool) {
        isPinned = value
        UserDefaults.standard.set(isPinned, forKey: kDefaultsPinnedKey)
        panel?.isMovableByWindowBackground = isPinned
        panel?.isMovable = isPinned
        detail?.setPinned(isPinned)
        if isPanelShown {
            installPanelMonitors()
            if !isPinned {
                positionPanelUnderStatusItem(animated: true)
            } else {
                UserDefaults.standard.set(Double(panel.frame.origin.x), forKey: kDefaultsPinnedOriginX)
                UserDefaults.standard.set(Double(panel.frame.maxY), forKey: kDefaultsPinnedOriginY)
            }
        }
        if !PanelSession.renderer { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    // MARK: 菜单栏（10pt 合规等宽定宽单色模板图 + 告急单色微标）
    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.target = self
            b.action = #selector(statusClicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.imagePosition = .imageOnly
        }
        renderMenuBarImage()
    }

    func fmtPct(_ v: Double?) -> String {
        guard let v else { return "--" }
        let iv = Int(v.rounded())
        return "\(iv)%"
    }

    func isPoolCritical(_ week: Double?, _ h5: Double?) -> Bool {
        if let w = week, w <= 15.0 { return true }
        if let h = h5, h <= 15.0 { return true }
        return false
    }

    func renderMenuBarImage() {
        guard let b = statusItem.button else { return }
        let sources = [
            ("Antigravity", "antigravity_gemini", gWeek, gH5),
            ("Codex", "codex", cWeek, cH5),
        ]
        let available = sources.filter { $0.2 != nil || $0.3 != nil }
        let columns = available.isEmpty ? sources : available
        let labels = textAttributes(10, .medium, 0.76)
        let numbers = textAttributes(10, .semibold, 1)
        let w: CGFloat = 51
        let size = NSSize(width: columns.count == 1 ? w : w * 2 + 7, height: 24)
        var summaries: [String] = []
        var lines: [[(String, String)]] = []
        for (name, id, week, h5) in columns {
            var row: [(String, String)] = []
            if let week { row.append(("周", fmtPct(week))) }
            if let h5 { row.append(("5h", fmtPct(h5))) }
            let state = staleSources.contains(id) ? "（更新失败）" : isPoolCritical(week, h5) ? "（告急）" : ""
            let summary = row.isEmpty ? "暂不可用" : row.map { $0.0 + " " + $0.1 }.joined(separator: " / ")
            summaries.append(name + state + " " + summary)
            if row.isEmpty { row.append(("", "—")) }
            if row.count < 2 { row.append(("", id == "codex" ? "Codex" : "反重力")) }
            lines.append(row)
        }
        let img = NSImage(size: size, flipped: false) { [lines] _ in
            NSColor.black.withAlphaComponent(0.28).setFill()
            if columns.count > 1 { NSRect(x: w + 3, y: 4, width: 1, height: 16).fill() }
            for (i, column) in columns.enumerated() {
                let left = CGFloat(i) * (w + 7)
                if [column.2, column.3].contains(where: { ($0 ?? 100) <= 15 }) {
                    NSColor.black.setFill()
                    NSBezierPath(ovalIn: NSRect(x: left, y: 10.5, width: 3, height: 3)).fill()
                }
                for (line, row) in lines[i].enumerated() {
                    let y: CGFloat = line == 0 ? 11.5 : 0.5
                    let (key, str) = row
                    let val = str as NSString
                    let attrs = key.isEmpty ? labels : numbers
                    let width = ceil(val.size(withAttributes: attrs).width)
                    let x = key.isEmpty ? (w - width) / 2 : w - width
                    (key as NSString).draw(at: NSPoint(x: left + 5, y: y), withAttributes: labels)
                    val.draw(at: NSPoint(x: left + x, y: y), withAttributes: attrs)
                }
            }
            return true
        }
        img.isTemplate = true
        let summary = summaries.joined(separator: " ｜ ")
        img.accessibilityDescription = summary
        b.image = img
        b.title = ""
        b.toolTip = summary
    }

    private func textAttributes(_ size: CGFloat, _ weight: NSFont.Weight, _ alpha: CGFloat) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
         .foregroundColor: NSColor.black.withAlphaComponent(alpha)]
    }

    func makeMenuItem(title: String, action: Selector, key: String, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            sym.isTemplate = true
            item.image = sym
        }
        return item
    }

    func buildContextMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(makeMenuItem(title: "立即刷新额度", action: #selector(forceRefresh), key: "r", symbol: "arrow.clockwise"))
        m.addItem(makeMenuItem(
            title: isPinned ? "取消固定，恢复下拉弹窗" : "固定为可拖拽悬浮窗",
            action: #selector(togglePinned),
            key: "p",
            symbol: isPinned ? "pin.slash" : "pin"
        ))
        m.addItem(.separator())
        m.addItem(makeMenuItem(title: "退出 QuotaHUD", action: #selector(quit), key: "q", symbol: "power"))
        return m
    }

    @objc func statusClicked() {
        if let e = NSApp.currentEvent, e.type == .rightMouseUp {
            statusItem.menu = buildContextMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        if let session { session.finish() }
        else if isPanelShown {hidePanel()}
        else {openDetail()}
    }

    func openDetail() {
        guard session == nil, !isPanelShown else { return }
        if isOffline || latest == nil || !staleSources.isEmpty ||
            (HUDSnapshot.date(latest?["generated_at"])?.timeIntervalSinceNow ?? -.infinity) < -20 {
            poll()
        }
        do {
            let opening = try PanelSession(owner: self)
            session = opening
            statusItem.button?.highlight(true)
            // 从点击菜单栏到弹窗接管之间也要响应外部点击。
            let cancel: () -> Void = { [weak self, weak opening] in
                guard let self, let opening, self.session === opening, !self.isPinned else { return }
                opening.finish()
            }
            let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
            let global = NSEvent.addGlobalMonitorForEvents(matching: events) { _ in cancel() }
            let local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                if event.window !== self?.statusItem.button?.window { cancel() }
                return event
            }
            opening.endOfStartup = {
                if let global { NSEvent.removeMonitor(global) }
                if let local { NSEvent.removeMonitor(local) }
            }
        } catch {
            // 系统拒绝创建子进程时，仍能在当前进程显示同一个原生面板。
            showPanel()
        }
    }

    @objc func forceRefresh() {
        if PanelSession.renderer { PanelSession.notify(3); return }
        guard !isSystemAsleep, !isRefreshing else { return }
        isRefreshing = true
        session?.push()
        if isPanelShown { detail.refreshing = true }
        poll(manual: true)
    }

    @objc func quit() {
        if PanelSession.renderer {PanelSession.notify(5);return}
        NSApp.terminate(nil)
    }

    // 缓存按软件分开。网络错误或服务重启时保留上次布局，成功的单窗响应可以撤销双窗。
    func accept(_ obj: [String: Any]) -> Bool {
        guard let providers = obj["providers"] as? [[String: Any]] else { return false }
        guard providers.contains(where: { ["codex", "antigravity_gemini"].contains($0["id"] as? String ?? "") }) else { return false }
        var cards: [[String: Any]] = []
        var stale = Set<String>()
        for id in ["antigravity_gemini", "codex"] {
            var next = providers.first(where: { $0["id"] as? String == id })
                ?? ["id": id, "status": "error", "stale": true]
            if next["stale"] as? Bool == true || ["loading", "error"].contains(next["status"] as? String ?? "") {
                if let prev = (latest?["providers"] as? [[String: Any]])?.first(where: { $0["id"] as? String == id }),
                   let windows = prev["windows"] as? [[String: Any]], !windows.isEmpty {
                    next["windows"] = windows
                    next["stale"] = true
                    next["updated_at"] = prev["updated_at"]
                }
            }
            if next["stale"] as? Bool == true { stale.insert(id) }
            cards.append(next)
        }
        var updated = obj
        updated["providers"] = cards
        let pair = HUDSnapshot(updated)
        let values = pair.cards.flatMap { card in ["week", "h5"].map { kind in
            card.windows.first { $0.kind == kind }?.remaining
        }}
        if values != [gWeek, gH5, cWeek, cH5] || staleSources != stale {
            (gWeek, gH5, cWeek, cH5) = (values[0], values[1], values[2], values[3])
            staleSources = stale
            renderMenuBarImage()
        }
        latest = updated
        return true
    }

    // MARK: 数据轮询
    private var requestID: UInt64 = 0
    private var polling = false
    func poll(manual: Bool = false) {
        if isSystemAsleep || (polling && !manual) { return }
        polling = true
        requestID &+= 1
        let id = requestID
        var req = URLRequest(url: manual ? kRefreshURL : kAPIURL)
        if manual { req.httpMethod = "POST" }
        req.timeoutInterval = manual ? 25 : (latest == nil ? 10 : 6)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            let result = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self, self.requestID == id else { return }
                self.isRefreshing = false
                self.polling = false
                guard err == nil, (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = result, self.accept(obj) else {
                    self.isOffline = true
                    self.session?.push()
                    if self.isPanelShown { self.updateDetail() }
                    self.ensureHubAsync()
                    return
                }
                self.isOffline = false
                self.session?.push()
                if obj["pending"] as? Bool == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.requestID == id else { return }
                        self.poll()
                    }
                }
                if self.isPanelShown {
                    self.updateDetail()
                    if manual {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                }
            }
        }.resume()
    }

    // MARK: 后台非阻塞健康探测与自动拉起本地采集服务（日志写入 ~/Library/Logs/QuotaHUD）
    func checkHubHealthSync() -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var result = false
        var req = URLRequest(url: kHealthURL)
        req.timeoutInterval = 1.2
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let d = data,
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  (obj["ok"] as? Bool) == true else { return }
            result = obj["service"] as? String == "quota-hud"
        }.resume()
        _ = sem.wait(timeout: .now() + 1.5)
        return result
    }

    func ensureHubAsync() {
        hubQueue.async { [weak self] in
            self?.ensureHubOnBackgroundQueue()
        }
    }

    func ensureHubOnBackgroundQueue() {
        let health = checkHubHealthSync()
        // 只管理由当前进程启动的服务，不向健康检查中返回的 PID 发送信号。
        if health { return }

        if let p = hubProcess, p.isRunning { return }
        if let t = lastHubLaunch, Date().timeIntervalSince(t) < 10 { return }

        let script = (root as NSString).appendingPathComponent("hub/server.py")
        guard FileManager.default.fileExists(atPath: script) else { return }

        let pythons = [
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        guard let py = pythons.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }

        // 日志统一写入 ~/Library/Logs/QuotaHUD/hub.log，不污染 .app 签名包，超 512KB 自动轮转截断
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let logDir = homeDir.appendingPathComponent("Library/Logs/QuotaHUD", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("hub.log")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64, size > kMaxLogBytes {
            try? Data().write(to: logURL)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: py)
        p.arguments = ["-B", script]
        p.currentDirectoryURL = URL(fileURLWithPath: (script as NSString).deletingLastPathComponent)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["QUOTA_HUD_PORT"] = String(kPort)
        env["QUOTA_HUD_HOST"] = kHost
        if env["QUOTA_HUD_HOME"] == nil {
            env["QUOTA_HUD_HOME"] = homeDir.path
        }
        p.environment = env
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            p.standardOutput = fh
            p.standardError = fh
        }
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
            hubProcess = p
            lastHubLaunch = Date()
            // 服务刚拉起后尽快读取首批数据。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.poll()
            }
        } catch {}
    }
}

@main
enum QuotaHUD {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
