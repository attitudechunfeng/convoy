import Cocoa
import CryptoKit
import CommonCrypto
import IOKit
import IOKit.pwr_mgt
import SQLite3

// MARK: 手机远程：Mac 主动连到你自己的中继服务器，手机从中继收发。
// 只走普通 HTTPS（一条 SSE 长连接收、POST 发），不用 UDP 和 WebRTC；断线后按序号补发。
// 内容端到端加密（AES-GCM），中继只看得到密文；通知由 Mac 直接发给苹果的推送服务器。

/// 本机保存的远程设置（不进仓库）：~/Library/Application Support/AgentDock/remote.json，只有自己可读
struct RemoteConfig: Codable, Equatable {
    var relay = ""          // 中继地址，例如 https://1.2.3.4:8443
    var token = ""          // 中继口令
    var key = ""            // base64，32 字节，端到端加密的密钥（配对时交给手机）
    var vapid = ""          // base64，推送签名私钥
    var subs: [WebPush.Subscription] = []
    var enabled = false
    var keepAwake = true

    init() {}

    /// 缺哪项就用默认值：以后加了新设置，旧的配置文件照样读得出来，不会把密钥丢掉
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        relay = try c.decodeIfPresent(String.self, forKey: .relay) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        vapid = try c.decodeIfPresent(String.self, forKey: .vapid) ?? ""
        subs = try c.decodeIfPresent([WebPush.Subscription].self, forKey: .subs) ?? []
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? true
    }
}

/// 演练模式（--test-remote）用单独的配置文件，不动正式设置
var remoteTestConfig: URL?
private var remoteURL: URL {
    remoteTestConfig ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentDock/remote.json")
}

/// 加密：明文第一个字节标记有没有压缩（1 = raw deflate），再整体 AES-256-GCM；输出 base64(nonce|密文|tag)
struct Sealer {
    let key: SymmetricKey

    func seal(_ plain: Data) -> String? {
        var flag: UInt8 = 0
        var body = plain
        if plain.count > 600, let z = try? (plain as NSData).compressed(using: .zlib) as Data, z.count < plain.count {
            body = z; flag = 1
        }
        return (try? AES.GCM.seal(Data([flag]) + body, using: key))?.combined?.base64EncodedString()
    }

    func open(_ s: String) -> Data? {
        guard let d = Data(base64Encoded: s), let box = try? AES.GCM.SealedBox(combined: d),
              let p = try? AES.GCM.open(box, using: key), let flag = p.first else { return nil }
        let body = p.dropFirst()
        return flag == 1 ? (try? (Data(body) as NSData).decompressed(using: .zlib) as Data) : Data(body)
    }
}

func sha256hex(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

func pbkdf2(_ password: String, salt: String, rounds: UInt32, bytes: Int = 32) -> Data {
    var out = Data(count: bytes)
    let pw = Array(password.utf8).map { Int8(bitPattern: $0) }
    let sa = Array(salt.utf8)
    _ = out.withUnsafeMutableBytes { o in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw, pw.count, sa, sa.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                             o.bindMemory(to: UInt8.self).baseAddress!, bytes)
    }
    return out
}

/// 这台 Mac 的硬件标识：硬件 UUID 的哈希（中继只看到哈希）。邀请码第一次使用时绑定它，之后只有这台 Mac 能用
let macDeviceId: String = {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    defer { IOObjectRelease(svc) }
    let uuid = (IORegistryEntryCreateCFProperty(svc, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? ""
    return String(sha256hex("convoy-device:" + uuid).prefix(32))
}()

/// 中继上授权的一个人（只有中继主人看得到）
struct RelayPerson: Identifiable, Equatable {
    let id: String
    let name: String
    let code: String        // 邀请码：长期有效，可以反复用
    let bound: Bool         // 已经绑定到一台 Mac
    let device: String      // 绑定的那台 Mac 的名字
    let online: Bool
    let lastSeen: Date?
}

// MARK: 和中继的连接

final class RelayLink: NSObject, URLSessionDataDelegate {
    /// halted：被中继明确拒绝（授权收回、绑定在别的 Mac、被另一处顶掉），不再自动重连，改了设置再试
    enum State: Equatable { case connecting, online, failed(String), halted(String) }

    var onMessage: ((String) -> Void)?
    var onState: ((State) -> Void)?
    var onPeer: ((Bool) -> Void)?

    private let base: URL
    private let token: String
    private let room: String
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var buf = Data()
    private var lastId = ""
    private var backoff = 1.0
    private var stopped = false
    private var gen = 0

    // 发件箱：带 k 的（状态快照）只留最新一条；正在发的那一批不动，失败了原样重发，保证顺序
    private var outbox: [(k: String?, c: String)] = []
    private var inflight = 0
    private var retryAt = Date.distantPast

    init(base: URL, token: String, room: String) {
        self.base = base; self.token = token; self.room = room
        super.init()
        // 上次读到哪了：重启后接着读，不让中继把收件箱里已经处理过的指令（发送、切模型…）再发一遍
        if let s = try? String(contentsOf: cursorURL, encoding: .utf8) {
            let p = s.split(separator: "\n").map(String.init)
            if p.count == 2, p[0] == room { lastId = p[1] }
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 40     // 中继每 15 秒发一次心跳；40 秒什么都没收到就当断了，重连
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        // 睡醒、网络切换后连接多半已经死了，立刻重连，不等超时
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(kick), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// 读到的位置存在配置旁边（房间 + 消息编号），换了房间（换新密钥）就作废
    private var cursorURL: URL { remoteURL.deletingLastPathComponent().appendingPathComponent("remote-cursor") }
    private func saveCursor() {
        try? "\(room)\n\(lastId)".write(to: cursorURL, atomically: true, encoding: .utf8)
    }

    private func url(_ path: String, _ q: [String: String]) -> URL {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        let mine = ["room": room, "role": "mac", "t": token, "d": macDeviceId, "dev": Host.current().localizedName ?? "Mac"]
        c.queryItems = (q.merging(mine) { a, _ in a }).map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url!
    }

    func start() {
        stopped = false
        connect()
    }

    func stop() {
        stopped = true
        gen += 1
        task?.cancel(); task = nil
        session.invalidateAndCancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc func kick() {
        guard !stopped else { return }
        backoff = 1
        connect()
    }

    private func connect() {
        gen += 1
        task?.cancel()
        buf = Data()
        // 从没读过（新装、换了密钥）：只要新消息，收件箱里攒着的旧指令不要
        var req = URLRequest(url: url("api/events", lastId.isEmpty ? ["since": "now"] : [:]))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !lastId.isEmpty { req.setValue(lastId, forHTTPHeaderField: "Last-Event-ID") }
        onState?(.connecting)
        task = session.dataTask(with: req)
        task?.taskDescription = "\(gen)"
        task?.resume()
    }

    /// 中继明确拒绝：不再重连
    private func halt(_ why: String) {
        guard !stopped else { return }
        stopped = true
        gen += 1
        task?.cancel(); task = nil
        onState?(.halted(why))
    }

    /// 403：问一下中继这个口令还认不认，分清是“授权没了”还是“绑定在别的 Mac 上”
    private func refused() {
        Task { @MainActor in
            let known = (try? await request("GET", "api/whoami", nil)) != nil
            halt(known ? tr("这个邀请码已经绑定在另一台 Mac 上。要换电脑，请中继主人在他的 Convoy 里解除绑定",
                            "This invite code is bound to another Mac. To switch computers, ask the relay owner to unbind it in their Convoy.")
                       : tr("中继不认这个口令或邀请码：可能填错了，或者授权已被收回",
                            "The relay doesn’t accept this token or invite code: it may be wrong, or access was revoked."))
        }
    }

    private func reconnectLater(_ why: String) {
        guard !stopped else { return }
        onState?(.failed(why))
        let g = gen
        let wait = backoff
        backoff = min(backoff * 2, 20)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, !self.stopped, self.gen == g else { return }
            self.connect()
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask.taskDescription == "\(gen)" else { completionHandler(.cancel); return }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 {
            backoff = 1
            onState?(.online)
            completionHandler(.allow)
        } else {
            if code == 403 {
                gen += 1            // 这条连接接下来的“已取消”不算断线，不去重连
                completionHandler(.cancel)
                refused()
            } else {
                completionHandler(.cancel)
                reconnectLater(tr("中继返回 \(code)", "Relay returned \(code)"))
            }
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask.taskDescription == "\(gen)" else { return }
        buf.append(data)
        // 一个事件以空行结束
        while let r = buf.range(of: Data("\n\n".utf8)) {
            let block = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
            buf.removeSubrange(buf.startIndex..<r.upperBound)
            var event = "", id = "", lines: [String] = []
            for line in block.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix(":") { continue }
                let (f, v) = line.firstIndex(of: ":").map { (String(line[..<$0]), String(line[line.index(after: $0)...]).trimmingCharacters(in: .init(charactersIn: " "))) } ?? (String(line), "")
                switch f {
                case "event": event = v
                case "id": id = v
                case "data": lines.append(v)
                default: break
                }
            }
            if event == "ping" { continue }
            if event == "revoked" {
                halt(tr("中继主人收回了这台电脑的授权", "The relay owner revoked this Mac’s access")); return
            }
            if event == "replaced" {
                halt(tr("同一个授权在另一处连上了，这台已断开", "The same access was used from somewhere else, so this Mac was disconnected")); return
            }
            if event == "presence" {
                let peer = (try? JSONSerialization.jsonObject(with: Data(lines.joined().utf8)) as? [String: Any])?["peer"] as? Bool ?? false
                onPeer?(peer)
            } else if !lines.isEmpty {
                if !id.isEmpty { lastId = id; saveCursor() }
                onMessage?(lines.joined(separator: "\n"))
            }
        }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        guard t.taskDescription == "\(gen)", !stopped else { return }
        reconnectLater(error?.localizedDescription ?? tr("连接断了", "Connection closed"))
    }

    // MARK: 发

    func send(_ c: String, k: String?) {
        if let k { outbox.removeAll(where: { $0.k == k }, after: inflight) }
        outbox.append((k, c))
        pump()
    }

    private func pump() {
        guard inflight == 0, !outbox.isEmpty, !stopped else { return }
        if Date() < retryAt {
            DispatchQueue.main.asyncAfter(deadline: .now() + retryAt.timeIntervalSinceNow + 0.05) { [weak self] in self?.pump() }
            return
        }
        // 一批最多约 4 MB
        var n = 0, size = 0
        while n < outbox.count, n == 0 || size + outbox[n].c.count < 4_000_000 { size += outbox[n].c.count; n += 1 }
        inflight = n
        let batch = outbox.prefix(n).map { e -> [String: String] in e.k.map { ["k": $0, "c": e.c] } ?? ["c": e.c] }
        var req = URLRequest(url: url("api/send", [:]), timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["m": batch])
        let g = gen
        session.dataTask(with: req) { [weak self] _, resp, err in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                _ = g
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let ok = err == nil && code == 200
                if code == 403 { self.inflight = 0; self.refused(); return }
                if ok {
                    self.outbox.removeFirst(min(self.inflight, self.outbox.count))
                    self.retryAt = .distantPast
                } else {
                    self.retryAt = Date().addingTimeInterval(2)
                }
                self.inflight = 0
                self.pump()
            }
        }.resume()
    }

    /// 配对：把用配对码加密的密钥放到中继，10 分钟内手机凭配对码取走
    func putPair(slot: String, blob: Data) async throws {
        var req = URLRequest(url: url("api/pair/" + slot, [:]), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = blob
        let (_, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw SendError(message: code == 403 ? tr("中继拒绝了：口令或邀请码不对，或者绑定在别的 Mac 上", "Relay refused: wrong token or invite code, or it’s bound to another Mac")
                                                 : tr("中继返回 \(code)", "Relay returned \(code)"))
        }
    }

    /// 普通请求（查身份、管理授权的人）：不是 200 就报错
    func request(_ method: String, _ path: String, _ body: [String: Any]?) async throws -> [String: Any] {
        var req = URLRequest(url: url(path, [:]), timeoutInterval: 20)
        req.httpMethod = method
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let o = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard code == 200 else { throw SendError(message: tr("中继返回 \(code)", "Relay returned \(code)") + ((o["error"] as? String).map { "：\($0)" } ?? "")) }
        return o
    }
}

private extension Array {
    mutating func removeAll(where match: (Element) -> Bool, after start: Int) {
        var i = count - 1
        while i >= start { if match(self[i]) { remove(at: i) }; i -= 1 }
    }
}

// MARK: 手机远程的总管

final class RemoteHub: ObservableObject {
    weak var model: Model?
    @Published private(set) var config = RemoteConfig()
    @Published private(set) var state = ""         // 给人看的连接状态
    @Published private(set) var online = false     // 和中继连着
    @Published private(set) var peer = false {
        didSet { chat.setRemoteActive(peer && phoneVisible) }
    }
    @Published private(set) var pairing: (code: String, expires: Date)?
    @Published var error: String?
    /// 这台 Mac 用的是中继主人的口令：可以管理授权的人
    @Published private(set) var isOwner = false
    @Published private(set) var people: [RelayPerson] = []
    @Published private(set) var peopleBusy = false

    /// 手机正在看的会话：一个不显示在窗口里的聊天控制器，推给手机而不是网页视图
    private(set) lazy var chat = ChatController(remote: self)
    private var link: RelayLink?
    private var sealer: Sealer?
    private var phoneVisible = true {
        didSet { chat.setRemoteActive(peer && phoneVisible) }
    }
    private var prev: [String: (running: Bool, waiting: Bool)] = [:]
    private var agyNotified = Set<String>()
    private var agyTimer: Timer?
    private var listTimer: Timer?
    private var lastList = ""
    private var awake: IOPMAssertionID = 0

    init() {
        if let d = try? Data(contentsOf: remoteURL), let c = try? JSONDecoder().decode(RemoteConfig.self, from: d) { config = c }
    }

    /// 中继要用 HTTPS；只有本机调试时可以用 http://localhost
    var canStart: Bool {
        guard let u = URL(string: config.relay), !config.token.isEmpty else { return false }
        return u.scheme == "https" || (u.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(u.host ?? ""))
    }

    private func save() {
        try? FileManager.default.createDirectory(at: remoteURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(config) else { return }
        try? d.write(to: remoteURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: remoteURL.path)
    }

    func update(_ f: (inout RemoteConfig) -> Void) {
        var c = config
        f(&c)
        guard c != config else { return }
        let restart = c.relay != config.relay || c.token != config.token || c.enabled != config.enabled || c.key != config.key
        config = c
        save()
        if restart { apply() } else { updateAwake() }
    }

    /// 启动时调用一次；设置变了也调用
    func apply() {
        link?.stop(); link = nil
        online = false; peer = false
        agyTimer?.invalidate(); agyTimer = nil
        guard config.enabled, !headless || remoteTestConfig != nil, !demoMode, canStart, let base = URL(string: config.relay) else {
            state = config.enabled ? tr("还没填中继地址和口令", "Relay address and token not set") : tr("已关闭", "Off")
            updateAwake()
            return
        }
        ensureKeys()
        guard let kd = Data(base64Encoded: config.key) else { return }
        sealer = Sealer(key: SymmetricKey(data: kd))
        let l = RelayLink(base: base, token: config.token, room: roomId(kd))
        l.onState = { [weak self] st in
            guard let self else { return }
            switch st {
            case .connecting: self.state = tr("正在连接中继…", "Connecting to relay…")
            case .online:
                self.online = true; self.state = tr("已连上中继", "Connected to relay"); self.error = nil; log("remote: relay connected")
                self.checkOwner()
            case .halted(let why):
                log("remote: relay refused: \(why)")
                self.online = false; self.peer = false; self.isOwner = false; self.people = []
                self.state = tr("已停止连接", "Stopped"); self.error = why
            case .failed(let why): log("remote: relay lost: \(why)"); self.online = false; self.peer = false; self.state = tr("连接断了，稍后重试", "Disconnected, retrying"); self.error = why
            }
        }
        l.onPeer = { [weak self] p in self?.peer = p }
        l.onMessage = { [weak self] m in self?.receive(m) }
        link = l
        l.start()
        agyTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.pollAgyApprovals() }
        updateAwake()
        pushSessions(force: true)
        pushUsage(force: true)
    }

    // MARK: 授权的人（只有中继主人能管）

    private func checkOwner() {
        guard let link else { return }
        Task { @MainActor in
            let me = try? await link.request("GET", "api/whoami", nil)
            isOwner = me?["owner"] as? Bool ?? false
            if isOwner { refreshPeople() } else { people = [] }
        }
    }

    func refreshPeople() {
        guard let link, isOwner else { return }
        Task { @MainActor in
            guard let o = try? await link.request("GET", "api/people", nil), let list = o["people"] as? [[String: Any]] else { return }
            people = list.map {
                let seen = ($0["lastSeen"] as? Double) ?? 0
                return RelayPerson(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "", code: $0["code"] as? String ?? "",
                                   bound: $0["bound"] as? Bool ?? false, device: $0["device"] as? String ?? "",
                                   online: $0["online"] as? Bool ?? false, lastSeen: seen > 0 ? Date(timeIntervalSince1970: seen) : nil)
            }
        }
    }

    /// 邀请一个人：生成他专用的邀请码（长期有效，第一次用时绑定他那台 Mac）
    func invite(_ name: String) {
        managePeople("api/people/invite", ["name": name])
    }

    /// 解除绑定：这个人要换一台 Mac 时用
    func unbind(_ id: String) { managePeople("api/people/unbind", ["id": id]) }

    /// 收回授权：他的 Mac 和手机马上断开，邀请码作废
    func removePerson(_ id: String) { managePeople("api/people/remove", ["id": id]) }

    private func managePeople(_ path: String, _ body: [String: Any]) {
        guard let link, isOwner else { return }
        peopleBusy = true
        Task { @MainActor in
            defer { peopleBusy = false }
            do {
                _ = try await link.request("POST", path, body)
                error = nil
            } catch let e as SendError {
                error = e.message
            } catch {
                self.error = error.localizedDescription
            }
            refreshPeople()
        }
    }

    private func ensureKeys() {
        var changed = false
        if Data(base64Encoded: config.key)?.count != 32 {
            config.key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString(); changed = true
        }
        if (try? P256.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: config.vapid) ?? Data())) == nil {
            config.vapid = P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(); changed = true
        }
        if changed { save() }
    }

    private func roomId(_ key: Data) -> String { String(sha256hex("convoy-room:" + key.base64EncodedString()).prefix(32)) }

    /// 换一把新密钥：已配对的手机全部失效，要重新配对
    func resetKey() {
        update { $0.key = ""; $0.subs = [] }
        ensureKeys()
        apply()
    }

    /// 开着远程时不让电脑空闲睡眠（合上盖子仍会睡）
    private func updateAwake() {
        let want = config.enabled && config.keepAwake && !headless && !demoMode
        if want, awake == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Convoy phone remote" as CFString, &awake)
        } else if !want, awake != 0 {
            IOPMAssertionRelease(awake); awake = 0
        }
    }

    // MARK: 发给手机

    /// 聊天控制器的推送：fn 是页面上 AD 的方法名，args 是 JSON 字面量
    func send(fn: String, args: [String], sid: String?) {
        if fn == "setTimezone" || fn == "pickDone" { return }   // 手机用自己的时区；没有选文件面板
        let keys = ["setSession": "h", "setDetail": "d", "setQueue": "q", "approval": "a", "live": "l"]
        let sidJSON = sid.map { "\"\($0)\"" } ?? "null"
        post("{\"fn\":\"\(fn)\",\"sid\":\(sidJSON),\"args\":[\(args.joined(separator: ","))]}", k: keys[fn])
    }

    private func post(_ json: String, k: String?) {
        guard let link, let c = sealer?.seal(Data(json.utf8)) else { return }
        link.send(c, k: k)
    }

    private func postObj(_ fn: String, _ arg: Any, k: String? = nil) {
        guard let d = try? JSONSerialization.data(withJSONObject: ["fn": fn, "args": [arg]]) else { return }
        post(String(decoding: d, as: UTF8.self), k: k)
    }

    /// 用量：和电脑侧栏底部的「用量」一样，按应用分组，每项是名称、已用比例（有的话）和重置时间或额度。变了才推
    private var lastUsage = ""
    func pushUsage(force: Bool = false) {
        guard let m = model, link != nil else { return }
        let apps: [[String: Any]] = m.usage.map { a in
            ["app": a.app, "items": a.items.map { it -> [String: Any] in
                var o: [String: Any] = ["label": it.label, "note": it.note]
                if let u = it.used { o["used"] = u }
                return o
            }]
        }
        let obj: [String: Any] = ["apps": apps, "time": m.usageTime.map { hhmm($0) } ?? "", "loading": m.usageLoading]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: .sortedKeys) else { return }
        let j = String(decoding: d, as: UTF8.self)
        guard force || j != lastUsage else { return }
        lastUsage = j
        post("{\"fn\":\"usage\",\"args\":[\(j)]}", k: "u")
    }

    /// 会话列表变了：一秒内合并成一次推送
    func sessionsChanged() {
        guard link != nil else { return }
        notifyChanges()
        chat.update(model?.sessions.first { $0.id == chat.currentId })
        if listTimer == nil {
            listTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                self?.listTimer = nil
                self?.pushSessions()
            }
        }
    }

    private func pushSessions(force: Bool = false) {
        guard let m = model, link != nil else { return }
        let iso = ISO8601DateFormatter()
        let list: [[String: Any]] = m.sessions.prefix(120).map { s in
            ["id": s.id, "kind": s.kind.rawValue, "app": s.app, "title": s.title, "project": s.project,
             "running": s.running || s.bg > 0, "waiting": s.waiting, "asking": s.asking, "unread": m.isUnread(s),
             "updated": iso.string(from: s.updated), "model": s.model]
        }
        guard let d = try? JSONSerialization.data(withJSONObject: list) else { return }
        let j = String(decoding: d, as: UTF8.self)
        guard force || j != lastList else { return }
        lastList = j
        post("{\"fn\":\"sessions\",\"args\":[\(j)]}", k: "s")
    }

    private func pushInfo() {
        let vapid = (try? P256.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: config.vapid) ?? Data()))?.publicKey.x963Representation.base64url ?? ""
        postObj("info", ["name": Host.current().localizedName ?? "Mac", "lang": appLang, "vapid": vapid,
                         "pushCount": config.subs.count] as [String: Any], k: "i")
    }

    // MARK: 手机发来的

    private func receive(_ c: String) {
        guard let d = sealer?.open(c), let body = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let type = body["type"] as? String else { log("remote: dropped a message that didn't decrypt"); return }
        if type != "vis" { log("remote: phone → \(type)") }
        switch type {
        case "hello":
            pushInfo()
            pushSessions(force: true)
            pushUsage(force: true)
            if let id = body["sid"] as? String, chat.currentId != id { select(id) }
        case "select":
            select(body["id"] as? String)
        case "vis":
            phoneVisible = body["visible"] as? Bool ?? false
        case "sub":
            guard let ep = body["endpoint"] as? String, let p = body["p256dh"] as? String, let a = body["auth"] as? String else { return }
            update { c in
                c.subs.removeAll { $0.endpoint == ep }
                c.subs.append(WebPush.Subscription(endpoint: ep, p256dh: p, auth: a))
            }
            pushInfo()
            notify(title: tr("通知已开启", "Notifications are on"), body: tr("任务结束、等你批准时会在这里提醒", "You’ll be alerted here when a task finishes or needs approval"), sid: nil)
        case "usage":
            model?.refreshUsage()
            pushUsage()
        case "testPush":
            notify(title: tr("测试通知", "Test notification"), body: tr("能看到这条，推送就通了", "If you can see this, push works"), sid: nil)
        default:
            chat.receive(body)
        }
    }

    private func select(_ id: String?) {
        let s = id.flatMap { id in model?.sessions.first { $0.id == id } }
        chat.select(s)
        if let s { model?.remoteViewed(s) }
    }

    // MARK: 通知

    /// 一轮结束（在跑 → 停下）、开始等你批准或回答：推一条通知。手机正开着这条会话时不推
    private func notifyChanges() {
        guard let m = model else { return }
        let first = prev.isEmpty
        var now: [String: (running: Bool, waiting: Bool)] = [:]
        for s in m.sessions {
            let st = (running: s.running, waiting: s.waiting)
            now[s.id] = st
            guard !first, let p = prev[s.id], !config.subs.isEmpty else { continue }
            if peer && phoneVisible && chat.currentId == s.id { continue }
            if !p.waiting && st.waiting {
                notify(title: (s.asking ? tr("等你回答 · ", "Needs your answer · ") : tr("等你批准 · ", "Needs approval · ")) + s.title,
                       body: s.app + (s.project.isEmpty ? "" : " · " + s.project), sid: s.id)
            } else if p.running && !st.running && !st.waiting {
                DispatchQueue.global(qos: .utility).async {
                    let last = readTranscript(s).last { $0.kind == "assistant" }?.text ?? ""
                    let snippet = last.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                    DispatchQueue.main.async {
                        self.notify(title: tr("回复完了 · ", "Done · ") + s.title,
                                    body: snippet.isEmpty ? s.app : String(snippet.prefix(140)), sid: s.id)
                    }
                }
            }
        }
        prev = now
    }

    /// Antigravity 的批准请求不在会话列表里：在跑的 Antigravity 会话每 4 秒问一次它的本地服务
    private func pollAgyApprovals() {
        guard !config.subs.isEmpty, let m = model else { return }
        let running = m.sessions.filter { $0.kind == .antigravity && $0.running }
        guard !running.isEmpty else { return }
        let counts = agyStepCounts(running.map(\.rawId))
        Task { @MainActor in
            for s in running {
                guard let a = await agyApproval(s, offset: max(0, (counts[s.rawId] ?? 0) - 4)), let g = a.agy else { continue }
                let sig = "\(g.trajectoryId):\(g.stepIndex)"
                guard !agyNotified.contains(sig) else { continue }
                agyNotified.insert(sig)
                if peer && phoneVisible && chat.currentId == s.id { continue }
                notify(title: tr("等你批准 · ", "Needs approval · ") + s.title, body: a.detail.isEmpty ? s.app : a.detail, sid: s.id)
            }
        }
    }

    func notify(title: String, body: String, sid: String?) {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: config.vapid) ?? Data()) else { return }
        var o: [String: Any] = ["title": title, "body": body]
        if let sid { o["sid"] = sid }
        guard let payload = try? JSONSerialization.data(withJSONObject: o) else { return }
        let subject = config.relay.isEmpty ? "mailto:convoy@localhost" : config.relay
        for sub in config.subs {
            Task {
                do {
                    try await WebPush.send(sub, payload: payload, vapid: key, subject: subject)
                    log("push ok: \(title)")
                } catch WebPush.PushError.gone {
                    log("push subscription gone, removing")
                    await MainActor.run { self.update { $0.subs.removeAll { $0.endpoint == sub.endpoint } } }
                } catch {
                    log("push failed: \(error)")
                }
            }
        }
    }

    // MARK: 配对

    /// 生成配对码：8 位，去掉容易看错的 0 O 1 I L；10 分钟内有效，用一次就作废
    func startPairing() {
        guard let link, let base = URL(string: config.relay) else { error = tr("先开启手机远程并连上中继", "Turn on phone remote and connect to the relay first"); return }
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
        let code = String((0..<8).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
        let slot = String(sha256hex("convoy-slot:" + code).prefix(32))
        let pk = SymmetricKey(data: pbkdf2(code, salt: "convoy-pair", rounds: 100_000))
        let o: [String: Any] = ["v": 1, "key": config.key, "token": config.token, "name": Host.current().localizedName ?? "Mac",
                                "relay": base.absoluteString]
        guard let plain = try? JSONSerialization.data(withJSONObject: o),
              let blob = try? AES.GCM.seal(plain, using: pk).combined else { return }
        Task { @MainActor in
            do {
                try await link.putPair(slot: slot, blob: blob)
                pairing = (code, Date().addingTimeInterval(600))
                error = nil
                if remoteTestConfig != nil { log("test-remote pairing code \(code)") }
            } catch let e as SendError {
                error = e.message
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func endPairing() { pairing = nil }
}

/// Antigravity 每条对话现在有多少步（批准请求在最后几步里）
private func agyStepCounts(_ ids: [String]) -> [String: Int] {
    let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/conversation_summaries.db").path
    var db: OpaquePointer?
    var st: OpaquePointer?
    var out: [String: Int] = [:]
    let list = ids.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
    for uri in [path, "file:\(path)?immutable=1"] {
        sqlite3_close(db); db = nil
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { continue }
        sqlite3_busy_timeout(db, 500)
        if sqlite3_prepare_v2(db, "select conversation_id, step_count from conversation_summaries where conversation_id in (\(list))", -1, &st, nil) == SQLITE_OK { break }
        st = nil
    }
    defer { sqlite3_finalize(st); sqlite3_close(db) }
    guard st != nil else { return out }
    while sqlite3_step(st) == SQLITE_ROW {
        if let c = sqlite3_column_text(st, 0) { out[String(cString: c)] = Int(sqlite3_column_int(st, 1)) }
    }
    return out
}
