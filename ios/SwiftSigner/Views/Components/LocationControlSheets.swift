import CoreLocation
import SwiftUI
import UIKit

/// 连接状态、本机配对（iOS 27+）/ 配对文件导入（iOS 18~26）与高级设置弹窗
struct LocationSetupSheet: View {
    @ObservedObject var service: LocationSimulationService
    @StateObject private var pairing = OnDevicePairingManager.shared
    @Environment(\.dismiss) private var dismiss

    @AppStorage(LocationSimulationService.mapCorrectionKey) private var mapGCJCorrection = true
    @AppStorage(LocationSimulationService.targetHostKey) private var targetHost = ""
    @AppStorage(LocationSimulationService.manualPortKey) private var manualPort = ""

    @State private var showFileImporter = false
    @State private var showRemoveConfirm = false
    @State private var showAdvanced = false

    private var osVersionText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "iOS \(v.majorVersion).\(v.minorVersion)"
    }

    private var canCheckConnection: Bool {
        !service.isBusy && !pairing.phase.isRunning && (service.hasPairingFile || service.connectionMode == .direct)
    }

    private var checkButtonTitle: String {
        if service.isBusy { return "处理中…" }
        return service.connectionMode == .direct ? "检测本机直连" : "检测设备隧道与镜像"
    }

    private var pairingChangesBlocked: Bool {
        service.isBusy || pairing.phase.isRunning || (service.simulatedCoordinate != nil && !service.simulationInterrupted)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground()

                ScrollView {
                    VStack(spacing: 16) {
                        connectionStatusCard
                        if OnDevicePairingManager.isSupported {
                            onDevicePairingCard
                        } else {
                            legacyPairingImportCard
                        }
                        usageTipsCard
                        advancedSettingsCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .navigationTitle("连接与配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: LocationPairingStore.supportedTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    guard !pairingChangesBlocked else { return }
                    service.importPairingFile(from: url)
                } else if case .failure(let error) = result {
                    service.lastError = error.localizedDescription
                }
            }
            .confirmationDialog("确认删除已保存的配对凭证吗？", isPresented: $showRemoveConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard !pairingChangesBlocked else { return }
                    service.removePairingFile()
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear {
                if !pairingChangesBlocked { service.refreshPairingState() }
            }
            .onDisappear {
                pairing.resetIfFinished()
            }
        }
    }

    // MARK: - 连接状态卡

    private var connectionStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("设备连接状态", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.subheadline.bold())
                Spacer()
                Text(osVersionText)
                    .font(.caption2.bold().monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.blue.opacity(0.15))
                    .foregroundStyle(.blue)
                    .clipShape(Capsule())
            }

            Picker("连接方式", selection: Binding(
                get: { service.connectionMode },
                set: { service.setConnectionMode($0) }
            )) {
                Text("LocalDevVPN").tag(LocationSimulationService.ConnectionMode.localDevVPN)
                Text("直连").tag(LocationSimulationService.ConnectionMode.direct)
            }
            .pickerStyle(.segmented)
            .disabled(service.isBusy || pairing.phase.isRunning)

            if service.simulationInterrupted {
                Text("定位连接已中断。请重新应用定位或还原 GPS。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if service.connectionMode == .direct {
                Text(service.hasPairingFile
                     ? "请关闭 LocalDevVPN，再检测本机开发者服务。"
                     : "关闭 LocalDevVPN 后可先发现本机服务，完成配对后再检测握手。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                statusRow(
                    title: "配对凭证",
                    icon: "key.horizontal.fill",
                    state: service.hasPairingFile ? .ready : .failed("未配对"),
                    readyText: "已就绪"
                )
                if service.connectionMode == .direct {
                    statusRow(
                        title: "本机服务发现",
                        icon: "magnifyingglass",
                        state: service.discoveryState,
                        readyText: service.discoveredEndpointsText ?? "已发现"
                    )
                }
                statusRow(
                    title: service.connectionMode == .direct ? "设备握手" : "设备隧道",
                    icon: "point.3.connected.trianglepath.dotted",
                    state: service.tunnelState,
                    readyText: service.resolvedEndpoint ?? "已连接"
                )
                statusRow(
                    title: "开发者镜像",
                    icon: "externaldrive.fill.badge.checkmark",
                    state: service.imageState,
                    readyText: "已挂载"
                )
                HStack(spacing: 10) {
                    Image(systemName: "location.fill")
                        .foregroundStyle(service.simulatedCoordinate == nil ? Color.secondary : service.simulationInterrupted ? .orange : .green)
                        .frame(width: 22)
                    Text("当前模拟").font(.caption.weight(.medium))
                    Spacer()
                    if service.simulationInterrupted {
                        Text("连接中断").font(.caption2).foregroundStyle(.orange)
                    } else if let name = service.simulatedName, service.simulatedCoordinate != nil {
                        Text(name)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.green)
                            .lineLimit(1)
                    } else {
                        Text("未启用（真实 GPS）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let progress = service.progressMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.caption2).foregroundStyle(.secondary)
                }
            }

            if let error = service.lastError,
               ![service.discoveryState, service.tunnelState, service.imageState].contains(.failed(error)) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Button {
                Task { await service.checkConnection() }
            } label: {
                Label(checkButtonTitle, systemImage: "bolt.horizontal.circle")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
            .disabled(!canCheckConnection)
            .opacity(canCheckConnection ? 1 : 0.5)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - iOS 27+ 本机直接配对

    private var onDevicePairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本机直接配对", systemImage: "iphone.radiowaves.left.and.right")
                    .font(.subheadline.bold())
                Spacer()
                Text("iOS 27+ 免电脑")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.16))
                    .foregroundStyle(.green)
                    .clipShape(Capsule())
            }

            switch pairing.phase {
            case .idle:
                Text(
                    service.hasPairingFile
                        ? "当前已完成设备配对。如修改过锁屏密码或重置过隐私设置导致隧道失效，可随时重新本机配对。"
                        : "检测到当前为 \(osVersionText)，可直接在手机上完成配对，无需电脑和 iloader。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Button {
                    pairing.startPairing()
                } label: {
                    Label(service.hasPairingFile ? "重新本机配对" : "开始本机配对", systemImage: "sparkles")
                        .font(.callout.bold())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                        )
                }
                .buttonStyle(.plain)
                .disabled(pairingChangesBlocked)

            case .waitingForSettings(let hostName):
                HStack(spacing: 10) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在广播本机配对服务…")
                            .font(.caption.bold())
                        Text("主机名：\(hostName)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    stepLine(1, "请勿关闭翎签，直接切换到手机「系统设置」。")
                    stepLine(2, "进入「隐私与安全性 → 开发者模式」。")
                    stepLine(3, "在远程配对列表中点击「\(hostName)」。")
                    stepLine(4, "系统顶部通知会弹出 6 位验证码，直接输入即可完成。")
                }
                .padding(.vertical, 4)

                HStack(spacing: 10) {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("打开系统设置", systemImage: "gearshape")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.blue))
                    }
                    .buttonStyle(.plain)

                    Button {
                        pairing.cancel()
                    } label: {
                        Text("取消")
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                }

            case .handshaking:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("已收到本机连接请求，正在生成验证码…")
                        .font(.caption.weight(.medium))
                }
                Button("取消配对", role: .destructive) {
                    pairing.cancel()
                }
                .font(.caption.bold())

            case .showingPIN(let pin):
                VStack(spacing: 10) {
                    Text("请在系统设置中输入验证码")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)

                    Text(pin)
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .tracking(6)
                        .textSelection(.enabled)

                    Text("验证码已同步通过系统通知推送，可在「设置」顶部横幅直接查看。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    ProgressView().controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)

                Button {
                    pairing.cancel()
                } label: {
                    Text("取消配对")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

            case .succeeded(let deviceName):
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("配对成功：\(deviceName)")
                            .font(.subheadline.bold())
                        Text(service.connectionMode == .direct
                             ? "配对凭证已保存。点「检测本机直连」检查设备握手。"
                             : "配对凭证已保存。开启 LocalDevVPN 后，返回地图即可开始虚拟定位。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)

                Button {
                    pairing.resetIfFinished()
                    pairing.startPairing()
                } label: {
                    Label("重试本机配对", systemImage: "arrow.clockwise")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(interactive: true, tint: .blue)
                }
                .buttonStyle(.plain)
                .disabled(pairingChangesBlocked)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - iOS 18 ~ 26 配对文件导入

    private var legacyPairingImportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("导入设备配对文件", systemImage: "doc.badge.plus")
                    .font(.subheadline.bold())
                Spacer()
                Text("需 iloader 一次")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.16))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())
            }

            VStack(alignment: .leading, spacing: 8) {
                stepLine(1, "在电脑安装 iloader（iloader.app），用数据线连接 iPhone 并信任电脑。")
                stepLine(2, "在 iloader 中导出本机的 RemotePairing 配对文件（.plist）。")
                stepLine(3, "传到手机后点击下方按钮导入；也可通过 Finder 文件共享放入本应用 Documents 并命名为 pairingFile.plist。")
            }

            Button {
                showFileImporter = true
            } label: {
                Label(service.hasPairingFile ? "更换配对文件" : "导入配对文件", systemImage: "folder.badge.plus")
                    .font(.callout.bold())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                    )
            }
            .buttonStyle(.plain)
            .disabled(pairingChangesBlocked)

            Text("提示：升级至 iOS 27 及以上系统后，将自动启用免电脑「本机直接配对」。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 使用前提提示

    private var usageTipsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("使用前提", systemImage: "checkmark.shield.fill")
                .font(.subheadline.bold())
            stepLine(1, "设置 → 隐私与安全性 → 开启「开发者模式」。")
            if service.connectionMode == .direct {
                stepLine(2, "在「设置 → 隐私与安全性 → 本地网络」中允许翎签访问本地网络。")
            } else {
                stepLine(2, "开启 LocalDevVPN 并保持手机连接 Wi-Fi。")
            }
            stepLine(3, "首次应用定位会自动下载并挂载开发者镜像（需联网验证签名）。")
            stepLine(4, "重启手机、关闭 App 或连接中断后，可重新应用定位。")
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 高级设置

    private var advancedSettingsCard: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $mapGCJCorrection) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("地图坐标纠偏（GCJ-02）").font(.caption.weight(.semibold))
                        Text("中国大陆 Apple 地图使用 GCJ-02，开启后地图选点会自动换算为 GPS 坐标，避免约 500 米偏移。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if service.connectionMode == .localDevVPN {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("设备回环地址").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        TextField(LocationSimulationService.defaultHost, text: $targetHost)
                            .keyboardType(.numbersAndPunctuation)
                            .font(.caption.monospacedDigit())
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("RemotePairing 端口（留空自动发现）").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        TextField("自动", text: $manualPort)
                            .keyboardType(.numberPad)
                            .font(.caption.monospacedDigit())
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                    }
                }

                if OnDevicePairingManager.isSupported {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("手动导入配对文件（备用）", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(pairingChangesBlocked)
                }

                HStack(spacing: 10) {
                    Button {
                        service.clearDeveloperImageCache()
                    } label: {
                        Text("清除镜像缓存")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showRemoveConfirm = true
                    } label: {
                        Text("删除配对凭证")
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(!service.hasPairingFile || pairingChangesBlocked)
                    .opacity(service.hasPairingFile && !pairingChangesBlocked ? 1 : 0.5)
                }

                Text("镜像模式：\(DeveloperDiskImageManager.method == .cryptex ? "Cryptex（iOS 26.4+）" : "个性化 DMG")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 10)
        } label: {
            Label("高级设置", systemImage: "slider.horizontal.3")
                .font(.subheadline.bold())
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 22)
    }

    // MARK: - 辅助组件

    private func statusRow(title: String, icon: String, state: LocationSimulationService.StepState, readyText: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(stateColor(state))
                .frame(width: 22)
            Text(title).font(.caption.weight(.medium)).fixedSize()
            Spacer()
            Group {
                switch state {
                case .idle:
                    Text("待连接").foregroundStyle(.secondary)
                case .working:
                    Text("处理中…").foregroundStyle(.orange)
                case .ready:
                    Text(readyText).foregroundStyle(.green)
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                }
            }
            .font(.caption2)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    private func stateColor(_ state: LocationSimulationService.StepState) -> Color {
        switch state {
        case .idle: return .secondary
        case .working: return .orange
        case .ready: return .green
        case .failed: return .red
        }
    }

    private func stepLine(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.caption2.bold())
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.blue.opacity(0.18)))
                .foregroundStyle(.blue)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 常用地点（最近 / 收藏）列表弹窗
struct LocationPlacesSheet: View {
    @ObservedObject var service: LocationSimulationService
    let onPreview: (SimulatedPlace) -> Void
    let onApply: (SimulatedPlace) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("列表", selection: $selectedTab) {
                    Text("最近 (\(service.recents.count))").tag(0)
                    Text("收藏 (\(service.favorites.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                let items = selectedTab == 0 ? service.recents : service.favorites
                if items.isEmpty {
                    ContentUnavailableView(
                        selectedTab == 0 ? "暂无最近记录" : "暂无收藏地点",
                        systemImage: selectedTab == 0 ? "clock" : "star",
                        description: Text(selectedTab == 0 ? "应用过的模拟定位会自动记录在这里" : "在地图选点后点击星标即可收藏")
                    )
                } else {
                    List {
                        ForEach(items) { place in
                            HStack(spacing: 12) {
                                Button {
                                    onPreview(place)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(place.name)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(LocationSimulationService.format(place.coordinate) + " · WGS-84")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onApply(place)
                                    dismiss()
                                } label: {
                                    Image(systemName: "location.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(.blue)
                                }
                                .buttonStyle(.plain)
                                .disabled(service.isBusy)
                                .accessibilityLabel("应用 \(place.name)")
                            }
                            .swipeActions(edge: .trailing) {
                                if selectedTab == 0 {
                                    Button(role: .destructive) {
                                        service.removeRecent(place)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                                Button {
                                    service.toggleFavorite(place)
                                } label: {
                                    Label(service.isFavorite(place.coordinate) ? "取消收藏" : "收藏", systemImage: "star")
                                }
                                .tint(.yellow)
                            }
                            .contextMenu {
                                Button {
                                    service.toggleFavorite(place)
                                } label: {
                                    Label(service.isFavorite(place.coordinate) ? "取消收藏" : "收藏", systemImage: "star")
                                }
                                Button {
                                    UIPasteboard.general.string = LocationSimulationService.format(place.coordinate)
                                } label: {
                                    Label("复制坐标 (WGS-84)", systemImage: "doc.on.doc")
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("常用地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selectedTab == 0 && !service.recents.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("清空", role: .destructive) {
                            service.clearRecents()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
