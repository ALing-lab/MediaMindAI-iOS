import SwiftUI
import UIKit

/// 添加网盘账号入口页（123云盘 / 光鸭云盘原生验证码 / WebDAV）。
public struct AddAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    public init() {}
    @State private var selectedProvider: ProviderKind?

    public var body: some View {
        NavigationStack {
            List {
                Section("选择网盘提供方") {
                    ForEach(ProviderKind.allCases) { kind in
                        Button {
                            AppHaptics.navigationRowOpened()
                            selectedProvider = kind
                        } label: {
                            HStack(spacing: 12) {
                                ProviderBadgeIcon(kind: kind)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(kind.label)
                                        .font(.headline)
                                        .foregroundStyle(Color(.label))
                                    Text(kind.loginHint)
                                        .font(.caption)
                                        .foregroundStyle(Color(.secondaryLabel))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color(.tertiaryLabel))
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .tint(Color(.label))
                    }
                }
            }
            .softTopScrollEdge()
            .secondaryPageBackground()
            .navigationTitle("添加云盘账号")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .navigationDestination(item: $selectedProvider) { kind in
                ProviderLoginForm(provider: kind) { dismiss() }
            }
        }
    }
}

struct ProviderLoginForm: View {
    let provider: ProviderKind
    var targetAccountId: String? = nil
    let onSuccess: () -> Void

    var body: some View {
        switch provider {
        case .p123: Pan123LoginView(targetAccountId: targetAccountId, onSuccess: onSuccess)
        case .guangya: GuangyaLoginView(targetAccountId: targetAccountId, onSuccess: onSuccess)
        case .webdav: WebDavLoginView(targetAccountId: targetAccountId, onSuccess: onSuccess)
        }
    }
}

private struct LoginButton: View {
    @Binding var busy: Bool
    var title = "登录"
    var progress = "登录中…"

    var body: some View {
        Button { busy = true } label: {
            HStack {
                Spacer()
                if busy { ProgressView().padding(.trailing, 6) }
                Text(busy ? progress : title).fontWeight(.semibold)
                Spacer()
            }
        }
        .disabled(busy)
    }
}

// MARK: - 光鸭云盘原生手机号 + 短信验证码登录（完整移植自 Android v0.5.77）

public struct GuangyaLoginView: View {
    public var targetAccountId: String? = nil
    public let onSuccess: () -> Void
    public init(targetAccountId: String? = nil, onSuccess: @escaping () -> Void) {
        self.targetAccountId = targetAccountId
        self.onSuccess = onSuccess
    }

    private enum LoginField: Hashable { case phone, code }
    @FocusState private var focusedField: LoginField?
    @State private var phone = ""
    @State private var smsCode = ""
    @State private var captchaToken = ""
    @State private var showCaptcha = false
    @State private var smsDeviceId = GuangyaDrive.randomDeviceId()
    @State private var resendAfter: Date?
    @State private var challenge: GySmsChallenge?
    @State private var sending = false
    @State private var submitting = false
    @State private var countdown = 0
    @State private var status = "使用手机号和短信验证码登录光鸭云盘"
    @State private var errorMsg: String?

    private var phoneInput: Binding<String> {
        Binding(get: { phone }, set: { value in
            guard challenge == nil, !sending, !submitting else { return }
            if (try? GuangyaDrive.validatedSmsPhone(value)) != (try? GuangyaDrive.validatedSmsPhone(phone)) {
                captchaToken = ""
                showCaptcha = false
            }
            phone = value
            errorMsg = nil
        })
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ProviderBadgeIcon(kind: .guangya, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("登录光鸭云盘").font(.headline)
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section(footer: Text("直接填 11 位中国大陆手机号（自动补 +86），也支持 +1 / +44 / +852 等国际号码。")) {
                HStack {
                    TextField("手机号（默认 +86）", text: phoneInput)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                        .focused($focusedField, equals: .phone)
                        .disabled(challenge != nil || sending || submitting)
                    if challenge != nil {
                        Button("更换号码") {
                            changePhone()
                        }
                            .buttonStyle(.borderless)
                            .disabled(sending || submitting)
                    }
                }

                HStack {
                    TextField("短信验证码", text: $smsCode)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($focusedField, equals: .code)
                        .disabled(submitting)
                    Button {
                        sending = true
                    } label: {
                        Text(countdown > 0 ? "\(countdown)s" : (sending ? "发送中…" : "获取验证码"))
                            .monospacedDigit()
                            .frame(minWidth: 76)
                            .contentTransition(.identity)
                    }
                    .transaction { $0.animation = nil }
                    .disabled(sending || submitting || countdown > 0 || phone.trimmingCharacters(in: .whitespaces).isEmpty)
                    .buttonStyle(.bordered)
                }

                if showCaptcha {
                    TextField("人机验证凭证（captcha_token，可选）", text: $captchaToken)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
            }

            if let errorMsg {
                Section {
                    Text(errorMsg).foregroundStyle(MMTheme.redErr).font(.footnote)
                }
            }

            Section {
                LoginButton(busy: $submitting)
                    .disabled(sending || challenge == nil || smsCode.trimmingCharacters(in: .whitespaces).count < 4)
            }
        }
        .softTopScrollEdge()
        .secondaryPageBackground()
        .navigationTitle("光鸭云盘登录")
        .navigationBarTitleDisplayMode(.inline)
        .viewRequest($sending, perform: requestSms)
        .viewRequest($submitting, perform: submitLogin)
        .task(id: resendAfter) {
            guard let deadline = resendAfter else { return }
            while !Task.isCancelled {
                countdown = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
                if countdown == 0 { return }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    private func changePhone() {
        guard !sending, !submitting else { return }
        challenge = nil
        smsDeviceId = GuangyaDrive.randomDeviceId()
        resendAfter = nil
        countdown = 0
        smsCode = ""
        captchaToken = ""
        showCaptcha = false
        errorMsg = nil
        status = "请输入新号码并获取验证码"
        focusedField = .phone
    }

    private func requestSms() async {
        guard !submitting, countdown == 0 else { return }
        let requestedPhone: String
        do {
            requestedPhone = try GuangyaDrive.validatedSmsPhone(phone)
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = error.localizedDescription
            focusedField = .phone
            return
        }
        focusedField = nil
        errorMsg = nil
        let codeBeforeSend = smsCode
        status = "正在发送短信验证码…"
        do {
            let res = try await GuangyaDrive.sendSmsCode(rawPhone: requestedPhone, deviceId: smsDeviceId, captchaToken: captchaToken)
            guard !Task.isCancelled else { return }
            guard res.phone == requestedPhone, (try? GuangyaDrive.validatedSmsPhone(phone)) == requestedPhone else {
                status = "请核对号码后重新获取验证码"
                return
            }
            challenge = res
            resendAfter = Date().addingTimeInterval(60)
            if smsCode == codeBeforeSend { smsCode = "" }
            countdown = 60
            status = "验证码已发送，请查收短信"
            focusedField = .code
        } catch let cap as GyCaptchaRequiredError {
            guard !Task.isCancelled else { return }
            showCaptcha = true
            errorMsg = cap.message
            status = "需要人机验证"
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = error.localizedDescription
            status = "发送失败"
        }
    }

    private func submitLogin() async {
        guard !sending else { return }
        guard let ch = challenge, (try? GuangyaDrive.validatedSmsPhone(phone)) == ch.phone else {
            errorMsg = "请为当前号码获取验证码后再登录"
            return
        }
        errorMsg = nil
        status = "正在校验验证码并验证账号…"
        do {
            let creds = try await GuangyaDrive.verifySmsLogin(challenge: ch, code: smsCode)
            try Task.checkCancellation()
            let probe = GuangyaDrive(accountId: "validate", initialCreds: creds)
            let verified = await probe.ping()
            try Task.checkCancellation()
            guard verified else { throw DriveError.unauthorized("凭据验证失败（根目录探测未通过），请重试") }
            let suffix = creds.sub.isEmpty ? "账号" : String(creds.sub.suffix(4))
            try AccountStore.shared.upsert(
                provider: .guangya,
                label: "光鸭 · \(suffix)",
                extra: creds.sub.isEmpty ? [:] : ["sub": creds.sub],
                secret: GuangyaDrive.encodeCreds(creds),
                targetId: targetAccountId,
                dedupeSub: creds.sub
            )
            status = "登录成功"
            onSuccess()
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = error.localizedDescription
            status = "登录失败"
        }
    }
}

// MARK: - 123 云盘登录（原生账号密码直连）

public struct Pan123LoginView: View {
    public var targetAccountId: String? = nil
    public let onSuccess: () -> Void
    public init(targetAccountId: String? = nil, onSuccess: @escaping () -> Void) {
        self.targetAccountId = targetAccountId
        self.onSuccess = onSuccess
    }

    @State private var passport = ""
    @State private var password = ""
    @State private var busy = false
    @State private var errorMsg: String?

    public var body: some View {
        Form {
            Section(footer: Text("手机号不带 +86；密码不会保存在本机。")) {
                TextField("手机号或邮箱", text: $passport)
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $password).textContentType(.password)
            }
            if let errorMsg {
                Section { Text(errorMsg).foregroundStyle(MMTheme.redErr).font(.footnote) }
            }
            Section {
                LoginButton(busy: $busy)
                    .disabled(passport.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
            }
        }
        .disabled(busy)
        .viewRequest($busy, perform: loginPassword)
        .softTopScrollEdge()
        .secondaryPageBackground()
        .navigationTitle("123 云盘登录")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func loginPassword() async {
        errorMsg = nil
        do {
            let token = try await Pan123Drive.loginPassport(passport, password: password)
            try Task.checkCancellation()
            password = ""
            let probe = Pan123Drive(accountId: "validate", token: token)
            let verified = await probe.ping()
            try Task.checkCancellation()
            guard verified else { throw DriveError.unauthorized("Token 探测失败，请重新登录") }
            let suffix = String(passport.suffix(4))
            try AccountStore.shared.upsert(provider: .p123, label: "123 · \(suffix.isEmpty ? "账号" : suffix)",
                                           secret: token, targetId: targetAccountId)
            onSuccess()
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - WebDAV 登录（1:1 对齐 Android WebDavFormScreen：WebDavAddress 实时解析 + 示例速填 + check() + TOFU 证书指纹弹窗）

public struct WebDavLoginView: View {
    public var targetAccountId: String? = nil
    public let onSuccess: () -> Void
    public init(targetAccountId: String? = nil, onSuccess: @escaping () -> Void) {
        self.targetAccountId = targetAccountId
        self.onSuccess = onSuccess
    }

    @State private var label = ""
    @State private var baseUrl = "https://"
    @State private var username = ""
    @State private var password = ""
    @State private var trustSelfSigned = false
    @State private var certPin = ""
    @State private var showHelp = false
    @State private var busy = false
    @State private var errorMsg: String?
    @State private var testStatus: String?
    @State private var pendingUntrusted: CertPinning.UntrustedCertError?

    private var addrInfo: WebDavAddress.Info {
        WebDavAddress.describe(baseUrl)
    }

    private var isLan: Bool {
        guard let host = URL(string: baseUrl)?.host else { return false }
        return DriveRateProfile.isLanHost(host)
    }

    private var canSubmit: Bool {
        !busy && !addrInfo.error && baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).count > 10
    }

    public var body: some View {
        Form {
            Section {
                TextField("服务器地址（http:// 或 https://）", text: $baseUrl)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text(addrInfo.text)
                    .font(.caption)
                    .foregroundStyle(addrInfo.error ? MMTheme.redErr : .secondary)

                TextField("用户名", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $password).textContentType(.password)
                TextField("显示名称（可选，如 家里 NAS）", text: $label)
            } header: {
                Text("WebDAV 服务器")
            } footer: {
                Text(isLan
                     ? "已识别为局域网 NAS，将自动启用 8 路极速扫描与高并发写入。密码仅保存于本机 Keychain。"
                     : "远程 WebDAV（如 OpenList/AList）将自动启用 AIMD 防风控保护。密码仅保存于本机 Keychain。")
            }

            Section {
                DisclosureGroup("怎么填？查看常见 NAS / Alist 示例", isExpanded: $showHelp) {
                    Text(WebDavAddress.help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)

                    ForEach(Array(WebDavAddress.examples.enumerated()), id: \.offset) { _, ex in
                        Button {
                            baseUrl = ex.url
                        } label: {
                            HStack {
                                Text(ex.label).font(.caption.weight(.medium)).foregroundStyle(.primary)
                                Spacer()
                                Text(ex.url).font(.caption.monospaced()).foregroundStyle(MMTheme.accent)
                            }
                        }
                    }
                }
            }

            if baseUrl.lowercased().hasPrefix("https://") {
                Section {
                    Toggle("信任自签名 HTTPS 证书（TOFU 固定指纹）", isOn: $trustSelfSigned)
                    if trustSelfSigned {
                        TextField("SHA-256 指纹（留空则首次连接时弹窗确认）", text: $certPin)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("自签名证书安全选项")
                } footer: {
                    Text("仅信任你明确确认过的那一张服务器证书，绝不盲目放行未知证书。")
                }
            }

            if let testStatus {
                Section { Text(testStatus).foregroundStyle(MMTheme.greenOk).font(.footnote) }
            }
            if let errorMsg {
                Section { Text(errorMsg).foregroundStyle(MMTheme.redErr).font(.footnote) }
            }

            Section {
                LoginButton(busy: $busy, title: "验证并保存", progress: "正在验证连接…")
                    .disabled(!canSubmit)
            }
        }
        .disabled(busy)
        .viewRequest($busy, perform: connect)
        .softTopScrollEdge()
        .secondaryPageBackground()
        .navigationTitle("WebDAV 配置")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "确认信任此自签名证书？",
            isPresented: Binding(
                get: { pendingUntrusted != nil },
                set: { if !$0 { pendingUntrusted = nil } }
            ),
            presenting: pendingUntrusted
        ) { cert in
            Button("信任并固定此指纹") {
                trustSelfSigned = true
                certPin = cert.fingerprint
                pendingUntrusted = nil
                busy = true
            }
            Button("取消", role: .cancel) {
                pendingUntrusted = nil
            }
        } message: { cert in
            Text("服务器 \(cert.host) 的证书未被系统信任。\n\nSHA-256 指纹：\n\(cert.fingerprint)\n\n确认是你的 NAS 后再信任。")
        }
    }

    private func connect() async {
        errorMsg = nil
        testStatus = nil
        let trimmedUrl = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let pin = trustSelfSigned ? CertPinning.normalize(certPin) : nil
            let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = password
            let probe = try WebDavDrive(
                accountId: "validate",
                baseUrl: trimmedUrl,
                username: user,
                password: secret,
                pinnedFingerprint: pin
            )
            let count = try await probe.check()
            try Task.checkCancellation()
            let host = URL(string: trimmedUrl)?.host ?? "WebDAV"
            let title = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "WebDAV · \(host)" : label.trimmingCharacters(in: .whitespacesAndNewlines)
            try AccountStore.shared.upsert(
                provider: .webdav,
                label: title,
                extra: [
                    "baseUrl": trimmedUrl,
                    "user": user,
                    "certPin": pin ?? "",
                ],
                secret: secret,
                targetId: targetAccountId
            )
            testStatus = "连接成功（根目录共 \(count) 项）"
            onSuccess()
        } catch let untrusted as CertPinning.UntrustedCertError {
            guard !Task.isCancelled else { return }
            if trustSelfSigned {
                pendingUntrusted = untrusted
                errorMsg = "需要确认并固定服务器证书指纹"
            } else {
                errorMsg = "服务器使用自签名证书（\(untrusted.host)）。如需信任请打开上方「信任自签名 HTTPS 证书」开关后重试。"
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = "连接失败：\(error.localizedDescription)"
        }
    }
}
