import SwiftUI
import UniformTypeIdentifiers

/// 证书管理页面：支持液态玻璃卡片、iPad 分屏拖拽导入 .p12/.mobileprovision、iPhone Duo 与 iPad Pro 自适应主从仪表盘
struct CertificateListView: View {
    @EnvironmentObject private var store: SignerStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var onJumpToSign: (() -> Void)? = nil

    @State private var showingImportSheet = false
    @State private var selectedP12URL: URL?
    @State private var selectedProvisionURL: URL?
    @State private var password: String = ""
    @State private var customName: String = ""
    @State private var pickingType: PickTarget?
    @State private var errorMessage: String?
    @State private var isCertDropTargeted = false

    enum PickTarget: Identifiable {
        case p12, provision
        var id: Int { hashValue }
    }

    private var activeCertificate: CertificateProfile? {
        store.certificates.first { $0.id == store.selectedCertificateID } ?? store.certificates.first
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                TimelineView(.periodic(from: .now, by: 60)) { context in
                    GeometryReader { proxy in
                        let tier = ViewportTier(width: proxy.size.width, horizontalSizeClass: horizontalSizeClass)

                        Group {
                            if store.certificates.isEmpty {
                                emptyStateView
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else if tier.isMultiColumn {
                                // iPhone Duo 展开内屏 / iPad 分屏与全屏横竖屏：自适应主从双栏工作台
                                HStack(alignment: .top, spacing: tier.columnSpacing) {
                                    ScrollView {
                                        certificateCardsStack(referenceDate: context.date)
                                            .padding(.vertical, 12)
                                    }
                                    .frame(maxWidth: min(460, proxy.size.width * tier.primaryPaneRatio))

                                    ScrollView {
                                        if let cert = activeCertificate {
                                            CertificateInspectorPanel(
                                                cert: cert,
                                                referenceDate: context.date,
                                                onUseForSigning: { onJumpToSign?() },
                                                onDelete: { store.deleteCertificate(cert) }
                                            )
                                            .padding(.vertical, 12)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .frame(maxWidth: tier.maxContainerWidth)
                                .padding(.horizontal, tier.horizontalPadding)
                                .frame(maxWidth: .infinity)
                            } else {
                                // 直板 iPhone / iPhone Duo 外屏 / iPad Slide Over 悬浮小窗：紧凑单列
                                ScrollView {
                                    VStack(spacing: 16) {
                                        if let active = activeCertificate {
                                            ActiveCertSummaryBanner(
                                                cert: active,
                                                referenceDate: context.date,
                                                onJumpToSign: onJumpToSign
                                            )
                                        }

                                        certificateCardsStack(referenceDate: context.date)

                                        Text("系统自动比对 .p12 证书（X.509 NotAfter）与 .mobileprovision 的到期时间，并以较早到期者实时倒计时。在 iPad 分屏下可直接将证书文件拖入本页快速导入。")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.bottom, 20)
                                    }
                                    .padding(.horizontal, tier.horizontalPadding)
                                    .padding(.top, 10)
                                }
                            }
                        }
                    }
                }
            }
            // 支持 iPad 分屏从“文件”App 直接将 .p12 与 .mobileprovision 拖入主视图唤起导入
            .dropDestination(for: URL.self) { urls, _ in
                handleDroppedCertificateURLs(urls)
            } isTargeted: { targeted in
                isCertDropTargeted = targeted
            }
            .overlay {
                if isCertDropTargeted {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.cyan, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                        .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("证书与有效期")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    AdaptiveGlassCluster(spacing: 8) {
                        HStack(spacing: 8) {
                            ThemeQuickSwitchMenu(mode: $store.appearanceMode)

                            Button {
                                errorMessage = nil
                                showingImportSheet = true
                            } label: {
                                Label("导入", systemImage: "plus")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .liquidGlassCapsule(interactive: true, tint: .blue)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .onChange(of: nav.triggerImportCertSheet) { _, shouldOpen in
                if shouldOpen {
                    errorMessage = nil
                    showingImportSheet = true
                    nav.triggerImportCertSheet = false
                }
            }
            .sheet(isPresented: $showingImportSheet) {
                importSheetView
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 46))
                .foregroundStyle(.blue.gradient)

            Text("暂无签名证书")
                .font(.title3.bold())

            Text("若通过网页在线重签安装，您的证书将在首次启动时自动挂载；在 iPad 分屏模式下也可直接从“文件”拖入 .p12 与 .mobileprovision 文件。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)

            HStack(spacing: 12) {
                if store.hasEmbeddedWebCertificate {
                    Button {
                        _ = try? store.restoreEmbeddedBootstrapCertificate()
                    } label: {
                        Label("恢复网页默认证书", systemImage: "arrow.counterclockwise.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(interactive: true, tint: .cyan)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    showingImportSheet = true
                } label: {
                    Label("手动导入证书", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(28)
        .liquidGlassCard(cornerRadius: 28)
        .padding(20)
    }

    private func certificateCardsStack(referenceDate: Date) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(store.certificates) { cert in
                CertificateGlassCard(
                    cert: cert,
                    referenceDate: referenceDate,
                    isSelected: activeCertificate?.id == cert.id,
                    onSelect: {
                        withAnimation(.snappy(duration: 0.25)) {
                            store.selectedCertificateID = cert.id
                        }
                    },
                    onDelete: {
                        withAnimation(.snappy(duration: 0.25)) {
                            store.deleteCertificate(cert)
                        }
                    }
                )
            }
        }
    }

    private var importSheetView: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                Form {
                    Section {
                        Button {
                            pickingType = .p12
                        } label: {
                            HStack {
                                Label("P12 证书", systemImage: "key.fill")
                                Spacer()
                                Text(selectedP12URL?.lastPathComponent ?? "点击选择或拖入 .p12")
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
                                Text(selectedProvisionURL?.lastPathComponent ?? "点击选择或拖入 .mobileprovision")
                                    .foregroundStyle(selectedProvisionURL == nil ? .secondary : .primary)
                                    .lineLimit(1)
                            }
                        }
                    } header: {
                        Text("1. 选择证书与描述文件")
                    } footer: {
                        Text("iPad 用户可直接从分屏的“文件”App 将两个文件拖入此窗口自动识别。")
                    }

                    Section {
                        SecureField("请输入 P12 证书密码（无密码可留空）", text: $password)
                        TextField("自定义备注名称（可选，默认使用团队名）", text: $customName)
                    } header: {
                        Text("2. 证书凭据")
                    } footer: {
                        Text("证书密码将使用系统钥匙串（Keychain）硬件级加密隔离保存。")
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
                    handleDroppedCertificateURLs(urls)
                }
            }
            .navigationTitle("导入新证书")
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

    private func handleDroppedCertificateURLs(_ urls: [URL]) -> Bool {
        var matched = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "p12" || ext == "pfx" {
                selectedP12URL = url
                matched = true
            } else if ext == "mobileprovision" || ext == "provisionprofile" {
                selectedProvisionURL = url
                matched = true
            }
        }
        if matched && !showingImportSheet {
            errorMessage = nil
            showingImportSheet = true
        }
        return matched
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

/// 紧凑屏顶部的当前默认激活证书横幅
private struct ActiveCertSummaryBanner: View {
    let cert: CertificateProfile
    let referenceDate: Date
    let onJumpToSign: (() -> Void)?

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.10), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: cert.remainingFraction(at: referenceDate))
                    .stroke(
                        AngularGradient(colors: [.cyan, .blue, .indigo], center: .center),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                Image(systemName: cert.isBuiltInFromWeb ? "sparkles" : "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(.blue)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("当前默认证书")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if cert.isBuiltInFromWeb {
                        Text("网页默认预置")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundStyle(.cyan)
                            .clipShape(Capsule())
                    }
                }
                Text(cert.name)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Text(cert.remainingTimeText(at: referenceDate))
                    .font(.caption)
                    .foregroundStyle(cert.status(at: referenceDate) == .expired ? .red : .blue)
            }

            Spacer()

            if let onJumpToSign, cert.status(at: referenceDate) != .expired {
                Button {
                    onJumpToSign()
                } label: {
                    Text("去签名")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22, tint: .blue)
    }
}

/// 单张液态玻璃证书卡片
private struct CertificateGlassCard: View {
    let cert: CertificateProfile
    let referenceDate: Date
    let isSelected: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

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
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? .blue : .secondary)
                    .font(.body.weight(.semibold))

                Text(cert.name)
                    .font(.headline)
                    .lineLimit(1)

                Spacer()

                Text(cert.remainingTimeText(at: referenceDate))
                    .font(.caption.bold())
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(statusColor.opacity(0.16))
                    .foregroundStyle(statusColor)
                    .clipShape(Capsule())
            }

            HStack(spacing: 6) {
                if cert.isBuiltInFromWeb {
                    Label("网页上传免导", systemImage: "icloud.and.arrow.down.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.16))
                        .foregroundStyle(.cyan)
                        .clipShape(Capsule())
                }

                Text(cert.isWildcard ? "通配符证书" : "显式 App ID")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())

                Text(cert.provisionedDeviceCount > 0 ? "\(cert.provisionedDeviceCount) 台 UDID" : "企业 / 不限设备")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("团队：\(cert.teamName)\(cert.teamID.isEmpty ? "" : " (\(cert.teamID))")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text("截止：\(cert.expirationDate.formatted(date: .numeric, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(currentStatus == .expired ? .red : .secondary)
                }

                Spacer()

                Menu {
                    Button {
                        onSelect()
                    } label: {
                        Label("设为默认签名证书", systemImage: "checkmark.circle")
                    }
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("删除该证书", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
            }
        }
        .padding(16)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        .onTapGesture(perform: onSelect)
        .liquidGlassCard(
            cornerRadius: 20,
            interactive: false,
            tint: isSelected ? .blue : nil
        )
    }
}

/// iPhone Duo 展开内屏与 iPad 右侧常驻的全息证书有效期透视面板
private struct CertificateInspectorPanel: View {
    let cert: CertificateProfile
    let referenceDate: Date
    let onUseForSigning: () -> Void
    let onDelete: () -> Void

    private var status: CertificateStatus {
        cert.status(at: referenceDate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 18) {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.10), lineWidth: 8)
                    Circle()
                        .trim(from: 0, to: cert.remainingFraction(at: referenceDate))
                        .stroke(
                            AngularGradient(colors: [.cyan, .blue, .indigo], center: .center),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 2) {
                        Text("\(Int(cert.remainingFraction(at: referenceDate) * 100))%")
                            .font(.subheadline.bold().monospacedDigit())
                        Text("余量")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 78, height: 78)

                VStack(alignment: .leading, spacing: 6) {
                    if cert.isBuiltInFromWeb {
                        Label("来自网页重签自动预置 · 免二次导入", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.cyan)
                    }
                    Text(cert.name)
                        .font(.title3.bold())
                    Text(cert.remainingTimeText(at: referenceDate))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(status == .expired ? .red : .blue)
                }

                Spacer()
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("开发团队").font(.caption).foregroundStyle(.secondary)
                    Text("\(cert.teamName) \(cert.teamID.isEmpty ? "" : "(\(cert.teamID))")").font(.caption.weight(.medium))
                }
                GridRow {
                    Text("X.509 通用名").font(.caption).foregroundStyle(.secondary)
                    Text(cert.certCommonName).font(.caption.weight(.medium))
                }
                GridRow {
                    Text("应用作用域").font(.caption).foregroundStyle(.secondary)
                    Text(cert.isWildcard ? "通配符 (\(cert.applicationIdentifier))" : "显式 (\(cert.explicitBundleID ?? cert.applicationIdentifier))")
                        .font(.caption.monospaced())
                }
                GridRow {
                    Text("P12 证书到期").font(.caption).foregroundStyle(.secondary)
                    Text(cert.certificateExpirationDate.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                }
                GridRow {
                    Text("描述文件到期").font(.caption).foregroundStyle(.secondary)
                    Text(cert.provisionExpirationDate.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                }
                GridRow {
                    Text("授权设备数量").font(.caption).foregroundStyle(.secondary)
                    Text(cert.provisionedDeviceCount > 0 ? "\(cert.provisionedDeviceCount) 台已注册 UDID" : "企业级 / 不限设备").font(.caption)
                }
            }

            HStack(spacing: 12) {
                Button {
                    onUseForSigning()
                } label: {
                    Label("使用此证书签名 IPA", systemImage: "signature")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
                .disabled(status == .expired)

                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.semibold))
                        .padding(12)
                        .liquidGlassCapsule(interactive: true, tint: .red)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(24)
        .liquidGlassCard(cornerRadius: 26)
    }
}
