import SwiftUI
import UIKit

/// 已签名 IPA 列表页面：适配 iPad Pro 三列矩阵、iPhone Duo 双列矩阵、快速搜索、拖拽导出、一键 OTA 安装与安装后自动清理置灰
struct SignedAppsView: View {
    @EnvironmentObject private var store: SignerStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var searchText: String = ""
    @State private var installingRecordID: UUID?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var filteredRecords: [SignedIPARecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            return store.signedRecords
        }
        return store.signedRecords.filter { item in
            item.appName.lowercased().contains(query)
                || item.bundleID.lowercased().contains(query)
                || item.certificateName.lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                GeometryReader { proxy in
                    let tier = ViewportTier(width: proxy.size.width, horizontalSizeClass: horizontalSizeClass)
                    let columns: [GridItem] = {
                        switch tier {
                        case .compact:
                            return [GridItem(.flexible())]
                        case .dualPane:
                            return [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]
                        case .widePad:
                            return [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 18)]
                        }
                    }()

                    if store.signedRecords.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "app.badge.checkmark.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(.blue.gradient)
                            Text("暂无已签名应用")
                                .font(.title3.bold())
                            Text("在“签名”页完成 IPA 重签名后将展示在此处，支持通过自有 HTTPS 服务一键安装到 iPhone / iPad 桌面，或在 iPad 分屏下直接拖出 IPA 文件。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 380)
                        }
                        .padding(28)
                        .liquidGlassCard(cornerRadius: 28)
                        .padding(20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                LazyVGrid(columns: columns, spacing: tier == .widePad ? 18 : 14) {
                                    ForEach(filteredRecords) { item in
                                        let isCleaned = store.isSignedIPACleaned(item)
                                        SignedAppGlassCard(
                                            item: item,
                                            fileURL: store.localIPAURL(for: item),
                                            isCleaned: isCleaned,
                                            isInstalling: installingRecordID == item.id,
                                            isAnyInstalling: installingRecordID != nil,
                                            onInstall: { triggerOTAInstall(for: item) },
                                            onDelete: {
                                                withAnimation(.snappy(duration: 0.25)) {
                                                    store.deleteSignedRecord(item)
                                                }
                                            }
                                        )
                                    }
                                }

                                Text("点击“一键安装”会将重签后的 IPA 流式上传至自有 HTTPS 分发站并拉起系统安装弹窗；开启“安装后自动清理 IPA”时，安装完成后将自动释放本地包体并保留置灰记录。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.bottom, 16)
                            }
                            .frame(maxWidth: tier.maxContainerWidth)
                            .padding(.horizontal, tier.horizontalPadding)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .navigationTitle("已签应用")
            .searchable(
                text: $searchText,
                placement: .automatic,
                prompt: "搜索应用名、Bundle ID 或证书"
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ThemeQuickSwitchMenu(mode: $store.appearanceMode)
                }
            }
            .alert(alertTitle, isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("知道了", role: .cancel) {
                    alertMessage = nil
                }
            } message: {
                if let alertMessage {
                    Text(alertMessage)
                }
            }
        }
    }

    private func triggerOTAInstall(for record: SignedIPARecord) {
        guard installingRecordID == nil, !store.isSignedIPACleaned(record) else { return }
        installingRecordID = record.id

        Task {
            defer {
                installingRecordID = nil
            }
            do {
                let session = try await store.prepareOTAInstallSession(for: record)
                let opened = await UIApplication.shared.open(session.installURL)
                if opened {
                    store.trackOTAInstallSession(session, for: record)
                } else {
                    alertTitle = "无法唤起系统安装"
                    alertMessage = "系统未能响应 itms-services:// 协议，请确认在 iPhone 或 iPad 真机环境下运行。"
                }
            } catch {
                alertTitle = "在线安装准备失败"
                alertMessage = error.localizedDescription
            }
        }
    }
}

/// 单张已签名应用液态玻璃卡片（支持 iPad 分屏拖拽导出、气泡分享与自动清理后的置灰历史展示）
private struct SignedAppGlassCard: View {
    let item: SignedIPARecord
    let fileURL: URL
    let isCleaned: Bool
    let isInstalling: Bool
    let isAnyInstalling: Bool
    let onInstall: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let cardContent = VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isCleaned ? "archivebox.fill" : "app.gift.fill")
                    .font(.title2)
                    .foregroundStyle(isCleaned ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(Color.blue.gradient))
                    .frame(width: 44, height: 44)
                    .background((isCleaned ? Color.secondary : Color.blue).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.appName)
                            .font(.headline)
                            .foregroundStyle(isCleaned ? Color.secondary : Color.primary)
                            .lineLimit(1)
                        Text("v\(item.version)")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((isCleaned ? Color.secondary : Color.blue).opacity(0.14))
                            .foregroundStyle(isCleaned ? Color.secondary : Color.blue)
                            .clipShape(Capsule())
                        if isCleaned {
                            Text("已清理")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.16))
                                .foregroundStyle(Color.secondary)
                                .clipShape(Capsule())
                        }
                    }

                    Text(item.bundleID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Menu {
                    Button(role: .destructive, action: onDelete) {
                        Label(isCleaned ? "移除此历史记录" : "删除此安装包", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text(
                    isCleaned
                        ? "已释放 \(item.formattedFileSize) · \(item.certificateName) · \(item.signedAt.formatted(date: .abbreviated, time: .shortened))"
                        : "\(item.formattedFileSize) · \(item.certificateName) · \(item.signedAt.formatted(date: .abbreviated, time: .shortened))"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                Spacer()
            }

            if isCleaned {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                    Text("安装包已自动清理 · 记录已留存")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.05), in: Capsule())
            } else {
                AdaptiveGlassCluster(spacing: 10) {
                    HStack(spacing: 10) {
                        if FileManager.default.fileExists(atPath: fileURL.path) {
                            ShareLink(item: fileURL) {
                                Label("导出", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        Button(action: onInstall) {
                            HStack(spacing: 6) {
                                if isInstalling {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.down.app.fill")
                                }
                                Text(isInstalling ? "上传中..." : "一键安装")
                                    .font(.caption.bold())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true, tint: .blue)
                        }
                        .buttonStyle(.plain)
                        .disabled(isAnyInstalling)
                    }
                }
            }
        }
        .padding(16)
        .liquidGlassCard(cornerRadius: 22)
        .saturation(isCleaned ? 0 : 1)
        .opacity(isCleaned ? 0.68 : 1.0)

        if isCleaned {
            cardContent
        } else {
            cardContent
                .draggable(fileURL)
        }
    }
}
