import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// IPA 重签名工作台：支持源 IPA 导入列表、原生左滑删除、安装完成后自动清理置灰、iPad 分屏拖拽与双栏工作台
struct SignIPAView: View {
    @EnvironmentObject private var store: SignerStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var onSignedSuccess: (() -> Void)? = nil

    @State private var selectedDylibURL: URL?
    @State private var isImportingIPA = false
    @State private var isIPADropTargeted = false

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
    @State private var latestSignedRecord: SignedIPARecord?
    @State private var isInstallingLatest = false

    enum FilePickTarget: Identifiable {
        case ipa, dylib
        var id: Int { hashValue }
    }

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
                    activePicker = .ipa
                    nav.triggerPickIPADialog = false
                }
            }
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

    // MARK: - 模块化液态玻璃面板

    private var ipaSourceGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("1. 导入的源 IPA 列表", systemImage: "shippingbox.fill")
                    .font(.subheadline.bold())

                Spacer()

                if isIPADropTargeted {
                    Text("松手导入列表")
                        .font(.caption2.bold())
                        .foregroundStyle(.cyan)
                }

                Button {
                    activePicker = .ipa
                } label: {
                    HStack(spacing: 4) {
                        if isImportingIPA {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "plus")
                        }
                        Text(isImportingIPA ? "导入中..." : "导入 IPA")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
                .disabled(isImportingIPA)
            }

            if store.importedRecords.isEmpty {
                Button {
                    activePicker = .ipa
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.badge.plus")
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .frame(width: 40, height: 40)
                            .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(isImportingIPA ? "正在解析并导入 IPA..." : "点击导入或从分屏直接拖入 .ipa")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("支持系统“分享到 翎签”、iPad 拖拽与 ⌘O 快捷导入")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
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
                                    statusMessage = "「\(item.appName)」原包已在安装完成后自动删除并置灰保留记录；如需重签请重新导入 IPA。"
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
                    : "条目支持左滑删除；前往“设置”开启“安装后自动清理 IPA”可在安装后自动删包并置灰留存记录。",
                systemImage: store.autoCleanIPAAfterInstall ? "checkmark.seal.fill" : "hand.draw.fill"
            )
            .font(.caption2)
            .foregroundStyle(store.autoCleanIPAAfterInstall ? Color.cyan : Color.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22, tint: isIPADropTargeted ? .cyan : nil)
    }

    private var certificateSelectionGlassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("2. 签名证书", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.bold())
                Spacer()
                if activeCert?.isBuiltInFromWeb == true {
                    Text("已自动选用网页上传证书")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.18))
                        .foregroundStyle(.cyan)
                        .clipShape(Capsule())
                }
            }

            if store.certificates.isEmpty {
                Label("尚未检测到可用证书，请前往“证书”页面导入或恢复网页默认证书。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Picker("选择签名证书", selection: Binding(
                    get: { activeCert?.id ?? UUID() },
                    set: { store.selectedCertificateID = $0 }
                )) {
                    ForEach(store.certificates) { cert in
                        Text("\(cert.name)（\(cert.remainingTimeText)）")
                            .tag(cert.id)
                    }
                }
                .pickerStyle(.menu)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))

                if let cert = activeCert {
                    if cert.status == .expired {
                        Label("当前证书已过期，禁止执行签名。", systemImage: "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if let explicitID = cert.explicitBundleID {
                        Label("显式 App ID 证书：留空时将自动对齐 Bundle ID 为 \(explicitID)", systemImage: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                    }
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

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
                    activePicker = .dylib
                } label: {
                    HStack {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .foregroundStyle(.indigo)
                        Text(selectedDylibURL?.lastPathComponent ?? "点击选择或拖入 .dylib 动态库（可选）")
                            .font(.subheadline)
                            .foregroundStyle(selectedDylibURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .hoverEffect(.highlight)
                }
                .buttonStyle(.plain)

                if selectedDylibURL != nil {
                    Button {
                        selectedDylibURL = nil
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
                isImportingIPA ||
                selectedImportedIPA == nil ||
                activeCert == nil ||
                activeCert?.status == .expired
            )
            .opacity(
                (isSigning || isImportingIPA || selectedImportedIPA == nil || activeCert == nil || activeCert?.status == .expired)
                    ? 0.5 : 1.0
            )

            if isSigning {
                ProgressView(value: signingProgress, total: 1.0)
                    .tint(.cyan)
            }

            if let statusMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isStatusError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isStatusError ? .red : .green)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(isStatusError ? .red : .primary)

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

    // MARK: - 导入、拖拽与重签逻辑

    private func handleDroppedFiles(_ urls: [URL]) -> Bool {
        var accepted = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "ipa" {
                handleSelectedIPA(url)
                accepted = true
            } else if ext == "dylib" || ext == "deb" {
                selectedDylibURL = url
                accepted = true
            }
        }
        return accepted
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
            } catch {
                isStatusError = true
                statusMessage = "导入 IPA 失败：\(error.localizedDescription)"
            }
            isImportingIPA = false
        }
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
                    dylibURL: selectedDylibURL,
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
