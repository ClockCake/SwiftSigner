import SwiftUI

/// 新版本提示与原地覆盖自更新弹窗
struct AppUpdateSheet: View {
    @ObservedObject var updater: AppUpdateService
    @EnvironmentObject private var store: SignerStore
    @Environment(\.dismiss) private var dismiss

    private var activeCertificate: CertificateProfile? {
        store.certificates.first(where: { $0.id == store.selectedCertificateID }) ?? store.certificates.first
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                if let release = updater.availableRelease {
                    ScrollView {
                        VStack(spacing: 16) {
                            headerCard(release)
                            if !release.notes.isEmpty {
                                releaseNotesCard(release.notes)
                            }
                            signingContextCard
                            actionCard(release)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                } else {
                    ContentUnavailableView(
                        "已是最新版本",
                        systemImage: "checkmark.seal.fill",
                        description: Text("当前版本 v\(updater.currentVersion) 为最新版本。")
                    )
                }
            }
            .navigationTitle("发现新版本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .disabled(updater.installPhase.isRunning)
                }
            }
            .interactiveDismissDisabled(updater.installPhase.isRunning)
        }
    }

    // MARK: - 版本概览

    private func headerCard(_ release: AppReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))

                VStack(alignment: .leading, spacing: 3) {
                    Text(release.title)
                        .font(.headline)
                    HStack(spacing: 6) {
                        Text("v\(updater.currentVersion)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("v\(release.version)")
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.16))
                            .foregroundStyle(.blue)
                            .clipShape(Capsule())
                    }
                }
                Spacer()
            }

            HStack(spacing: 14) {
                Label(release.formattedSize, systemImage: "doc.zipper")
                if let published = release.publishedAt {
                    Label(published.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 更新说明

    private func releaseNotesCard(_ notes: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("更新内容", systemImage: "text.alignleft")
                .font(.subheadline.bold())
            Text(notes)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 原地覆盖签名信息

    private var signingContextCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("原地覆盖升级（免卸载）", systemImage: "checkmark.shield.fill")
                .font(.subheadline.bold())

            if let cert = activeCertificate {
                LabeledContent("重签证书", value: cert.name)
                    .font(.caption)
            } else {
                Label("尚未导入签名证书，请先在「证书」页导入", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            LabeledContent("目标 Bundle ID", value: updater.currentBundleID)
                .font(.caption.monospacedDigit())

            Text("将自动从 GitHub Release 下载新母包，使用当前证书并保持相同 Bundle ID 重签覆盖安装；证书、配对凭证及收藏数据全部保留。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 进度与操作

    private func actionCard(_ release: AppReleaseInfo) -> some View {
        VStack(spacing: 12) {
            switch updater.installPhase {
            case .idle:
                primaryUpdateButton
                secondaryButtons(release)

            case .downloading(let progress, let detail):
                progressBlock(title: "第 1/3 步 · 下载母包", progress: progress, detail: detail)
                cancelButton

            case .signing(let progress, let detail):
                progressBlock(title: "第 2/3 步 · 端侧自动重签", progress: progress, detail: detail)
                cancelButton

            case .launchingInstaller:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("第 3/3 步 · 正在启动本机回环并拉起系统安装弹窗…")
                        .font(.caption.weight(.medium))
                }
                .frame(maxWidth: .infinity, alignment: .leading)

            case .promptTriggered:
                VStack(alignment: .leading, spacing: 8) {
                    Label("已拉起系统安装弹窗", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.green)
                    Text("请点击系统弹窗中的「安装」，几秒后将原地覆盖升级到 v\(release.version)。升级期间请勿强制划掉本应用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    updater.reopenSystemInstallPrompt()
                } label: {
                    Label("再次拉起安装弹窗", systemImage: "arrow.down.circle.fill")
                        .font(.callout.bold())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                        )
                }
                .buttonStyle(.plain)

            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    updater.resetInstallError()
                    updater.startSelfUpdate(using: store)
                } label: {
                    Label("重试原地更新", systemImage: "arrow.clockwise")
                        .font(.callout.bold())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                        )
                }
                .buttonStyle(.plain)

                secondaryButtons(release)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var primaryUpdateButton: some View {
        let canUpdate = activeCertificate != nil && activeCertificate?.status() != .expired
        return Button {
            updater.startSelfUpdate(using: store)
        } label: {
            Label("立即原地更新", systemImage: "arrow.down.circle.fill")
                .font(.callout.bold())
                .foregroundStyle(canUpdate ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background {
                    if canUpdate {
                        Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                    } else {
                        Capsule().fill(Color.primary.opacity(0.08))
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!canUpdate)
    }

    private func secondaryButtons(_ release: AppReleaseInfo) -> some View {
        HStack(spacing: 10) {
            Button {
                updater.ignoreCurrentRelease()
            } label: {
                Text("忽略此版本")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)

            Link(destination: release.htmlURL) {
                Label("GitHub 发布页", systemImage: "safari")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(interactive: true)
            }
        }
    }

    private func progressBlock(title: String, progress: Double, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.caption.bold())
                Spacer()
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.blue)
            }
            ProgressView(value: progress, total: 1.0)
                .tint(.blue)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var cancelButton: some View {
        Button {
            updater.cancelUpdate()
        } label: {
            Text("取消更新")
                .font(.caption.bold())
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .liquidGlassCapsule(interactive: true)
        }
        .buttonStyle(.plain)
    }
}
