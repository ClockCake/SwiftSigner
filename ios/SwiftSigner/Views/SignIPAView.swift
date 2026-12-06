import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// IPA 重签名工作台：支持本地文件/远程 URL 双通道导入 IPA、原地切换或更换签名证书、iPad 分屏拖拽与双栏工作台
struct SignIPAView: View {
    @EnvironmentObject private var store: SignerStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var onSignedSuccess: (() -> Void)? = nil

    // MARK: - 文件选择与动态库状态（isPresented 与 target 独立存储，避免关闭选择器时清空枚举）
    enum FilePickTarget {
        case ipa
        case dylib
    }

    @State private var isShowingFileImporter = false
    @State private var currentPickTarget: FilePickTarget = .ipa

    @State private var stagedDylibURL: URL?
    @State private var selectedDylibName: String?

    // MARK: - 本地导入与远程 URL 下载状态
    @State private var isImportingIPA = false
    @State private var isIPADropTargeted = false

    @State private var showRemoteURLPanel = false
    @State private var remoteIPAURLInput: String = ""
    @State private var isDownloadingRemoteIPA = false
    @State private var remoteDownloadProgress: IPADownloadProgress?
    @State private var remoteDownloadError: String?
    @State private var remoteDownloadTask: Task<Void, Never>?

    // MARK: - 证书快捷导入/更换弹窗状态
    @State private var activeCertSheet: CertificateSheetContext?

    // MARK: - 签名定制参数与状态
    @State private var customAppName: String = ""
    @State private var customBundleID: String = ""
    @State private var customVersion: String = ""

    @State private var removeWatchApp: Bool = true
    @State private var removeExtensions: Bool = false
    @State private var enableFileSharing: Bool = false

    @State private var isSigning = false
    @State private var signingStageText: String = ""
    @State private var signingProgress: Double = 0
    @State private var statusMessage: String?
    @State private var isStatusError = false
    @State private var latestSignedRecord: SignedIPARecord?
    @State private var isInstallingLatest = false

    private var activeCert: CertificateProfile? {
        store.certificates.first { $0.id == store.selectedCertificateID } ?? store.certificates.first
    }

    /// 当前选中的有效（未清理）源 IPA 记录
    private var selectedImportedIPA: ImportedIPARecord? {
        if let selectedID = store.selectedImportedIPAID,
           let matched = store.importedRecords.first(where: { $0.id == selectedID }),
           !store.isImportedIPACleaned(matched) {
            return matched
        }
        return store.importedRecords.first(where: { !store.isImportedIPACleaned($0) })
    }

    private var allowedContentTypesForCurrentPicker: [UTType] {
        switch currentPickTarget {
        case .ipa:
            var types: [UTType] = [.archive, .zip, .data, .item]
            if let ipaType = UTType(filenameExtension: "ipa"), !types.contains(ipaType) {
                types.insert(ipaType, at: 0)
            }
            return types
        case .dylib:
            return [.data, .item]
        }
    }

    private var isBusyWithIPA: Bool {
        isImportingIPA || isDownloadingRemoteIPA
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                GeometryReader { proxy in
                    let tier = ViewportTier(width: proxy.size.width, horizontalSizeClass: horizontalSizeClass)

                    ScrollView {
                        if tier.isMultiColumn {
                            // iPhone Duo 展开内屏 / iPad 分屏与横竖屏全屏：左右双屏并行工作台
                            HStack(alignment: .top, spacing: tier.columnSpacing) {
                                VStack(spacing: 16) {
                                    ipaSourceGlassCard
                                    certificateSelectionGlassCard
                                }
                                .frame(maxWidth: min(500, proxy.size.width * tier.primaryPaneRatio))

                                VStack(spacing: 16) {
                                    customizationGlassCard
                                    advancedOptionsGlassCard
                                    actionConsoleGlassCard
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .frame(maxWidth: tier.maxContainerWidth)
                            .padding(.horizontal, tier.horizontalPadding)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity)
                        } else {
                            // 外屏 / 直板 / Slide Over 小窗：单列液态玻璃卡片流
                            VStack(spacing: 16) {
                                ipaSourceGlassCard
                                certificateSelectionGlassCard
                                customizationGlassCard
                                advancedOptionsGlassCard
                                actionConsoleGlassCard
                            }
                            .padding(.horizontal, tier.horizontalPadding)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                handleDroppedFiles(urls)
            } isTargeted: { targeted in
                isIPADropTargeted = targeted
            }
            .navigationTitle("IPA 签名")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ThemeQuickSwitchMenu(mode: $store.appearanceMode)
                }
            }
            .onChange(of: nav.triggerPickIPADialog) { _, shouldOpen in
                if shouldOpen {
                    nav.triggerPickIPADialog = false
                    presentFilePicker(for: .ipa)
                }
            }
            .fileImporter(
                isPresented: $isShowingFileImporter,
                allowedContentTypes: allowedContentTypesForCurrentPicker
            ) { result in
                switch result {
                case .success(let url):
                    switch currentPickTarget {
                    case .ipa:
                        handleSelectedIPA(url)
                    case .dylib:
                        handleSelectedDylib(url)
                    }
                case .failure(let error):
                    isStatusError = true
                    statusMessage = "读取文件失败：\(error.localizedDescription)"
                }
            }
            .sheet(item: $activeCertSheet) { sheetContext in
                CertificateImportSheet(context: sheetContext) { updatedCert in
                    store.selectedCertificateID = updatedCert.id
                    if let selected = selectedImportedIPA, selected.hasPlugIns, !updatedCert.isWildcard {
                        removeExtensions = true
                    }
                }
            }
        }
    }

    // MARK: - 1. 源 IPA 导入与远程 URL 下载面板

    private var ipaSourceGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("1. 导入源 IPA", systemImage: "shippingbox.fill")
                    .font(.subheadline.bold())
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isIPADropTargeted {
                    Text("松手导入")
                        .font(.caption2.bold())
                        .foregroundStyle(.cyan)
                }

                // 远程 URL 下载入口
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        remoteDownloadError = nil
                        showRemoteURLPanel.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showRemoteURLPanel ? "chevron.up" : "link.badge.plus")
                        Text("URL 下载")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true, tint: showRemoteURLPanel ? .cyan : nil)
                }
                .buttonStyle(.plain)
                .disabled(isDownloadingRemoteIPA)

                // 本地文件选择入口
                Button {
                    presentFilePicker(for: .ipa)
                } label: {
                    HStack(spacing: 4) {
                        if isImportingIPA {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "folder.badge.plus")
                        }
                        Text(isImportingIPA ? "读取中..." : "本地导入")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
                .disabled(isBusyWithIPA)
            }

            // 远程 URL 下载展开面板
            if showRemoteURLPanel || isDownloadingRemoteIPA {
                remoteDownloadInlinePanel
            }

            if store.importedRecords.isEmpty {
                emptyIPASourcePrompt
            } else {
                let rowHeight: CGFloat = 72
                let listHeight = min(CGFloat(store.importedRecords.count) * rowHeight, 4 * rowHeight + 24)

                List {
                    ForEach(store.importedRecords) { item in
                        let isCleaned = store.isImportedIPACleaned(item)
                        let isSelected = !isCleaned && selectedImportedIPA?.id == item.id

                        ImportedIPARowView(
                            item: item,
                            isSelected: isSelected,
                            isCleaned: isCleaned,
                            onTap: {
                                if isCleaned {
                                    isStatusError = false
                                    statusMessage = "「\(item.appName)」原包已在安装完成后自动删除并置灰保留记录；如需重签请重新导入或下载 IPA。"
                                } else {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        store.selectedImportedIPAID = item.id
                                    }
                                    if item.hasPlugIns, activeCert?.isWildcard == false {
                                        removeExtensions = true
                                    }
                                }
                            }
                        )
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                withAnimation(.snappy(duration: 0.25)) {
                                    store.deleteImportedRecord(item)
                                }
                            } label: {
                                Label(isCleaned ? "删除记录" : "删除", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            if !isCleaned {
                                Button {
                                    store.selectedImportedIPAID = item.id
                                } label: {
                                    Label("选为当前待签名 IPA", systemImage: "checkmark.circle")
                                }
                            }
                            Button(role: .destructive) {
                                withAnimation(.snappy(duration: 0.25)) {
                                    store.deleteImportedRecord(item)
                                }
                            } label: {
                                Label(isCleaned ? "移除此历史记录" : "删除导入的 IPA", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDisabled(store.importedRecords.count <= 4)
                .frame(height: listHeight)
            }

            if let selected = selectedImportedIPA {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前待签原包：\(selected.appName)（\(selected.formattedFileSize)）")
                        .font(.caption.weight(.medium))
                    Text("原 Bundle ID：\(selected.bundleID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Text("原版本号：\(selected.version) (\(selected.buildVersion))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }

            Label(
                store.autoCleanIPAAfterInstall
                    ? "已开启“安装后自动清理 IPA”：应用安装完成后将自动删除原包并置灰保留记录。"
                    : "支持本地文件、远程直链下载与系统分享导入；左滑可删除条目。",
                systemImage: store.autoCleanIPAAfterInstall ? "checkmark.seal.fill" : "hand.draw.fill"
            )
            .font(.caption2)
            .foregroundStyle(store.autoCleanIPAAfterInstall ? Color.cyan : Color.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22, tint: isIPADropTargeted ? .cyan : nil)
    }

    /// 远程 URL 输入与流式下载进度内嵌面板
    private var remoteDownloadInlinePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.subheadline)
                    .foregroundStyle(.cyan)

                TextField("输入或粘贴 .ipa 远程直链 (http / https)", text: $remoteIPAURLInput)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline)
                    .disabled(isDownloadingRemoteIPA)
                    .submitLabel(.go)
                    .onSubmit {
                        startRemoteIPADownload()
                    }

                if !remoteIPAURLInput.isEmpty && !isDownloadingRemoteIPA {
                    Button {
                        remoteIPAURLInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                if !isDownloadingRemoteIPA {
                    Button {
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            remoteIPAURLInput = clip
                            remoteDownloadError = nil
                        }
                    } label: {
                        Text("粘贴")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.cyan.opacity(0.16), in: Capsule())
                            .foregroundStyle(.cyan)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            if isDownloadingRemoteIPA {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ProgressView()
                            .controlSize(.mini)
                        Text(remoteDownloadProgress?.formattedProgressText ?? "正在连接远程服务器并读取 IPA...")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("取消下载") {
                            cancelRemoteIPADownload()
                        }
                        .font(.caption2.bold())
                        .foregroundStyle(.red)
                        .buttonStyle(.plain)
                    }

                    if let fraction = remoteDownloadProgress?.fractionCompleted {
                        ProgressView(value: fraction, total: 1.0)
                            .tint(.cyan)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(.cyan)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        startRemoteIPADownload()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.circle.fill")
                            Text("下载到本地并导入")
                                .font(.caption.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(interactive: true, tint: .cyan)
                    }
                    .buttonStyle(.plain)
                    .disabled(remoteIPAURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isImportingIPA)
                    .opacity(remoteIPAURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1.0)

                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            remoteDownloadError = nil
                            showRemoteURLPanel = false
                        }
                    } label: {
                        Text("收起")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let remoteDownloadError {
                Label(remoteDownloadError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(Color.cyan.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.cyan.opacity(0.25), lineWidth: 0.8)
        )
    }

    /// 尚无导入记录时的双入口引导区
    private var emptyIPASourcePrompt: some View {
        VStack(spacing: 8) {
            Button {
                presentFilePicker(for: .ipa)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.badge.plus")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .frame(width: 40, height: 40)
                        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isImportingIPA ? "正在读取并解析本地 IPA..." : "从手机“文件”选择本地 .ipa")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("支持系统“分享到 翎签”、iPad 分屏拖入与 ⌘O 导入")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    if isImportingIPA {
                        ProgressView()
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(
                    (isIPADropTargeted ? Color.cyan.opacity(0.16) : Color.primary.opacity(0.05)),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .hoverEffect(.highlight)
            }
            .buttonStyle(.plain)
            .disabled(isBusyWithIPA)

            if !showRemoteURLPanel && !isDownloadingRemoteIPA {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        remoteDownloadError = nil
                        showRemoteURLPanel = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.title3)
                            .foregroundStyle(.cyan)
                            .frame(width: 40, height: 40)
                            .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("输入远程 URL 直链下载 .ipa")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("输入 http / https 链接直接下载 IPA 包体到本地")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(
                        Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .hoverEffect(.highlight)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 2. 签名证书选择与原地更换卡片（彻底解决长文本截断并支持自由更换证书）

    private var certificateSelectionGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("2. 签名证书", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.bold())

                Spacer(minLength: 4)

                // 原地更换/导入证书快捷菜单按钮
                Menu {
                    Button {
                        activeCertSheet = .addNew
                    } label: {
                        Label("导入新证书 (.p12 + 描述文件)", systemImage: "plus.circle")
                    }

                    if let cert = activeCert {
                        Button {
                            activeCertSheet = .updateProvisionOnly(cert)
                        } label: {
                            Label("仅更换当前描述文件 (.mobileprovision)", systemImage: "doc.badge.arrow.up")
                        }

                        Button {
                            activeCertSheet = .replaceCertificate(cert)
                        } label: {
                            Label("替换当前整套证书", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }

                    Divider()

                    Button {
                        nav.selectedTab = .certificates
                    } label: {
                        Label("前往“证书”页面管理全部", systemImage: "list.bullet.rectangle")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("更换 / 导入")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
            }

            if store.certificates.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label("尚未检测到可用证书，可立即导入自有 .p12 与 .mobileprovision 证书。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            activeCertSheet = .addNew
                        } label: {
                            Label("手动导入证书", systemImage: "plus.circle.fill")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .liquidGlassCapsule(interactive: true, tint: .blue)
                        }
                        .buttonStyle(.plain)

                        if store.hasEmbeddedWebCertificate {
                            Button {
                                _ = try? store.restoreEmbeddedBootstrapCertificate()
                            } label: {
                                Label("恢复网页预置证书", systemImage: "arrow.counterclockwise")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule(interactive: true, tint: .cyan)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if let cert = activeCert {
                // 使用自定义多行自适应 Menu 替代原生受限高度的 Picker，避免长证书名上下被裁剪
                Menu {
                    Section("切换已导入的签名证书") {
                        ForEach(store.certificates) { item in
                            Button {
                                store.selectedCertificateID = item.id
                                if let selected = selectedImportedIPA, selected.hasPlugIns, !item.isWildcard {
                                    removeExtensions = true
                                }
                            } label: {
                                HStack {
                                    Text("\(item.name)（\(item.remainingTimeText)）")
                                    if item.id == cert.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }

                    Section("更换或新增证书") {
                        Button {
                            activeCertSheet = .addNew
                        } label: {
                            Label("导入新证书并启用...", systemImage: "plus.circle")
                        }

                        Button {
                            activeCertSheet = .updateProvisionOnly(cert)
                        } label: {
                            Label("仅更换描述文件 (.mobileprovision)...", systemImage: "doc.badge.arrow.up")
                        }

                        Button {
                            activeCertSheet = .replaceCertificate(cert)
                        } label: {
                            Label("替换当前整套证书...", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                } label: {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: certStatusIcon(for: cert))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(certStatusColor(for: cert))
                            .frame(width: 36, height: 36)
                            .background(
                                certStatusColor(for: cert).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )

                        VStack(alignment: .leading, spacing: 5) {
                            Text(cert.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 6) {
                                Text(cert.remainingTimeText)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(certStatusColor(for: cert))

                                Text("·")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                Text(cert.isBuiltInFromWeb ? "网页默认" : "自定义导入")
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((cert.isBuiltInFromWeb ? Color.cyan : Color.blue).opacity(0.15))
                                    .foregroundStyle(cert.isBuiltInFromWeb ? Color.cyan : Color.blue)
                                    .clipShape(Capsule())

                                Text(cert.isWildcard ? "通配符" : "显式 ID")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.bold())
                            .foregroundStyle(.blue)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if cert.status == .expired {
                    Label("当前证书已过期，请点击右上角“更换 / 导入”切换有效证书。", systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let explicitID = cert.explicitBundleID {
                    Label("显式 App ID 证书：留空时将自动对齐 Bundle ID 为 \(explicitID)", systemImage: "info.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private func certStatusColor(for cert: CertificateProfile) -> Color {
        switch cert.status {
        case .valid: return .blue
        case .expiringSoon: return .orange
        case .expired: return .red
        }
    }

    private func certStatusIcon(for cert: CertificateProfile) -> String {
        switch cert.status {
        case .valid: return cert.isBuiltInFromWeb ? "sparkles" : "checkmark.seal.fill"
        case .expiringSoon: return "exclamationmark.triangle.fill"
        case .expired: return "xmark.octagon.fill"
        }
    }

    // MARK: - 3. 自定义信息与 4. 高级选项

    private var customizationGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("3. 自定义应用信息（可选）", systemImage: "pencil.and.scribble")
                .font(.subheadline.bold())

            VStack(spacing: 10) {
                TextField(
                    selectedImportedIPA.map { "应用名称（默认：\($0.appName)）" } ?? "修改桌面应用名称（留空保持原样）",
                    text: $customAppName
                )
                .padding(11)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))

                TextField(
                    activeCert?.explicitBundleID.map { "Bundle ID（默认对齐：\($0)）" }
                        ?? selectedImportedIPA.map { "Bundle ID（默认：\($0.bundleID)）" }
                        ?? "修改 Bundle ID（留空保持原样）",
                    text: $customBundleID
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(11)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))

                TextField(
                    selectedImportedIPA.map { "版本号（默认：\($0.version)）" } ?? "修改版本号（留空保持原样）",
                    text: $customVersion
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(11)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }
            .font(.subheadline)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var advancedOptionsGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("4. 扩展清理与动态库注入", systemImage: "slider.horizontal.3")
                .font(.subheadline.bold())

            Toggle("移除 Watch 手表组件", isOn: $removeWatchApp)
                .font(.subheadline)
            Toggle("移除 PlugIns 应用扩展插件", isOn: $removeExtensions)
                .font(.subheadline)
            Toggle("开启“文件”App 文档共享", isOn: $enableFileSharing)
                .font(.subheadline)

            Divider()

            HStack {
                Button {
                    presentFilePicker(for: .dylib)
                } label: {
                    HStack {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .foregroundStyle(.indigo)
                        Text(selectedDylibName ?? "点击选择或拖入 .dylib 动态库（可选）")
                            .font(.subheadline)
                            .foregroundStyle(selectedDylibName == nil ? Color.secondary : Color.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .hoverEffect(.highlight)
                }
                .buttonStyle(.plain)

                if stagedDylibURL != nil {
                    Button {
                        clearSelectedDylib()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 5. 提交签名与安装控制台

    private var actionConsoleGlassCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                startSigning()
            } label: {
                HStack(spacing: 8) {
                    Spacer()
                    if isSigning {
                        ProgressView()
                        Text(signingStageText.isEmpty ? "正在执行 zsign 重签..." : signingStageText)
                            .font(.subheadline.bold())
                    } else {
                        Image(systemName: "signature")
                        Text("立即执行液态极速重签")
                            .font(.subheadline.bold())
                    }
                    Spacer()
                }
                .padding(.vertical, 14)
                .liquidGlassCapsule(interactive: true, tint: .blue)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(
                isSigning ||
                isBusyWithIPA ||
                selectedImportedIPA == nil ||
                activeCert == nil ||
                activeCert?.status == .expired
            )
            .opacity(
                (isSigning || isBusyWithIPA || selectedImportedIPA == nil || activeCert == nil || activeCert?.status == .expired)
                    ? 0.5 : 1.0
            )

            if isSigning {
                ProgressView(value: signingProgress, total: 1.0)
                    .tint(.cyan)
            }

            if let statusMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isStatusError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isStatusError ? Color.red : Color.green)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(isStatusError ? Color.red : Color.primary)

                        if !isStatusError, let signed = latestSignedRecord, !store.isSignedIPACleaned(signed) {
                            HStack(spacing: 12) {
                                Button {
                                    triggerQuickOTAInstall(for: signed)
                                } label: {
                                    HStack(spacing: 5) {
                                        if isInstallingLatest {
                                            ProgressView()
                                                .controlSize(.mini)
                                        } else {
                                            Image(systemName: "arrow.down.app.fill")
                                        }
                                        Text(isInstallingLatest ? "上传中..." : "立即一键安装")
                                    }
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .liquidGlassCapsule(interactive: true, tint: .blue)
                                }
                                .buttonStyle(.plain)
                                .disabled(isInstallingLatest)

                                if let onSignedSuccess {
                                    Button("前往“已签应用” →") {
                                        onSignedSuccess()
                                    }
                                    .font(.caption.bold())
                                    .foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .liquidGlassCard(cornerRadius: 16, tint: isStatusError ? .red : .green)
            }
        }
    }

    // MARK: - 导入、远程下载、拖拽与重签逻辑

    private func presentFilePicker(for target: FilePickTarget) {
        currentPickTarget = target
        isShowingFileImporter = true
    }

    private func handleDroppedFiles(_ urls: [URL]) -> Bool {
        var accepted = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "ipa" {
                handleSelectedIPA(url)
                accepted = true
            } else if ext == "dylib" || ext == "deb" {
                handleSelectedDylib(url)
                accepted = true
            }
        }
        return accepted
    }

    private func handleSelectedDylib(_ url: URL) {
        do {
            let originalName = url.lastPathComponent
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("staged_dylib_\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let tempStaged = try store.stageSecurityScopedFile(url, prefix: "raw_dylib")
            let namedDest = tempDir.appendingPathComponent(originalName)
            try FileManager.default.moveItem(at: tempStaged, to: namedDest)

            if let old = stagedDylibURL {
                try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
            }
            stagedDylibURL = namedDest
            selectedDylibName = originalName
        } catch {
            isStatusError = true
            statusMessage = "读取动态库失败：\(error.localizedDescription)"
        }
    }

    private func clearSelectedDylib() {
        if let old = stagedDylibURL {
            try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
        }
        stagedDylibURL = nil
        selectedDylibName = nil
    }

    private func handleSelectedIPA(_ url: URL) {
        statusMessage = nil
        latestSignedRecord = nil
        isImportingIPA = true

        Task {
            do {
                let imported = try await store.importSourceIPA(from: url)
                if imported.hasPlugIns, activeCert?.isWildcard == false {
                    removeExtensions = true
                }
                isStatusError = false
                statusMessage = "已成功导入本地应用：\(imported.appName) v\(imported.version)（\(imported.formattedFileSize)）"
            } catch {
                isStatusError = true
                statusMessage = "导入 IPA 失败：\(error.localizedDescription)"
            }
            isImportingIPA = false
        }
    }

    private func startRemoteIPADownload() {
        let trimmedURL = remoteIPAURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !isDownloadingRemoteIPA else { return }

        remoteDownloadError = nil
        statusMessage = nil
        latestSignedRecord = nil
        isDownloadingRemoteIPA = true
        remoteDownloadProgress = nil

        remoteDownloadTask = Task {
            do {
                let imported = try await store.downloadAndImportRemoteIPA(from: trimmedURL) { progress in
                    Task { @MainActor in
                        remoteDownloadProgress = progress
                    }
                }

                if imported.hasPlugIns, activeCert?.isWildcard == false {
                    removeExtensions = true
                }

                withAnimation(.snappy(duration: 0.22)) {
                    remoteIPAURLInput = ""
                    showRemoteURLPanel = false
                    isStatusError = false
                    statusMessage = "远程 IPA 下载并导入成功：\(imported.appName) v\(imported.version)（\(imported.formattedFileSize)）"
                }
            } catch is CancellationError {
                remoteDownloadError = IPADownloadError.cancelled.localizedDescription
            } catch let dlErr as IPADownloadError {
                if case .cancelled = dlErr {
                    remoteDownloadError = nil
                } else {
                    remoteDownloadError = dlErr.localizedDescription
                }
            } catch {
                remoteDownloadError = error.localizedDescription
            }

            isDownloadingRemoteIPA = false
            remoteDownloadProgress = nil
            remoteDownloadTask = nil
        }
    }

    private func cancelRemoteIPADownload() {
        remoteDownloadTask?.cancel()
        remoteDownloadTask = nil
        isDownloadingRemoteIPA = false
        remoteDownloadProgress = nil
    }

    private func startSigning() {
        guard let imported = selectedImportedIPA, let cert = activeCert else { return }
        let sourceURL = store.localImportedIPAURL(for: imported)
        isSigning = true
        signingProgress = 0.02
        signingStageText = SigningStage.preparing.rawValue
        statusMessage = nil
        latestSignedRecord = nil
        isStatusError = false

        Task {
            do {
                let record = try await store.signIPA(
                    ipaURL: sourceURL,
                    certificate: cert,
                    customAppName: customAppName,
                    customBundleID: customBundleID,
                    customVersion: customVersion,
                    dylibURL: stagedDylibURL,
                    removeWatchApp: removeWatchApp,
                    removeExtensions: removeExtensions,
                    enableFileSharing: enableFileSharing,
                    sourceImportedID: imported.id
                ) { stage, progress in
                    Task { @MainActor in
                        signingStageText = stage.rawValue
                        signingProgress = progress
                    }
                }
                isStatusError = false
                latestSignedRecord = record
                statusMessage = "重签完成：\(record.appName)（\(record.bundleID)，\(record.formattedFileSize)）"
            } catch {
                isStatusError = true
                statusMessage = "重签失败：\(error.localizedDescription)"
            }
            isSigning = false
        }
    }

    private func triggerQuickOTAInstall(for record: SignedIPARecord) {
        guard !isInstallingLatest else { return }
        isInstallingLatest = true

        Task {
            defer {
                isInstallingLatest = false
            }
            do {
                let session = try await store.prepareOTAInstallSession(for: record)
                let opened = await UIApplication.shared.open(session.installURL)
                if opened {
                    store.trackOTAInstallSession(session, for: record)
                } else {
                    isStatusError = true
                    statusMessage = "系统未能响应 itms-services:// 协议，请确认在 iPhone 或 iPad 真机环境下运行。"
                }
            } catch {
                isStatusError = true
                statusMessage = "在线安装准备失败：\(error.localizedDescription)"
            }
        }
    }
}

/// 单条导入的源 IPA 列表项（正常态可点击选中重签；安装后自动删除包体时置灰保留记录）
private struct ImportedIPARowView: View {
    let item: ImportedIPARecord
    let isSelected: Bool
    let isCleaned: Bool
    let onTap: () -> Void

    private var accentColor: Color {
        isCleaned ? Color.secondary : Color.blue
    }

    private var rowFillColor: Color {
        if isCleaned {
            return Color.primary.opacity(0.025)
        }
        return isSelected ? Color.blue.opacity(0.11) : Color.primary.opacity(0.05)
    }

    private var rowBorderColor: Color {
        (isSelected && !isCleaned) ? Color.blue.opacity(0.45) : Color.primary.opacity(0.06)
    }

    private var subtitleText: String {
        if isCleaned {
            return "已释放 \(item.formattedFileSize) · 记录已保留（\(item.bundleID)）"
        }
        return "\(item.formattedFileSize) · \(item.bundleID)"
    }

    private var a11yText: String {
        if isCleaned {
            return "\(item.appName)，版本 \(item.version)，安装包已自动清理，历史记录已保留"
        }
        return "\(item.appName)，版本 \(item.version)，体积 \(item.formattedFileSize)"
    }

    var body: some View {
        Button(action: onTap) {
            rowContent
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a11yText)
    }

    private var rowContent: some View {
        HStack(spacing: 11) {
            leadingIcon
            middleInfo
            Spacer(minLength: 4)
            trailingIndicator
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(rowFillColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(rowBorderColor, lineWidth: (isSelected && !isCleaned) ? 1.2 : 0.8)
        )
        .saturation(isCleaned ? 0 : 1)
        .opacity(isCleaned ? 0.64 : 1.0)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
    }

    private var leadingIcon: some View {
        Image(systemName: isCleaned ? "archivebox" : "shippingbox.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(accentColor)
            .frame(width: 38, height: 38)
            .background(
                accentColor.opacity(isCleaned ? 0.12 : 0.14),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
    }

    private var middleInfo: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(item.appName)
                    .font(.subheadline.weight(isCleaned ? .medium : .semibold))
                    .foregroundStyle(isCleaned ? Color.secondary : Color.primary)
                    .lineLimit(1)

                Text("v\(item.version)")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accentColor.opacity(0.14))
                    .foregroundStyle(accentColor)
                    .clipShape(Capsule())

                if isCleaned {
                    Text("已自动清理")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.16))
                        .foregroundStyle(Color.secondary)
                        .clipShape(Capsule())
                }
            }

            Text(subtitleText)
                .font(.caption2.monospaced())
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var trailingIndicator: some View {
        if isCleaned {
            Image(systemName: "checkmark.circle")
                .font(.subheadline)
                .foregroundStyle(Color.secondary.opacity(0.7))
        } else {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.body.weight(.semibold))
                .foregroundStyle(isSelected ? Color.blue : Color.secondary)
        }
    }
}
