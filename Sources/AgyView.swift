import Foundation

// MARK: Antigravity 会话按原生界面的规则排版
//
// 原生界面（Antigravity 2.x）读本地服务里的完整步骤，规则是：
// - 每次执行（executionId）开头的系统消息和文字露在外面，最后的回复也露在外面；
// - 中间的过程折叠成一行「用时 X」，正在跑的那次展开、不显示这一行；
// - 折叠里，两段文字之间连续的工具步骤合成一组：组名是 update_focus 写的当前重点，没有就概括成
//   「查看了文件，运行了命令，编辑了文件」；只有一条命令、或全是系统消息的不合组，直接列出；
// - update_focus、update_steps 自己不显示，后者变成「计划」卡片；思考过程默认不显示（原生设置里选 Verbose 才显示）；
// - 自动接着跑的下一次执行（没有新的开头消息）并进上一个折叠。
// 数据优先取本地接口（带执行编号、完成时间、服务器给的步骤标题）；Antigravity 没开时退回读记录文件，
// 执行按用户输入和系统消息自己切。两种来源先统一成 AgyStep，再用同一套规则排版。

struct AgyStep {
    enum K { case user, text, tool, system, error, ask, hidden }
    var id: String
    var index: Int
    var exec = ""
    var k: K = .hidden
    var status = "DONE"
    var ts = ""             // 创建时间（ISO）
    var created: Date?
    var completed: Date?
    var text = ""           // user / text：正文；system / error / ask：卡片正文（Markdown）
    var title = ""          // system / error / ask：标题
    var verb = ""           // tool：前缀（原生的英文说法，显示时再翻译）
    var summary = ""        // tool：对象
    var mono = false        // summary 是命令原文
    var input = ""
    var output = ""
    var cat = "other"       // terminal / edit / other
    var file = ""           // 查看、编辑的文件（数文件用）
    var explore = false     // 算进「查看了文件」
    var focus: String?      // update_focus 写的当前重点
    var plan: [PlanItem]?   // update_steps 写的计划
    var add: Int?
    var del: Int?
    var label = ""          // 正在跑时的说法：Running xxx / Reading xxx

    init(id: String, index: Int) { self.id = id; self.index = index }

    var final: Bool { !["RUNNING", "GENERATING", "PENDING", "WAITING", "QUEUED"].contains(status) }
    var visible: Bool { k != .hidden }
}

// MARK: 文案（英文是原生原文）

private let verbZh: [String: String] = [
    "Analyzed": "查看", "Analyzing": "正在查看", "Ran": "运行", "Running": "正在运行", "Run": "运行",
    "Edited": "编辑", "Editing": "正在编辑", "Created": "新建", "Creating": "正在新建", "Deleted": "删除", "Deleting": "正在删除",
    "Searched": "搜索", "Searching": "正在搜索", "Read": "读取", "Reading": "正在读取", "Viewed": "查看", "Listed": "列出",
    "Errored": "出错", "Canceled": "已取消", "Interrupted": "已中断", "Rejected": "已拒绝", "Failed": "失败",
    "Canceled edit to": "取消编辑", "Canceled creation of": "取消新建", "Canceled deletion of": "取消删除",
    "Killing task": "结束任务", "Killed task": "结束任务", "Wait for": "等待", "Semantic searched": "语义搜索", "Timed": "定时",
]
private func verbText(_ v: String) -> String { tr(verbZh[v] ?? v, v) }

/// 原生判断“这只是泛泛的‘运行命令’”的说法：这种说明不如直接显示命令
private func genericCommandPhrase(_ s: String) -> Bool {
    s.trimmingCharacters(in: .whitespaces).isEmpty
        || s.range(of: #"^(running|run|execute|executing)?\s*(a\s*)?(shell\s*|bash\s*|terminal\s*)?command(s)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
}
private func lowerFirst(_ s: String) -> String {
    guard let c = s.first, !(s.count >= 2 && s.prefix(2).allSatisfy(\.isUppercase)) else { return s }
    return c.lowercased() + s.dropFirst()
}
private func firstLine(_ s: String, _ n: Int = 120) -> String {
    let l = s.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
    return l.count > n ? String(l.prefix(n)) + "…" : l
}
/// 命令原文压成一行（原生在一行里显示整条命令，放不下就截断）
private func oneLine(_ s: String, _ n: Int = 300) -> String {
    let l = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    return l.count > n ? String(l.prefix(n)) + "…" : l
}
private func cutField(_ s: String, _ n: Int = 4000) -> String {
    s.count > n ? String(s.prefix(n)) + tr("\n…（已截断）", "\n…(truncated)") : s
}
private func agyPath(_ uri: String) -> String {
    let u = uri.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
    return u.hasPrefix("file://") ? (URL(string: u)?.path ?? String(u.dropFirst(7))) : u
}
private func baseName(_ p: String) -> String { (agyPath(p) as NSString).lastPathComponent }
private func isArtifact(_ p: String) -> Bool { agyPath(p).contains("/.gemini/antigravity/brain/") }

private let isoSec: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
/// 小数秒截到毫秒：页面（Safari 内核）不一定认更多位
private func msTime(_ s: String) -> String {
    guard s.count > 24, s.dropFirst(19).first == ".", s.hasSuffix("Z") else { return s }
    return String(s.prefix(23)) + "Z"
}
/// “2026-12-09T02:38:58.863865Z”：微秒精度，系统的格式化器不认，秒和小数分开解析
func agyTime(_ s: String) -> Date? {
    guard s.count >= 19, let d = isoSec.date(from: String(s.prefix(19)) + "Z") else { return nil }
    let rest = s.dropFirst(19)
    guard rest.first == "." else { return d }
    return d.addingTimeInterval(Double("0." + rest.dropFirst().prefix { $0.isNumber }) ?? 0)
}

// MARK: 本地接口的一步 → AgyStep

private func str(_ d: [String: Any]?, _ k: String) -> String { d?[k] as? String ?? "" }
private func obj(_ d: [String: Any]?, _ k: String) -> [String: Any]? { d?[k] as? [String: Any] }
private func num(_ d: [String: Any]?, _ k: String) -> Int? {
    if let n = d?[k] as? Int { return n }
    if let s = d?[k] as? String { return Int(s) }
    return nil
}
private func prettyJSON(_ v: Any) -> String {
    guard JSONSerialization.isValidJSONObject(v),
          let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]) else { return "" }
    return String(decoding: d, as: UTF8.self)
}

/// 编辑类工具（原生按这些名字算“编辑”）
private let editTools: Set<String> = ["edit_file", "write_file", "write_to_file", "replace_file_content", "multi_replace_file_content", "create_file", "delete_file"]

/// update_steps 的清单：「- [>] 标题」这种 Markdown，或参数里的 steps 数组
private func planFrom(markdown: String, args: [String: Any]) -> [PlanItem]? {
    let marks: [Character: String] = [" ": "pending", ">": "in_progress", "x": "done", "X": "done", "-": "skipped", "!": "failed"]
    var out: [PlanItem] = []
    for l in markdown.split(separator: "\n") {
        guard let m = l.firstMatch(of: #/^\s*[-*]\s+\[([ >xX\-!])\]\s+(.+?)\s*$/#) else { continue }
        out.append(PlanItem(content: String(m.2), status: marks[m.1.first ?? " "] ?? "pending"))
    }
    if out.isEmpty {
        for s in (args["steps"] as? [[String: Any]]) ?? [] {
            let t = (s["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            let st = s["status"] as? String ?? "pending"
            out.append(PlanItem(content: t, status: ["pending", "in_progress", "done", "skipped", "failed"].contains(st) ? st : "pending"))
        }
    }
    return out.isEmpty ? nil : out
}

/// 原生的「说明」：在跑时先用 toolAction，跑完先用 toolSummary
private func e2(_ action: String, _ summary: String, running: Bool) -> String {
    let a = action.trimmingCharacters(in: .whitespacesAndNewlines), s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    return running ? (a.isEmpty ? s : a) : (s.isEmpty ? a : s)
}

/// 服务器给的步骤标题（stepRenderInfo / renderInfo）：前缀 + 各段（文件只留文件名，带行号、增删行数）
private func renderTitle(_ ri: [String: Any]?) -> (prefix: String, text: String, files: [String], add: Int?, del: Int?) {
    var parts: [String] = [], files: [String] = []
    var add: Int?, del: Int?
    for p in (ri?["titleParts"] as? [[String: Any]]) ?? [] {
        if let t = p["text"] as? String, !t.isEmpty { parts.append(t) }
        if let f = obj(p, "file") ?? obj(p, "fileDiff") {
            let uri = str(f, "uri")
            if let ds = obj(f, "diffStats") { add = num(ds, "additions") ?? add; del = num(ds, "deletions") ?? del }
            guard !uri.isEmpty, !files.contains(uri) else { continue }
            files.append(uri)
            var name = baseName(uri)
            if let a = num(f, "startLine"), let b = num(f, "endLine") { name += "#L\(a)-\(b)" }
            parts.append(name)
        }
        if let a = obj(p, "agent"), let t = a["title"] as? String, !t.isEmpty { parts.append(t) }
    }
    let text = parts.isEmpty ? str(ri, "title") : parts.joined(separator: " ")
    return (str(ri, "titlePrefix"), text, files, add, del)
}

/// 卡片正文：服务器给的内容块（Markdown、终端输出）
private func renderBody(_ ri: [String: Any]?) -> (md: String, command: String, output: String) {
    var md: [String] = [], cmd = "", out = ""
    if let m = ri?["markdown"] as? String, !m.isEmpty { md.append(m) }
    for b in (ri?["contentBlocks"] as? [[String: Any]]) ?? [] {
        if let m = b["markdown"] as? String, !m.isEmpty { md.append(m) }
        if let t = obj(b, "terminal") {
            cmd = str(t, "command")
            out = str(t, "output").replacingOccurrences(of: "\r\n", with: "\n")
            if let c = num(t, "exitCode"), c != 0 { out += "\n(exit \(c))" }
        }
    }
    return (md.joined(separator: "\n\n"), cmd, out)
}

func agyStep(_ d: [String: Any], index: Int) -> AgyStep {
    var st = AgyStep(id: "\(index)", index: index)
    let md = obj(d, "metadata")
    st.exec = str(md, "executionId")
    st.status = str(d, "status").replacingOccurrences(of: "CORTEX_STEP_STATUS_", with: "")
    st.ts = msTime(str(md, "createdAt"))
    st.created = agyTime(st.ts)
    st.completed = agyTime(str(obj(d, "taskDetails"), "movedToBackgroundAt")) ?? agyTime(str(md, "completedAt"))
    let call = obj(md, "toolCall")
    let tool = str(call, "name")
    let args = (try? JSONSerialization.jsonObject(with: Data(str(call, "argumentsJson").utf8))) as? [String: Any] ?? [:]
    // 模型给每次调用写的说明在参数里（toolSummary / toolAction），元数据里通常没有
    let summary = str(md, "toolSummary").nonEmptyOr(str(args, "toolSummary"))
    let action = str(md, "toolAction").nonEmptyOr(str(args, "toolAction"))
    let running = !st.final
    let statusPrefix: String? = st.status == "CANCELED" ? "Canceled" : st.status == "INTERRUPTED" ? "Interrupted" : nil

    switch str(d, "type").replacingOccurrences(of: "CORTEX_STEP_TYPE_", with: "") {
    case "USER_INPUT":
        let ui = obj(d, "userInput")
        st.k = .user
        st.text = str(ui, "userResponse")
        if st.text.isEmpty { st.text = ((ui?["items"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n") }
        if let r = st.text.range(of: "<USER_REQUEST>"), let e = st.text.range(of: "</USER_REQUEST>") { st.text = String(st.text[r.upperBound..<e.lowerBound]) }
        st.text = st.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if st.text.isEmpty { st.k = .hidden }

    case "PLANNER_RESPONSE":
        // 出错的那次回复不显示；只有思考没有文字的也不显示（原生默认不显示思考）
        let resp = str(obj(d, "plannerResponse"), "response")
        if st.status != "ERROR", !resp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { st.k = .text; st.text = resp }

    case "ERROR_MESSAGE":
        let em = obj(d, "errorMessage")
        if em?["shouldShowUser"] as? Bool == true {
            let e = obj(em, "error")
            st.k = .error
            st.title = tr("出错了", "Error")
            st.text = str(e, "userErrorMessage").isEmpty ? str(e, "shortError") : str(e, "userErrorMessage")
        }

    case "SYSTEM_MESSAGE":
        // 被清理过的旧系统消息没有内容，原生也不显示
        guard let sm = obj(d, "systemMessage") else { break }
        let ri = obj(sm, "renderInfo"), msg = str(sm, "message"), meta = obj(sm, "metadata")
        let t = renderTitle(ri), body = renderBody(ri)
        let userMd = str(meta, "user_markdown")
        guard !t.text.isEmpty || !msg.isEmpty || !userMd.isEmpty || meta?["auto_proceed_uri"] != nil else { break }
        st.k = .system
        if !t.text.isEmpty { st.title = t.prefix.isEmpty ? t.text : "\(t.prefix) \(t.text)" }
        else if let ev = sm["eventType"] as? String, !ev.isEmpty {
            st.title = ["goal_stop": "Goal Verification", "idle_no_message": "Idle Guard Warning", "fork_notice": "Fork Environment Notice"][ev]
                ?? ev.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        } else {
            let l = msg.split(separator: "\n").first.map(String.init) ?? ""
            st.title = l.isEmpty ? "System Message" : l.count > 60 ? String(l.prefix(57)) + "..." : l
        }
        st.text = !userMd.isEmpty ? userMd : !body.md.isEmpty ? body.md : body.command.isEmpty ? (agyPushedMessages(msg).first ?? msg) : ""
        if !body.command.isEmpty { st.input = body.command; st.output = cutField(body.output) }

    case "RUN_COMMAND":
        let rc = obj(d, "runCommand")
        let cmd = str(rc, "commandLine")
        let say = e2(action, summary, running: running)
        st.k = .tool; st.cat = "terminal"
        st.input = cmd
        st.output = cutField((str(obj(rc, "combinedOutput"), "full").isEmpty ? str(rc, "output") : str(obj(rc, "combinedOutput"), "full")).replacingOccurrences(of: "\r\n", with: "\n"))
        if let c = num(rc, "exitCode"), c != 0 { st.output += "\n(exit \(c))" }
        if st.status == "WAITING" {
            st.verb = "Run"; st.summary = oneLine(cmd) + "?"; st.mono = true
        } else {
            st.verb = rc?["userRejected"] as? Bool == true ? "Rejected" : st.status == "ERROR" ? "Errored" : statusPrefix ?? ""
            if genericCommandPhrase(say) { st.summary = oneLine(cmd.isEmpty ? "terminal" : cmd); st.mono = true } else { st.summary = say }
        }
        st.label = genericCommandPhrase(say) ? tr("正在运行命令", "Running command")
            : (say.lowercased().hasPrefix("running") ? tr("正在运行 ", "Running ") + say.dropFirst(7).trimmingCharacters(in: .whitespaces) : tr("正在运行 ", "Running ") + lowerFirst(say))

    case "VIEW_FILE":
        let vf = obj(d, "viewFile")
        let uri = str(vf, "absolutePathUri")
        st.k = .tool; st.explore = true; st.file = uri
        if agyPath(uri).contains("/.system_generated/tasks/") {
            st.summary = summary.isEmpty ? (running ? "Analyzing Task Log" : "Analyzed Task Log") : summary
        } else {
            st.verb = running ? "Analyzing" : "Analyzed"
            st.summary = baseName(uri)
            if let a = num(vf, "startLine"), let b = num(vf, "endLine") { st.summary += "#L\(a + 1)-\(b + 1)" }
            else if let b = num(vf, "endLine") { st.summary += "#L1-\(b + 1)" }
        }
        st.output = cutField(str(vf, "content"))
        st.label = tr("正在读取 ", "Reading ") + baseName(uri)

    case "CODE_ACTION":
        let ca = obj(d, "codeAction"), spec = obj(ca, "actionSpec"), edit = obj(obj(ca, "actionResult"), "edit")
        let canceled = st.status == "CANCELED"
        if spec?["createFile"] != nil, obj(spec, "createFile")?["overwrite"] as? Bool != true {
            st.verb = running ? "Creating" : canceled ? "Canceled creation of" : "Created"
        } else if spec?["deleteFile"] != nil {
            st.verb = running ? "Deleting" : canceled ? "Canceled deletion of" : "Deleted"
        } else {
            st.verb = running ? "Editing" : canceled ? "Canceled edit to" : "Edited"
        }
        var uri = str(edit, "absoluteUri")
        if uri.isEmpty { uri = str(obj(obj(spec, "createFile"), "path"), "absoluteUri") }
        if uri.isEmpty { uri = str(obj(obj(spec, "command"), "file"), "absoluteUri") }
        if uri.isEmpty { uri = str(obj(obj(spec, "deleteFile"), "path"), "absoluteUri") }
        st.k = .tool; st.cat = "edit"; st.file = uri
        st.summary = uri.isEmpty ? "Unknown file edit" : baseName(uri)
        if let ds = obj(ca, "diffStats") { st.add = num(ds, "additions"); st.del = num(ds, "deletions") }
        let lines = (obj(obj(edit, "diff"), "unifiedDiff")?["lines"] as? [[String: Any]]) ?? []
        st.output = cutField(lines.map { l -> String in
            let t = str(l, "type")
            return (t.hasSuffix("INSERT") ? "+" : t.hasSuffix("DELETE") ? "-" : " ") + str(l, "text")
        }.joined(separator: "\n"))
        st.label = tr("正在编辑 ", "Editing ") + baseName(uri)

    case "LIST_DIRECTORY":
        let ld = obj(d, "listDirectory")
        let uri = str(ld, "directoryPathUri")
        st.k = .tool; st.explore = true; st.file = uri
        st.verb = "Analyzed"; st.summary = baseName(uri)
        st.output = cutField(((ld?["results"] as? [[String: Any]]) ?? []).map { ($0["isDir"] as? Bool == true ? "📁 " : "") + str($0, "name") }.joined(separator: "\n"))
        st.label = tr("正在列出 ", "Listing ") + baseName(uri)

    case "GREP_SEARCH", "FIND":
        let g = obj(d, "grepSearch") ?? obj(d, "find")
        let q = str(g, "query").isEmpty ? str(g, "pattern") : str(g, "query")
        st.k = .tool; st.verb = running ? "Searching" : "Searched"; st.summary = q
        st.label = tr("正在搜索 ", "Searching ") + q

    case "WAIT":
        st.k = .tool; st.verb = "Wait for"
        st.summary = "\(Int(((Double(str(obj(d, "wait"), "durationMs")) ?? 0) / 1000).rounded()))s"

    case "ASK_QUESTION":
        st.k = .ask
        st.title = tr("提了问题", "Asked a question")
        let req = (obj(d, "askQuestion")?["questions"] as? [[String: Any]])
            ?? (((d["completedInteractions"] as? [[String: Any]])?.first.flatMap { obj(obj($0, "request"), "askQuestion") })?["questions"] as? [[String: Any]]) ?? []
        let resp = ((d["completedInteractions"] as? [[String: Any]])?.first.flatMap { obj(obj($0, "response"), "askQuestion") }?["responses"] as? [[String: Any]]) ?? []
        st.text = req.enumerated().map { i, q in
            var s = "**\(str(q, "question"))**"
            if i < resp.count {
                let r = resp[i]
                let picked = ((r["options"] as? [[String: Any]]) ?? []).map { str($0, "text") }
                let write = str(r, "writeInResponse")
                let ans = (picked + (write.isEmpty ? [] : [write])).joined(separator: "；")
                if !ans.isEmpty { s += "\n\n→ " + ans }
            }
            return s
        }.joined(separator: "\n\n")
        if st.text.isEmpty { st.k = .hidden }

    case "CHECKPOINT", "EPHEMERAL_MESSAGE", "COMMAND_STATUS", "SUGGESTED_RESPONSES", "NOTIFY_USER", "TASK_BOUNDARY":
        break

    default:
        // 通用步骤：标题由服务器给（stepRenderInfo），update_focus / update_steps 自己不显示
        let g = obj(d, "generic"), ri = obj(obj(g, "result"), "stepRenderInfo")
        let gargs = obj(g, "args") ?? args
        if tool == "update_focus" {
            let f = str(ri, "title").isEmpty ? str(gargs, "focus") : str(ri, "title")
            if !f.trimmingCharacters(in: .whitespaces).isEmpty { st.focus = f.trimmingCharacters(in: .whitespaces) }
            break
        }
        if tool == "update_steps" { st.plan = planFrom(markdown: str(ri, "markdown"), args: gargs); break }
        if ri?["hidden"] as? Bool == true { break }
        if running, ri == nil, (d["completedInteractions"] as? [Any])?.isEmpty != false { break }
        // 工具本身出错（不是命令失败）的步骤原生不显示，除非它说了要显示
        if d["error"] != nil, ri?["showOnError"] as? Bool != true { break }
        let t = renderTitle(ri), body = renderBody(ri)
        st.k = .tool
        var prefix = t.prefix
        if d["taskDetails"] != nil, prefix == "Running" { prefix = "Ran" }
        st.verb = statusPrefix ?? prefix
        st.summary = t.text.isEmpty ? e2(action, summary, running: running) : t.text
        if st.summary.isEmpty { st.summary = str(obj(d, "taskDetails"), "title") }
        if st.summary.isEmpty { st.summary = tool.isEmpty ? "Generic Tool" : tool }
        st.add = t.add; st.del = t.del
        let agg = str(ri, "aggregationKey")
        let hasDiff = ((ri?["titleParts"] as? [[String: Any]]) ?? []).contains { $0["fileDiff"] != nil }
        st.cat = agg == "edits" || editTools.contains(tool) || hasDiff ? "edit" : (agg == "terminal" || tool == "run_command") ? "terminal" : "other"
        let lower = tool.lowercased()
        st.explore = st.cat == "other" && (agg == "files" || agg == "folders"
            || (!lower.isEmpty && lower != "list_permissions" && !lower.contains("search") && !lower.contains("grep") && !lower.contains("find")
                && ["file", "read", "view", "dir", "list"].contains { lower.contains($0) }))
        st.file = t.files.first ?? str(gargs, "TargetFile").nonEmptyOr(str(gargs, "Path")).nonEmptyOr(str(gargs, "AbsolutePath"))
        if !body.command.isEmpty { st.input = body.command; st.output = cutField(body.output) }
        else {
            st.input = cutField(prettyJSON(gargs))
            st.output = cutField(body.md)
        }
        let say = e2(action, summary, running: true)
        st.label = st.cat == "terminal" ? (genericCommandPhrase(say) ? tr("正在运行命令", "Running command") : tr("正在运行 ", "Running ") + lowerFirst(say))
            : !say.isEmpty ? say
            : st.cat == "edit" ? tr("正在编辑 ", "Editing ") + baseName(st.file)
            : st.explore && !st.file.isEmpty ? tr("正在读取 ", "Reading ") + baseName(st.file)
            : tr("正在浏览", "Exploring")
    }
    return st
}

private extension String {
    func nonEmptyOr(_ s: String) -> String { isEmpty ? s : self }
}

// MARK: 记录文件 → AgyStep（Antigravity 没开时用）

func agyStepsFromLog(_ lines: [Substring]) -> [AgyStep] {
    var out: [AgyStep] = []
    var pending: [Int] = []
    var exec = 0
    for l in lines {
        guard let o = json(l) else { continue }
        let step = Int("\(o["step_index"] ?? "")") ?? (out.last?.index ?? 0) + 1
        let ts = o["created_at"] as? String ?? ""
        let content = o["content"] as? String ?? ""
        var st = AgyStep(id: "\(step)", index: step)
        st.ts = ts; st.created = agyTime(ts)
        st.status = (o["status"] as? String ?? "DONE").replacingOccurrences(of: "CORTEX_STEP_STATUS_", with: "")
        switch o["type"] as? String {
        case "USER_INPUT":
            exec += 1
            var t = content
            if let r = content.range(of: "<USER_REQUEST>"), let e = content.range(of: "</USER_REQUEST>") { t = String(content[r.upperBound..<e.lowerBound]) }
            st.exec = "log\(exec)"; st.k = .user; st.text = t.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(st)
        case "SYSTEM_MESSAGE":
            // 别的会话、定时器或 Convoy 通过接口发来的消息：当系统消息卡片
            exec += 1
            st.exec = "log\(exec)"
            let msgs = agyPushedMessages(content)
            if !msgs.isEmpty {
                st.k = .system
                let l = firstLine(msgs[0], 1000)
                st.title = l.count > 60 ? String(l.prefix(57)) + "..." : l
                st.text = msgs.joined(separator: "\n\n")
            }
            out.append(st)
        case "PLANNER_RESPONSE":
            // 调用的结果紧跟在它那次回复后面；上一次回复还没配上结果的调用（后台任务只写了“在跑”）就不再等了
            pending = []
            st.exec = "log\(exec)"
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { st.k = .text; st.text = content }
            out.append(st)
            for (i, t) in ((o["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
                var c = logTool(t["name"] as? String ?? "tool", t["args"] as? [String: Any] ?? [:], id: "\(step)#tool\(i)", index: step)
                c.exec = st.exec; c.ts = ts; c.created = st.created
                pending.append(out.count)
                out.append(c)
            }
        case "GENERIC":
            // 后台任务（定时器等）只写一行“在跑”，也算它的结果
            guard !pending.isEmpty else { continue }
            let i = pending.removeFirst()
            out[i].output = cutField(content)
            out[i].completed = st.created
        default: break
        }
    }
    // 还没有结果的调用算在跑
    for i in pending where out[i].k == .tool { out[i].status = "RUNNING" }
    return out
}

private func logTool(_ name: String, _ args: [String: Any], id: String, index: Int) -> AgyStep {
    var st = AgyStep(id: id, index: index)
    func a(_ keys: String...) -> String { for k in keys { if let v = args[k] as? String, !v.isEmpty { return v } }; return "" }
    st.k = .tool
    st.input = cutField(prettyJSON(args))
    switch name {
    case "run_command":
        let cmd = a("CommandLine", "command")
        let say = a("toolSummary", "toolAction")
        st.cat = "terminal"; st.input = cmd
        if genericCommandPhrase(say) { st.summary = oneLine(cmd); st.mono = true } else { st.summary = say }
        st.label = tr("正在运行命令", "Running command")
    case "read_file", "view_file", "view_file_outline":
        let p = a("Path", "AbsolutePath", "path", "file_path")
        st.explore = true; st.file = p; st.verb = "Analyzed"; st.summary = baseName(p)
        if let s = args["StartLine"] as? Int, let e = args["EndLine"] as? Int { st.summary += "#L\(s)-\(e)" }
        st.label = tr("正在读取 ", "Reading ") + baseName(p)
    case "list_dir", "list_directory":
        let p = a("DirectoryPath", "Path", "path")
        st.explore = true; st.file = p; st.verb = "Analyzed"; st.summary = baseName(p)
    case _ where editTools.contains(name):
        let p = a("TargetFile", "Path", "AbsolutePath", "path")
        st.cat = "edit"; st.file = p; st.verb = name == "write_file" || name == "write_to_file" || name == "create_file" ? "Created" : name == "delete_file" ? "Deleted" : "Edited"
        st.summary = baseName(p)
        st.label = tr("正在编辑 ", "Editing ") + baseName(p)
    case "update_focus":
        st.k = .hidden; st.focus = a("focus").isEmpty ? nil : a("focus")
    case "update_steps":
        st.k = .hidden; st.plan = planFrom(markdown: "", args: args)
    case "search_web":
        st.verb = "Searched"; st.summary = a("query", "Query")
    case "schedule":
        let s = (args["DurationSeconds"] as? Int) ?? 0
        st.verb = "Timed"
        st.summary = s % 3600 == 0 && s > 0 ? "\(s / 3600)h" : s % 60 == 0 && s > 0 ? "\(s / 60)m" : "\(s)s"
    case "manage_task":
        st.verb = a("Action").lowercased() == "kill" ? "Killed task" : ""; st.summary = a("TaskId").split(separator: "/").last.map(String.init) ?? "manage_task"
    default:
        st.summary = a("toolSummary", "toolAction").isEmpty ? name : a("toolSummary", "toolAction")
    }
    return st
}

// MARK: 排版

/// 一次执行（或并在一起的几次）拆成：开头露在外面的、折进「用时 X」的、结尾露在外面的
func agySplit(_ r: [AgyStep]) -> (fold: Bool, leading: [AgyStep], body: [AgyStep], tail: [AgyStep]) {
    let fold = r.contains { $0.k == .tool }
    var lead: [Int] = []
    for (i, st) in r.enumerated() {
        if st.k == .system || st.k == .text { lead.append(i); continue }
        if st.k == .hidden { continue }
        break
    }
    var tail: [Int] = []
    if fold {
        var j = r.count - 1
        while j >= 0, !lead.contains(j) {
            let k = r[j].k
            if k == .text || k == .error || k == .ask || k == .system { tail.insert(j, at: 0) } else if k != .hidden { break }
            j -= 1
        }
        // 原生：结尾从第一条不是系统消息的开始
        while let f = tail.first, r[f].k == .system { tail.removeFirst() }
    }
    let skip = Set(lead).union(tail)
    return (fold, lead.map { r[$0] }, r.indices.filter { !skip.contains($0) }.map { r[$0] }, tail.map { r[$0] })
}

/// 折叠的用时：每次执行从第一步开始到最后一步完成，加起来
func agyTook(_ steps: [AgyStep]) -> Int {
    var ms = 0.0, i = 0
    while i < steps.count {
        var j = i
        while j + 1 < steps.count, steps[j + 1].exec == steps[i].exec { j += 1 }
        if let a = steps[i].created, let b = steps[j].completed ?? steps[j].created { ms += max(0, b.timeIntervalSince(a)) * 1000 }
        i = j + 1
    }
    return Int(ms)
}

/// 合起来的工具组的概括：「查看了文件，运行了命令，编辑了文件」（原生不带数字）
func agySummary(_ run: [AgyStep]) -> String {
    let tools = run.filter { $0.k == .tool }
    let other = tools.filter { $0.cat == "other" }, term = tools.filter { $0.cat == "terminal" }, edit = tools.filter { $0.cat == "edit" }
    // 数文件：同一个文件算一次；放在对话目录里的算“产物”
    func noun(_ ss: [AgyStep]) -> String {
        var files = 0, arts = 0, seen = Set<String>()
        for s in ss where s.cat == "edit" || s.explore {
            if !s.file.isEmpty { if seen.contains(s.file) { continue }; seen.insert(s.file) }
            if isArtifact(s.file) { arts += 1 } else { files += 1 }
        }
        return files > 0 ? (files + arts == 1 ? "file" : "files") : arts > 0 ? (arts == 1 ? "artifact" : "artifacts") : ""
    }
    var parts: [String] = []
    if !other.isEmpty {
        let n = noun(other)
        parts.append(tr(n.isEmpty ? "查看了内容" : "查看了文件", n.isEmpty ? "Explored" : "Explored \(n)"))
    }
    if !term.isEmpty { parts.append(tr("运行了命令", "\(parts.isEmpty ? "Ran" : "ran") \(term.count == 1 ? "command" : "commands")")) }
    if !edit.isEmpty { parts.append(tr("编辑了文件", "\(parts.isEmpty ? "Edited" : "edited") \(noun(edit))")) }
    return parts.isEmpty ? tr("已完成", "Done") : parts.joined(separator: tr("，", ", "))
}

private func runningLabel(_ run: [AgyStep]) -> String {
    let tools = run.filter { $0.k == .tool }
    let cur = tools.last { !$0.final } ?? tools.last
    return cur.map { $0.label.isEmpty ? tr("正在处理", "Working") : $0.label } ?? tr("正在处理", "Working")
}

private func toolItem(_ st: AgyStep) -> Item {
    var it = Item(id: st.id, kind: "tool", verb: verbText(st.verb), summary: st.summary, input: st.input, output: st.output, done: st.final, ts: st.ts)
    it.cat = st.cat
    if st.mono { it.mono = true }
    it.add = st.add; it.del = st.del
    return it
}

private func topItem(_ st: AgyStep) -> Item {
    switch st.k {
    case .user: return Item(id: st.id, kind: "user", text: st.text, ts: st.ts)
    case .text: return Item(id: st.id, kind: "assistant", text: st.text, ts: st.ts)
    case .tool: return toolItem(st)
    default:
        var it = Item(id: st.id, kind: "notice", text: st.text, name: st.k == .error ? "error" : st.k == .ask ? "ask" : "system",
                      summary: st.title, input: st.input, output: st.output, ts: st.ts)
        it.done = st.final
        return it
    }
}

/// 折叠里面：两段文字之间连续的工具步骤合成一组
private func groups(_ body: [AgyStep], live: Bool) -> [Item] {
    var kids: [Item] = [], run: [AgyStep] = []
    var focus: String?
    func flush() {
        guard !run.isEmpty else { return }
        let tools = run.filter { $0.k == .tool }
        if tools.isEmpty || (tools.count == 1 && tools[0].cat == "terminal") {
            kids += run.map(topItem)
        } else {
            var g = Item(id: "tg-\(run[0].id)", kind: "tgroup", ts: run[0].ts)
            let open = run.contains { !$0.final }
            g.done = !open
            g.summary = focus ?? (open && live ? runningLabel(run) : agySummary(run))
            g.kids = run.map(topItem)
            kids.append(g)
        }
        run = []
    }
    for st in body {
        if let f = st.focus { focus = f }
        switch st.k {
        case .text, .error, .ask:
            flush()
            var it = topItem(st)
            if st.k == .text { it = Item(id: st.id, kind: "note", text: st.text, ts: st.ts) }
            kids.append(it)
            if st.k != .ask { focus = nil }
        case .tool, .system: run.append(st)
        default: break
        }
    }
    flush()
    return kids
}

/// 整个会话（或末尾一段）的步骤 → 页面上的条目
func agyLayout(_ all: [AgyStep], running: Bool) -> [Item] {
    // 先按执行切开，用户输入单独成段
    var runs: [[AgyStep]] = []
    for st in all {
        if st.k == .user { runs.append([st]); continue }
        if let last = runs.last?.last, last.k != .user, last.exec == st.exec { runs[runs.count - 1].append(st) } else { runs.append([st]) }
    }
    let lastExec = all.last { $0.k != .user }?.exec
    let active = running ? lastExec : nil
    // 自动接着跑的执行并进上一段：上一段有折叠、上一次执行没有露在外面的结尾，这一次开头也没有露在外面的东西
    var segs: [[AgyStep]] = []
    var lastFold = false, lastTail = false
    for r in runs {
        if r.first?.k == .user { segs.append(r); lastFold = false; continue }
        let mergeable = lastFold && !lastTail && segs.last?.first?.k != .user && r.last?.exec != active
        if mergeable, !r.contains(where: \.visible) { segs[segs.count - 1] += r; continue }
        let p = agySplit(r)
        if mergeable, p.fold, p.leading.isEmpty { segs[segs.count - 1] += r; lastTail = !p.tail.isEmpty; continue }
        segs.append(r)
        lastFold = p.fold
        lastTail = p.fold && !p.tail.isEmpty
    }
    var out: [Item] = []
    for (n, seg) in segs.enumerated() {
        if seg.first?.k == .user { out.append(topItem(seg[0])); continue }
        let p = agySplit(seg)
        out += p.leading.map(topItem)
        guard p.fold else { out += p.body.filter(\.visible).map(topItem); continue }
        // 正在跑的那一段（最后一段、还在跑）展开、不显示「用时」这一行
        let live = running && n == segs.count - 1
        var fold = Item(id: "fold-\((p.body.first ?? seg[0]).id)", kind: "fold", ts: (p.body.first ?? seg[0]).ts)
        fold.took = agyTook(p.body)
        fold.done = !live
        fold.kids = groups(p.body, live: live)
        fold.plan = seg.compactMap(\.plan).last
        if live { fold.text = seg.compactMap(\.focus).last ?? runningLabel(p.body) }
        out.append(fold)
        out += p.tail.map(topItem)
    }
    return out
}

// MARK: 本地接口取步骤（同步；在后台队列里用），已经完成的步骤缓存起来，只重取没完成的和新的

private struct AgyCache {
    var steps: [Int: AgyStep] = [:]
    var from = Int.max
}
private var agyCaches: [String: AgyCache] = [:]
private var agyRecent: [String] = []
private let agyLock = NSLock()

func agyRPCSync(_ method: String, _ body: [String: Any], timeout: TimeInterval = 10) -> [String: Any]? {
    guard let hub = try? agyHub() else { return nil }
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/\(method)")!)
    req.httpMethod = "POST"
    req.timeoutInterval = timeout
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
    req.setValue(hub.csrf, forHTTPHeaderField: "x-codeium-csrf-token")
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    let sem = DispatchSemaphore(value: 0)
    var out: [String: Any]?
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        defer { sem.signal() }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let data else { return }
        out = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 1)
    return out
}

/// 这条会话从 start 起的步骤；取不到（Antigravity 没开）返回 nil
func agyFetchSteps(_ cid: String, start: Int) -> [AgyStep]? {
    agyLock.lock()
    var c = agyCaches[cid] ?? AgyCache()
    if c.from > start { c = AgyCache() }     // 要的比缓存的更早：整个重取
    let next = (c.steps.keys.max() ?? (start - 1)) + 1
    let open = c.steps.values.filter { !$0.final }.map(\.index).min()
    let offset = c.steps.isEmpty ? start : min(open ?? next, next)
    agyLock.unlock()
    guard let r = agyRPCSync("GetCascadeTrajectorySteps", ["cascadeId": cid, "stepOffset": offset]) else { return nil }
    let raw = (r["steps"] as? [[String: Any]]) ?? []
    // 对话被回退过（步骤比缓存的少）：从头再取一次
    if offset < next, offset + raw.count < next {
        agyLock.lock(); agyCaches[cid] = nil; agyLock.unlock()
        guard let r2 = agyRPCSync("GetCascadeTrajectorySteps", ["cascadeId": cid, "stepOffset": start]) else { return nil }
        c = AgyCache()
        for (i, d) in ((r2["steps"] as? [[String: Any]]) ?? []).enumerated() { c.steps[start + i] = agyStep(d, index: start + i) }
    } else {
        for (i, d) in raw.enumerated() { c.steps[offset + i] = agyStep(d, index: offset + i) }
    }
    c.from = start
    for k in c.steps.keys where k < start { c.steps[k] = nil }
    agyLock.lock()
    agyCaches[cid] = c
    // 只留最近用过的几条会话（看板汇总会把每条会话都读一遍）
    agyRecent.removeAll { $0 == cid }
    agyRecent.append(cid)
    while agyRecent.count > 6 { agyCaches[agyRecent.removeFirst()] = nil }
    agyLock.unlock()
    return c.steps.keys.sorted().compactMap { c.steps[$0] }
}

/// 最多从末尾往前取这么多步：再早的轮次只显示提问和回复（历史骨架）
private let agyWindow = 900

/// Antigravity 会话的条目：先试本地接口，取不到就读记录文件末尾那段
// MARK: 后台任务（定时器等）

/// 会话的后台状态：是否正在执行，挂着的定时器（说明和到点时间，毫秒）和后台任务总数。
/// 原生在会话停下、但还挂着后台任务时，最后一条消息下面写一行「Waiting for 19m timer, 1m left」
struct AgyBg: Encodable {
    struct Timer: Encodable { let label: String; let deadline: Double? }
    let exec: Bool
    let timers: [Timer]
    let tasks: Int
}

/// 读流式接口 StreamAgentStateUpdates 推回的第一条（完整状态）就断开，从里面取后台任务。取不到返回 nil
private final class FirstFrame: NSObject, URLSessionDataDelegate {
    var buf = Data()
    var done: ((Data?) -> Void)?
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buf.append(data)
        guard buf.count >= 5 else { return }
        let b = [UInt8](buf.prefix(5))
        let n = Int(b[1]) << 24 | Int(b[2]) << 16 | Int(b[3]) << 8 | Int(b[4])
        if buf.count >= 5 + n {
            let frame = Data(buf.dropFirst(5).prefix(n))
            dataTask.cancel()
            finish(frame)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish(nil) }
    func finish(_ d: Data?) { if let f = done { done = nil; f(d) } }
}

func agyAgentState(_ cid: String) -> AgyBg? {
    guard let hub = try? agyHub() else { return nil }
    let body: [String: Any] = ["conversationId": cid, "subscriberId": UUID().uuidString.lowercased(),
                               "initialStepsPageBounds": ["startIndex": -1],
                               "initialGeneratorMetadatasPageBounds": ["startIndex": 0, "endIndexExclusive": 0],
                               "initialExecutorMetadatasPageBounds": ["startIndex": 0, "endIndexExclusive": 0]]
    guard let j = try? JSONSerialization.data(withJSONObject: body) else { return nil }
    var env = Data([0, UInt8(j.count >> 24 & 0xff), UInt8(j.count >> 16 & 0xff), UInt8(j.count >> 8 & 0xff), UInt8(j.count & 0xff)])
    env.append(j)
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/StreamAgentStateUpdates")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 5
    req.setValue("application/connect+json", forHTTPHeaderField: "Content-Type")
    req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
    req.setValue(hub.csrf, forHTTPHeaderField: "x-codeium-csrf-token")
    req.httpBody = env
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    let del = FirstFrame()
    let sem = DispatchSemaphore(value: 0)
    var frame: Data?
    del.done = { frame = $0; sem.signal() }
    let session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    session.dataTask(with: req).resume()
    _ = sem.wait(timeout: .now() + 6)
    session.invalidateAndCancel()
    guard let frame, let o = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any],
          let u = o["update"] as? [String: Any] else { return nil }
    let tasks = ((u["backgroundTasksUpdate"] as? [String: Any])?["backgroundTasks"] as? [[String: Any]]) ?? []
    // 到点时间在定时那一步的结果里（schedule 的 fireTime）
    func fireTime(_ x: Any) -> String? {
        if let d = x as? [String: Any] {
            if let t = d["fireTime"] as? String { return t }
            for v in d.values { if let t = fireTime(v) { return t } }
        } else if let a = x as? [Any] {
            for v in a { if let t = fireTime(v) { return t } }
        }
        return nil
    }
    let timers = tasks.filter { ($0["taskSnapshot"] as? [String: Any])?["toolName"] as? String == "schedule" }.map { t -> AgyBg.Timer in
        let label = ((t["taskSnapshot"] as? [String: Any])?["toolSummary"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        return AgyBg.Timer(label: label.range(of: #"\btimer$"#, options: [.regularExpression, .caseInsensitive]) != nil ? label : "timer",
                           deadline: t["step"].flatMap(fireTime).flatMap(agyTime).map { $0.timeIntervalSince1970 * 1000 })
    }
    return AgyBg(exec: (u["status"] as? String ?? "") != "CASCADE_RUN_STATUS_IDLE", timers: timers, tasks: tasks.count)
}

func agyItems(_ s: Session, _ lines: [Substring], running: Bool? = nil) -> (items: [Item], steps: Int, model: String) {
    let running = running ?? s.running
    // 记录文件末尾：模型名、最大步骤号、窗口起点
    var model = ""
    for l in lines.reversed() where l.contains("\"PLANNER_RESPONSE\"") {
        if let m = json(l)?["model"] as? String {
            model = m.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            break
        }
    }
    func stepOf(_ l: Substring) -> Int? { json(l).flatMap { Int("\($0["step_index"] ?? "")") } }
    let last = lines.last.flatMap(stepOf) ?? -1
    let first = lines.first.flatMap(stepOf) ?? 0
    var start = max(first, last - agyWindow)
    // 从一轮的开头（用户输入、或唤醒它的系统消息）开始，免得窗口从半截执行里切进去
    if let u = lines.lazy.filter({ $0.contains("\"USER_INPUT\"") || $0.contains("\"SYSTEM_MESSAGE\"") }).compactMap(stepOf).first(where: { $0 >= start }) { start = u }
    if let steps = agyFetchSteps(s.rawId, start: start), !steps.isEmpty {
        return (agyLayout(steps, running: running), (steps.last?.index ?? last) + 1, model)
    }
    let steps = agyStepsFromLog(lines).filter { $0.index >= start }
    return (agyLayout(steps, running: running), last + 1, model)
}
