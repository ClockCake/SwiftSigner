import CoreLocation
import MapKit
import SwiftUI
import UIKit

/// 虚拟定位工作台：全屏大地图优先，顶部悬浮搜索与状态胶囊，底部悬浮液态玻璃控制坞
struct LocationSimulatorView: View {
    @StateObject private var service = LocationSimulationService.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @AppStorage(LocationSimulationService.mapCorrectionKey) private var mapGCJCorrection = true
    @AppStorage("location.inputSystem") private var inputSystem: GeoCoordinateSystem = .gcj02

    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var visibleRegion: MKCoordinateRegion?
    /// 地图坐标空间中的选点（中国大陆开启纠偏时为 GCJ-02）
    @State private var pickedMapCoordinate: CLLocationCoordinate2D?
    @State private var pickedName: String?

    @State private var latitudeText = ""
    @State private var longitudeText = ""
    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching = false

    @State private var isCoordinateEditorExpanded = false
    @State private var showSetupSheet = false
    @State private var showPlacesSheet = false
    @FocusState private var focusedField: Field?

    private enum Field { case latitude, longitude, search }

    var body: some View {
        GeometryReader { proxy in
            let tier = ViewportTier(width: proxy.size.width, horizontalSizeClass: horizontalSizeClass)
            if tier.isMultiColumn {
                wideMapWorkspace
            } else {
                compactMapWorkspace
            }
        }
        .sheet(isPresented: $showSetupSheet) {
            LocationSetupSheet(service: service)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPlacesSheet) {
            LocationPlacesSheet(
                service: service,
                onPreview: { place in
                    pick(wgs: place.coordinate, name: place.name)
                },
                onApply: { place in
                    pick(wgs: place.coordinate, name: place.name)
                    Task { await service.apply(place.coordinate, name: place.name) }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onAppear {
            service.refreshPairingState()
            service.requestLocationPermission()
            if pickedMapCoordinate == nil, let active = service.simulatedCoordinate {
                pick(mapCoordinate: toMap(active), name: service.simulatedName, moveCamera: true)
            }
        }
    }

    // MARK: - iPhone 全屏大地图布局

    private var compactMapWorkspace: some View {
        interactiveMap
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 8) {
                    topSearchAndStatusRow
                    contextualStatusPill
                    bannerOverlay
                    if !searchResults.isEmpty {
                        searchResultList
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 4)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomControlDock
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil }
                }
            }
    }

    // MARK: - iPad 宽屏全画布地图 + 右侧悬浮玻璃控制台

    private var wideMapWorkspace: some View {
        interactiveMap
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 8) {
                    contextualStatusPill
                    bannerOverlay
                }
                .frame(maxWidth: 360, alignment: .leading)
                .padding(.leading, 18)
                .padding(.top, 14)
            }
            .safeAreaInset(edge: .trailing, spacing: 0) {
                ScrollView {
                    VStack(spacing: 12) {
                        topSearchAndStatusRow
                        if !searchResults.isEmpty {
                            searchResultList
                        }
                        bottomControlDock(forceExpanded: true)
                    }
                    .padding(14)
                }
                .frame(width: 368)
                .scrollIndicators(.hidden)
            }
    }

    // MARK: - 核心交互地图

    private var interactiveMap: some View {
        MapReader { proxy in
            Map(position: $camera) {
                UserAnnotation()

                if let active = service.simulatedCoordinate {
                    Annotation("模拟中", coordinate: toMap(active), anchor: .center) {
                        ZStack {
                            Circle().fill(Color.green.opacity(0.24)).frame(width: 40, height: 40)
                            Circle().fill(Color.green).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2.2))
                        }
                    }
                }

                if let picked = pickedMapCoordinate {
                    Marker(pickedName ?? "选中位置", systemImage: "mappin", coordinate: picked)
                        .tint(.red)
                }
            }
            .mapStyle(.standard(pointsOfInterest: .including([.publicTransport, .airport, .university, .park])))
            .mapControls {
                MapUserLocationButton()
                MapCompass()
                MapScaleView()
            }
            .onTapGesture(coordinateSpace: .local) { point in
                focusedField = nil
                searchResults = []
                if let coordinate = proxy.convert(point, from: .local) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    pick(mapCoordinate: coordinate, name: nil, moveCamera: false)
                }
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleRegion = context.region
            }
        }
        .ignoresSafeArea(.keyboard)
    }

    // MARK: - 顶部搜索栏 + 状态按钮

    private var topSearchAndStatusRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("搜索地点或粘贴坐标", text: $searchText)
                    .font(.callout)
                    .submitLabel(.search)
                    .focused($focusedField, equals: .search)
                    .onSubmit { Task { await performSearch() } }
                if isSearching {
                    ProgressView().controlSize(.small)
                } else if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .liquidGlassCapsule(interactive: true)

            Button {
                focusedField = nil
                showSetupSheet = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接与配对设置")
        }
    }

    private var connectionDotColor: Color {
        if service.simulationInterrupted { return .red }
        if case .failed = service.discoveryState { return .red }
        if !service.hasPairingFile { return .orange }
        if case .failed = service.tunnelState { return .red }
        if case .failed = service.imageState { return .red }
        if service.simulatedCoordinate != nil || service.tunnelState == .ready { return .green }
        return .blue
    }

    /// 紧凑状态条（仅在未配对 / 执行中 / 模拟中时显示）
    @ViewBuilder
    private var contextualStatusPill: some View {
        if service.isBusy, let msg = service.progressMessage {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(msg)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .liquidGlassCapsule()
        } else if !service.hasPairingFile {
            Button {
                showSetupSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: OnDevicePairingManager.isSupported ? "iphone.radiowaves.left.and.right" : "key.horizontal.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                    Text(OnDevicePairingManager.isSupported ? "尚未配对 · 点此本机直接配对 (iOS 27)" : "未导入配对文件 · 点此配置")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
        } else if let active = service.simulatedCoordinate {
            Button {
                let mapPoint = toMap(active)
                withAnimation(.snappy) {
                    camera = .region(MKCoordinateRegion(center: mapPoint, latitudinalMeters: 1000, longitudinalMeters: 1000))
                }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(service.simulationInterrupted ? Color.orange : Color.green).frame(width: 7, height: 7)
                    Text("\(service.simulationInterrupted ? "连接中断" : "模拟中")：\(service.simulatedName ?? LocationSimulationService.format(active))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 底部悬浮控制坞

    private var bottomControlDock: some View {
        bottomControlDock(forceExpanded: false)
    }

    private func bottomControlDock(forceExpanded: Bool) -> some View {
        let expanded = forceExpanded || isCoordinateEditorExpanded
        return VStack(spacing: 10) {
            // 选点摘要栏 + 快捷按钮
            HStack(spacing: 8) {
                Button {
                    if !forceExpanded {
                        withAnimation(.snappy(duration: 0.25)) {
                            isCoordinateEditorExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: pickedMapCoordinate == nil ? "hand.tap.fill" : "mappin.circle.fill")
                            .font(.title3)
                            .foregroundStyle(pickedMapCoordinate == nil ? Color.secondary : Color.red)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(pickedTitleText)
                                .font(.caption.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(pickedSubtitleText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let wgs = inputWGS {
                    Button {
                        let name = pickedName ?? LocationSimulationService.format(wgs)
                        service.toggleFavorite(SimulatedPlace(name: name, latitude: wgs.latitude, longitude: wgs.longitude))
                    } label: {
                        Image(systemName: service.isFavorite(wgs) ? "star.fill" : "star")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(service.isFavorite(wgs) ? Color.yellow : Color.secondary)
                            .frame(width: 34, height: 34)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(service.isFavorite(wgs) ? "取消收藏" : "收藏当前坐标")
                }

                if !forceExpanded {
                    Button {
                        withAnimation(.snappy(duration: 0.25)) {
                            isCoordinateEditorExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "scope")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(expanded ? Color.white : Color.primary)
                            .frame(width: 34, height: 34)
                            .liquidGlassCapsule(interactive: true, tint: expanded ? .blue : nil)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "收起经纬度输入" : "手动输入经纬度")
                }

                Button {
                    focusedField = nil
                    showPlacesSheet = true
                } label: {
                    Image(systemName: "list.star")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("常用与最近地点")
            }

            // 展开后的经纬度手动输入面板
            if expanded {
                VStack(spacing: 8) {
                    Divider()

                    HStack(spacing: 8) {
                        Picker("坐标系", selection: $inputSystem) {
                            ForEach(GeoCoordinateSystem.allCases) { system in
                                Text(system.title).tag(system)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: inputSystem) { oldValue, newValue in
                            guard let lat = Double(latitudeText), let lon = Double(longitudeText) else { return }
                            let converted = GeoCoordinateConverter.convert(
                                CLLocationCoordinate2D(latitude: lat, longitude: lon), from: oldValue, to: newValue
                            )
                            latitudeText = String(format: "%.6f", converted.latitude)
                            longitudeText = String(format: "%.6f", converted.longitude)
                        }

                        Button {
                            if let text = UIPasteboard.general.string, let parsed = CoordinateTextParser.parse(text) {
                                latitudeText = String(format: "%.6f", parsed.latitude)
                                longitudeText = String(format: "%.6f", parsed.longitude)
                                syncInputToMap()
                            } else {
                                service.lastError = "剪贴板中没有可识别的坐标"
                            }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.caption.bold())
                                .frame(width: 32, height: 30)
                                .liquidGlassCapsule(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("粘贴坐标")
                    }

                    HStack(spacing: 8) {
                        compactCoordinateField(label: "纬", placeholder: "39.908720", text: $latitudeText, field: .latitude)
                        compactCoordinateField(label: "经", placeholder: "116.397500", text: $longitudeText, field: .longitude)
                        Button {
                            syncInputToMap()
                        } label: {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .liquidGlassCapsule(interactive: true, tint: .blue)
                        }
                        .buttonStyle(.plain)
                        .disabled(inputWGS == nil)
                        .opacity(inputWGS == nil ? 0.45 : 1)
                        .accessibilityLabel("定位到地图")
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // 底部主操作栏：应用定位 / 一键还原
            AdaptiveGlassCluster(spacing: 10) {
                HStack(spacing: 10) {
                    if inputWGS == nil, service.simulatedCoordinate == nil, let last = service.lastAppliedPlace {
                        Button {
                            pick(wgs: last.coordinate, name: last.name)
                            Task { await service.apply(last.coordinate, name: last.name) }
                        } label: {
                            Label("恢复：\(last.name)", systemImage: "arrow.clockwise.circle.fill")
                                .font(.callout.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(
                                    Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(service.isBusy)
                        .opacity(service.isBusy ? 0.55 : 1)
                    } else {
                        let applyDisabled = service.isBusy || inputWGS == nil
                        Button {
                            guard let wgs = inputWGS else {
                                service.lastError = "请先在地图上点选位置或输入经纬度"
                                return
                            }
                            focusedField = nil
                            Task { await service.apply(wgs, name: pickedName) }
                        } label: {
                            Label("应用定位", systemImage: "location.fill")
                                .font(.callout.bold())
                                .foregroundStyle(applyDisabled ? Color.secondary : Color.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background {
                                    if applyDisabled {
                                        Capsule().fill(Color.primary.opacity(0.08))
                                    } else {
                                        Capsule().fill(LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing))
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .disabled(applyDisabled)
                    }

                    Button {
                        focusedField = nil
                        Task { await service.restore() }
                    } label: {
                        Label("一键还原", systemImage: "location.slash.fill")
                            .font(.callout.bold())
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(service.isBusy)
                    .opacity(service.isBusy ? 0.55 : 1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var pickedTitleText: String {
        if let name = pickedName, !name.isEmpty { return name }
        return pickedMapCoordinate == nil ? "轻点地图选点" : "已选地图位置"
    }

    private var pickedSubtitleText: String {
        if !latitudeText.isEmpty && !longitudeText.isEmpty {
            return "\(latitudeText), \(longitudeText) · \(inputSystem.title)"
        }
        return "点右侧图标可手动输入经纬度"
    }

    private func compactCoordinateField(label: String, placeholder: String, text: Binding<String>, field: Field) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(.numbersAndPunctuation)
                .font(.caption.monospacedDigit())
                .focused($focusedField, equals: field)
                .submitLabel(.done)
                .onSubmit { syncInputToMap() }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
    }

    // MARK: - 搜索结果浮层

    private var searchResultList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(searchResults.enumerated()), id: \.offset) { idx, item in
                    Button {
                        let coordinate = Self.coordinate(of: item)
                        searchResults = []
                        focusedField = nil
                        pick(mapCoordinate: coordinate, name: item.name, moveCamera: true)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name ?? "未命名地点")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            if let subtitle = Self.subtitle(of: item) {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if idx < searchResults.count - 1 {
                        Divider().padding(.leading, 14)
                    }
                }
            }
        }
        .frame(maxHeight: 240)
        .liquidGlassCard(cornerRadius: 18)
    }

    // MARK: - 顶部提示条

    @ViewBuilder
    private var bannerOverlay: some View {
        if let error = service.lastError {
            banner(text: error, icon: "exclamationmark.triangle.fill", tint: .red) {
                service.lastError = nil
            }
        } else if let toast = service.toastMessage {
            banner(text: toast, icon: "checkmark.circle.fill", tint: .green) {
                service.toastMessage = nil
            }
        }
    }

    private func banner(text: String, icon: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text)
                .font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .liquidGlassCard(cornerRadius: 16, tint: tint)
        .transition(.move(edge: .top).combined(with: .opacity))
        .task(id: text) {
            try? await Task.sleep(for: .seconds(tint == .red ? 6 : 3))
            withAnimation { dismiss() }
        }
    }

    // MARK: - 坐标换算与搜索逻辑

    private func toMap(_ wgs: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        mapGCJCorrection ? GeoCoordinateConverter.wgs84ToGcj02(wgs) : wgs
    }

    private var mapSystem: GeoCoordinateSystem { mapGCJCorrection ? .gcj02 : .wgs84 }

    private var inputWGS: CLLocationCoordinate2D? {
        guard let lat = Double(latitudeText.trimmingCharacters(in: .whitespaces)),
              let lon = Double(longitudeText.trimmingCharacters(in: .whitespaces)) else { return nil }
        let raw = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        guard CLLocationCoordinate2DIsValid(raw) else { return nil }
        return GeoCoordinateConverter.convert(raw, from: inputSystem, to: .wgs84)
    }

    private func pick(mapCoordinate: CLLocationCoordinate2D, name: String?, moveCamera: Bool) {
        pickedMapCoordinate = mapCoordinate
        pickedName = name
        let display = GeoCoordinateConverter.convert(mapCoordinate, from: mapSystem, to: inputSystem)
        latitudeText = String(format: "%.6f", display.latitude)
        longitudeText = String(format: "%.6f", display.longitude)
        if moveCamera {
            withAnimation(.snappy) {
                camera = .region(MKCoordinateRegion(center: mapCoordinate, latitudinalMeters: 1200, longitudinalMeters: 1200))
            }
        }
    }

    private func pick(wgs: CLLocationCoordinate2D, name: String?) {
        pick(mapCoordinate: toMap(wgs), name: name, moveCamera: true)
    }

    private func syncInputToMap() {
        guard let wgs = inputWGS else {
            service.lastError = "请输入有效的经纬度（纬度 -90~90，经度 -180~180）"
            return
        }
        focusedField = nil
        let mapCoordinate = toMap(wgs)
        pickedMapCoordinate = mapCoordinate
        pickedName = nil
        withAnimation(.snappy) {
            camera = .region(MKCoordinateRegion(center: mapCoordinate, latitudinalMeters: 1200, longitudinalMeters: 1200))
        }
    }

    private static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return item.location.coordinate
        }
        #endif
        return item.placemark.coordinate
    }

    private static func subtitle(of item: MKMapItem) -> String? {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return item.address?.shortAddress ?? item.address?.fullAddress
        }
        #endif
        return item.placemark.title
    }

    private func performSearch() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if let parsed = CoordinateTextParser.parse(query),
           query.range(of: #"[\p{Han}A-Za-z]{2,}"#, options: .regularExpression) == nil {
            let wgs = GeoCoordinateConverter.convert(parsed, from: inputSystem, to: .wgs84)
            pick(wgs: wgs, name: nil)
            focusedField = nil
            return
        }
        isSearching = true
        defer { isSearching = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let visibleRegion {
            request.region = visibleRegion
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            searchResults = Array(response.mapItems.prefix(12))
            if searchResults.isEmpty {
                service.lastError = "没有找到「\(query)」相关地点"
            }
        } catch {
            searchResults = []
            service.lastError = "搜索失败：\(error.localizedDescription)"
        }
    }
}
