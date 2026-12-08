import SwiftUI
import CoreImage.CIFilterBuiltins

/// 侧栏上的手机图标：连上中继、手机在线时变色
struct RemoteIcon: View {
    @ObservedObject var hub: RemoteHub
    var body: some View {
        Image(systemName: "iphone")
            .foregroundStyle(hub.config.enabled ? (hub.peer ? Color.green : hub.online ? Color.accentColor : Color.orange) : Color.secondary)
    }
}

/// 手机远程的设置：中继地址和口令、开关、配对新手机
struct RemoteView: View {
    @ObservedObject var hub: RemoteHub
    let close: () -> Void
    @State private var relay = ""
    @State private var token = ""
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "iphone").font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("手机远程", "Phone remote")).font(.title3.weight(.semibold))
                    Text(tr("经你自己的中继服务器，在 iPhone 上看会话、回复、批准、停止。只走 HTTPS，断线自动续上；内容端到端加密，中继看不到。",
                            "View, reply, approve, and stop sessions from your iPhone through your own relay server. HTTPS only, resumes after drops, end-to-end encrypted so the relay can’t read anything."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text(tr("中继地址", "Relay address"))
                    TextField("https://1.2.3.4:8443", text: $relay).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text(tr("口令或邀请码", "Token or invite"))
                    SecureField(tr("中继主人给你的邀请码，或部署中继时生成的口令", "An invite code from the relay owner, or the token from deploying the relay"), text: $token).textFieldStyle(.roundedBorder)
                }
            }
            HStack {
                Toggle(tr("开启手机远程", "Turn on phone remote"), isOn: Binding(
                    get: { hub.config.enabled },
                    set: { on in save(); hub.update { $0.enabled = on } }))
                Spacer()
                if relay != hub.config.relay || token != hub.config.token {
                    Button(tr("保存", "Save")) { save() }.controlSize(.small)
                }
            }
            Toggle(tr("开着时不让电脑空闲睡眠（合上盖子仍会睡）", "Keep this Mac from idle sleep while on (closing the lid still sleeps)"), isOn: Binding(
                get: { hub.config.keepAwake }, set: { v in hub.update { $0.keepAwake = v } }))

            // 状态
            HStack(spacing: 14) {
                status(hub.online, hub.config.enabled ? hub.state : tr("已关闭", "Off"))
                if hub.online { status(hub.peer, hub.peer ? tr("手机在线", "Phone online") : tr("手机不在线", "Phone offline")) }
                Text(tr("通知：\(hub.config.subs.count) 台", "Notifications: \(hub.config.subs.count) device(s)")).font(.caption).foregroundStyle(.secondary)
            }
            if let e = hub.error { Text(e).font(.caption).foregroundStyle(.red) }

            Divider()

            // 配对
            if let p = hub.pairing, p.expires > Date() {
                pairingBox(p.code, p.expires)
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("配对新手机", "Pair a phone")).font(.body.weight(.medium))
                        Text(tr("生成一个 10 分钟内有效的配对码，在手机上输入一次即可，之后不用再配", "Creates a code valid for 10 minutes. Enter it once on the phone; you won’t need to pair again."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(tr("生成配对码", "Get pairing code")) { hub.startPairing() }.disabled(!hub.online)
                }
            }

            if hub.isOwner {
                Divider()
                PeopleSection(hub: hub)
            }

            HStack {
                Button(tr("发一条测试通知", "Send test notification")) {
                    hub.notify(title: tr("测试通知", "Test notification"), body: tr("能看到这条，推送就通了", "If you can see this, push works"), sid: nil)
                }.disabled(hub.config.subs.isEmpty)
                Button(tr("换新密钥…", "New key…")) { confirmReset = true }
                Spacer()
                Button(tr("完成", "Done")) { save(); hub.endPairing(); close() }.keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { relay = hub.config.relay; token = hub.config.token }
        .alert(tr("换一把新密钥？", "Use a new key?"), isPresented: $confirmReset) {
            Button(tr("换", "Replace"), role: .destructive) { hub.resetKey() }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("已配对的手机都会失效，要重新配对；通知也要在手机上重新开启。", "Every paired phone stops working and must pair again; notifications must be turned on again on the phone."))
        }
    }

    private func save() {
        let r = relay.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        relay = r; token = t
        hub.update { $0.relay = r; $0.token = t }
    }

    private func status(_ ok: Bool, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(ok ? Color.green : Color.orange).frame(width: 7, height: 7)
            Text(text).font(.caption)
        }
    }

    @ViewBuilder private func pairingBox(_ code: String, _ expires: Date) -> some View {
        HStack(alignment: .top, spacing: 16) {
            if let img = qrImage(hub.config.relay) {
                Image(nsImage: img).interpolation(.none).resizable().frame(width: 132, height: 132)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("1. 用 iPhone 相机扫左边的码，在 Safari 里打开", "1. Scan the code with the iPhone camera and open it in Safari")).font(.caption)
                Text(tr("2. 点分享 → 添加到主屏幕，然后从主屏幕打开", "2. Tap Share → Add to Home Screen, then open it from the Home Screen")).font(.caption)
                Text(tr("3. 输入配对码：", "3. Enter the pairing code:")).font(.caption)
                Text(code.prefix(4) + "-" + code.suffix(4)).font(.system(size: 26, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                Text(tr("4. 配好后在手机上点「开启通知」", "4. After pairing, tap “Turn on notifications” on the phone")).font(.caption)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let left = Int(expires.timeIntervalSince(ctx.date))
                    Text(left > 0 ? tr("还剩 \(left / 60):\(String(format: "%02d", left % 60))，用一次就作废", "\(left / 60):\(String(format: "%02d", left % 60)) left; works once")
                                  : tr("已过期，请重新生成", "Expired, get a new one")).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func qrImage(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

/// 中继主人管理授权的人：每人一个邀请码，长期有效；第一次用时绑定他那台 Mac
struct PeopleSection: View {
    @ObservedObject var hub: RemoteHub
    @State private var name = ""
    @State private var removing: RelayPerson?
    @State private var shown = Set<String>()
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("授权的人", "People with access")).font(.body.weight(.medium))
                Text(tr("你是这个中继的主人", "You own this relay")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if hub.peopleBusy { ProgressView().controlSize(.small) }
                Button { hub.refreshPeople() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help(tr("刷新", "Refresh"))
            }
            Text(tr("每人一个邀请码，长期有效、可以反复用，但第一次用时会绑定他那台 Mac，拿到别的 Mac 上用不了。他换电脑时点「解除绑定」；不再给他用就点「收回」，他的 Mac 和手机会马上断开。",
                    "Each person gets one invite code. It never expires and can be reused, but it binds to the first Mac that uses it and won’t work on any other. Click “Unbind” when they switch computers, or “Revoke” to cut off their Mac and phones immediately."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if hub.people.isEmpty {
                Text(tr("还没有授权别人", "No one else has access yet")).font(.caption).foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) { ForEach(hub.people) { row($0) } }
                }
                .frame(maxHeight: 220)
            }
            HStack {
                TextField(tr("对方的名字，例如 小王", "Their name, e.g. Alex"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(create)
                Button(tr("生成邀请码", "Create invite code"), action: create).disabled(trimmed.isEmpty || hub.peopleBusy)
            }
        }
        .onAppear { hub.refreshPeople() }
        .alert(tr("收回「\(removing?.name ?? "")」的授权？", "Revoke access for “\(removing?.name ?? "")”?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(tr("收回", "Revoke"), role: .destructive) { if let p = removing { hub.removePerson(p.id) }; removing = nil }
            Button(tr("取消", "Cancel"), role: .cancel) { removing = nil }
        } message: {
            Text(tr("他的 Mac 和手机会马上断开，邀请码作废。以后要再给他用，得重新生成一个邀请码。",
                    "Their Mac and phones disconnect right away and the invite code stops working. To give access again later, create a new invite code."))
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func create() {
        guard !trimmed.isEmpty else { return }
        hub.invite(trimmed)
        name = ""
    }

    private func row(_ p: RelayPerson) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(p.online ? Color.green : Color.secondary.opacity(0.35)).frame(width: 7, height: 7).padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).font(.callout.weight(.medium))
                Text(status(p)).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(shown.contains(p.id) ? p.code : String(p.code.prefix(5)) + "••••••••")
                        .font(.caption.monospaced()).textSelection(.enabled)
                    Button(shown.contains(p.id) ? tr("隐藏", "Hide") : tr("显示", "Show")) {
                        if shown.contains(p.id) { shown.remove(p.id) } else { shown.insert(p.id) }
                    }
                    Button(copied == p.id ? tr("已复制", "Copied") : tr("复制邀请", "Copy invite")) { copyInvite(p) }
                }
                .buttonStyle(.borderless).font(.caption)
            }
            Spacer(minLength: 4)
            if p.bound {
                Button(tr("解除绑定", "Unbind")) { hub.unbind(p.id) }.controlSize(.small)
                    .help(tr("让这个邀请码换绑到他的新电脑：下次哪台 Mac 先用就绑哪台", "Let the code move to their new computer: it binds to the next Mac that uses it"))
            }
            Button(tr("收回", "Revoke")) { removing = p }.controlSize(.small)
        }
    }

    private func status(_ p: RelayPerson) -> String {
        guard p.bound else { return tr("还没在 Mac 上用过", "Not used on a Mac yet") }
        var s = tr("绑定在：", "Bound to: ") + (p.device.isEmpty ? "Mac" : p.device)
        if p.online { s += tr(" · 在线", " · online") }
        else if let t = p.lastSeen {
            let f = RelativeDateTimeFormatter()
            f.locale = Locale(identifier: isEnglish ? "en" : "zh-Hans")
            s += tr(" · 最近在线 ", " · last seen ") + f.localizedString(for: t, relativeTo: Date())
        }
        return s
    }

    /// 复制一段可以直接发给对方的邀请
    private func copyInvite(_ p: RelayPerson) {
        let text = tr("""
            Convoy 手机远程邀请
            中继地址：\(hub.config.relay)
            邀请码：\(p.code)
            在 Convoy 侧栏顶部点手机图标，填进这两项，再打开「开启手机远程」。这个邀请码只能在一台 Mac 上用。
            """, """
            Convoy phone remote invite
            Relay address: \(hub.config.relay)
            Invite code: \(p.code)
            In Convoy, click the phone icon at the top of the sidebar, fill in both, then turn on phone remote. The code works on one Mac only.
            """)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = p.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == p.id { copied = nil } }
    }
}
