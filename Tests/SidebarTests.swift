import Foundation

// Claude 侧栏一行的名字：“会话名 + 状态词”（4.16 起写在链接的说明里）

func testClaudeRowParse() {
    let run = claudeRowParse(label: "Antigravity 手机远程连接稳定性 运行中", first: "Antigravity 手机远程连接稳定性")
    expectEq(run?.title ?? "", "Antigravity 手机远程连接稳定性", "运行中的行取出会话名")
    expect(run?.unread == false, "运行中不算未读")
    expect(claudeRowParse(label: "AgentDock开发 未读回复", first: "AgentDock开发")?.unread == true, "未读回复")
    expectEq(claudeRowParse(label: "足球赛后解读视频：巴萨样片 (fork) 从 足球赛后解读视频：巴萨样片 分叉", first: "足球赛后解读视频：巴萨样片 (fork)")?.title ?? "",
             "足球赛后解读视频：巴萨样片 (fork)", "分叉来源不算进会话名")
    expectEq(claudeRowParse(label: "AI发展史", first: "AI发展史")?.title ?? "", "AI发展史", "没有状态词")
    expect(claudeRowParse(label: "在 claude 中新建会话", first: "新建") == nil, "名字不以第一段文字开头的不是会话行")
    // 「A」不能认成「A B」：带状态词时按第一段文字核对
    let ab = claudeRowParse(label: "Gemini 基座更新任务进度 (fork) 运行中", first: "Gemini 基座更新任务进度 (fork)")
    expect(ab?.title != "Gemini 基座更新任务进度", "前缀相同的另一条会话")
}

// Codex 侧栏的会话名：有名字用名字，没有就用第一条消息截到 60 个字
func testCodexDisplayTitle() {
    expectEq(codexDisplayTitle(name: "  清理全双工记忆 ", preview: "很长的第一条消息"), "清理全双工记忆", "有名字用名字")
    expectEq(codexDisplayTitle(name: "", preview: "codex内的credits\n\n如何使用呢"), "codex内的credits 如何使用呢", "空白合成一个空格")
    let long = String(repeating: "一二三四五六七八九十", count: 7)   // 70 个字
    expectEq(codexDisplayTitle(name: "", preview: long), String(long.prefix(59)) + "…", "超过 60 个字截成 59 个字加省略号")
    expectEq(codexDisplayTitle(name: "", preview: String(long.prefix(60))), String(long.prefix(60)), "正好 60 个字不截")
    expectEq(codexDisplayTitle(name: "", preview: String(repeating: "a", count: 58) + " bcd"), String(repeating: "a", count: 58) + "…", "截断处的空格去掉")
    expect(codexDisplayTitle(name: " ", preview: "  ") == nil, "都空就没有")
}
