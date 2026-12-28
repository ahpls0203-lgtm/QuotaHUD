import AppKit

// 弹窗和常驻菜单栏复用同一个可执行文件。数据只通过匿名管道传输。
// 由菜单栏独占采集与定时器，弹窗退出后释放图形框架缓存。
final class PanelSession {
  static let renderer = CommandLine.arguments.contains("--render-gemini")
  private let process = Process()
  private let toPanel = Pipe()
  private let actions = Pipe()
  private let writer = DispatchQueue(label: "local.legion.quotahud.panel")
  private weak var owner: AppDelegate?
  private var closed = false
  private var ready = false
  private var presented = false
  var endOfStartup: (() -> Void)?

  private func finishStartup() {
    endOfStartup?()
    endOfStartup = nil
  }

  init(owner: AppDelegate) throws {
    self.owner = owner
    process.executableURL = Bundle.main.executableURL
    process.arguments = ["--render-gemini"]
    process.standardInput = toPanel
    process.standardOutput = actions
    _ = fcntl(toPanel.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    process.terminationHandler = { [weak self] _ in
      DispatchQueue.main.async { self?.finish() }
    }
    try process.run()
    actions.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      if data.isEmpty {
        handle.readabilityHandler = nil
        return
      }
      DispatchQueue.main.async {
        guard let self, let owner = self.owner else { return }
        for byte in data {
          // 同一批消息中可能先收到关闭请求，余下操作必须逐条校验归属。
          guard !self.closed, owner.session === self else { return }
          switch byte {
          case 1: self.finish()
          case 2: owner.togglePinned()
          case 3: owner.forceRefresh()
          case 5: owner.quit()
          case 7:
            // 收到就绪通知才下发首帧，启动期间已撤销的请求不会产生窗口。
            self.ready = true
            self.push()
          case 8:
            self.presented = true
            self.finishStartup()
          #if QUOTA_PERF_TEST
            case 6:
              owner.verifiedPresentations += 1
              traceTrial("原生弹窗提交绘制 \(Int(1000*(ProcessInfo.processInfo.systemUptime-owner.openTime))) ms")
          #endif
          default: break
          }
        }
      }
    }
  }

  func push() {
    guard ready, !closed, let o = owner else { return }
    let frame = o.statusItem.button?.window?.frame ?? .zero
    let state: [String: Any] = [
      "anchor": NSStringFromRect(frame), "pinned": o.isPinned,
      "busy": o.isRefreshing, "offline": o.isOffline,
      "snapshot": o.latest as Any? ?? NSNull(),
    ]
    guard var payload = try? JSONSerialization.data(withJSONObject: state) else { return }
    payload.append(10)
    let packet = payload
    writer.async { [weak self] in
      do { try self?.toPanel.fileHandleForWriting.write(contentsOf: packet) } catch {
        DispatchQueue.main.async { self?.finish() }
      }
    }
  }

  func finish() {
    guard !closed else { return }
    closed = true
    finishStartup()
    if ready && !presented && process.isRunning { process.terminate() }
    actions.fileHandleForReading.readabilityHandler = nil
    if let owner, owner.session === self {
      owner.session = nil
      owner.statusItem.button?.highlight(false)
    }
    let input = toPanel.fileHandleForWriting
    writer.async { try? input.close() }
  }

  static func notify(_ action: UInt8) {
    try? FileHandle.standardOutput.write(contentsOf: Data([action]))
  }

  static func listen(_ app: AppDelegate) {
    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
    notify(7)
    DispatchQueue.global(qos: .userInitiated).async {
      while let line = readLine() {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { continue }
        DispatchQueue.main.async {
          let previous = app.panelAnchor
          app.panelAnchor = NSRectFromString(obj["anchor"] as? String ?? "")
          let pin = obj["pinned"] as? Bool == true
          let changed = app.isPinned != pin
          let didRefresh = app.isRefreshing
          app.isRefreshing = obj["busy"] as? Bool == true
          app.isOffline = obj["offline"] as? Bool == true
          app.latest = obj["snapshot"] as? [String: Any]
          if app.panel == nil {
            app.isPinned = pin
            app.showPanel()
            notify(8)
          } else if app.isPanelShown {
            if changed { app.applyPinned(pin) }
            if !pin && previous != app.panelAnchor { app.positionPanelUnderStatusItem() }
            app.updateDetail()
            if didRefresh && !app.isRefreshing && !app.isOffline {
              NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
          }
        }
      }
      DispatchQueue.main.async {
        if app.isPanelShown { app.hidePanel() } else { NSApp.terminate(nil) }
      }
    }
  }
}
