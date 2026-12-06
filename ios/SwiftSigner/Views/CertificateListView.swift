import SwiftUI
import UniformTypeIdentifiers

/// 证书管理页面：支持多套证书自由切换、单独更新描述文件、整套替换证书、iPad 分屏拖拽导入与自适应主从仪表盘
struct CertificateListView: View {
    @EnvironmentObject private var store: SignerStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var onJumpToSign: (() -> Void)? = nil

    @State private var activeSheetContext: CertificateSheetContext?
    @State private var pendingDroppedURLs: [URL] = []
    @State private var isCertDropTargeted = false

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
                                                onUpdateProvision: {
                                                    pendingDroppedURLs = []
                                                    activeSheetContext = .updateProvisionOnly(cert)
                                                },
                                                onReplaceCertificate: {
                                                    pendingDroppedURLs = []
                                                    activeSheetContext = .replaceCertificate(cert)
                                                },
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
                                                onJumpToSign: onJumpToSign,
                                                onReplaceOrImport: {
                                                    pendingDroppedURLs = []
                                                    activeSheetContext = .replaceCertificate(active)
                                                }
                                            )
                                        }

                                        certificateCardsStack(referenceDate: context.date)

                                        Text("系统支持同时管理并随时切换多套自定义证书，也支持对已有证书单独更新 .mobileprovision 描述文件。自动取 .p12（X.509 NotAfter）与描述文件较早到期者实时倒计时。")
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
                                pendingDroppedURLs = []
                                activeSheetContext = .addNew
                            } label: {
                                Label("导入证书", systemImage: "plus")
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
                    nav.triggerImportCertSheet = false
                    pendingDroppedURLs = []
                    activeSheetContext = .addNew
                }
            }
            .sheet(item: $activeSheetContext) { sheetCtx in
                CertificateImportSheet(
                    context: sheetCtx,
                    initialDroppedURLs: pendingDroppedURLs
                )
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

            Text("您可随时手动导入任意自有 .p12 与 .mobileprovision 证书；若通过网页重签安装，也可一键恢复随包预置证书。")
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
                    pendingDroppedURLs = []
                    activeSheetContext = .addNew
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
                    onUpdateProvision: {
                        pendingDroppedURLs = []
                        activeSheetContext = .updateProvisionOnly(cert)
                    },
                    onReplace: {
                        pendingDroppedURLs = []
                        activeSheetContext = .replaceCertificate(cert)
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

    private func handleDroppedCertificateURLs(_ urls: [URL]) -> Bool {
        let validURLs = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "p12" || ext == "pfx" || ext == "mobileprovision" || ext == "provisionprofile"
        }
        guard !validURLs.isEmpty else { return false }

        pendingDroppedURLs = validURLs
        if activeSheetContext == nil {
            activeSheetContext = .addNew
        }
        return true
    }
}

/// 紧凑屏顶部的当前默认激活证书横幅
private struct ActiveCertSummaryBanner: View {
    let cert: CertificateProfile
    let referenceDate: Date
    let onJumpToSign: (() -> Void)?
    let onReplaceOrImport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                        Text("当前激活证书")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(cert.isBuiltInFromWeb ? "网页预置" : "自定义导入")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((cert.isBuiltInFromWeb ? Color.cyan : Color.blue).opacity(0.18))
                            .foregroundStyle(cert.isBuiltInFromWeb ? Color.cyan : Color.blue)
                            .clipShape(Capsule())
                    }
                    Text(cert.name)
                        .font(.subheadline.bold())
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(cert.remainingTimeText(at: referenceDate))
                        .font(.caption)
                        .foregroundStyle(cert.status(at: referenceDate) == .expired ? Color.red : Color.blue)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                Button {
                    onReplaceOrImport()
                } label: {
                    Label("更换证书 / 描述文件", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

                if let onJumpToSign, cert.status(at: referenceDate) != .expired {
                    Button {
                        onJumpToSign()
                    } label: {
                        Label("去签名", systemImage: "signature")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true, tint: .blue)
                    }
                    .buttonStyle(.plain)
                }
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
    let onUpdateProvision: () -> Void
    let onReplace: () -> Void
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
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                    .font(.body.weight(.semibold))
                    .padding(.top, 2)

                Text(cert.name)
                    .font(.subheadline.bold())
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 6)

                Text(cert.remainingTimeText(at: referenceDate))
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(statusColor.opacity(0.16))
                    .foregroundStyle(statusColor)
                    .clipShape(Capsule())
                    .fixedSize()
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
                } else {
                    Label("自定义导入", systemImage: "person.badge.key.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.14))
                        .foregroundStyle(.blue)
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
                    .lineLimit(1)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("团队：\(cert.teamName)\(cert.teamID.isEmpty ? "" : " (\(cert.teamID))")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text("截止：\(cert.expirationDate.formatted(date: .numeric, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(currentStatus == .expired ? Color.red : Color.secondary)
                }

                Spacer()

                Menu {
                    Button {
                        onSelect()
                    } label: {
                        Label("设为当前默认签名证书", systemImage: "checkmark.circle")
                    }

                    Button {
                        onUpdateProvision()
                    } label: {
                        Label("仅更换描述文件 (.mobileprovision)", systemImage: "doc.badge.arrow.up")
                    }

                    Button {
                        onReplace()
                    } label: {
                        Label("替换此证书 (.p12 + 描述文件)", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Divider()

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
    let onUpdateProvision: () -> Void
    let onReplaceCertificate: () -> Void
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
                        Label("来自网页重签自动预置 · 支持随时更换", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.cyan)
                    } else {
                        Label("用户自定义导入证书", systemImage: "person.badge.key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.blue)
                    }
                    Text(cert.name)
                        .font(.title3.bold())
                    Text(cert.remainingTimeText(at: referenceDate))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(status == .expired ? Color.red : Color.blue)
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

            HStack(spacing: 10) {
                Button {
                    onUpdateProvision()
                } label: {
                    Label("换描述文件", systemImage: "doc.badge.arrow.up")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

                Button {
                    onReplaceCertificate()
                } label: {
                    Label("替换整套证书", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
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
