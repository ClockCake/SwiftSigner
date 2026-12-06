import SwiftUI

/// 设置页面：支持 Light / Dark / 自动外观切换、网页预置证书状态恢复、自有 HTTPS OTA 域名配置与 iPad 宽屏居中双栏布局
struct SettingsView: View {
    @EnvironmentObject private var store: SignerStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var storageUsageText: String = "计算中..."
    @State private var showClearAllConfirm = false
    @State private var toastMessage: String?
    @State private var activeCertSheet: CertificateSheetContext?

    private var activeCertificate: CertificateProfile? {
        store.certificates.first { $0.id == store.selectedCertificateID } ?? store.certificates.first
    }

    private var isHTTPSValid: Bool {
        let trimmed = store.relayServerURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("https://") && trimmed.count > "https://".count
    }

    /// 应用对外短版本号（优先读取 Info.plist 的 CFBundleShortVersionString）
    private var appShortVersion: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "1.0.2" : raw
    }

    /// 应用内部构建号（读取 Info.plist 的 CFBundleVersion）
    private var appBuildVersion: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 完整版本展示文本（如 v1.0.2 (Build 3)）
    private var appVersionDetailText: String {
        appBuildVersion.isEmpty ? "v\(appShortVersion)" : "v\(appShortVersion) (Build \(appBuildVersion))"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                GeometryReader { proxy in
                    let tier = ViewportTier(width: proxy.size.width, horizontalSizeClass: horizontalSizeClass)

                    ScrollView {
                        if tier.isMultiColumn {
                            HStack(alignment: .top, spacing: tier.columnSpacing) {
                                VStack(spacing: 16) {
                                    appearanceGlassCard
                                    webBootstrapGlassCard
                                    notificationGlassCard
                                }
                                .frame(maxWidth: .infinity)

                                VStack(spacing: 16) {
                                    otaServerGlassCard
                                    storageGlassCard
                                    aboutGlassCard
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .frame(maxWidth: tier.maxContainerWidth)
                            .padding(.horizontal, tier.horizontalPadding)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity)
                        } else {
                            VStack(spacing: 16) {
                                appearanceGlassCard
                                webBootstrapGlassCard
                                otaServerGlassCard
                                notificationGlassCard
                                storageGlassCard
                                aboutGlassCard
                            }
                            .padding(.horizontal, tier.horizontalPadding)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .onAppear {
                refreshStorageUsage()
            }
            .onChange(of: store.importedRecords) { _, _ in
                refreshStorageUsage()
            }
            .onChange(of: store.signedRecords) { _, _ in
                refreshStorageUsage()
            }
            .confirmationDialog(
                "确认清空所有已签名的 IPA 安装包吗？",
                isPresented: $showClearAllConfirm,
                titleVisibility: .visible
            ) {
                Button("确认清空", role: .destructive) {
                    store.clearAllSignedIPAsAndTempCache()
                    refreshStorageUsage()
                    toastMessage = "已清空全部已签名 IPA 及临时缓存。"
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已导入的签名证书不会受到影响。")
            }
            .sheet(item: $activeCertSheet) { sheetCtx in
                CertificateImportSheet(context: sheetCtx) { cert in
                    toastMessage = "已启用证书「\(cert.name)」作为当前默认签名证书。"
                }
            }
        }
    }

    private var appearanceGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("外观模式与液态玻璃", systemImage: "sparkles.rectangle.stack.fill")
                .font(.subheadline.bold())

            Picker("外观主题", selection: $store.appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text("支持跟随系统或手动固定浅色 / 深色模式；在 iOS / iPadOS 26+ 自动启用原生 Liquid Glass 光学透镜渲染，iOS / iPadOS 18 自动启用多层高光折射玻璃。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var webBootstrapGlassCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("签名证书与预置凭据", systemImage: "icloud.and.arrow.down.fill")
                    .font(.subheadline.bold())
                Spacer()
                Text(store.hasEmbeddedWebCertificate ? "已内置默认包" : "自由导入")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((store.hasEmbeddedWebCertificate ? Color.cyan : Color.blue).opacity(0.18))
                    .foregroundStyle(store.hasEmbeddedWebCertificate ? Color.cyan : Color.blue)
                    .clipShape(Capsule())
            }

            if let current = activeCertificate {
                Text("当前正在使用：\(current.name)（\(current.isBuiltInFromWeb ? "网页预置" : "自定义导入")）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }

            Text(
                store.hasEmbeddedWebCertificate
                    ? "网页预置证书仅作为首次免导入默认项，不会限制更换。您可随时导入或替换任意自定义 .p12 与 .mobileprovision 证书，也可一键恢复网页预置证书。"
                    : "您可随时导入或切换多套自有 .p12 与 .mobileprovision 证书；若通过网页重签安装本应用，上传的证书也会随包自动挂载。"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    if let current = activeCertificate {
                        activeCertSheet = .replaceCertificate(current)
                    } else {
                        activeCertSheet = .addNew
                    }
                } label: {
                    Label("导入 / 更换证书", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.bold())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)

                if store.hasEmbeddedWebCertificate {
                    Button {
                        if (try? store.restoreEmbeddedBootstrapCertificate()) != nil {
                            toastMessage = "已成功恢复网页随包预置证书并设为默认。"
                        }
                    } label: {
                        Label("恢复随包预置证书", systemImage: "arrow.counterclockwise")
                            .font(.caption.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true, tint: .cyan)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var otaServerGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("自有 HTTPS OTA 中转服务", systemImage: "network.badge.shield.half.filled")
                .font(.subheadline.bold())

            VStack(alignment: .leading, spacing: 6) {
                Text("HTTPS 分发站域名")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("例如：https://sign.example.com", text: $store.relayServerURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline)
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("中转鉴权密钥（X-App-Secret，可选）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("与服务端 APP_SECRET 保持一致", text: $store.relayAppSecret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline)
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }

            if !isHTTPSValid {
                Label("OTA 协议要求必须使用受信任的 https:// 域名。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var notificationGlassCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $store.enableExpiryNotifications) {
                Label("证书到期前推送预警", systemImage: "bell.badge.fill")
                    .font(.subheadline.bold())
            }
            Text("在证书或描述文件到期前 7 天、3 天、1 天发送系统本地通知。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var storageGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("存储与缓存清理", systemImage: "internaldrive.fill")
                    .font(.subheadline.bold())
                Spacer()
                Text(storageUsageText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $store.autoCleanIPAAfterInstall) {
                    Label("安装后自动清理 IPA", systemImage: "externaldrive.badge.checkmark")
                        .font(.subheadline.bold())
                }
                Text("应用安装完成后自动删除本地安装包以释放空间，列表保留历史记录并置灰显示。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    store.cleanTemporaryDirectory()
                    refreshStorageUsage()
                    toastMessage = "已清理临时解压缓存。"
                } label: {
                    Text("清理临时缓存")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

                Button {
                    showClearAllConfirm = true
                } label: {
                    Text("清空已签 IPA")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: true, tint: .red)
                }
                .buttonStyle(.plain)
                .disabled(store.signedRecords.isEmpty)
                .opacity(store.signedRecords.isEmpty ? 0.5 : 1.0)
            }

            if let toastMessage {
                Label(toastMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var aboutGlassCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("关于 翎签 · SwiftPlume", systemImage: "info.circle.fill")
                    .font(.subheadline.bold())
                Spacer()
                Text("v\(appShortVersion)")
                    .font(.caption2.bold().monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.blue.opacity(0.16))
                    .foregroundStyle(Color.blue)
                    .clipShape(Capsule())
            }
            LabeledContent("应用名称", value: "翎签 (SwiftPlume)")
                .font(.caption)
            LabeledContent("当前版本", value: appVersionDetailText)
                .font(.caption.monospacedDigit())
            LabeledContent("平台适配", value: "iOS / iPadOS 18+ · iPhone Duo & iPad")
                .font(.caption)
            LabeledContent("外设交互", value: "分屏拖拽 · 触控板悬停 · 妙控键盘快捷键")
                .font(.caption)
            LabeledContent("签名内核", value: "zsign (C++17) + OpenSSL 3.6.5")
                .font(.caption)
            LabeledContent("凭据保护", value: "AES-256-GCM 预置 + Keychain")
                .font(.caption)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private func refreshStorageUsage() {
        storageUsageText = store.calculateStorageUsageText()
    }
}
