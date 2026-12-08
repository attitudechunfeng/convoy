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
                    Text(tr("中继口令", "Relay token"))
                    SecureField(tr("部署中继时生成的口令", "The token generated when deploying the relay"), text: $token).textFieldStyle(.roundedBorder)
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
