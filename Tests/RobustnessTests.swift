import Foundation

func testModelNameWithoutVersion() {
    expectEq(modelName("gpt-"), "gpt-", "只有前缀时原样显示")
}

func testReadingUnreadableFiles() {
    let d = tempDir()
    // 目录、不存在的文件：读不到就当空的
    expectEq(tailLines(d, 100), [], "把目录当文件读")
    let missing = d.appendingPathComponent("nope.jsonl")
    expectEq(tailLines(missing, 100), [], "文件不存在")
    expectEq(historyItems(.claude, d), [], "历史骨架：目录")
    expectEq(historyItems(.claude, missing), [], "历史骨架：文件不存在")
    let s = Session(id: "x", kind: .claude, rawId: "x", transcript: d, app: "Claude", title: "t", project: "p",
                    running: false, updated: Date(), link: nil, appPath: "/Applications/Claude.app")
    expectEq(searchSessions([s], "anything"), [], "搜索：记录读不到")
    expectEq(readDetail(s).items.count, 0, "详情：记录读不到")
}

func testBoardProcessPipes() async {
    // 大于管道容量，确保读端提前关闭时还有数据没写完。
    let prompt = String(repeating: "会话记录\n", count: 100_000)
    let echo = Process()
    echo.executableURL = URL(fileURLWithPath: "/bin/cat")
    do {
        let (status, out, _) = try await runBoardProcess(echo, prompt: prompt)
        expectEq(status, 0, "汇总子进程正常退出")
        expect(out == Data(prompt.utf8), "长提示词完整送达，读写不会互相卡住")
    } catch {
        expect(false, "正常读写失败：\(error)")
    }

    let early = Process()
    early.executableURL = URL(fileURLWithPath: "/bin/sh")
    early.arguments = ["-c", "exec 0<&-; echo rejected >&2; sleep 0.1"]
    do {
        _ = try await runBoardProcess(early, prompt: prompt)
        expect(false, "输入没写完，即使子进程返回 0 也不能当作汇总成功")
    } catch let error as BoardError {
        expect(error.message.contains("rejected"), "保留子进程的错误信息")
    } catch {
        expect(false, "应当返回看板错误：\(error)")
    }
}

func testBoardProcessTimeout() async {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["5"]
    do {
        let (status, _, _) = try await runBoardProcess(child, prompt: "", timeout: 0.2)
        expectEq(status, SIGTERM, "读输出阻塞时，超时任务仍能终止进程")
    } catch {
        expect(false, "超时测试失败：\(error)")
    }
}
