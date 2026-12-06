import SwiftUI
import UniformTypeIdentifiers

/// 证书导入 / 更换弹窗入口上下文
enum CertificateSheetContext: Identifiable, Equatable {
    /// 新增导入一套证书并自动切换为当前默认证书
    case addNew
    /// 针对已有证书进行更换（默认进入整套替换，可在弹窗内切换为“仅更换描述文件”或“新增共存”）
    case replaceCertificate(CertificateProfile)
    /// 针对已有证书仅更换 .mobileprovision 描述文件
    case updateProvisionOnly(CertificateProfile)

    var id: String {
        switch self {
        case .addNew:
            return "add_new"
        case .replaceCertificate(let cert):
            return "replace_\(cert.id.uuidString)"
        case .updateProvisionOnly(let cert):
            return "update_prov_\(cert.id.uuidString)"
        }
    }
}

/// 跨页面复用的证书导入与更换 Sheet（供「签名页」「证书页」「设置页」统一调用）
struct CertificateImportSheet: View {
    @EnvironmentObject private var store: SignerStore
    @Environment(\.dismiss) private var dismiss

    let context: CertificateSheetContext
    var initialDroppedURLs: [URL] = []
    var onCompleted: ((CertificateProfile) -> Void)? = nil

    enum OperationMode: String, CaseIterable, Identifiable {
        case addNew = "新增并切换"
        case replaceAll = "替换当前证书"
        case updateProvision = "仅换描述文件"

        var id: String { rawValue }
    }

    enum PickTarget {
        case p12
        case provision
    }

    @State private var operationMode: OperationMode = .addNew
    @State private var isShowingFilePicker = false
    @State private var currentPickTarget: PickTarget = .p12

    @State private var stagedP12URL: URL?
    @State private var selectedP12Name: String?
    @State private var stagedProvisionURL: URL?
    @State private var selectedProvisionName: String?
    @State private var parsedProvisionPreview: ProvisionInfo?

    @State private var password: String = ""
    @State private var customName: String = ""
    @State private var errorMessage: String?

    private var targetCertificate: CertificateProfile? {
        switch context {
        case .addNew:
            return nil
        case .replaceCertificate(let cert), .updateProvisionOnly(let cert):
            return cert
        }
    }

    private var canSubmit: Bool {
        if operationMode == .updateProvision {
            return stagedProvisionURL != nil && targetCertificate != nil
        }
        return stagedP12URL != nil && stagedProvisionURL != nil
    }

    private var navigationTitleText: String {
        switch operationMode {
        case .addNew:
            return "导入新证书"
        case .replaceAll:
            return "更换证书与描述文件"
        case .updateProvision:
            return "更换描述文件"
        }
    }

    private var allowedContentTypesForCurrentTarget: [UTType] {
        switch currentPickTarget {
        case .p12:
            var types: [UTType] = [.pkcs12, .data, .item]
            if let p12Type = UTType(filenameExtension: "p12"), !types.contains(p12Type) {
                types.insert(p12Type, at: 0)
            }
            return types
        case .provision:
            var types: [UTType] = [.data, .item]
            if let provType = UTType(filenameExtension: "mobileprovision") {
                types.insert(provType, at: 0)
            }
            return types
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                Form {
                    if let cert = targetCertificate {
                        Section {
                            Picker("操作方式", selection: $operationMode) {
                                ForEach(OperationMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("目标证书：\(cert.name)")
                                    .font(.caption.weight(.semibold))
                                Text(modeDescriptionText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        } header: {
                            Text("更换方式")
                        }
                    }

                    Section {
                        if operationMode != .updateProvision {
                            Button {
                                presentPicker(for: .p12)
                            } label: {
                                HStack(spacing: 10) {
                                    Label("P12 私钥证书", systemImage: "key.fill")
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 8)
                                    Text(selectedP12Name ?? "点击选择 .p12")
                                        .font(.subheadline)
                                        .foregroundStyle(selectedP12Name == nil ? Color.secondary : Color.blue)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }

                        Button {
                            presentPicker(for: .provision)
                        } label: {
                            HStack(spacing: 10) {
                                Label("描述文件", systemImage: "doc.badge.gearshape")
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Text(selectedProvisionName ?? "点击选择 .mobileprovision")
                                    .font(.subheadline)
                                    .foregroundStyle(selectedProvisionName == nil ? Color.secondary : Color.blue)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    } header: {
                        Text(operationMode == .updateProvision ? "1. 选择新的描述文件" : "1. 选择证书与描述文件")
                    } footer: {
                        Text(
                            operationMode == .updateProvision
                                ? "适用于同一套 P12 证书新增设备 UDID 后，单独更新 .mobileprovision 描述文件（原证书密码自动保留）。"
                                : "支持选择任意自有个人开发、Ad-Hoc 或企业证书；iPad 分屏下也可直接拖入文件。"
                        )
                    }

                    if let preview = parsedProvisionPreview {
                        Section {
                            LabeledContent("开发团队", value: preview.teamName)
                                .font(.caption)
                            LabeledContent("作用域", value: preview.isWildcard ? "通配符 (\(preview.applicationIdentifier))" : "显式 (\(preview.explicitBundleID ?? preview.applicationIdentifier))")
                                .font(.caption)
                            LabeledContent("授权设备", value: preview.provisionedDevices.isEmpty ? "企业级 / 不限设备" : "\(preview.provisionedDevices.count) 台 UDID")
                                .font(.caption)
                            LabeledContent("描述文件到期", value: preview.expirationDate.formatted(date: .numeric, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(preview.expirationDate <= Date() ? Color.red : Color.primary)
                        } header: {
                            Text("描述文件预检")
                        }
                    }

                    Section {
                        if operationMode != .updateProvision {
                            SecureField("请输入 P12 证书密码（无密码可留空）", text: $password)
                        }
                        TextField("自定义备注名称（可选，默认使用团队名）", text: $customName)
                    } header: {
                        Text("2. 凭据与备注")
                    } footer: {
                        Text("密码仅加密存储于系统钥匙串（Keychain），完成后将自动切换为当前使用的签名证书。")
                    }

                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.footnote)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .dropDestination(for: URL.self) { urls, _ in
                    handleDroppedURLs(urls)
                }
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmButtonTitle) {
                        performSubmit()
                    }
                    .bold()
                    .disabled(!canSubmit)
                }
            }
            // 注意：isPresented 与 currentPickTarget 彻底解耦，防止关闭选择器时提前清空枚举导致选完无响应
            .fileImporter(
                isPresented: $isShowingFilePicker,
                allowedContentTypes: allowedContentTypesForCurrentTarget
            ) { result in
                switch result {
                case .success(let url):
                    stageSelectedFile(url, for: currentPickTarget)
                case .failure(let err):
                    errorMessage = "读取文件失败：\(err.localizedDescription)"
                }
            }
            .onAppear {
                switch context {
                case .addNew:
                    operationMode = .addNew
                case .replaceCertificate(let cert):
                    operationMode = .replaceAll
                    if customName.isEmpty, cert.name != cert.teamName {
                        customName = cert.name
                    }
                case .updateProvisionOnly(let cert):
                    operationMode = .updateProvision
                    if customName.isEmpty, cert.name != cert.teamName {
                        customName = cert.name
                    }
                }
                if !initialDroppedURLs.isEmpty {
                    _ = handleDroppedURLs(initialDroppedURLs)
                }
            }
            .onDisappear {
                cleanupStagedFiles()
            }
        }
    }

    private var confirmButtonTitle: String {
        switch operationMode {
        case .addNew:
            return "导入并启用"
        case .replaceAll:
            return "确认替换"
        case .updateProvision:
            return "更新描述文件"
        }
    }

    private var modeDescriptionText: String {
        switch operationMode {
        case .addNew:
            return "保留原证书不删除，导入新证书并立即切换为当前默认签名证书。"
        case .replaceAll:
            return "使用新的 .p12 与 .mobileprovision 直接替换该证书（校验通过后自动移除旧证书）。"
        case .updateProvision:
            return "保留原 .p12 证书与密码不变，仅替换其关联的 .mobileprovision 描述文件。"
        }
    }

    private func presentPicker(for target: PickTarget) {
        errorMessage = nil
        currentPickTarget = target
        isShowingFilePicker = true
    }

    /// 供外部分屏拖拽文件进入弹窗时直接预填充
    func ingestInitialDroppedURLs(_ urls: [URL]) {
        _ = handleDroppedURLs(urls)
    }

    private func handleDroppedURLs(_ urls: [URL]) -> Bool {
        var matched = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "p12" || ext == "pfx" {
                stageSelectedFile(url, for: .p12)
                matched = true
            } else if ext == "mobileprovision" || ext == "provisionprofile" {
                stageSelectedFile(url, for: .provision)
                matched = true
            }
        }
        return matched
    }

    private func stageSelectedFile(_ url: URL, for target: PickTarget) {
        errorMessage = nil
        do {
            let displayName = url.lastPathComponent
            switch target {
            case .p12:
                let staged = try store.stageSecurityScopedFile(url, prefix: "sheet_p12")
                if let old = stagedP12URL {
                    try? FileManager.default.removeItem(at: old)
                }
                stagedP12URL = staged
                selectedP12Name = displayName

            case .provision:
                let staged = try store.stageSecurityScopedFile(url, prefix: "sheet_prov")
                let data = try Data(contentsOf: staged)
                let preview = try ProvisionParser.parse(data: data)

                if let old = stagedProvisionURL {
                    try? FileManager.default.removeItem(at: old)
                }
                stagedProvisionURL = staged
                selectedProvisionName = displayName
                parsedProvisionPreview = preview

                if preview.expirationDate <= Date() {
                    errorMessage = "所选描述文件已于 \(preview.expirationDate.formatted(date: .numeric, time: .omitted)) 过期，建议更换有效描述文件。"
                }
            }
        } catch {
            errorMessage = "读取所选文件失败：\(error.localizedDescription)"
        }
    }

    private func performSubmit() {
        errorMessage = nil
        do {
            let resultProfile: CertificateProfile
            switch operationMode {
            case .addNew:
                guard let p12 = stagedP12URL, let prov = stagedProvisionURL else { return }
                resultProfile = try store.importCertificate(
                    p12URL: p12,
                    provisionURL: prov,
                    password: password,
                    customName: customName
                )

            case .replaceAll:
                guard let target = targetCertificate, let p12 = stagedP12URL, let prov = stagedProvisionURL else { return }
                resultProfile = try store.replaceCertificate(
                    target,
                    p12URL: p12,
                    provisionURL: prov,
                    password: password,
                    customName: customName
                )

            case .updateProvision:
                guard let target = targetCertificate, let prov = stagedProvisionURL else { return }
                resultProfile = try store.updateProvisioningProfile(
                    for: target,
                    provisionURL: prov,
                    customName: customName
                )
            }

            onCompleted?(resultProfile)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func cleanupStagedFiles() {
        if let p12 = stagedP12URL {
            try? FileManager.default.removeItem(at: p12)
            stagedP12URL = nil
        }
        if let prov = stagedProvisionURL {
            try? FileManager.default.removeItem(at: prov)
            stagedProvisionURL = nil
        }
    }
}
