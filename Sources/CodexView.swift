import Foundation

// MARK: Codex 会话按原生界面的规则排版
//
// 原生 Codex 桌面版（中文界面）的规则：
// - 一轮 = 用户消息 + 这一轮的工作 + 最终回复（phase final_answer）+「已编辑 N 个文件」卡片；
// - 工作区只有在已经有最终回复、且这一轮没被打断时才折成「用时 3分钟 5秒 ›」，默认收起；
//   正在跑（还没出最终回复）、被打断、没有最终回复的轮次全部摊开，被打断的顶上一行「活动」；
// - 工作区里，过程说明（commentary）是正文；两段说明之间连续的工具调用合成一组，组名按固定顺序拼：
//   集成、加载工具、调用工具、编辑文件、读取文件、命令、搜索网页，都不带数字；一组只有一项时直接显示那一项；
// - 命令按 Codex 自己的拆分（parsed_cmd）每个动作一行：读文件「已读取 x」、搜索、列文件、其余命令显示命令原文；
// - 思考、sleep、update_running_summary 不显示。
// 解析在 Transcript.swift 的 parseCodexItems（每一行先出成平的条目），这里分轮、分组、套文案。

/// 「用时」的时长：秒向下取整，零的单位省掉（3分钟、1小时 5秒），不到 1 秒算 0秒
func codexDur(_ ms: Int) -> String {
    var s = max(0, ms / 1000)
    if s >= 86400 { return tr("\(s / 86400)天", "\(s / 86400)d") }
    let h = s / 3600; s %= 3600
    let m = s / 60; s %= 60
    var parts: [String] = []
    if h > 0 { parts.append(tr("\(h)小时", "\(h)h")) }
    if m > 0 { parts.append(tr("\(m)分钟", "\(m)m")) }
    if s > 0 || parts.isEmpty { parts.append(tr("\(s)秒", "\(s)s")) }
    return parts.joined(separator: " ")
}

/// 单条命令的耗时：不省零（1m 0s），不到 1 秒不写
private func rowDur(_ ms: Int) -> String? {
    guard ms >= 1000 else { return nil }
    let t = ms / 1000, h = t / 3600, m = t % 3600 / 60, s = t % 60
    if h > 0 { return tr("\(h)小时 \(m)分钟 \(s)秒", "\(h)h \(m)m \(s)s") }
    if m > 0 { return tr("\(m)分钟 \(s)秒", "\(m)m \(s)s") }
    return tr("\(s)秒", "\(s)s")
}

private func oneLine(_ s: String, _ n: Int = 500) -> String {
    let l = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    return l.count > n ? String(l.prefix(n - 1)) + "…" : l
}

/// 命令记录里 parsed_cmd 的一项 → 一行。读、搜索、列文件是“查看”，点不开；其余是命令，点开看 $ 命令、输出、结果
func codexCmdRow(id: String, act: [String: Any], full: String, output: String, status: String, exit: Int?, ms: Int, ts: String) -> Item {
    func s(_ k: String) -> String { (act[k] as? String) ?? "" }
    var it = Item(id: id, kind: "tool", ts: ts)
    it.done = status != "inProgress" && status != "in_progress"
    switch s("type") {
    case "read":
        let path = s("path"), name = s("name").isEmpty ? (path as NSString).lastPathComponent : s("name")
        // 读技能说明（…/skills/<id>/SKILL.md）算“加载了工具”
        if path.hasSuffix("SKILL.md"), path.contains("/skills/") {
            let skill = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            it.cat = "skill"; it.verb = tr("已读取", "Read"); it.summary = tr("\(skill)技能", "\(skill) skill")
        } else {
            it.cat = "read"; it.verb = tr("已读取", "Read"); it.summary = name
        }
        it.text = tr("正在读取 \(name)", "Reading \(name)")
    case "search":
        let q = s("query"), p = s("path")
        it.cat = "search"
        it.summary = !q.isEmpty && !p.isEmpty ? tr("已在 \(p) 中搜索“\(q)”", "Searched for \(q) in \(p)")
            : !q.isEmpty ? tr("已对“\(q)”进行搜索", "Searched for \(q)") : tr("已搜索文件", "Searched for files")
        it.text = q.isEmpty ? tr("正在搜索文件", "Searching files") : tr("正在搜索 \(q)", "Searching for \(q)")
    case "list_files":
        let p = s("path")
        it.cat = "list"
        it.summary = p.isEmpty ? tr("已列出的文件", "Listed files") : tr("已列出 \(p) 中的文件", "Listed files in \(p)")
        it.text = p.isEmpty ? tr("正在列出文件", "Listing files") : tr("正在列出 \(p) 文件夹中的文件", "Listing files in \(p) folder")
    default:
        let cmd = s("cmd").isEmpty ? full : s("cmd")
        it.cat = "cmd"
        it.summary = oneLine(cmd)
        it.mono = true
        it.input = "$ " + cmd
        it.output = output.isEmpty ? tr("无输出", "No output") : output
        it.took = ms
        // name 记结果：ok / fail / declined / stopped；text 是展开后底部那一行
        it.name = status == "declined" ? "declined" : status == "interrupted" ? "stopped" : (exit ?? 0) == 0 && status != "failed" ? "ok" : "fail"
        it.text = it.name == "ok" ? tr("成功", "Success") : it.name == "stopped" ? tr("已停止", "Stopped")
            : it.name == "declined" ? "" : tr("退出码 \(exit ?? 1)", "Exit code \(exit ?? 1)")
    }
    return it
}

private let groupable: Set<String> = ["read", "search", "list", "skill", "cmd", "edit", "mcp", "tool", "web"]

/// 合起来的一组的名字：按固定顺序，第一段用开头的说法，后面的用接续的说法；中文之间不加分隔
func codexSummary(_ run: [Item]) -> String {
    var parts: [String] = []
    func lead() -> Bool { parts.isEmpty }
    let apps = run.filter { $0.cat == "mcp" && !$0.name.isEmpty }.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    if !apps.isEmpty {
        parts.append(tr("已使用 \(apps.joined(separator: "和")) 集成",
                        "Used \(apps.count > 1 ? apps.dropLast().joined(separator: ", ") + " and " + apps.last! : apps[0]) \(apps.count == 1 ? "integration" : "integrations")"))
    }
    let skills = run.filter { $0.cat == "skill" }.count
    if skills > 0 { parts.append(skills == 1 ? tr("加载了一个工具", lead() ? "Loaded a tool" : "loaded a tool") : tr("加载了工具", lead() ? "Loaded tools" : "loaded tools")) }
    let called = run.filter { $0.cat == "tool" || ($0.cat == "mcp" && $0.name.isEmpty) }.count
    if called > 0 { parts.append(called == 1 ? tr("调用了一个工具", lead() ? "Called a tool" : "called a tool") : tr("调用了工具", lead() ? "Called tools" : "called tools")) }
    let files = Set(run.filter { $0.cat == "edit" }.map(\.name)).count
    if files > 0 {
        parts.append(files == 1 ? tr("编辑了一个文件", lead() ? "Edited a file" : "edited a file")
                     : tr(lead() ? "编辑了文件" : "编辑了多个文件", lead() ? "Edited files" : "edited files"))
    }
    if run.contains(where: { ["read", "search", "list"].contains($0.cat) }) { parts.append(tr(lead() ? "已读取文件" : "读取文件", lead() ? "Read files" : "read files")) }
    let cmds = run.filter { $0.cat == "cmd" }.count
    if cmds > 0 { parts.append(tr("运行了命令", cmds == 1 ? (lead() ? "Ran a command" : "ran a command") : (lead() ? "Ran commands" : "ran commands"))) }
    if run.contains(where: { $0.cat == "web" }) { parts.append(tr("已搜索网页", lead() ? "Searched the web" : "searched the web")) }
    return parts.isEmpty ? tr("已完成", "Worked") : parts.joined(separator: tr("", ", "))
}

/// 组里的一行：命令成功只写命令本身，失败写「命令执行失败（…）」
private func inGroup(_ it: Item) -> Item {
    guard it.cat == "cmd" else { return it }
    var r = it
    if !it.done { r.summary = tr("正在运行 \(it.summary)", "Running \(it.summary)"); r.mono = nil }
    else if it.name == "fail" { r.summary = tr("命令执行失败（\(it.summary)）", "Command failed (\(it.summary))"); r.mono = nil }
    else if it.name == "declined" { r.summary = tr("已拒绝执行 \(it.summary)", "Declined \(it.summary)"); r.mono = nil }
    else if it.name == "stopped" { r.summary = tr("已停止 \(it.summary)", "Stopped \(it.summary)"); r.mono = nil }
    return r
}

/// 单独一行（一组只有它）：命令写成「已在 2秒 内运行 …」
private func standalone(_ it: Item) -> Item {
    guard it.cat == "cmd", it.done else { return inGroup(it) }
    var r = it
    r.mono = nil
    let c = it.summary, e = rowDur(it.took)
    if it.name == "declined" { r.summary = tr("已拒绝执行 \(c)", "Declined \(c)") }
    else if it.name == "stopped" { r.summary = e.map { tr("运行 \($0) 后停止 \(c)", "Stopped \(c) after \($0)") } ?? tr("已停止 \(c)", "Stopped \(c)") }
    else if c.hasPrefix("date") && !c.contains("|") { r.summary = tr("已检查当前日期和时间", "Checked the current date and time") }
    else { r.summary = e.map { tr("已在 \($0) 内运行 \(c)", "Ran \(c) in \($0)") } ?? tr("已运行 \(c)", "Ran \(c)") }
    return r
}

/// 在跑的那一组：组名换成正在做的那一步
private func liveLabel(_ run: [Item]) -> String {
    guard let cur = run.last(where: { !$0.done }) ?? run.last else { return tr("处理中", "Working") }
    switch cur.cat {
    case "cmd": return tr("正在运行 \(cur.summary)", "Running \(cur.summary)")
    case "read", "search", "list", "skill": return cur.text.isEmpty ? tr("处理中", "Working") : cur.text
    case "edit": return tr("正在编辑 \(cur.summary)", "Editing \(cur.summary)")
    default: return tr("处理中", "Working")
    }
}

private func groups(_ work: [Item], live: Bool) -> [Item] {
    var kids: [Item] = [], run: [Item] = []
    func flush() {
        guard !run.isEmpty else { return }
        if run.count == 1, run[0].done {
            kids.append(standalone(run[0]))
        } else {
            var g = Item(id: "tg-\(run[0].id)", kind: "tgroup", ts: run[0].ts)
            g.done = run.allSatisfy(\.done)
            g.summary = live && !g.done ? liveLabel(run) : codexSummary(run)
            g.kids = run.map(inGroup)
            kids.append(g)
        }
        run = []
    }
    for it in work {
        if it.kind == "tool", groupable.contains(it.cat) { run.append(it); continue }
        flush()
        if it.kind == "tool", it.cat == "image" {
            // 连着看的图合成一行「已查看 3 张图像」
            if let last = kids.last, last.cat == "image" {
                kids[kids.count - 1].took += 1
                let n = kids[kids.count - 1].took
                kids[kids.count - 1].summary = tr("已查看 \(n) 张图像", "Viewed \(n) images")
            } else {
                var r = it; r.took = 1; r.summary = tr("已查看 1 张图像", "Viewed an image")
                kids.append(r)
            }
            continue
        }
        kids.append(it)
    }
    flush()
    return kids
}

/// 正在跑时底部那行：最近一段思考摘要的标题（# 标题或单独一行的粗体），没有就是「正在思考」
private func thinkingTitle(_ items: [Item]) -> String {
    for it in items.reversed() where it.kind == "thinking" {
        for l in it.text.split(separator: "\n").reversed() {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#") { return t.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("**"), t.hasSuffix("**"), t.count > 4 { return String(t.dropFirst(2).dropLast(2)) }
        }
    }
    return tr("正在思考", "Thinking")
}

/// parseCodexItems 出的平条目 → 按轮排好的条目
func codexLayout(_ flat: [Item], running: Bool) -> [Item] {
    // 按 turnstart 切成轮（窗口开头可能是半轮，没有 turnstart）
    var turns: [(start: String, items: [Item])] = [("", [])]
    for it in flat {
        if it.kind == "turnstart" { turns.append((it.ts, [])) } else { turns[turns.count - 1].items.append(it) }
    }
    func isWork(_ it: Item) -> Bool { it.kind == "tool" || it.kind == "note" || it.kind == "compact" }
    var out: [Item] = []
    for (n, t) in turns.enumerated() where !t.items.isEmpty {
        var rest = t.items
        // 开头的用户消息
        while let f = rest.first, f.kind == "user" || f.kind == "worked" { out.append(f); rest.removeFirst() }
        let end = rest.first { $0.kind == "turnend" }
        let aborted = rest.contains { $0.kind == "turnabort" }
        rest.removeAll { $0.kind == "turnend" || $0.kind == "turnabort" }
        let live = running && n == turns.count - 1 && end == nil && !aborted
        // 最终回复：最后一条回复，后面没有别的工作
        var answer: Item?
        if let k = rest.lastIndex(where: { $0.kind == "assistant" }), !rest[(k + 1)...].contains(where: isWork) { answer = rest.remove(at: k) }
        // 没有最终回复就结束了：最后一段说明放在外面，但这一轮不折叠
        var outside: Item?
        if answer == nil, !live, let k = rest.lastIndex(where: { $0.kind == "note" }), !rest[(k + 1)...].contains(where: isWork) {
            let nt = rest.remove(at: k)
            outside = Item(id: nt.id, kind: "assistant", text: nt.text, ts: nt.ts)
        }
        let work = rest.filter { $0.kind != "thinking" }
        if !work.isEmpty || live {
            var f = Item(id: "cx-\((work.first ?? rest.first ?? t.items[0]).id)", kind: "fold", ts: (work.first ?? t.items[0]).ts)
            f.kids = groups(work, live: live)
            f.done = !live
            let onlyCompaction = work.count == 1 && work[0].cat == "compact"
            if answer != nil, !aborted, !onlyCompaction, !work.isEmpty {
                var ms = end?.took ?? 0
                if ms == 0, let a = answer.flatMap({ isoDate($0.ts) }), let s = isoDate(t.start) { ms = Int(a.timeIntervalSince(s) * 1000) }
                f.summary = tr("用时 ", "Worked for ") + codexDur(ms)
                f.took = ms
            } else {
                f.name = "inline"
                if aborted { f.summary = tr("活动", "Activity") }
            }
            if live { f.text = thinkingTitle(rest) }
            out.append(f)
        }
        if let a = answer { out.append(a) }
        if let o = outside { out.append(o) }
        if let e = end { out.append(e) }
    }
    return out
}
