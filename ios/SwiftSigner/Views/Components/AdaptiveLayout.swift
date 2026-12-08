import SwiftUI

/// 跨设备自适应布局层级（无缝覆盖直板 iPhone、iPad Slide Over、iPhone Duo 展开内屏、iPad 分屏与 iPad Pro 13" 横屏全屏）
enum ViewportTier: Equatable {
    /// 紧凑单列（< 640pt：直板 iPhone、iPhone Duo 外屏、iPad Slide Over 悬浮窗、iPad 1/3 分屏）
    case compact
    /// 双栏平衡屏（640pt ..< 980pt：iPhone Duo 展开内屏、iPad 竖屏、iPad 1/2 对半分屏）
    case dualPane
    /// 宽幅生产力大屏（>= 980pt：iPad Air / iPad Pro 横屏全屏及大尺寸台前调度 Stage Manager 窗口）
    case widePad

    init(width: CGFloat, horizontalSizeClass: UserInterfaceSizeClass?) {
        guard horizontalSizeClass == .regular else {
            self = .compact
            return
        }
        if width >= 980 {
            self = .widePad
        } else if width >= 640 {
            self = .dualPane
        } else {
            self = .compact
        }
    }

    var isMultiColumn: Bool {
        self != .compact
    }

    /// 页面水平安全内边距
    var horizontalPadding: CGFloat {
        switch self {
        case .compact: return 16
        case .dualPane: return 20
        case .widePad: return 28
        }
    }

    /// 双栏间距
    var columnSpacing: CGFloat {
        switch self {
        case .compact: return 14
        case .dualPane: return 20
        case .widePad: return 24
        }
    }

    /// 主从双栏中左侧主栏的宽度占比
    var primaryPaneRatio: CGFloat {
        switch self {
        case .compact: return 1.0
        case .dualPane: return 0.46
        case .widePad: return 0.42
        }
    }

    /// 内容最大阅读/操作容器宽度（防止 13 寸 iPad Pro 超宽屏过度拉伸表单）
    var maxContainerWidth: CGFloat {
        switch self {
        case .compact: return .infinity
        case .dualPane: return 960
        case .widePad: return 1280
        }
    }
}

/// 导航与全局快捷操作状态（供 iPad 妙控键盘菜单栏与快捷键联动）
@MainActor
final class NavigationCoordinator: ObservableObject {
    @Published var selectedTab: AppSectionTab = .certificates
    @Published var triggerImportCertSheet: Bool = false
    @Published var triggerPickIPADialog: Bool = false

    init() {
        #if DEBUG
        // 调试用：通过启动参数直接打开指定页面，如 `-initialTab location`
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-initialTab"),
           index + 1 < ProcessInfo.processInfo.arguments.count,
           let tab = AppSectionTab(rawValue: ProcessInfo.processInfo.arguments[index + 1]) {
            selectedTab = tab
        }
        #endif
    }
}
