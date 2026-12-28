// 仅在隔离测试进程内注入额度事件和本地键盘事件。
import AppKit
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let hud = AppDelegate()
let iso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(172800))
func window(_ kind: String, _ percent: Double) -> [String: Any] {
    ["kind":kind,"remaining_pct":percent,"reset_at":iso]
}
func sample(_ list:[[String:Any]], _ stale:Bool=false) -> [String:Any] {
    let stats = ["today_tokens":30000,"week_tokens":130000000,"sessions_7d":3]
    return ["generated_at":iso,"providers":[
        ["id":"antigravity_claude", "status":"critical","windows":[window("week",0)]],
        ["id":"codex","status":stale ? "error":"ok","stale":stale,"activity":stats,"windows":list],
        ["id":"antigravity_gemini","status":"ok","activity":stats,
         "windows":[window("week",51),window("h5",88)]],
    ]]
}
func check(_ yes:Bool,_ msg:String) {
    if !yes {print("失败",msg);exit(2)}
    print("通过",msg)
}
func key(_ s:String, _ code:UInt16, _ cmd:Bool=true) {
    let e=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:cmd ? [.command]:[],
             timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:hud.panel.windowNumber,
             context:nil,characters:s,charactersIgnoringModifiers:s,isARepeat:false,keyCode:code)!
    NSApp.sendEvent(e)
}
@MainActor func pause(_ ms:UInt64) async {try? await Task.sleep(nanoseconds:ms*1_000_000)}
Task { @MainActor in
    hud.buildStatusItem()
    let item=hud.statusItem.button!
    let fixed=item.image!.size
    let probe=QuotaPanelView(owner:hud)
    let blank:[String:Any]=["id":"codex","status":"error","stale":true,"windows":[]]
    let agy:[String:Any]=["id":"antigravity_gemini","status":"ok","windows":[window("week",37)]]
    let codex:[String:Any]=["id":"codex","status":"critical","windows":[window("week",0)]]
    let absent:[String:Any]=["id":"antigravity_gemini","status":"error","stale":true,"windows":[]]
    for (name, providers) in [("Codex",[codex,absent]),("Antigravity",[agy,blank]),("Codex",[codex])] {
        hud.latest=nil
        check(hud.accept(["providers":providers]),"接受单平台 " + name)
        let model=HUDSnapshot(hud.latest!)
        probe.show(model)
        let shown=probe.subviews.filter { !$0.isHidden && String(describing:type(of:$0))=="PlatformCard" }
        check(model.visibleCards.map{$0.name} == [name] && shown.count==1 && shown[0].frame.minY==10 && probe.panelHeight==shown[0].frame.height+52,"仅一张卡片，自动收高 " + name)
        let expected = name=="Codex" ? "Codex（告急） 周 0%" : "Antigravity 周 37%"
        check(item.image!.size.width==51 && item.toolTip==expected,"菜单栏仅一列 " + name)
    }
    check(hud.accept(["providers":[blank,absent]]) && hud.cWeek==0 && hud.staleSources.contains("codex"),"断网不隐藏已有零额度")
    hud.latest=nil
    check(hud.accept(["providers":[blank,absent]]) && item.image!.size==fixed && HUDSnapshot(hud.latest!).visibleCards.count==2,"两端均不可用时显示诊断")
    probe.show(HUDSnapshot(hud.latest!))
    check(probe.subviews.filter { !$0.isHidden && String(describing:type(of:$0))=="PlatformCard" }.count==2,"双卡恢复显示")
    let single=sample([window("week",63)])
    let dual=sample([window("h5",0),window("week",77)])
    check(hud.accept(single) && hud.cWeek == 63 && hud.cH5 == nil && hud.gWeek == 51 && hud.gH5 == 88,"两卡数据不串池")
    check(hud.buildContextMenu().items.map{$0.keyEquivalent} == ["r","p","","q"],"右键操作仅保留刷新、固定和退出")
    hud.showPanel()
    await pause(420)
    let h=hud.panel.frame.height
    check(hud.isPanelShown && h==406 && hud.detail.frame.height==h,"单额度布局和展开动画")
    check(hud.accept(dual) && hud.cH5==0 && hud.cWeek==77 && item.image!.size==fixed,"双额度、零值、固定宽度")
    hud.updateDetail()
    await pause(510)
    check(hud.panel.frame.height==h+56 && hud.detail.frame.height==h+56,"双额度高度切换")
    check(hud.accept(sample([],true)) && hud.cH5==0 && hud.cWeek==77 && hud.staleSources.contains("codex"),"更新失败时保留双额度")
    check(hud.accept(single) && hud.cH5==nil && hud.staleSources.isEmpty && item.image!.size==fixed,"恢复单额度")
    hud.updateDetail()
    await pause(400)
    check(hud.panel.frame.height==h,"收缩至单额度高度")
    let rows=hud.detail.subviews.flatMap{$0.subviews}.compactMap{$0 as? QuotaRow}
    check(HUDSnapshot(single).cards.map { $0.name } == ["Antigravity", "Codex"], "详情仅显示应用名称")
    check(rows.count == 3 && rows[0].accessibilityLabel()?.hasPrefix("Antigravity 周限额") == true && rows[2].accessibilityLabel()?.hasPrefix("Codex 周限额") == true,"读屏标题与行数")
    check(item.toolTip?.hasPrefix("Antigravity 周 ") == true && item.toolTip?.contains("Gemini") == false,"菜单提示与详情标题一致")
    let e=NSEvent.enterExitEvent(with:.mouseEntered,location:.zero,modifierFlags:[],timestamp:0,windowNumber:hud.panel.windowNumber,context:nil,eventNumber:0,trackingNumber:0,userData:nil)!
    hud.panel.makeFirstResponder(nil)
    rows[0].mouseEntered(with:e)
    check(rows[0].timeText.contains(":"),"悬停显示重置时刻")
    rows[0].mouseExited(with:e)
    check(rows[0].timeText.contains("后重置"),"离开恢复倒计时")
    check(hud.panel.makeFirstResponder(rows[2]),"键盘聚焦")
    rows[2].tick()
    check(rows[2].timeText.contains(":"),"聚焦时刻")
    key("p",35)
    check(hud.isPinned && hud.panel.isMovable && hud.panel.isMovableByWindowBackground,"固定允许原生拖动")
    let pos=hud.panel.frame.origin
    hud.panel.setFrameOrigin(NSPoint(x:pos.x-110,y:pos.y-63))
    await pause(250)
    check(hud.targetRectForPinned(height:h).origin==hud.panel.frame.origin,"移动后记忆位置")
    key("\u{1b}",53,false)
    check(hud.isPanelShown,"固定时 Esc 保持")
    key("p",35)
    await pause(340)
    check(!hud.isPinned && !hud.panel.isMovable && hud.panel.frame.origin==pos,"取消固定重新吸附")
    hud.startPollTimer()
    let event=Notification(name:NSWorkspace.willSleepNotification)
    hud.systemWillSleep(event)
    check(hud.timer==nil && hud.isSystemAsleep,"休眠停轮询")
    hud.systemDidWake(event)
    check(hud.timer?.isValid==true && !hud.isSystemAsleep,"唤醒恢复轮询")
    hud.screenParametersChanged(event)
    check(hud.panel.frame==hud.clampedRect(hud.panel.frame) || hud.panel.frame==hud.targetRectUnderStatusItem(height:h),"屏幕变化后仍在可见区域")
    key("\u{1b}",53,false)
    await pause(250)
    check(!hud.isPanelShown && !hud.panel.isVisible,"Esc 收起及动画")
    hud.showPanel()
    await pause(250)
    key("w",13)
    await pause(240)
    check(!hud.panel.isVisible,"快捷键关闭")
    exit(0)
}
DispatchQueue.main.asyncAfter(deadline:.now()+15){exit(9)}
application.run()
