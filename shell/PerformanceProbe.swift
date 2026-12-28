#if QUOTA_PERF_TEST
  import AppKit

  // 隔离试验包使用，收起测试结束后按原频率运行，不在采样期间发起额外网络请求。
  func traceTrial(_ str: String) {
    try? FileHandle.standardError.write(contentsOf: Data(("\(Date()) " + str + "\n").utf8))
  }
  extension AppDelegate {
    func runPanelCycle() {
      func after(_ delay: Double, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
      }
      for (i, delay) in [21.0, 25.0, 27.4].enumerated() {
        after(delay) {
          precondition(self.session == nil && !self.isPanelShown)
          guard self.gWeek != nil, self.gH5 != nil else {
            traceTrial("无有效菜单栏数据")
            NSApp.terminate(nil)
            return
          }
          self.openTime = ProcessInfo.processInfo.systemUptime
          self.openDetail()
        }
        after(delay + (i == 2 ? 12.0 : 2.2)) {
          guard self.verifiedPresentations == i + 1 else {
            traceTrial("弹窗未完成呈现，停止计量")
            NSApp.terminate(nil)
            return
          }
          self.session?.finish()
          traceTrial("收起")
        }
      }
    }
  }
#endif
