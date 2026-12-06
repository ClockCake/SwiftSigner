import SwiftUI
import UniformTypeIdentifiers

/// 证书管理页面：展示已导入证书与分钟级实时剩余有效时长，支持导入 .p12 与 .mobileprovision
struct CertificateListView: View {
    @EnvironmentObject private var store: SignerStore

    @State private var showingImportSheet = false
    @State private var selectedP12URL: URL?
    @State private var selectedProvisionURL: URL?
    @State private var password: String = ""
    @State private var customName: String = ""
    @State private var pickingType: PickTarget?
    @State private var errorMessage: String?

    enum PickTarget: Identifiable {
        case p12, provision
        var id: Int { hashValue }
    }

    var body: some View {
        NavigationStack {
            // 使用 TimelineView 每 60 秒自动触发一次参考时间推进，实现页面级实时倒计时
            TimelineView(.periodic(from: .now, by: 60)) { context in
                List {
                    if store.certificates.isEmpty {
                        ContentUnavailableView(
                            "暂无签名证书",
                            systemImage: "checkmark.seal",
                            description: Text("点击右上角“导入证书”，选择 .p12 与 .mobileprovision 文件后即可自动计算双源到期时间并进行 IPA 重签。")
                        )
                    } else {
                        Section {
                            ForEach(store.certificates) { cert in
                                CertificateRowView(
                                    cert: cert,
                                    referenceDate: context.date,
                                    isSelected: store.selectedCertificateID == cert.id
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    store.selectedCertificateID = cert.id
                                }
                            }
                            .onDelete { indexSet in
                                for index in indexSet {
                                    store.deleteCertificate(store.certificates[index])
                                }
                            }
                        } footer: {
                            Text("提示：系统会同时比对 .p12 证书（X.509 NotAfter）与 .mobileprovision 描述文件的到期时间，并以较早到期者作为有效剩余时长基准。点击任意证书可设为当前默认签名证书。")
                        }
                    }
                }
            }
            .navigationTitle("证书与有效期")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        errorMessage = nil
                        showingImportSheet = true
                    } label: {
                        Label("导入证书", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingImportSheet) {
                importSheetView
            }
        }
    }

    private var importSheetView: some View {
        NavigationStack {
            Form {
                Section("1. 选择证书与描述文件") {
                    Button {
                        pickingType = .p12
                    } label: {
                        HStack {
                            Label("P12 证书", systemImage: "key.fill")
                            Spacer()
                            Text(selectedP12URL?.lastPathComponent ?? "选择 .p12 文件")
                                .foregroundStyle(selectedP12URL == nil ? .secondary : .primary)
                                .lineLimit(1)
                        }
                    }

                    Button {
                        pickingType = .provision
                    } label: {
                        HStack {
                            Label("描述文件", systemImage: "doc.badge.gearshape")
                            Spacer()
                            Text(selectedProvisionURL?.lastPathComponent ?? "选择 .mobileprovision")
                                .foregroundStyle(selectedProvisionURL == nil ? .secondary : .primary)
                                .lineLimit(1)
                        }
                    }
                }

                Section {
                    SecureField("请输入 P12 证书密码（无密码可留空）", text: $password)
                    TextField("自定义备注名称（可选，默认使用团队名）", text: $customName)
                } header: {
                    Text("2. 证书凭据")
                } footer: {
                    Text("证书密码将使用 iOS 系统钥匙串（Keychain）加密保存，绝不以明文写入本地磁盘。")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("导入证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingImportSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        performImport()
                    }
                    .bold()
                    .disabled(selectedP12URL == nil || selectedProvisionURL == nil)
                }
            }
            .fileImporter(
                isPresented: Binding(
                    get: { pickingType != nil },
                    set: { if !$0 { pickingType = nil } }
                ),
                allowedContentTypes: [.data, .item]
            ) { result in
                switch result {
                case .success(let url):
                    switch pickingType {
                    case .p12: selectedP12URL = url
                    case .provision: selectedProvisionURL = url
                    case .none: break
                    }
                case .failure(let err):
                    errorMessage = "读取文件失败：\(err.localizedDescription)"
                }
                pickingType = nil
            }
        }
    }

    private func performImport() {
        guard let p12URL = selectedP12URL, let provURL = selectedProvisionURL else { return }
        do {
            try store.importCertificate(
                p12URL: p12URL,
                provisionURL: provURL,
                password: password,
                customName: customName
            )
            errorMessage = nil
            password = ""
            customName = ""
            selectedP12URL = nil
            selectedProvisionURL = nil
            showingImportSheet = false
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 单个证书行视图（高亮显示实时倒计时与证书作用域详情）
private struct CertificateRowView: View {
    let cert: CertificateProfile
    let referenceDate: Date
    let isSelected: Bool

    private var currentStatus: CertificateStatus {
        cert.status(at: referenceDate)
    }

    private var statusColor: Color {
        switch currentStatus {
        case .valid: return .green
        case .expiringSoon: return .orange
        case .expired: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.blue)
                }
                Text(cert.name)
                    .font(.headline)
                    .lineLimit(1)

                Spacer()

                Text(cert.remainingTimeText(at: referenceDate))
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(statusColor.opacity(0.15))
                    .foregroundStyle(statusColor)
                    .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                Text(cert.isWildcard ? "通配符证书" : "显式 App ID")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                if cert.provisionedDeviceCount > 0 {
                    Text("设备数：\(cert.provisionedDeviceCount) 台")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("企业 / 不限设备")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Text("团队：\(cert.teamName)\(cert.teamID.isEmpty ? "" : " (\(cert.teamID))")")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let explicitID = cert.explicitBundleID {
                Text("绑定标识：\(explicitID)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("有效截止：\(cert.expirationDate.formatted(date: .numeric, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(currentStatus == .expired ? .red : .secondary)

                if abs(cert.certificateExpirationDate.timeIntervalSince(cert.provisionExpirationDate)) > 60 {
                    Text("P12 到期：\(cert.certificateExpirationDate.formatted(date: .numeric, time: .omitted)) · 描述文件到期：\(cert.provisionExpirationDate.formatted(date: .numeric, time: .omitted))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
