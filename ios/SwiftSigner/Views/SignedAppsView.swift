import SwiftUI
import UIKit

/// 已签名 IPA 列表页面（支持通过自有 HTTPS 后端一键 OTA 安装、导出分享与删除清理）
struct SignedAppsView: View {
    @EnvironmentObject private var store: SignerStore

    @State private var installingRecordID: UUID?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if store.signedRecords.isEmpty {
                    ContentUnavailableView(
                        "暂无已签名应用",
                        systemImage: "app.badge.checkmark",
                        description: Text("在“签名”页完成 IPA 重签名后，应用将保存在此处，支持通过自有 HTTPS 后端一键安装到桌面或直接导出文件。")
                    )
                } else {
                    Section {
                        ForEach(store.signedRecords) { item in
                            SignedAppRow(
                                item: item,
                                fileURL: store.localIPAURL(for: item),
                                isInstalling: installingRecordID == item.id,
                                isAnyInstalling: installingRecordID != nil
                            ) {
                                triggerOTAInstall(for: item)
                            }
                        }
                        .onDelete { indexSet in
                            for index in indexSet {
                                store.deleteSignedRecord(store.signedRecords[index])
                            }
                        }
                    } footer: {
                        Text("点击“安装”会将已签名的 IPA 上传至您在“设置”页配置的自有 HTTPS 分发站，生成临时 manifest.plist（15 分钟自动销毁）并直接拉起系统安装弹窗。")
                    }
                }
            }
            .navigationTitle("已签应用")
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
        guard installingRecordID == nil else { return }
        installingRecordID = record.id

        Task {
            defer {
                installingRecordID = nil
            }
            do {
                let installURL = try await store.requestOTAInstallURL(for: record)
                let opened = await UIApplication.shared.open(installURL)
                if !opened {
                    alertTitle = "无法唤起系统安装"
                    alertMessage = "系统未能响应 itms-services:// 协议，请确认在真机环境下运行。"
                }
            } catch {
                alertTitle = "在线安装准备失败"
                alertMessage = error.localizedDescription
            }
        }
    }
}

/// 单条已签名应用展示行
private struct SignedAppRow: View {
    let item: SignedIPARecord
    let fileURL: URL
    let isInstalling: Bool
    let isAnyInstalling: Bool
    let onInstall: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.appName)
                        .font(.headline)
                        .lineLimit(1)
                    Text("v\(item.version)")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.12))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }

                Text(item.bundleID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text("\(item.formattedFileSize) · 证书：\(item.certificateName) · \(item.signedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if FileManager.default.fileExists(atPath: fileURL.path) {
                ShareLink(item: fileURL) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline)
                        .padding(6)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                onInstall()
            } label: {
                if isInstalling {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.horizontal, 8)
                } else {
                    Text("安装")
                        .bold()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isAnyInstalling)
        }
        .padding(.vertical, 4)
    }
}
