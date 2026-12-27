// 真的去點每個按鈕：第一次打開 → 下載 → 選目的地 → 加中繼點 → 排順序 → 存行程 → 關掉重開 → 導航 → 結束
import XCTest

final class Taps: XCTestCase {
    let app = XCUIApplication()
    let out = ProcessInfo.processInfo.environment["NT_OUT"] ?? "/tmp/ui"
    var bad = 0, shots = 0

    override class func setUp() {      // 導航畫面一直在更新，測試工具每一步都會等它「靜下來」最多 60 秒 → 不等，改用自己寫的等待
        guard let c = objc_getClass("XCUIApplicationProcess") as? AnyClass else { return }
        let one: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }, two: @convention(block) (AnyObject, Bool, Bool) -> Void = { _, _, _ in }
        if let m = class_getInstanceMethod(c, NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:")) { method_setImplementation(m, imp_implementationWithBlock(one)) }
        if let m = class_getInstanceMethod(c, NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:isPreEvent:")) { method_setImplementation(m, imp_implementationWithBlock(two)) }
    }
    override func setUp() { continueAfterFailure = true }
    func say(_ s: String) {
        let l = "T| \(s)\n"
        print(l, terminator: "")
        if let h = FileHandle(forWritingAtPath: out + "/log.txt") { h.seekToEndOfFile(); h.write(l.data(using: .utf8)!); try? h.close() }
    }
    func shot(_ n: String) {
        shots += 1
        try? app.screenshot().image.jpegData(compressionQuality: 0.5)?.write(to: URL(fileURLWithPath: out + String(format: "/%02d%@.jpg", shots, n)))
    }
    func check(_ ok: Bool, _ s: String) {
        say("\(ok ? "◯" : "✗") \(s)"); calm()
        if ok { return }
        bad += 1
        shot("x")
        func labels(_ q: XCUIElementQuery) -> String { q.allElementsBoundByIndex.prefix(40).map { "[" + $0.label.prefix(40) + "]" }.joined() }
        say("　按鈕：\(labels(app.buttons))"); say("　文字：\(labels(app.staticTexts))")
    }
    func has(_ s: String, _ t: Double = 15) -> Bool {
        let p = NSPredicate(format: "label BEGINSWITH %@", s), t0 = Date()
        repeat {
            calm()
            if app.staticTexts.matching(p).firstMatch.exists || app.buttons.matching(p).firstMatch.exists { return true }
            usleep(500_000)
        } while -t0.timeIntervalSinceNow < t
        return false
    }
    var stuck = 0.0
    /// 等 App 的畫面有反應再繼續；卡很久會記下來
    func calm() {
        let t0 = Date(); var quiet = 0
        while -t0.timeIntervalSinceNow < 240 {
            let m = (try? FileManager.default.attributesOfItem(atPath: out + "/beat"))?[.modificationDate] as? Date
            if let m, -m.timeIntervalSinceNow < 1.5 { quiet += 1; if quiet >= 2 { break } } else { quiet = 0 }
            usleep(500_000)
        }
        let d = -t0.timeIntervalSinceNow
        if d > 6 { stuck = max(stuck, d); say(String(format: "　畫面卡了 %.0f 秒", d)) }
    }
    func button(_ s: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", s)).firstMatch }
    @discardableResult func tap(_ s: String, _ e: XCUIElement? = nil, wait: Double = 20) -> Bool {
        calm()
        let b = e ?? button(s)
        guard b.waitForExistence(timeout: wait) else { check(false, "找不到「\(s)」"); return false }
        usleep(700_000)
        if b.isHittable { b.tap() } else { b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); say("　「\(s)」被擋住，改點座標") }
        say("◯ 點「\(s)」")
        return true
    }
    /// 搜尋頁：打字、選第一筆開頭是 want 的
    func search(_ q: String, _ want: String) {
        calm(); let f = app.textFields.firstMatch
        guard f.waitForExistence(timeout: 15) else { check(false, "搜尋頁沒有輸入框"); return }
        sleep(1); f.tap(); sleep(1); f.typeText(q)
        sleep(4); calm()
        if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); calm() }      // 模擬器鍵盤第一次會跳教學
        let r = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", want, "公")).firstMatch   // 有距離的才是地點，不是建議字
        guard r.waitForExistence(timeout: 25) else { check(false, "搜「\(q)」沒有「\(want)」"); return }
        sleep(2); shot("搜尋"); say("◯ 搜「\(q)」：\(r.label.prefix(60))")
        r.tap(); sleep(3); calm()
    }
    func start(_ extra: [String: String] = [:]) {
        app.launchArguments = ["-AppleLanguages", "(zh-Hant-TW)", "-AppleLocale", "zh_TW"]
        app.launchEnvironment = ["NT_FAKE": "1", "NT_OUT": out].merging(extra) { $1 }
        app.launch()
    }

    func allow() {
        let a = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard a.waitForExistence(timeout: 6) else { return }
        let b = a.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "期間", "While Using")).firstMatch
        say("系統問：\(a.label.prefix(60))"); if b.exists { b.tap() } else { a.buttons.element(boundBy: 0).tap() }
    }
    /// 出發前提醒：真的網路上剛好有封閉、下雨才會跳出來，照原路出發
    func leave() {
        for _ in 0..<15 {
            if app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "儀表導航中")).firstMatch.exists { return }
            for s in ["照原路出發", "出發"] where app.buttons[s].exists { shot("出發前提醒"); tap(s, app.buttons[s]); return }
            sleep(1)
        }
    }
    func test1Trip() {
        start()
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        sleep(8)
        if has("先下載台灣圖檔", 60) { tap("下載", app.buttons["下載"]) }
        sleep(5); allow(); sleep(60)
        check(button("選目的地").waitForExistence(timeout: 420), "圖檔下載好，進到首頁"); allow(); shot("首頁")
        // 目的地
        tap("選目的地", app.buttons.matching(identifier: "選目的地").allElementsBoundByIndex.last); search("虎尾車站", "虎尾")
        check(has("開始導航", 60), "路線算好"); shot("路線")
        // 中繼點
        tap("加中繼點"); search("大甲鎮瀾宮", "大甲鎮瀾宮"); check(has("再加", 60), "加了第 1 個中繼點")
        tap("再加"); search("後龍車站", "後龍"); sleep(4)
        tap("再加"); search("通霄車站", "通霄"); sleep(4)
        check(app.buttons["刪除中繼點"].firstMatch.exists && app.buttons.matching(identifier: "刪除中繼點").count == 3, "面板列出 3 個中繼點（\(app.buttons.matching(identifier: "刪除中繼點").count)）"); shot("三個中繼點")
        // 排順序：大甲、後龍、通霄 → 後龍、通霄、大甲
        tap("排順序"); sleep(2); shot("排順序前")
        let grips = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS[c] %@ OR label CONTAINS %@", "重新排序", "Reorder", "重新排列"))
        say("　拖曳把手 \(grips.count) 個：\(grips.allElementsBoundByIndex.map(\.label))")
        func order() -> [String] { app.cells.allElementsBoundByIndex.compactMap { c in c.staticTexts.allElementsBoundByIndex.map(\.label).first { !$0.isEmpty && Int($0) == nil } } }
        let o0 = order()
        if grips.count >= 3 { grips.element(boundBy: 0).press(forDuration: 0.6, thenDragTo: grips.element(boundBy: 2)); sleep(2) }
        let o1 = order(); shot("排順序後")
        check(o1.count == o0.count && o1 != o0, "拖曳改順序：\(o0) → \(o1)")
        tap("停靠"); check(button("只經過").waitForExistence(timeout: 5), "停靠改成只經過")
        tap("完成", app.buttons["完成"]); check(has("開始導航", 60), "排好以後路線重新算好"); sleep(3); shot("排好")
        // 存行程
        tap("存成行程"); let a = app.alerts.firstMatch
        check(a.waitForExistence(timeout: 8), "跳出取名字"); a.textFields.firstMatch.tap(); a.textFields.firstMatch.typeText("環島第 1 天"); shot("取名字")
        a.buttons["儲存"].tap(); sleep(2); check(!button("存成行程").exists, "存好以後不再顯示「存成行程」"); shot("存好")
        // 關掉重開
        app.terminate(); try? FileManager.default.removeItem(atPath: out + "/beat"); start(); sleep(6)
        check(button("環島第 1 天").waitForExistence(timeout: 60), "關掉 App 再打開，行程還在"); shot("重開")
        tap("環島第 1 天"); check(button("從頭開始").waitForExistence(timeout: 8), "行程頁"); shot("行程頁")
        tap("從頭開始"); check(has("開始導航", 60), "從行程算好路線")
        check(app.buttons.matching(identifier: "刪除中繼點").count == 3, "行程帶回 3 個中繼點")
        // 導航
        tap("開始導航"); leave(); check(has("儀表導航中", 60), "儀表導航中"); shot("導航")
        tap("跳過"); tap("跳過這個中繼點"); sleep(4); check(has("儀表導航中", 20), "跳過中繼點以後還在導航"); shot("跳過後")
        // 導航中改路線：看一看就回去；再來一次，加一個中繼點
        tap("改路線"); check(button("回到導航").waitForExistence(timeout: 20), "導航中按改路線：回到選路線那頁"); check(button("改走這條").waitForExistence(timeout: 60), "按鈕變成「改走這條」"); shot("改路線")
        tap("回到導航"); check(has("儀表導航中", 30), "沒有改，回到導航")
        tap("改路線"); check(button("再加").waitForExistence(timeout: 60), "帶入剩下的中繼點"); tap("再加"); search("苗栗車站", "苗栗"); check(button("改走這條").waitForExistence(timeout: 60), "加了一個中繼點，路線算好"); shot("改好")
        tap("改走這條"); check(has("儀表導航中", 30), "改走新的路線，儀表還在導航"); sleep(3); shot("改路線後")
        tap("結束導航"); sleep(1); shot("問要不要結束")
        let ends = app.buttons.matching(NSPredicate(format: "label == %@", "結束導航")); tap("確定結束導航", ends.element(boundBy: max(0, ends.count - 1)))
        sleep(8); shot("結束後")
        if button("完成").exists { tap("完成", app.buttons["完成"]) }
        check(button("開始導航").waitForExistence(timeout: 60) || button("選目的地").exists, "結束後回到首頁或路線"); shot("回來")
        // 其他頁
        tap("儀表", app.tabBars.buttons["儀表"]); check(has("已連線", 20), "儀表分頁顯示已連線"); tap("複製這次"); check(button("已複製").waitForExistence(timeout: 3), "紀錄複製好"); shot("儀表頁")
        // 沙灘時鐘頁：裝、換日期排法、換一張、拿掉、再裝（下一段騎到目的地時會自動換）
        tap("沙灘時鐘頁"); check(button("裝進儀表").waitForExistence(timeout: 8), "時鐘頁的設定"); shot("時鐘頁")
        tap("裝進儀表"); check(button("換一張新的").waitForExistence(timeout: 90), "裝進儀表"); shot("裝好時鐘頁")
        let seg = app.segmentedControls.buttons["26 Dec"]
        if seg.waitForExistence(timeout: 5) { seg.tap(); sleep(3); shot("日期換排法"); app.segmentedControls.buttons["12/26"].tap() } else { check(false, "找不到日期的排法") }
        tap("換一張新的"); sleep(3); check(button("換一張新的").waitForExistence(timeout: 60), "換一張新的")
        app.swipeUp(); tap("從儀表拿掉這一頁"); sleep(1); tap("拿掉", app.buttons["拿掉"]); check(button("裝進儀表").waitForExistence(timeout: 30), "從儀表拿掉")
        tap("裝進儀表"); check(button("換一張新的").waitForExistence(timeout: 90), "再裝一次")
        if button("關閉").exists, !button("關閉").isHittable { app.swipeDown(); sleep(1) }      // 已經在最上面時，往下滑會直接把這頁收掉
        if button("關閉").exists { tap("關閉") }; sleep(1); shot("時鐘頁卡片")
        tap("路線", app.tabBars.buttons["路線"]); sleep(1)
        let gear = app.buttons.matching(NSPredicate(format: "identifier CONTAINS %@ OR label CONTAINS %@", "gearshape", "設定")).firstMatch
        tap("齒輪", gear); check(has("NoodoeTest", 5) || has("版本", 5), "設定頁有版本"); shot("設定"); tap("完成", app.buttons["完成"])
        if button("模擬行駛").waitForExistence(timeout: 20) {
            tap("模擬行駛"); check(has("儀表導航中", 60), "模擬行駛：儀表導航中"); tap("4 倍"); sleep(10); tap("暫停"); check(button("繼續").waitForExistence(timeout: 5), "暫停"); shot("模擬")
            tap("結束導航"); sleep(1); let e = app.buttons.matching(NSPredicate(format: "label == %@", "結束導航")); tap("確定結束導航", e.element(boundBy: max(0, e.count - 1))); sleep(8)
        } else { check(false, "結束後沒有路線可以模擬") }
        say("點按鈕：✗ \(bad) 個"); XCTAssertEqual(bad, 0)
    }

    /// 用系統的定位（不是測試塞進去的）騎一小段到目的地，會自己結束
    func test2Ride() {
        start()
        if has("先下載台灣圖檔", 20) { tap("下載", app.buttons["下載"]) }      // 單獨跑這個時還沒下載
        check(button("選目的地").waitForExistence(timeout: 420), "首頁"); allow()
        if app.buttons["清除"].exists { app.buttons["清除"].tap() }
        tap("選目的地", app.buttons.matching(identifier: "選目的地").allElementsBoundByIndex.last); search("輔仁大學", "輔仁大學")
        check(has("開始導航", 60), "路線算好")
        tap("開始導航"); leave(); check(has("儀表導航中", 60), "儀表導航中")
        FileManager.default.createFile(atPath: out + "/go", contents: nil)      // 外面的腳本開始餵定位
        let t = Date()
        // 騎到一半回主畫面（像鎖螢幕放口袋），1 分半後再打開
        sleep(40); say("回主畫面"); XCUIDevice.shared.press(.home); sleep(90); app.activate(); sleep(2)
        check(has("儀表導航中", 30) || has("到了", 1), "在背景 90 秒，回來還在導航"); shot("從背景回來")
        check(has("到了", 900), "自己騎到目的地，跑了 \(Int(-t.timeIntervalSinceNow)) 秒"); shot("到了")
        if has("正在把新里程換到時鐘頁", 20) { say("◯ 到了以後自動換時鐘頁的里程"); shot("換里程") }
        tap("完成", app.buttons["完成"]); check(button("選目的地").waitForExistence(timeout: 30), "回到首頁")
        tap("儀表", app.tabBars.buttons["儀表"]); sleep(12); shot("紀錄")
        say("騎一小段：✗ \(bad) 個"); XCTAssertEqual(bad, 0)
    }
}
