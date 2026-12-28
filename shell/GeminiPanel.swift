import AppKit

// 菜单与弹窗使用同一份双平台快照。后台轮询不创建任何视图或倒计时。
struct HUDSnapshot {
  struct Window {
    let kind: String
    let label: String
    let remaining: Double
    let reset: Date?
    let cap: String?
    let raw: Double?

    init?(_ w: [String: Any]) {
      guard let value = w["remaining_pct"] as? Double, value.isFinite, (0...100).contains(value)
      else { return nil }
      kind = w["kind"] as? String ?? ""
      label = w["label"] as? String ?? (kind == "week" ? "周限额" : "5h 限额")
      remaining = value
      reset = HUDSnapshot.date(w["reset_at"])
      let capped = w["capped_by_week"] as? Bool == true
      cap = capped ? (w["cap_reason"] as? String ?? "受周限额封顶") : nil
      raw = capped ? w["raw_remaining_pct"] as? Double : nil
    }
    var height: CGFloat { reset != nil || raw != nil ? 47 : 29 }
  }

  struct Card {
    let name: String
    let status: String
    let plan: String
    let windows: [Window]
    let stale: Bool
    let note: String
    let stats: [Int]?
    let partial: Bool
    let updated: Date?

    init(_ p: [String: Any], name: String) {
      self.name = name
      stale = p["stale"] as? Bool == true
      updated = HUDSnapshot.date(p["updated_at"])
      status = p["status"] as? String ?? "loading"
      let rawPlan = p["plan"] as? String ?? ""
      plan = ["promax": "Pro Max", "pro": "Pro", "plus": "Plus"][rawPlan.lowercased()] ?? rawPlan
      let parsed = (p["windows"] as? [[String: Any]] ?? []).compactMap(Window.init)
      windows = ["week", "h5"].compactMap { kind in parsed.first { $0.kind == kind } }
      let msg = p["note"] as? String ?? ""
      note = msg.isEmpty ? (status == "loading" ? "正在读取额度…" : "暂无可用额度数据") : msg
      let activity = p["activity"] as? [String: Any]
      if let today = activity?["today_tokens"] as? Int,
        let week = activity?["week_tokens"] as? Int,
        let count = activity?["sessions_7d"] as? Int, today >= 0, week >= today, count >= 0
      {
        stats = [today, week, count]
      } else {
        stats = nil
      }
      partial = activity?["partial"] as? Bool == true
    }
  }

  let cards: [Card]
  // 无可用窗口时保留两边的诊断信息。零额度也是有效窗口。
  var visibleCards: [Card] {
    let available = cards.filter { !$0.windows.isEmpty }
    return available.isEmpty ? cards : available
  }
  let generated: Date?
  var windows: [Window] { cards.flatMap { $0.windows } }
  private static let iso = ISO8601DateFormatter()
  private static let precise: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  static func date(_ value: Any?) -> Date? {
    guard let s = value as? String else { return nil }
    return precise.date(from: s) ?? iso.date(from: s)
  }
  init(_ obj: [String: Any]) {
    let list = obj["providers"] as? [[String: Any]] ?? []
    generated = Self.date(obj["generated_at"])
    cards = [("antigravity_gemini", "Antigravity"), ("codex", "Codex")].map { id, name in
      Card(list.first { $0["id"] as? String == id } ?? [:], name: name)
    }
  }
}

private func ink(_ light: Int, _ dark: Int) -> NSColor {
  let v =
    NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
  return NSColor(
    srgbRed: CGFloat(v >> 16) / 255, green: CGFloat((v >> 8) & 255) / 255,
    blue: CGFloat(v & 255) / 255, alpha: 1)
}

private func textStyle(_ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor)
  -> [NSAttributedString.Key: Any]
{
  [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color]
}

@discardableResult
private func label(
  _ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: NSColor,
  _ weight: NSFont.Weight = .regular, right: Bool = false
) -> CGFloat {
  let attrs = textStyle(size, weight, color)
  let width = ceil((s as NSString).size(withAttributes: attrs).width)
  (s as NSString).draw(at: NSPoint(x: right ? x - width : x, y: y), withAttributes: attrs)
  return width
}

private func pill(
  _ s: String, x: CGFloat, y: CGFloat, color: NSColor, right: Bool = false, limit: CGFloat = 158
) {
  let attrs = textStyle(10, .semibold, color)
  let w = min(limit, ceil((s as NSString).size(withAttributes: attrs).width) + 12)
  let rect = NSRect(x: right ? x - w : x, y: y, width: w, height: 17)
  let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
  color.withAlphaComponent(0.10).setFill()
  path.fill()
  color.withAlphaComponent(0.30).setStroke()
  path.lineWidth = 0.75
  path.stroke()
  (s as NSString).draw(
    with: rect.insetBy(dx: 5, dy: 1.5),
    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
}

private func clockLabel(_ date: Date) -> String {
  let c = Calendar.current
  let day =
    c.isDateInToday(date)
    ? "今天"
    : c.isDateInTomorrow(date)
      ? "明天" : "\(c.component(.month, from:date))月\(c.component(.day, from:date))日"
  return String(
    format: "%@ %02d:%02d 重置", day, c.component(.hour, from: date), c.component(.minute, from: date)
  )
}

private func countdown(_ date: Date) -> String {
  let s = Int(date.timeIntervalSinceNow)
  if s <= 0 { return "即将重置" }
  if s >= 86400 { return "\(s/86400)d \(s/3600%24)h 后重置" }
  if s >= 3600 { return String(format: "%dh %02dm 后重置", s / 3600, s / 60 % 60) }
  return String(format: "%dm %02ds 后重置", s / 60, s % 60)
}

final class QuotaRow: NSView {
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var canBecomeKeyView: Bool { true }
  override var mouseDownCanMoveWindow: Bool { true }
  private var hovered = false
  private(set) var timeText = ""
  private var value: HUDSnapshot.Window!
  private var fromValue = 0.0
  private var started: TimeInterval = 0
  private var animation: Timer?

  override init(frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(true)
    setAccessibilityRole(.progressIndicator)
    setAccessibilityMinValue(0)
    setAccessibilityMaxValue(100)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self,
        userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }

  func configure(_ updated: HUDSnapshot.Window, name: String) {
    let previous = value?.remaining
    value = updated
    setAccessibilityValue(updated.remaining)
    let rawValue = updated.raw.map { String(format: "5h 池原始剩 %.0f%%", $0) }
    let detail = [updated.cap, rawValue, updated.reset.map(clockLabel)].compactMap { $0 }.joined(
      separator: "，")
    setAccessibilityLabel(
      "\(name) \(updated.label) 剩余 \(String(format:"%.1f",updated.remaining))% \(detail)")
    tick()
    needsDisplay = true
    guard let old = previous, old != updated.remaining else { return }
    animation?.invalidate()
    started = 0
    // 隐藏时不启动动画，额度归零时立即清空可用进度。
    guard updated.remaining > 0, window?.isVisible == true,
      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    else { return }
    started = ProcessInfo.processInfo.systemUptime
    fromValue = old
    animation = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] timer in
      guard let self, self.window?.isVisible == true else {
        self?.started = 0
        self?.needsDisplay = true
        timer.invalidate()
        return
      }
      self.setNeedsDisplay(NSRect(x: 0, y: 20, width: self.bounds.width, height: 10))
      if ProcessInfo.processInfo.systemUptime - self.started >= 0.42 { timer.invalidate() }
    }
  }
  func tick() {
    guard let reset = value?.reset else {
      timeText = ""
      return
    }
    let s = (hovered || window?.firstResponder === self) ? clockLabel(reset) : countdown(reset)
    if s != timeText {
      timeText = s
      setNeedsDisplay(NSRect(x: 0, y: 31, width: bounds.width, height: 16))
    }
  }
  override func mouseEntered(with event: NSEvent) {
    hovered = true
    tick()
  }
  override func mouseExited(with event: NSEvent) {
    hovered = false
    tick()
  }
  override func becomeFirstResponder() -> Bool {
    DispatchQueue.main.async { [weak self] in self?.tick() }
    needsDisplay = true
    return true
  }
  override func resignFirstResponder() -> Bool {
    DispatchQueue.main.async { [weak self] in self?.tick() }
    needsDisplay = true
    return true
  }
  override func draw(_ dirtyRect: NSRect) {
    guard let v = value else { return }
    if window?.firstResponder === self {
      NSColor.keyboardFocusIndicatorColor.setStroke()
      let ring = NSBezierPath(
        roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 4, yRadius: 4)
      ring.lineWidth = 1.5
      ring.stroke()
    }
    let w = bounds.width
    let warn = v.remaining <= 35
    let critical = v.remaining <= 15
    let red = ink(0xA3122A, 0xFFA5B1)
    let color = critical ? red : warn ? ink(0x7A4900, 0xFFD482) : NSColor.labelColor
    let name = label(
      v.label, 0, 0, 12, v.kind == "week" ? .labelColor : ink(0x363E50, 0xD5DCEB), .medium)
    if let cap = v.cap { pill(cap, x: name + 6, y: 0, color: red, limit: w - name - 72) }
    let unit = label("%", w, 2, 11, color.withAlphaComponent(0.8), .medium, right: true)
    label(String(format: "%.1f", v.remaining), w - unit - 1, -1, 14, color, .semibold, right: true)
    let track = NSRect(x: 0, y: 21.5, width: w, height: 7)
    let path = NSBezierPath(roundedRect: track, xRadius: 3.5, yRadius: 3.5)
    NSColor.labelColor.withAlphaComponent(
      NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.20 : 0.09
    ).setFill()
    path.fill()
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    func stripes(_ width: CGFloat, _ direction: CGFloat) {
      let lines = NSBezierPath()
      for x in stride(from: CGFloat(0), to: width, by: 6) {
        lines.move(to: NSPoint(x: x, y: track.minY))
        lines.line(to: NSPoint(x: x + direction * 5, y: track.maxY))
      }
      lines.lineWidth = 2
      NSColor.labelColor.withAlphaComponent(0.20).setStroke()
      lines.stroke()
    }
    if let raw = v.raw { stripes(w * min(1, max(0, raw / 100)), 1) }
    let t = min(1, (ProcessInfo.processInfo.systemUptime - started) / 0.42)
    let current = v.remaining + (fromValue - v.remaining) * pow(1 - t, 3)
    if current > 0 {
      let fill = NSRect(x: 0, y: track.minY, width: max(4, min(w, w * current / 100)), height: 7)
      let shape = NSBezierPath(roundedRect: fill, xRadius: 3.5, yRadius: 3.5)
      let a =
        critical
        ? ink(0xC81D3A, 0xE13756) : warn ? ink(0xD47A00, 0xF0A30A) : ink(0x12965B, 0x0EB579)
      let b =
        critical
        ? ink(0xEC4560, 0xFF758B) : warn ? ink(0xF0A30A, 0xFFCD63) : ink(0x14B89B, 0x30D8BA)
      NSGradient(starting: a, ending: b)?.draw(in: shape, angle: 0)
      if warn && NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor {
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        stripes(fill.width, critical ? -1 : 1)
        NSGraphicsContext.restoreGraphicsState()
      }
    }
    NSColor.labelColor.withAlphaComponent(0.23).setFill()
    for mark in [0.15, 0.35] { NSRect(x: w * mark, y: track.minY, width: 1, height: 7).fill() }
    NSGraphicsContext.restoreGraphicsState()
    let muted = ink(0x4A546B, 0xB7C2D6)
    if let raw = v.raw { label(String(format: "5h 池原始剩 %.0f%%", raw), 0, 32, 11, muted) }
    if !timeText.isEmpty { label(timeText, w, 32, 11, muted, right: true) }
  }
}

private func compactCount(_ n: Int) -> String {
  if n >= 100_000_000 { return String(format: "%.2f亿", Double(n) / 100_000_000) }
  if n >= 10_000 { return String(format: "%.1f万", Double(n) / 10_000) }
  return String(n)
}

private final class PlatformCard: NSView {
  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { true }
  private var data: HUDSnapshot.Card!
  private var rows: [QuotaRow] = []
  private let title = NSTextField(labelWithString: "")
  private let note = NSTextField(labelWithString: "")
  private var values: [NSTextField] = []
  private var metricY: CGFloat = 0
  private let names = ["今日 Token", "近7天 Token", "7天会话"]

  override init(frame: NSRect) {
    super.init(frame: frame)
    title.font = .systemFont(ofSize: 13.5, weight: .semibold)
    title.frame = NSRect(x: 26, y: 11, width: 165, height: 20)
    note.font = .systemFont(ofSize: 11.5)
    note.textColor = .secondaryLabelColor
    addSubview(title)
    addSubview(note)
    for _ in names {
      let f = NSTextField(labelWithString: "")
      f.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
      addSubview(f)
      values.append(f)
    }
  }
  required init?(coder: NSCoder) { nil }

  func update(_ card: HUDSnapshot.Card) {
    data = card
    title.stringValue = card.name
    let status =
      card.stale ? "更新失败" : card.status == "critical" ? "告急" : card.status == "warning" ? "偏紧" : ""
    title.setAccessibilityLabel(
      [card.name, card.plan, status].filter { !$0.isEmpty }.joined(separator: "，"))
    while rows.count > card.windows.count { rows.removeLast().removeFromSuperview() }
    var y: CGFloat = 39
    for (idx, item) in card.windows.enumerated() {
      if idx == rows.count {
        let row = QuotaRow(frame: .zero)
        addSubview(row)
        rows.append(row)
      }
      rows[idx].frame = NSRect(x: 13, y: y, width: 294, height: item.height)
      rows[idx].configure(item, name: card.name)
      y += item.height + 9
    }
    note.isHidden = !rows.isEmpty
    if rows.isEmpty {
      note.stringValue = card.note
      note.frame = NSRect(x: 13, y: y, width: 294, height: 19)
      y += 29
    }
    metricY = y
    let show = card.stats != nil
    for (i, v) in values.enumerated() {
      v.isHidden = !show
      if let stats = card.stats {
        let exact = String(stats[i])
        v.stringValue = i == 2 ? exact : compactCount(stats[i])
        let tip = (card.partial ? "仅含已读取记录 · " : "") + names[i] + " " + exact + (i == 2 ? " 次" : "（含缓存读取）")
        v.toolTip = tip
        v.setAccessibilityLabel(tip)
        v.frame = NSRect(x: 13 + CGFloat(i) * 103, y: y + 23, width: 94, height: 19)
      }
    }
    setFrameSize(NSSize(width: 320, height: y + (show ? 50 : 1)))
    needsDisplay = true
  }
  func tick() { rows.forEach { $0.tick() } }

  override func draw(_ dirtyRect: NSRect) {
    guard let card = data else { return }
    let ws = NSWorkspace.shared
    let contrast = ws.accessibilityDisplayShouldIncreaseContrast
    let opaque = contrast || ws.accessibilityDisplayShouldReduceTransparency
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
    ink(0xFFFFFF, 0x12151C).withAlphaComponent(opaque ? 1 : 0.87).setFill()
    path.fill()
    NSColor.labelColor.withAlphaComponent(contrast ? 0.57 : 0.1).setStroke()
    path.stroke()
    let green = ink(0x12965B, 0x32D68B)
    let badge: (String, NSColor)
    if card.stale {
      badge = ("更新失败", .systemRed)
    } else {
      switch card.status {
      case "ok": badge = ("✓ 充裕", green)
      case "warning": badge = ("▲ 偏紧", ink(0x975000, 0xFFBF5C))
      case "critical": badge = ("! 告急", .systemRed)
      case "loading": badge = ("读取中", .secondaryLabelColor)
      default: badge = ("暂无额度", .secondaryLabelColor)
      }
    }
    badge.1.setFill()
    NSBezierPath(ovalIn: NSRect(x: 13, y: 17, width: 7, height: 7)).fill()
    if card.status != "ok" || card.stale || ws.accessibilityDisplayShouldDifferentiateWithoutColor {
      pill(badge.0, x: 307, y: 12, color: badge.1, right: true, limit: 88)
    } else if !card.plan.isEmpty {
      pill(card.plan, x: 307, y: 12, color: .secondaryLabelColor, right: true, limit: 118)
    }
    if card.stats != nil {
      NSColor.labelColor.withAlphaComponent(contrast ? 0.35 : 0.09).setFill()
      NSRect(x: 13, y: metricY, width: 294, height: 1).fill()
      for (i, n) in names.enumerated() {
        let caption = card.partial ? ["今日（部分）", "近7天（部分）", "会话（部分）"][i] : n
        label(caption, 13 + CGFloat(i) * 103, metricY + 7, 10.5, ink(0x4A546B, 0xB9C5DA), .medium)
      }
    }
  }
}

final class QuotaPanelView: NSView {
  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { true }
  private var snapshot: HUDSnapshot?
  private let cards = [PlatformCard(frame: .zero), PlatformCard(frame: .zero)]
  private var ticker: Timer?
  private let pin = NSButton()
  private let refresh = NSButton()
  private let retry = NSButton()
  private let progress = NSProgressIndicator()
  private let sync = NSTextField(labelWithString: "")
  private(set) var panelHeight: CGFloat = kPanelDefaultHeight
  var offline = false { didSet { updateTime() } }
  var refreshing = false {
    didSet {
      refresh.isHidden = refreshing
      if refreshing { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
      updateTime()
    }
  }

  init(owner: AppDelegate) {
    super.init(frame: NSRect(x: 0, y: 0, width: kPanelWidth, height: kPanelDefaultHeight))
    sync.font = .systemFont(ofSize: 11, weight: .medium)
    sync.textColor = .labelColor
    cards.forEach { addSubview($0) }
    addSubview(sync)
    for (button, symbol, action, tip) in [
      (pin, "pin", #selector(AppDelegate.togglePinned), "固定为可拖拽悬浮窗"),
      (refresh, "arrow.clockwise", #selector(AppDelegate.forceRefresh), "立即刷新额度 (⌘R)"),
    ] {
      button.isBordered = false
      button.bezelStyle = .regularSquare
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
      button.imagePosition = .imageOnly
      button.target = owner
      button.action = action
      button.toolTip = tip
      button.setAccessibilityLabel(tip)
      addSubview(button)
    }
    retry.title = "重新连接"
    retry.bezelStyle = .rounded
    retry.controlSize = .small
    retry.target = owner
    retry.action = #selector(AppDelegate.forceRefresh)
    addSubview(retry)
    progress.style = .spinning
    progress.controlSize = .small
    progress.isDisplayedWhenStopped = false
    addSubview(progress)
  }
  required init?(coder: NSCoder) { nil }
  deinit { ticker?.invalidate() }

  func setPinned(_ yes: Bool) {
    let tip = yes ? "取消固定，恢复下拉弹窗" : "固定为可拖拽悬浮窗"
    pin.image = NSImage(systemSymbolName: yes ? "pin.fill" : "pin", accessibilityDescription: tip)
    pin.contentTintColor = yes ? .controlAccentColor : .labelColor
    pin.toolTip = tip
    pin.setAccessibilityLabel(tip)
  }

  func show(_ value: HUDSnapshot?) {
    snapshot = value
    let model = value ?? HUDSnapshot([:])
    var y: CGFloat = 10
    let visible = model.visibleCards
    for (index, view) in cards.enumerated() {
      view.isHidden = index >= visible.count
      if view.isHidden { continue }
      let card = visible[index]
      view.update(card)
      view.setFrameOrigin(NSPoint(x: 10, y: y))
      y += view.frame.height + 8
    }
    retry.isHidden =
      !offline
      && (!model.windows.isEmpty || value == nil || model.cards.contains { $0.status == "loading" })
    retry.isEnabled = !refreshing
    panelHeight = min(kPanelMaxHeight, y + 34)
    retry.frame = NSRect(x: 158, y: panelHeight - 32, width: 93, height: 24)
    let bottom = panelHeight - 32
    sync.frame = NSRect(x: 23, y: bottom + 5, width: 210, height: 18)
    pin.frame = NSRect(x: 267, y: bottom, width: 28, height: 24)
    refresh.frame = NSRect(x: 299, y: bottom, width: 28, height: 24)
    progress.frame = NSRect(x: 305, y: bottom + 4, width: 16, height: 16)
    window?.recalculateKeyViewLoop()
    updateTime()
    needsDisplay = true
  }
  func setVisible(_ visible: Bool) {
    ticker?.invalidate()
    ticker = nil
    if visible {
      updateTime()
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateTime() }
      timer.tolerance = 0.1
      RunLoop.main.add(timer, forMode: .common)
      ticker = timer
    }
  }
  private func updateTime() {
    cards.filter { !$0.isHidden }.forEach { $0.tick() }
    let text: String
    if refreshing {
      text = "正在更新…"
    } else if offline {
      text = "采集服务离线"
    } else if snapshot?.visibleCards.contains(where: { $0.stale }) == true {
      text = snapshot?.visibleCards.allSatisfy { $0.stale } == true ? "额度更新失败" : "部分额度更新失败"
    } else if let date = snapshot?.visibleCards.compactMap({ $0.updated }).min() {
      let seconds = max(0, Int(Date().timeIntervalSince(date)))
      if seconds < 5 {
        text = "刚刚更新"
      } else if seconds < 60 {
        text = "\(seconds) 秒前更新"
      } else if seconds < 3600 {
        text = "\(seconds/60) 分钟前更新"
      } else {
        text = clockLabel(date).replacingOccurrences(of: "重置", with: "更新")
      }
    } else {
      text = "等待同步"
    }
    if sync.stringValue != text {
      sync.stringValue = text
      sync.textColor = offline ? .systemRed : .labelColor
      setNeedsDisplay(NSRect(x: 12, y: panelHeight - 24, width: 8, height: 9))
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    let ws = NSWorkspace.shared
    let contrast = ws.accessibilityDisplayShouldIncreaseContrast
    let opaque = contrast || ws.accessibilityDisplayShouldReduceTransparency
    let bg = ink(0xFAFBFE, 0x0E1016)
    bg.withAlphaComponent(opaque ? 1 : 0.22).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
    let stale = snapshot?.visibleCards.contains { $0.stale } == true
    (refreshing
      ? NSColor.controlAccentColor : offline || stale ? .systemRed : ink(0x12965B, 0x32D68B))
      .setFill()
    NSBezierPath(ovalIn: NSRect(x: 13, y: panelHeight - 22, width: 5, height: 5)).fill()
  }
}
