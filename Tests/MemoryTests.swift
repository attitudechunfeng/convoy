import Foundation
import Darwin

private func allocatedBytes() -> Int {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return stats.size_in_use
}

func testTranscriptTemporaryMemory() {
    let dir = tempDir()
    defer { try! FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("long.jsonl")
    let s = Session(id: "test", kind: .claude, rawId: "test", transcript: file, app: "Claude",
                    title: "test", project: "test", running: false, updated: Date(), link: nil, appPath: "")
    // 工具输出不进搜索索引。故意让整批读取共享外层释放池，模拟队列一直有新任务。
    let record = #"{"type":"progress","data":""# + String(repeating: "x", count: 64 * 1024) + "\"}\n"
    try! String(repeating: record, count: 384).write(to: file, atomically: false, encoding: .utf8)
    autoreleasepool {
        let start = allocatedBytes()
        expect(historyItems(.claude, file).isEmpty, "工具进度不进入搜索索引")
        let indexed = allocatedBytes()
        expect(indexed - start < 8 << 20, "索引后应释放读过的块，实际增长 \(indexed - start) 字节")
        for _ in 0..<6 { _ = readDetail(s) }
        let growth = allocatedBytes() - indexed
        expect(growth < 8 << 20, "多次读取详情不应逐次保留文件尾部，实际增长 \(growth) 字节")
    }
}

func testIndexAcrossChunksAndAppends() {
    let dir = tempDir()
    defer { try! FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("split.jsonl")
    let message = #"{"type":"user","uuid":"u","message":{"content":"一条跨块的消息"}}"#
    let next = #"{"type":"user","uuid":"v","message":{"content":"追加"}}"#
    let padding = String(repeating: " ", count: (8 << 20) - 20)
    try! (padding + "{}\n" + message + "\n" + next.prefix(12)).write(to: file, atomically: false, encoding: .utf8)
    expectEq(historyItems(.claude, file).map(\.text), ["一条跨块的消息"], "跨块消息不丢，半行等下一次")
    let writer = try! FileHandle(forWritingTo: file)
    try! writer.seekToEnd()
    try! writer.write(contentsOf: Data((next.dropFirst(12) + "\n").utf8))
    try! writer.close()
    expectEq(historyItems(.claude, file).map(\.text), ["一条跨块的消息", "追加"], "追加后保持顺序且不重复")
}
