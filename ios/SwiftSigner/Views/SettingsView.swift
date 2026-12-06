import SwiftUI

/// 设置页面：配置自有 HTTPS 分发中转地址、通知提醒开关与存储缓存清理
struct SettingsView: View {
    @EnvironmentObject private var store: SignerStore

    @State private var storageUsageText: String = "计算中..."
    @State private var showClearAllConfirm = false
    @State private var toastMessage: String?

    private var isHTTPSValid: Bool {
        let trimmed = store.relayServerURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("https://") && trimmed.count > "https://".count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("HTTPS 后端域名")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("例如：https://sign.example.com", text: $store.relayServerURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("中转接口鉴权密钥（X-App-Secret，可选）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("与服务端 APP_SECRET 环境变量保持一致", text: $store.relayAppSecret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if !isHTTPSValid {
                        Label("苹果 iOS OTA 安装协议强制要求使用受信任的 HTTPS 域名，请以 https:// 开头。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("自有 OTA 安装服务配置")
                } footer: {
                    Text("在“已签应用”中点击“安装”时，App 会将重签后的 IPA 上传至该地址的 /api/relay 接口，动态生成 manifest.plist 并唤起系统安装，全程不经过任何第三方公共平台。")
                }

                Section {
                    Toggle("证书到期前自动推送通知", isOn: $store.enableExpiryNotifications)
                } header: {
                    Text("有效期预警")
                } footer: {
                    Text("开启后，系统将在已导入证书到期前 7 天、3 天、1 天发送本地通知提醒续签。")
                }

                Section("存储与缓存管理") {
                    HStack {
                        Text("已签安装包与临时缓存占用")
                        Spacer()
                        Text(storageUsageText)
                            .foregroundStyle(.secondary)
                    }

                    Button("清理临时解压残余文件") {
                        store.cleanTemporaryDirectory()
                        refreshStorageUsage()
                        toastMessage = "已清理临时工作目录缓存。"
                    }

                    Button("清空全部已签 IPA 与缓存", role: .destructive) {
                        showClearAllConfirm = true
                    }
                    .disabled(store.signedRecords.isEmpty)
                }

                if let toastMessage {
                    Section {
                        Label(toastMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                Section("关于 SwiftSigner") {
                    LabeledContent("签名内核", value: "zsign (C++17) + OpenSSL 3.6")
                    LabeledContent("压缩引擎", value: "ZIPFoundation 流式归档")
                    LabeledContent("凭据保护", value: "iOS 系统 Keychain 硬件级隔离")
                }
            }
            .navigationTitle("设置")
            .onAppear {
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
        }
    }

    private func refreshStorageUsage() {
        storageUsageText = store.calculateStorageUsageText()
    }
}
