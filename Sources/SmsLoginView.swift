import SwiftUI

/// 短信登录页（SMS tab）：手机号 → 发码 → 输码提交 → 自动拿 key 入库
struct SmsLoginView: View {
    @EnvironmentObject private var store: KeyStore
    @State private var phone = ""
    @State private var code = ""
    @State private var secret: String?
    @State private var running: [Step] = []
    @State private var status = ""
    @State private var statusError = false
    @State private var gotKey: String?

    private enum Step: String, CaseIterable {
        case send = "发送验证码"
        case check = "验证码校验"
        case login = "v1/login"
        case create = "获取 Key"
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("手机号")) {
                    TextField("11 位手机号", text: $phone)
                        .keyboardType(.phonePad)
                        .disabled(isBusy)
                    Button(action: sendCode) {
                        HStack {
                            Text(secret == nil ? "1. 发送验证码" : "重新发送验证码")
                            if running.contains(.send) { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(phone.count != 11 || running.contains(.send))
                }
                Section(header: Text("验证码")) {
                    TextField("短信验证码", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)   // iOS 原生 OTP 自动填充
                        .disabled(secret == nil || isBusy)
                    Button(action: checkAndProceed) {
                        HStack {
                            Text("2. 提交并获取 Key")
                            if running.contains(.check) || running.contains(.login) || running.contains(.create) {
                                Spacer(); ProgressView()
                            }
                        }
                    }
                    .disabled(secret == nil || code.isEmpty || isBusy)
                }
                if !status.isEmpty {
                    Section {
                        Text(status)
                            .font(.footnote)
                            .foregroundColor(statusError ? .red : .secondary)
                    }
                }
                if let key = gotKey {
                    Section(header: Text("获取成功")) {
                        HStack {
                            Text(key).font(.system(.footnote, design: .monospaced))
                            Spacer()
                            Button { UIPasteboard.general.string = key } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button("存入 Key 库") {
                            store.upsert(ZKey(name: "本机·移动云", key: key))
                            status = "已存入 Key 库（Key 页可查额度）"
                            statusError = false
                            gotKey = nil
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                Section(header: Text("说明"), footer: Text("仅移动云（公网）模式。获取的 key 与 PC 端同账号共用。发码有频控，请勿频繁操作。").font(.caption2)) {
                    EmptyView()
                }
            }
            .navigationTitle("SMS")
        }
    }

    private var isBusy: Bool { !running.isEmpty }

    private func setStatus(_ s: String, error: Bool = false) {
        status = s; statusError = error
    }

    private func sendCode() {
        let ph = phone.trimmingCharacters(in: .whitespaces)
        guard ph.count == 11, ph.allSatisfy({ $0.isNumber }) else {
            setStatus("请输入 11 位手机号", error: true); return
        }
        setStatus("正在发送验证码…")
        Task {
            running.append(.send)
            do {
                let s = try await SmsLoginService.sendCode(phone: ph)
                await MainActor.run {
                    secret = s
                    setStatus("验证码已发送（secret 已留存）")
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch {
                await MainActor.run {
                    setStatus("发码失败: \(error.localizedDescription)", error: true)
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
            await MainActor.run { running.removeAll { $0 == .send } }
        }
    }

    private func checkAndProceed() {
        let ph = phone.trimmingCharacters(in: .whitespaces)
        guard let s = secret else { return }
        setStatus("校验验证码…")
        Task {
            do {
                running.append(.check)
                let cred = try await SmsLoginService.checkCode(phone: ph, code: code, secret: s)
                await MainActor.run { setStatus("验证码通过（ak/sk 已解密），登录中…") }
                running.append(.login)
                let (org, team) = try await SmsLoginService.v1Login(cred)
                var c = cred
                if org != "未配置" { c.organization = org }
                if team != "未配置" { c.team = team }
                await MainActor.run { setStatus("登录成功，获取 API Key…") }
                running.append(.create)
                let key = try await SmsLoginService.getOrCreate(c, org: c.organization, team: c.team)
                await MainActor.run {
                    running.removeAll()
                    gotKey = key
                    setStatus("完成！key 如下，点击「存入 Key 库」保存")
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch {
                await MainActor.run {
                    running.removeAll()
                    setStatus("失败: \(error.localizedDescription)", error: true)
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
    }
}
