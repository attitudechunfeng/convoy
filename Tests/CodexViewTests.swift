import Foundation

// Codex 按原生规则排版（CodexView.swift）

private func row(_ id: String, _ cat: String, done: Bool = true, name: String = "ok", summary: String = "x", took: Int = 0) -> Item {
    var it = Item(id: id, kind: "tool", name: name, summary: summary, done: done, ts: "2026-12-09T03:00:00Z")
    it.cat = cat; it.took = took
    return it
}
private func mark(_ kind: String, _ id: String, took: Int = 0) -> Item { Item(id: id, kind: kind, text: "x", ts: "2026-12-09T03:00:00Z", took: took) }
private func msg(_ kind: String, _ id: String) -> Item { Item(id: id, kind: kind, text: "t\(id)", ts: "2026-12-09T03:00:00Z") }

func testCodexDuration() {
    expectEq(codexDur(0), tr("0秒", "0s"), "不到 1 秒")
    expectEq(codexDur(42_900), tr("42秒", "42s"), "秒向下取整")
    expectEq(codexDur(180_000), tr("3分钟", "3m"), "零秒省掉")
    expectEq(codexDur(185_000), tr("3分钟 5秒", "3m 5s"), "分秒")
    expectEq(codexDur(3_605_000), tr("1小时 5秒", "1h 5s"), "零分钟省掉")
}

func testCodexSummaryOrderAndWording() {
    // 固定顺序：编辑在读取前，读取在命令前；不带数字
    let s = codexSummary([row("1", "cmd"), row("2", "read"), row("3", "edit", name: "/a"), row("4", "edit", name: "/b")])
    expectEq(s, tr("编辑了文件读取文件运行了命令", "Edited files, read files, ran a command"), "组名的顺序和说法")
    expectEq(codexSummary([row("1", "search"), row("2", "list")]), tr("已读取文件", "Read files"), "搜索、列文件都算读取文件")
    expectEq(codexSummary([row("1", "edit", name: "/a")]), tr("编辑了一个文件", "Edited a file"), "一个文件")
}

func testCodexFoldsOnlyWithFinalAnswer() {
    // 有最终回复：折成「用时」
    let done = codexLayout([mark("turnstart", "s1"), msg("user", "u1"), msg("note", "n1"), row("c1", "cmd"), row("c2", "read"),
                            msg("assistant", "a1"), mark("turnend", "e1", took: 185_000)], running: false)
    expectEq(done.map(\.kind), ["user", "fold", "assistant", "turnend"], "用户、折叠、回复、轮末卡片")
    expectEq(done[1].summary, tr("用时 3分钟 5秒", "Worked for 3m 5s"), "用时取 task_complete")
    expectEq(done[1].kids?.map(\.kind) ?? [], ["note", "tgroup"], "说明是正文，工具合成一组")
    // 被打断：摊开，顶上一行「活动」
    let cut = codexLayout([mark("turnstart", "s1"), msg("user", "u1"), row("c1", "cmd"), row("c2", "cmd"), mark("turnabort", "x1")], running: false)
    expectEq(cut.last?.name ?? "", "inline", "被打断的不折叠")
    expectEq(cut.last?.summary ?? "", tr("活动", "Activity"), "顶上写「活动」")
    // 正在跑、还没最终回复：摊开、没有标题
    let live = codexLayout([mark("turnstart", "s1"), msg("user", "u1"), row("c1", "cmd"), row("c2", "cmd", done: false)], running: true)
    expect(live.last?.name == "inline" && live.last?.summary == "", "在跑的一轮摊开")
    expect(live.last?.kids?.first?.done == false, "在跑的组还没完成")
}

func testCodexSingleRowAndFailedCommand() {
    // 一组只有一条命令：单独一行「已运行 …」；组里失败的命令写「命令执行失败（…）」
    let one = codexLayout([mark("turnstart", "s"), msg("user", "u"), row("c", "cmd", summary: "ls", took: 2_000), msg("assistant", "a")], running: false)
    expectEq(one[1].kids?.first?.summary ?? "", tr("已在 2秒 内运行 ls", "Ran ls in 2s"), "单独一行带耗时")
    let two = codexLayout([mark("turnstart", "s"), msg("user", "u"), row("c1", "cmd", name: "fail", summary: "false"), row("c2", "cmd", summary: "ls"),
                           msg("assistant", "a")], running: false)
    expectEq(two[1].kids?.first?.kids?.first?.summary ?? "", tr("命令执行失败（false）", "Command failed (false)"), "失败的命令")
    // parsed_cmd 的一项 → 一行
    let r = codexCmdRow(id: "e:0", act: ["type": "search", "query": "foo", "path": "src"], full: "rg foo src", output: "", status: "completed", exit: 0, ms: 0, ts: "")
    expectEq(r.summary, tr("已在 src 中搜索“foo”", "Searched for foo in src"), "搜索的说法")
    let c = codexCmdRow(id: "e:1", act: ["type": "unknown", "cmd": "make"], full: "make", output: "", status: "failed", exit: 2, ms: 0, ts: "")
    expectEq(c.text, tr("退出码 2", "Exit code 2"), "命令展开后底部写退出码")
}

// Codex 回复去掉 :: 指令行时，空行和代码块要原样留着
func testCodexStripDirectives() {
    let table = "| a | b |\n|---|---|\n| 1 | 2 |\n\n**结论。** 表格后面的一段\n\n::git-stage{cwd=\"/x\"}"
    expectEq(codexStripDirectives(table), "| a | b |\n|---|---|\n| 1 | 2 |\n\n**结论。** 表格后面的一段", "表格后的空行留着，指令行去掉")
    expectEq(codexStripDirectives("第一段\n\n第二段"), "第一段\n\n第二段", "段落之间的空行")
    let code = "```cpp\nint a;\n\n::std::move(a);\n```\n::archive{}"
    expectEq(codexStripDirectives(code), "```cpp\nint a;\n\n::std::move(a);\n```", "代码块里的空行和 :: 行不动")
    expectEq(codexStripDirectives("::browser-complete{}"), "", "只有指令就是空的")
}

// 发消息用的 codex 命令行：新版在 codex-cli/CodexCLI.app 里，旧版直接是 Resources/codex，都没有就是 nil
func testCodexCLI() {
    let root = NSTemporaryDirectory() + "convoy-cli-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: root) }
    let app = root + "/Codex.app"
    expect(codexCLI(app) == nil, "没有命令行")
    let old = app + "/Contents/Resources/codex"
    try? FileManager.default.createDirectory(atPath: app + "/Contents/Resources", withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: old, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    expectEq(codexCLI(app) ?? "", old, "旧版的位置")
    let new = app + "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
    try? FileManager.default.createDirectory(atPath: (new as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: new, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    expectEq(codexCLI(app) ?? "", new, "新版优先")
}

// 跑命令行：退出码、输出（含错误输出）、超时停掉
func testRunTool() {
    let ok = try? runTool("/bin/sh", ["-c", "echo hi; echo err >&2"])
    expectEq(ok?.status ?? -1, 0, "退出码")
    expect(ok?.out.contains("hi") == true && ok?.out.contains("err") == true, "标准输出和错误输出都收到")
    expectEq((try? runTool("/bin/sh", ["-c", "exit 3"]))?.status ?? -1, 3, "失败的退出码")
    let t0 = Date()
    let slow = try? runTool("/bin/sleep", ["5"], timeout: 0.5)
    expect(slow?.status != 0 && Date().timeIntervalSince(t0) < 3, "超时就停掉")
}

// 交给 Codex 队列的消息先摆占位，记录里出现同一条后由它接替
func testEchoMatches() {
    let at = ISO8601DateFormatter().date(from: "2026-12-10T04:42:08Z")!
    let real = Item(id: "u1", kind: "user", text: "在测试一下", ts: "2026-12-10T04:42:11.398Z")
    expect(echoMatches(real, "在测试一下", at), "几秒后写进记录的同一条")
    expect(echoMatches(Item(id: "u2", kind: "user", text: "长消息 开头一样\n后面还有很多", ts: "2026-12-10T04:42:12Z"), "长消息开头一样\n后面还有很多", at), "空白不同也算")
    expect(!echoMatches(Item(id: "u3", kind: "user", text: "在测试一下", ts: "2026-12-10T04:30:00Z"), "在测试一下", at), "更早发过的同样文字不算")
    expect(!echoMatches(Item(id: "a1", kind: "assistant", text: "在测试一下", ts: "2026-12-10T04:42:15Z"), "在测试一下", at), "回复不算")
    expect(!echoMatches(Item(id: "u4", kind: "user", text: "别的话", ts: "2026-12-10T04:42:11Z"), "在测试一下", at), "文字不同不算")
}
