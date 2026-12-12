import Foundation

// Antigravity 按原生规则排版（AgyView.swift）

private func step(_ i: Int, _ k: AgyStep.K, exec: String = "e1", cat: String = "other", text: String = "", focus: String? = nil,
                  file: String = "", explore: Bool = false, status: String = "DONE", t: Double = 0) -> AgyStep {
    var s = AgyStep(id: "\(i)", index: i)
    s.k = k; s.exec = exec; s.cat = cat; s.text = text; s.focus = focus; s.file = file; s.explore = explore; s.status = status
    s.summary = "s\(i)"
    s.created = Date(timeIntervalSince1970: 1000 + t)
    s.completed = Date(timeIntervalSince1970: 1000 + t + 1)
    return s
}

func testAgyFoldsWorkBetweenOpeningAndReply() {
    let items = agyLayout([
        step(0, .user, exec: "e1", text: "hi"),
        step(1, .text, text: "开头说明"),
        step(2, .tool, explore: true),
        step(3, .tool, cat: "terminal", t: 5),
        step(4, .text, text: "最后的回复", t: 9),
    ], running: false)
    expectEq(items.map(\.kind), ["user", "assistant", "fold", "assistant"], "开头文字、折叠、结尾回复")
    let fold = items[2]
    expectEq(fold.kids?.map(\.kind) ?? [], ["tgroup"], "两步合成一组")
    expectEq(fold.kids?.first?.kids?.count ?? 0, 2, "组里两步")
    expectEq(fold.took, 6000, "用时从折叠里第一步开始到最后一步完成")
    expect(fold.done, "不在跑的折叠是收起的")
}

func testAgySingleCommandAndFocus() {
    // 只有一条命令：不合组，直接列出
    let one = agyLayout([step(1, .tool, cat: "terminal"), step(2, .text, text: "好了")], running: false)
    expectEq(one.first?.kids?.map(\.kind) ?? [], ["tool"], "一条命令不合组")
    // 有 update_focus：组名用它
    let foc = agyLayout([step(1, .hidden, focus: "检查结果"), step(2, .tool), step(3, .tool, cat: "terminal"), step(4, .text, text: "好了")], running: false)
    expectEq(foc.first?.kids?.first?.summary ?? "", "检查结果", "组名是当前重点")
    // 中间的文字把工具分成两组，文字之后重点清掉
    let two = agyLayout([step(1, .hidden, focus: "A"), step(2, .tool), step(3, .tool), step(4, .text, text: "中间"),
                         step(5, .tool, file: "/x/a.swift", explore: true), step(6, .tool, cat: "edit", file: "/x/a.swift"), step(7, .text, text: "完")], running: false)
    let kids = two.first { $0.kind == "fold" }?.kids ?? []
    expectEq(kids.map(\.kind), ["tgroup", "note", "tgroup"], "文字把工具分成两组")
    expectEq(kids.last?.summary ?? "", tr("查看了文件，编辑了文件", "Explored file, edited file"), "没有重点就概括")
}

func testAgyMergesAutoContinuedRuns() {
    // 第一次执行只有工具、没有结尾；第二次接着跑、开头没有新消息：并进同一个折叠
    let items = agyLayout([
        step(0, .user, text: "go"),
        step(1, .tool, exec: "a"), step(2, .tool, exec: "a", cat: "terminal"),
        step(3, .tool, exec: "b", cat: "edit", file: "/x"), step(4, .text, exec: "b", text: "改好了"),
    ], running: false)
    expectEq(items.map(\.kind), ["user", "fold", "assistant"], "接着跑的执行并进上一个折叠")
    // 定时器唤醒（开头有系统消息）：另起一段
    let woke = agyLayout([
        step(1, .tool, exec: "a"), step(2, .tool, exec: "a", cat: "terminal"),
        step(3, .system, exec: "b", text: "5m timer"), step(4, .tool, exec: "b", cat: "terminal"), step(5, .text, exec: "b", text: "查完了"),
    ], running: false)
    expectEq(woke.map(\.kind), ["fold", "notice", "fold", "assistant"], "唤醒消息另起一段")
}

func testAgyLiveFoldStaysOpen() {
    let items = agyLayout([step(0, .user, text: "go"), step(1, .tool), step(2, .tool, cat: "terminal", status: "RUNNING")], running: true)
    let fold = items.last!
    expect(!fold.done, "在跑的折叠展开")
    expect(fold.kids?.first?.done == false, "在跑的组还没完成")
}

func testAgyLogFallbackPairsResults() {
    // 后台定时器只写一行“在跑”，后面那次回复的调用结果不能错位
    let log = [
        #"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-09T03:00:00Z","content":"<USER_REQUEST>go</USER_REQUEST>"}"#,
        #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-09T03:00:01Z","content":"","tool_calls":[{"name":"schedule","args":{"DurationSeconds":300}}]}"#,
        #"{"step_index":3,"type":"GENERIC","status":"RUNNING","created_at":"2026-12-09T03:00:02Z","content":"Tool is running as a background task"}"#,
        #"{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-09T03:00:03Z","content":"","tool_calls":[{"name":"update_focus","args":{"focus":"看结果"}},{"name":"run_command","args":{"CommandLine":"ls","toolSummary":"List files"}}]}"#,
        #"{"step_index":5,"type":"GENERIC","status":"DONE","created_at":"2026-12-09T03:00:04Z","content":"OK"}"#,
        #"{"step_index":6,"type":"GENERIC","status":"DONE","created_at":"2026-12-09T03:00:05Z","content":"a.txt"}"#,
    ].map { Substring($0) }
    let steps = agyStepsFromLog(log)
    let cmd = steps.first { $0.summary == "List files" }
    expectEq(cmd?.output ?? "", "a.txt", "命令配上自己的结果")
    expect(cmd?.final == true, "有结果的命令算完成")
    expectEq(steps.first { $0.focus != nil }?.focus ?? "", "看结果", "update_focus 记下重点")
}

func testAgyTimeParsesMicroseconds() {
    let d = agyTime("2026-12-09T02:38:58.863865Z")
    expect(d != nil, "微秒精度的时间能解析")
    expectEq(Int((d!.timeIntervalSince1970 * 1000).rounded()) % 1000, 864, "小数部分没丢")
}

// agentapi send-message 的回执：取收件会话 id，用来核对发对了会话
func testAgentapiRecipient() {
    let out = "{\n  \"response\": {\n    \"sendMessage\": {\n      \"recipientId\": \"c1529dc5-638c-455c-9083-1eeea930fcfe\",\n      \"content\": \"看现在中间结果\"\n    }\n  }\n}\n"
    expectEq(agentapiRecipient(out) ?? "", "c1529dc5-638c-455c-9083-1eeea930fcfe", "回执里的收件会话")
    expectEq(agentapiRecipient("I1210 log line\n" + out) ?? "", "c1529dc5-638c-455c-9083-1eeea930fcfe", "前面有日志行也能读")
    expect(agentapiRecipient("ok") == nil, "读不出来就是 nil")
}

func testAgyModelLabel() {
    let models = [AgyModel(label: "Gemini 4 Neon (High)", id: "gemini-4-neon-high", model: "MODEL_PLACEHOLDER_M532"),
                  AgyModel(label: "Orchestrator (Neon)", id: "gemini-pro-orchestrator-neon", model: "MODEL_PLACEHOLDER_M537")]
    // 记录里的模型被 agyItems 写成“Gemini 4 Neon High”显示，换回 id 再找界面上的名字
    expectEq(agyRecordModelId("Gemini 4 Neon High"), "gemini-4-neon-high", "记录里的模型名换回 id")
    expectEq(agyModelLabel("c1", recordModel: "Gemini 4 Neon High", models), "Gemini 4 Neon (High)", "按 id 换成界面上的名字")
    expectEq(agyModelLabel("c1", recordModel: "Gemini Pro Orchestrator Neon", models), "Orchestrator (Neon)", "名字和 id 差得远也能对上")
    expectEq(agyModelLabel("c1", recordModel: "Some New Model", models), "Some New Model", "列表里没有就原样显示")
    // 选了还没生效的优先
    agyPendingModel["c1"] = models[1]
    expectEq(agyModelLabel("c1", recordModel: "Gemini 4 Neon High", models), "Orchestrator (Neon)", "待生效的选择优先")
    expectEq(agyModelLabel("c2", recordModel: "Gemini 4 Neon High", models), "Gemini 4 Neon (High)", "别的会话不受影响")
    agyPendingModel["c1"] = nil
}
