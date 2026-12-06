import SwiftUI
import UniformTypeIdentifiers

/// IPA 重签名操作页（支持原包自动预检、应用信息修改、dylib 注入与不兼容插件清理）
struct SignIPAView: View {
    @EnvironmentObject private var store: SignerStore

    @State private var selectedIPAURL: URL?
    @State private var selectedDylibURL: URL?
    @State private var inspectedMeta: AppBundleMetadata?
    @State private var isInspectingIPA = false

    @State private var customAppName: String = ""
    @State private var customBundleID: String = ""
    @State private var customVersion: String = ""

    @State private var removeWatchApp: Bool = true
    @State private var removeExtensions: Bool = false
    @State private var enableFileSharing: Bool = false

    @State private var activePicker: FilePickTarget?
    @State private var isSigning = false
    @State private var signingStageText: String = ""
    @State private var signingProgress: Double = 0
    @State private var statusMessage: String?
    @State private var isStatusError = false

    enum FilePickTarget: Identifiable {
        case ipa, dylib
        var id: Int { hashValue }
    }

    private var activeCert: CertificateProfile? {
        store.certificates.first { $0.id == store.selectedCertificateID } ?? store.certificates.first
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("1. 选择待签名 IPA") {
                    Button {
                        activePicker = .ipa
                    } label: {
                        HStack {
                            Label("IPA 安装包", systemImage: "shippingbox")
                            Spacer()
                            if isInspectingIPA {
                                ProgressView()
                            } else {
                                Text(selectedIPAURL?.lastPathComponent ?? "点击从“文件”导入 .ipa")
                                    .foregroundStyle(selectedIPAURL == nil ? .secondary : .primary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if let meta = inspectedMeta {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("原应用名：\(meta.appName)")
                                .font(.caption)
                            Text("原 Bundle ID：\(meta.bundleID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("原版本号：\(meta.shortVersion) (\(meta.buildVersion))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("2. 签名证书选择") {
                    if store.certificates.isEmpty {
                        Label("尚未导入任何证书，请先前往“证书”页面导入。", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                    } else {
                        Picker("使用证书", selection: Binding(
                            get: { activeCert?.id ?? UUID() },
                            set: { store.selectedCertificateID = $0 }
                        )) {
                            ForEach(store.certificates) { cert in
                                Text("\(cert.name)（\(cert.remainingTimeText)）")
                                    .tag(cert.id)
                            }
                        }

                        if let cert = activeCert {
                            if cert.status == .expired {
                                Label("该证书或描述文件已过期，无法用于签名，请更换其他有效证书。", systemImage: "xmark.octagon.fill")
                                    .foregroundStyle(.red)
                                    .font(.caption)
                            } else if let explicitID = cert.explicitBundleID {
                                Label("当前为显式描述文件，未手动填写时将自动对齐 Bundle ID 为 \(explicitID)", systemImage: "info.circle")
                                    .foregroundStyle(.blue)
                                    .font(.caption)
                            }
                        }
                    }
                }

                Section("3. 自定义包信息（可选）") {
                    TextField(
                        inspectedMeta.map { "应用名称（默认：\($0.appName)）" } ?? "修改应用名称（留空保持原样）",
                        text: $customAppName
                    )
                    TextField(
                        activeCert?.explicitBundleID.map { "Bundle ID（默认对齐：\($0)）" }
                            ?? inspectedMeta.map { "Bundle ID（默认：\($0.bundleID)）" }
                            ?? "修改 Bundle ID（留空保持原样）",
                        text: $customBundleID
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    TextField(
                        inspectedMeta.map { "版本号（默认：\($0.shortVersion)）" } ?? "修改版本号（留空保持原样）",
                        text: $customVersion
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }

                Section {
                    Toggle("移除 Watch 手表端组件", isOn: $removeWatchApp)
                    Toggle("移除 PlugIns 应用扩展插件", isOn: $removeExtensions)
                    Toggle("开启“文件”应用文档共享", isOn: $enableFileSharing)

                    HStack {
                        Button {
                            activePicker = .dylib
                        } label: {
                            HStack {
                                Label("注入动态库 (.dylib)", systemImage: "puzzlepiece.extension")
                                Spacer()
                                Text(selectedDylibURL?.lastPathComponent ?? "未选择（可选）")
                                    .foregroundStyle(selectedDylibURL == nil ? .secondary : .primary)
                                    .lineLimit(1)
                            }
                        }
                        if selectedDylibURL != nil {
                            Button(role: .destructive) {
                                selectedDylibURL = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("4. 高级清理与动态库注入")
                } footer: {
                    if let meta = inspectedMeta, meta.hasPlugIns {
                        Text("检测到该 IPA 含有 PlugIns 扩展组件。若使用个人/普通描述文件安装后提示完整性验证失败，建议勾选“移除 PlugIns 应用扩展插件”。")
                    } else {
                        Text("移除 Watch 或不兼容的 PlugIns 可有效避免重签后因特殊 Entitlements 权限冲突导致无法安装。")
                    }
                }

                Section {
                    Button {
                        startSigning()
                    } label: {
                        HStack {
                            Spacer()
                            if isSigning {
                                ProgressView().padding(.trailing, 8)
                                Text(signingStageText.isEmpty ? "正在重签名..." : signingStageText)
                            } else {
                                Image(systemName: "signature")
                                Text("立即执行 zsign 重签名")
                                    .bold()
                            }
                            Spacer()
                        }
                    }
                    .disabled(
                        isSigning ||
                        isInspectingIPA ||
                        selectedIPAURL == nil ||
                        activeCert == nil ||
                        activeCert?.status == .expired
                    )

                    if isSigning {
                        ProgressView(value: signingProgress, total: 1.0)
                            .tint(.blue)
                    }
                }

                if let statusMessage {
                    Section("执行结果") {
                        Label(
                            statusMessage,
                            systemImage: isStatusError ? "xmark.circle.fill" : "checkmark.circle.fill"
                        )
                        .font(.footnote)
                        .foregroundStyle(isStatusError ? .red : .green)
                    }
                }
            }
            .navigationTitle("IPA 签名")
            .fileImporter(
                isPresented: Binding(
                    get: { activePicker != nil },
                    set: { if !$0 { activePicker = nil } }
                ),
                allowedContentTypes: [.data, .item]
            ) { result in
                let target = activePicker
                activePicker = nil
                switch result {
                case .success(let url):
                    switch target {
                    case .ipa:
                        handleSelectedIPA(url)
                    case .dylib:
                        selectedDylibURL = url
                    case .none:
                        break
                    }
                case .failure(let error):
                    isStatusError = true
                    statusMessage = "读取文件失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func handleSelectedIPA(_ url: URL) {
        selectedIPAURL = url
        inspectedMeta = nil
        statusMessage = nil
        isInspectingIPA = true

        Task {
            do {
                let meta = try await store.inspectIPA(at: url)
                inspectedMeta = meta
                // 若检测到包含扩展且当前证书为显式 ID，默认建议开启移除扩展以避免 BundleID 冲突
                if meta.hasPlugIns, activeCert?.isWildcard == false {
                    removeExtensions = true
                }
            } catch {
                isStatusError = true
                statusMessage = "预检 IPA 信息失败：\(error.localizedDescription)"
            }
            isInspectingIPA = false
        }
    }

    private func startSigning() {
        guard let ipaURL = selectedIPAURL, let cert = activeCert else { return }
        isSigning = true
        signingProgress = 0.02
        signingStageText = SigningStage.preparing.rawValue
        statusMessage = nil
        isStatusError = false

        Task {
            do {
                let record = try await store.signIPA(
                    ipaURL: ipaURL,
                    certificate: cert,
                    customAppName: customAppName,
                    customBundleID: customBundleID,
                    customVersion: customVersion,
                    dylibURL: selectedDylibURL,
                    removeWatchApp: removeWatchApp,
                    removeExtensions: removeExtensions,
                    enableFileSharing: enableFileSharing
                ) { stage, progress in
                    Task { @MainActor in
                        signingStageText = stage.rawValue
                        signingProgress = progress
                    }
                }
                isStatusError = false
                statusMessage = "签名成功：\(record.appName)（\(record.bundleID)，\(record.formattedFileSize)），请前往“已签应用”一键安装。"
            } catch {
                isStatusError = true
                statusMessage = "签名失败：\(error.localizedDescription)"
            }
            isSigning = false
        }
    }
}
