// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DesignSystem
import Domain
import LocalCatalog
import SwiftUI
import ThemeEngine
#if os(iOS)
import CoreSpotlight
import UIKit
#endif

/// Dock 手势只负责选择最终状态，不再把手指位移映射成动画进度。
/// 因此同方向的快滑、慢滑都会以完全相同的时长完成展开或收拢。
struct BottomDockProgressReducer: Sendable {
    static let publicationEpsilon: CGFloat = 0.008
    /// 采用接近标准触控目标高度的有效位移，轻微抖动和短划不会切换 Dock。
    static let minimumVerticalSwipeDistance: CGFloat = 44

    static func shouldPublish(current: CGFloat, next: CGFloat) -> Bool {
        // 两端必须精确落在 0/1，确保最终布局和可访问性状态不漂移。
        if next == 0 || next == 1 { return current != next }
        return abs(next - current) >= publicationEpsilon
    }

    /// 纵向滑动结束后必须落到确定端点，不能把 Dock 留在半展开状态。
    /// 横向货架手势不会触发，避免与首页横向卡片滚动冲突。
    static func terminalProgress(for translation: CGSize) -> CGFloat? {
        guard abs(translation.height) > abs(translation.width),
              abs(translation.height) >= minimumVerticalSwipeDistance
        else { return nil }
        return translation.height < 0 ? 1 : 0
    }

    /// 将连续 scroll offset 量化为低频桶值。顶部 rubber-band 的负 offset
    /// 始终归零，因此松手回弹不会反向触发 Dock 动画。
    static func scrollBucket(for zeroBasedOffset: CGFloat) -> Int {
        Int(floor(max(zeroBasedOffset, 0) / minimumVerticalSwipeDistance))
    }

    /// 同时裁掉底部 rubber-band。ScrollView 到达内容末尾后继续拖动时，
    /// contentOffset 会短暂超过正常最大值；若直接量化，回弹过程会跨桶，
    /// 被误判成一次“向回滚”，从而让 Dock 展开后又再次收拢。
    static func scrollBucket(
        for zeroBasedOffset: CGFloat,
        maximumOffset: CGFloat
    ) -> Int {
        let clampedMaximum = max(maximumOffset, 0)
        let clampedOffset = min(max(zeroBasedOffset, 0), clampedMaximum)
        return Int(floor(clampedOffset / minimumVerticalSwipeDistance))
    }

    /// 内容向下推进（offset 桶增大）时收拢 Dock；用户向回滚（桶减小）时展开。
    /// 同一桶内的高频滚动完全不发布状态变化。
    static func terminalProgress(oldScrollBucket: Int, newScrollBucket: Int) -> CGFloat? {
        if newScrollBucket > oldScrollBucket { return 1 }
        if newScrollBucket < oldScrollBucket { return 0 }
        return nil
    }

    /// Dock 的滚动方向判定不能直接依赖“相邻 bucket 增减”。到达底部后，
    /// ScrollView settling 可能从 177pt 回到 175pt；旧实现会跨过 176pt
    /// bucket 边界并误判成一次反向滚动。这里记录当前方向的极值，只有真正
    /// 反向移动满一个 44pt 触控距离才允许切换终态。
    struct HysteresisStep: Equatable, Sendable {
        let anchor: CGFloat
        let terminalProgress: CGFloat?
    }

    static func hysteresisStep(
        anchor: CGFloat,
        offset: CGFloat,
        collapseProgress: CGFloat
    ) -> HysteresisStep {
        let clampedOffset = max(offset, 0)
        let isCollapsed = collapseProgress >= 0.5

        if isCollapsed {
            // 收拢态持续向下滚时不断更新最大值；只有从这个最大值真正回滚
            // minimumVerticalSwipeDistance 才展开。
            let extreme = max(anchor, clampedOffset)
            guard extreme - clampedOffset >= minimumVerticalSwipeDistance else {
                return HysteresisStep(anchor: extreme, terminalProgress: nil)
            }
            return HysteresisStep(anchor: clampedOffset, terminalProgress: 0)
        }

        // 展开态持续向上（回滚）时不断更新最小值；只有从这个最小值真正
        // 向内容末尾推进 minimumVerticalSwipeDistance 才收拢。
        let extreme = min(anchor, clampedOffset)
        guard clampedOffset - extreme >= minimumVerticalSwipeDistance else {
            return HysteresisStep(anchor: extreme, terminalProgress: nil)
        }
        return HysteresisStep(anchor: clampedOffset, terminalProgress: 1)
    }

    /// 同时裁掉顶部与底部 rubber-band，并量化到整点，避免每个亚像素变化
    /// 都触发 SwiftUI action。Hysteresis 再负责真正的 44pt 方向阈值。
    static func clampedScrollSample(
        zeroBasedOffset: CGFloat,
        maximumOffset: CGFloat
    ) -> Int {
        let maximum = max(maximumOffset, 0)
        let clamped = min(max(zeroBasedOffset, 0), maximum)
        return Int(floor(clamped))
    }
}

/// Dock 本体、页面预留空间和 AI 输入框共用同一套固定节奏。
/// 动画只在手势结束、目标状态确定后启动，用户拖动速度不会改变它。
enum BottomDockMotion {
    // Dock 只做节奏微调：保留原有几何、淡入区间与交互结构，仅缩短完成时间。
    static let duration: TimeInterval = 0.50

    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .linear(duration: 0.18)
            : .smooth(duration: duration)
    }
}

/// Home shell 的底部悬浮控件度量。页面、Dock 和详情页都从这一个值计算避让空间，
/// 不再各自复制一套 magic padding。
struct BottomChromeMetrics: Equatable, Sendable {
    static let standard = BottomChromeMetrics()

    let miniPlayerHeight: CGFloat
    let dockHeight: CGFloat
    let spacing: CGFloat
    let bottomPadding: CGFloat
    let safeAreaBottom: CGFloat

    init(
        miniPlayerHeight: CGFloat = 56,
        dockHeight: CGFloat = 56,
        spacing: CGFloat = 8,
        bottomPadding: CGFloat = 6,
        safeAreaBottom: CGFloat = 0
    ) {
        self.miniPlayerHeight = miniPlayerHeight
        self.dockHeight = dockHeight
        self.spacing = spacing
        self.bottomPadding = bottomPadding
        self.safeAreaBottom = max(0, safeAreaBottom)
    }

    var singleBarReservation: CGFloat {
        dockHeight + bottomPadding + safeAreaBottom
    }

    var expandedReservation: CGFloat {
        miniPlayerHeight + spacing + singleBarReservation
    }

    func reservedHeight(hasAccessory: Bool, collapseProgress: CGFloat) -> CGFloat {
        guard hasAccessory else { return singleBarReservation }
        let progress = min(max(collapseProgress, 0), 1)
        return expandedReservation + (singleBarReservation - expandedReservation) * progress
    }

    func withSafeAreaBottom(_ value: CGFloat) -> BottomChromeMetrics {
        BottomChromeMetrics(
            miniPlayerHeight: miniPlayerHeight,
            dockHeight: dockHeight,
            spacing: spacing,
            bottomPadding: bottomPadding,
            safeAreaBottom: value
        )
    }
}

enum HomeChromeScrollSource: String, Sendable, Equatable {
    case home
    case library
    case assistant
    case browseDetail
}

/// Home shell 的唯一底部 Chrome 状态。它同时承载 Dock 展开进度和当前滚动来源，
/// 让首页、资料库、助手和二级详情页共享同一个滚动/避让控制器。
@MainActor
final class HomeChromeState: ObservableObject {
    @Published private(set) var collapseProgress: CGFloat = 0
    @Published private(set) var activeSource: HomeChromeScrollSource?
    @Published private(set) var metrics: BottomChromeMetrics = .standard

    func beginInteraction(source: HomeChromeScrollSource) {
        activeSource = source
    }

    func endInteraction(source: HomeChromeScrollSource) {
        guard activeSource == source else { return }
        activeSource = nil
    }

    func finishInteraction(translation: CGSize) {
        guard let terminal = BottomDockProgressReducer.terminalProgress(for: translation) else { return }
        setCollapseProgress(terminal)
    }

    func finishInteraction(source: HomeChromeScrollSource, translation: CGSize) {
        guard activeSource == source else { return }
        finishInteraction(translation: translation)
    }

    func reset() {
        activeSource = nil
        setCollapseProgress(0)
    }

    func setCollapseProgress(_ progress: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        guard BottomDockProgressReducer.shouldPublish(current: collapseProgress, next: clamped) else { return }
        collapseProgress = clamped
    }

    func updateSafeAreaBottom(_ value: CGFloat) {
        let next = metrics.withSafeAreaBottom(value)
        guard next != metrics else { return }
        metrics = next
    }
}

/// 滚动内容本身拥有 Dock 的底部避让空间；AI 页的输入栏需要响应键盘安全区，
/// 因此由 AssistantView 独占那一层 inset。根容器只负责 overlay，不再给内容树
/// 追加一份会与滚动容器重复的 reservation。
enum BottomDockReservationPolicy {
    static func scrollOwnsReservation(for source: HomeChromeScrollSource) -> Bool {
        source != .assistant
    }
}

/// 兼容既有页面和测试的名称；新的代码应使用 HomeChromeState。
typealias BottomDockScrollCoordinator = HomeChromeState

private struct BottomDockScrollCoordinatorEnvironmentKey: EnvironmentKey {
    static let defaultValue: HomeChromeState? = nil
}

extension EnvironmentValues {
    var homeChromeState: HomeChromeState? {
        get { self[BottomDockScrollCoordinatorEnvironmentKey.self] }
        set { self[BottomDockScrollCoordinatorEnvironmentKey.self] = newValue }
    }

    /// 旧调用点兼容入口；与 homeChromeState 指向同一个对象。
    var bottomDockScrollCoordinator: BottomDockScrollCoordinator? {
        get { homeChromeState }
        set { homeChromeState = newValue }
    }
}

public struct AuralisRootView: View {
    @StateObject private var model: AuralisAppModel
    @StateObject private var themeStore: ThemeStore
    /// 用 @State 只保持引用生命周期，不让每次滚动进度变化都使整个 AuralisRootView 失效。
    /// 真正需要重绘的 Dock 子视图会单独 @ObservedObject 订阅它。
    @State private var homeChromeState = HomeChromeState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase

    public init() {
        // 使用共享实例：快捷指令 / Siri 等系统入口与界面操作同一个播放服务。
        _model = StateObject(wrappedValue: AuralisAppModel.shared)
        _themeStore = StateObject(wrappedValue: ThemeStore())
    }

    /// 依赖注入：macOS 组合根创建唯一长期 ThemeStore / AppModel，
    /// 主窗口与 Settings Scene 共享同一实例（改主题后主窗口实时生效）。
    public init(model: AuralisAppModel, themeStore: ThemeStore) {
        _model = StateObject(wrappedValue: model)
        _themeStore = StateObject(wrappedValue: themeStore)
    }

    public var body: some View {
        Group {
#if os(macOS)
            MacMusicShell(model: model, themeStore: themeStore)
#elseif os(iOS)
            // iPhone 与 iPad 始终使用同一个 iOS Shell（同一导航 / 同一 Bottom Dock）。
            // size class 只允许影响局部布局尺寸，绝不允许切换整套 UI 架构——
            // Stage Manager / 分屏改变 horizontalSizeClass 时不能替换 root Shell。
            IOSMusicShell(model: model, themeStore: themeStore, homeChromeState: homeChromeState)
#endif
        }
        .environmentObject(model)
        .environmentObject(homeChromeState)
        .environment(\.homeChromeState, homeChromeState)
        .environment(\.bottomDockScrollCoordinator, homeChromeState)
        .environment(\.artworkStore, model.artworkStore)
        .environmentObject(themeStore)
        .preferredColorScheme(themeStore.current.colorScheme)
        .tint(themeStore.current.colorTokens.accent.color)
        .buttonStyle(HapticButtonStyle())
        .animation(reduceMotion ? nil : .easeInOut(duration: themeStore.current.motion.standardDuration), value: themeStore.selectedID)
        .environment(\.auralisReduceTransparency, reduceTransparency)
        .task {
#if os(iOS)
            // Smoke launches must not wait for persisted-account restoration or
            // briefly present the normal server setup sheet before configuring
            // their deterministic shell.
            if configureUISmokeLaunchIfRequested() {
                // The assistant smoke route deliberately keeps the real
                // process-wide bootstrap running.  This preserves the
                // cold-launch race that previously dismissed the first
                // session-sheet presentation, while still avoiding network
                // account restoration and its setup sheet.
                if CommandLine.arguments.contains("-auralis-ui-smoke-assistant") {
                    await model.agentCoordinator.bootstrapIfNeeded()
                }
                return
            }
#endif
            await model.prepareForApplicationLaunch()
        }
        .onOpenURL { url in
            model.handleIncomingURL(url)
        }
        .onContinueUserActivity("INPlayMediaIntent") { userActivity in
            model.handleSiriUserActivity(userActivity)
        }
#if os(iOS)
        .onContinueUserActivity(CSSearchableItemActionType) { userActivity in
            if let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                model.handleSpotlightIdentifier(identifier)
            }
        }
#endif
        .onContinueUserActivity("com.auralis.player.playback") { userActivity in
            model.handleHandoffActivity(userActivity)
        }
    }

#if os(iOS)
    /// Keeps UI smoke tests independent from a developer's persisted server
    /// accounts. This is a test-only launch hook; production launches follow
    /// the normal restore flow and never change navigation automatically.
    @discardableResult
    private func configureUISmokeLaunchIfRequested() -> Bool {
        let arguments = Set(CommandLine.arguments)
        let isDockInteractionSmoke = arguments.contains("-auralis-ui-smoke-dock-home")
            || arguments.contains("-auralis-ui-smoke-dock-library")
            || arguments.contains("-auralis-ui-smoke-dock-clearance-home")
            || arguments.contains("-auralis-ui-smoke-dock-clearance-library")
        let isDockClearanceSmoke = arguments.contains("-auralis-ui-smoke-dock-clearance-home")
            || arguments.contains("-auralis-ui-smoke-dock-clearance-library")
        guard arguments.contains("-auralis-ui-smoke")
            || arguments.contains("-auralis-ui-smoke-now-playing")
            || arguments.contains("-auralis-ui-smoke-assistant")
            || isDockInteractionSmoke else { return false }

        // A fresh test installation has no server account. Skip normal restore
        // entirely so neither the setup sheet nor a persisted-account probe can
        // block the shell before the UI test inspects it.
        model.shouldPresentServerSetup = false
        if isDockClearanceSmoke {
            model.installDockClearanceUISmokeCatalog()
        }
        if arguments.contains("-auralis-ui-smoke-dock-library") {
            model.selectTopLevelSection(.library)
        } else if arguments.contains("-auralis-ui-smoke-dock-home") {
            model.selectTopLevelSection(.home)
        } else if arguments.contains("-auralis-ui-smoke-dock-clearance-library") {
            model.selectTopLevelSection(.library)
        } else if arguments.contains("-auralis-ui-smoke-dock-clearance-home") {
            model.selectTopLevelSection(.home)
        }
        if arguments.contains("-auralis-ui-smoke-now-playing") {
            model.installNowPlayingControlsUISmokeFixture(
                withLyrics: arguments.contains("-auralis-ui-smoke-lyrics")
            )
            model.isNowPlayingPresented = true
        }
        if isDockInteractionSmoke {
            // Section changes intentionally reset the shared Chrome state. Wait
            // for that normal reset to finish, then put this smoke fixture at the
            // terminal compact state without changing production launch behavior.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 100_000_000)
                homeChromeState.setCollapseProgress(1)
            }
        }
        return true
    }
#endif
}

/// 统一 iOS UI 的布局视觉 token（iPhone 与 iPad 共用同一套 Shell）。
/// 这些只是「可用宽度」约束，不承载任何业务状态：
/// - 浮动控件（Bottom Dock / AI 输入框）在 iPad 宽屏不铺满，居中、最大约 760pt；
/// - 一级页面与横向货架使用窗口全宽；浮动控件保留自己的宽度上限；
/// - 播放页内容宽度上限约 680pt（与 NowPlayingView 既有策略一致）。
/// 一级页面自定义顶部 Chrome。三页使用同一左边距和标题基线；
/// 首页标题可随向上滚动离场，音乐库 / AI 助手保持固定。
enum IOSTopLevelChromeMetrics {
    static let horizontalPadding: CGFloat = AuralisSpacing.large
    static let verticalPadding: CGFloat = AuralisSpacing.small
    static let titleOnlyHeight: CGFloat = 60
    static let titleWithSubtitleHeight: CGFloat = 76
    static let scopeVerticalPadding: CGFloat = 6
}

enum IOSLayoutMetrics {
    /// 底部浮动控件（Dock / 输入框）在宽屏的最大宽度。
    static let floatingChromeMaxWidth: CGFloat = 760
    /// 长文本面板的可读宽度上限；不用于一级页面或横向货架。
    static let readableContentMaxWidth: CGFloat = 960
    /// 播放页内容最大宽度。
    static let playerContentMaxWidth: CGFloat = 680
    /// 最小触控目标高度（44pt），回归测试守护不回退。
    static let minimumTouchTargetHeight: CGFloat = 44

    /// 浮动控件宽度：窄屏取满可用宽度，宽屏封顶 floatingChromeMaxWidth，无负数。
    static func floatingChromeWidth(containerWidth: CGFloat) -> CGFloat {
        min(max(containerWidth, 0), floatingChromeMaxWidth)
    }

    /// 可读内容宽度：窄屏取满可用宽度，宽屏封顶 readableContentMaxWidth。
    static func readableContentWidth(containerWidth: CGFloat) -> CGFloat {
        min(max(containerWidth, 0), readableContentMaxWidth)
    }
}

/// 收拢态播放器的可视宽度与命中区域必须使用同一个几何值。
///
/// 旧实现把点击手势挂在完整 Dock 的 `fullWidth` 外层容器上；播放器虽然已经
/// 缩短到中间胶囊，透明的左右区域仍会打开播放页。这个纯函数让命中区域可以
/// 在不渲染 SwiftUI View 的测试中被锁定，并同时覆盖 iPhone 与 iPad 宽度。
enum BottomDockLayoutMetrics {
    enum InteractionLayer: Equatable {
        case morphing
        case compact
    }

    static let playerCollapseWidth: CGFloat = 128
    static let minimumBarHeight: CGFloat = 56
    /// 进入终态后使用真实的紧凑 Dock 交互树，而不是继续让展开态容器接收点击。
    static let compactInteractionThreshold: CGFloat = 0.96

    static func interactionLayer(for collapseProgress: CGFloat) -> InteractionLayer {
        let progress = min(max(collapseProgress, 0), 1)
        return progress >= compactInteractionThreshold ? .compact : .morphing
    }

    static func usesCompactInteraction(collapseProgress: CGFloat) -> Bool {
        interactionLayer(for: collapseProgress) == .compact
    }

    static func expandedInteractionHeight(
        barHeight: CGFloat = minimumBarHeight,
        spacing: CGFloat = BottomChromeMetrics.standard.spacing,
        bottomPadding: CGFloat = BottomChromeMetrics.standard.bottomPadding
    ) -> CGFloat {
        barHeight * 2 + spacing + bottomPadding
    }

    static func compactInteractionHeight(
        barHeight: CGFloat = minimumBarHeight,
        bottomPadding: CGFloat = BottomChromeMetrics.standard.bottomPadding
    ) -> CGFloat {
        barHeight + bottomPadding
    }

    static func playerWidth(
        fullWidth: CGFloat,
        collapseProgress: CGFloat,
        barHeight: CGFloat = minimumBarHeight
    ) -> CGFloat {
        let progress = min(max(collapseProgress, 0), 1)
        let eased = progress * progress * (3 - 2 * progress)
        return max(fullWidth - playerCollapseWidth * eased, barHeight)
    }
}

#if os(iOS)
/// 底部双层 Dock 两控件共享的可见高度（迷你播放条与主菜单栏完全一致）。
/// 之前 72pt 太大、占用过多纵向空间，现统一收小到 56pt。
let bottomBarHeight: CGFloat = BottomChromeMetrics.standard.dockHeight
/// 两控件之间的固定间距（与 BottomDock 的 VStack spacing 同源）。
let dockSpacing: CGFloat = BottomChromeMetrics.standard.spacing
/// Dock 整体的底部内边距（与 BottomDock 的 .padding(.bottom) 同源）。
let dockBottomPadding: CGFloat = BottomChromeMetrics.standard.bottomPadding


private struct IOSMusicShell: View {
    @ObservedObject var model: AuralisAppModel
    @ObservedObject var themeStore: ThemeStore
    let homeChromeState: HomeChromeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var browseTransitionNamespace
    @Namespace private var nowPlayingTransitionNamespace

    var body: some View {
        NavigationStack {
            DockReservedSectionContent(
                model: model,
                themeStore: themeStore,
                browseTransitionNamespace: browseTransitionNamespace
            )
                // Destination 必须注册在 NavigationStack 的内容树内。此前把 modifier
                // 挂在 NavigationStack 外层，状态虽已写入，但 SwiftUI 不会执行导航，
                // 因而首页、专辑、艺术家和歌单看起来都“点了没反应”。
                .navigationDestination(item: browseDestinationBinding) { destination in
                    BrowseDetailSheet(
                        destination: destination,
                        model: model,
                        theme: themeStore.current,
                        showsCloseButton: false
                    )
                    .auralisZoomNavigationTransition(
                        sourceID: IOSBrowseTransitionID(destination),
                        in: browseTransitionNamespace,
                        reduceMotion: reduceMotion
                    )
                }
                // Home / Library / Assistant 使用自己的顶部 Chrome，完全关闭
                // 系统 NavigationBar，避免 Large Title 预留大片空白，也避免上滑后
                // 自动生成 inline 小标题。Search / Settings 仍保留系统导航栏。
                .navigationTitle(usesCustomTopLevelChrome ? "" : model.selectedSection.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(usesCustomTopLevelChrome ? .hidden : .visible, for: .navigationBar)
        }
        // Dock 切换的是应用一级分区；若当前停在设置/资料库的二级 NavigationLink，
        // 必须丢弃旧路径并回到新分区根页，不能让二级页面“悬在”新的根内容之上。
        .id(model.selectedSection)
        .transition(.opacity)
        .animation(AuralisMotion.crossFade(reduceMotion: reduceMotion), value: model.selectedSection)
        // Dock 作为 overlay 固定在根容器上；Home / Library / BrowseDetail 的实际
        // ScrollView/List 通过 reportsBottomDockScroll 自己持有动态 clearance，
        // AssistantView 则由输入栏自己的 safeAreaInset 持有。根层不再重复避让内容。
        .overlay(alignment: .bottom) {
            dockOverlay
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .overlay(alignment: .top) { TagClassificationNotice(model: model) }
        // 正在播放页必须真正覆盖整块屏幕。iOS 26 的 large sheet 会保留
        // 明显的顶部外露区域和圆角，视觉上仍像半屏卡片；改为 fullScreenCover，
        // 背景可延伸到状态栏，关闭手势由 NowPlayingView 自己的顶部拖拽柄承担。
        .fullScreenCover(isPresented: nowPlayingBinding) {
            NowPlayingView(model: model, theme: themeStore.current)
                .auralisZoomNavigationTransition(
                    sourceID: IOSNowPlayingTransitionID.player,
                    in: nowPlayingTransitionNamespace,
                    reduceMotion: reduceMotion
                )
                // Lyrics can be pulled down to restore their controls, including at
                // the top of the scroll view. Reserve dismissal for our own handle.
                .interactiveDismissDisabled()
        }
        .sheet(isPresented: $model.shouldPresentServerSetup) {
            ServerConnectionSheet(model: model, theme: themeStore.current)
        }
        // 设置页没有底部附件；离开首页 / 音乐库 / AI 助手时回到完整导航态。
        .onChange(of: model.selectedSection) { _, _ in
            homeChromeState.reset()
        }
        .alert(String(localized: "播放失败", bundle: .module), isPresented: .init(
            get: { model.playbackError != nil },
            set: { if !$0 { model.dismissPlaybackError() } }
        )) {
            Button(String(localized: "重试", bundle: .module)) { model.retryPlayback() }
            if model.canGoNext {
                Button(String(localized: "下一首", bundle: .module)) { model.next() }
            }
            Button(String(localized: "确定", bundle: .module)) { model.dismissPlaybackError() }
        } message: {
            if let error = model.playbackError {
                switch error {
                case .networkUnavailable:
                    Text(String(localized: "网络不可用，请检查网络连接", bundle: .module))
                case .unsupportedFormat(let format):
                    Text(String(localized: "不支持的音频格式：\(format)", bundle: .module))
                case .authorizationFailed:
                    Text(String(localized: "授权失败，请检查登录状态", bundle: .module))
                case .engineFailure(let message):
                    Text(message)
                }
            }
        }
    }

    private var usesCustomTopLevelChrome: Bool {
        switch model.selectedSection {
        case .home, .library, .assistant:
            true
        case .search, .settings:
            false
        }
    }

    private var showsPlaybackAccessory: Bool {
        model.selectedSection == .home || model.selectedSection == .library
    }

    private var showsAssistantAccessory: Bool {
        model.selectedSection == .assistant
    }

    private var collapsedDockAccessory: CollapsedDockAccessory? {
        if showsPlaybackAccessory { return .player }
        if showsAssistantAccessory { return .assistant }
        return nil
    }

    /// 同一 Dock 的两种布局：展开态对应 Apple Music 的完整底栏，紧凑态把播放附件
    /// 内联到导航栏。它们在同一个 ZStack 内缩放淡入淡出，避免出现两套栏位同时抢手势。
    @ViewBuilder
    private var dockOverlay: some View {
        MorphingBottomDockProgressHost(
            model: model,
            theme: themeStore.current,
            accessory: collapsedDockAccessory,
            coordinator: homeChromeState,
            nowPlayingTransitionNamespace: nowPlayingTransitionNamespace,
            onExpand: { setDockPresentation(.expanded) },
            onAssistant: {
                selectTopLevelSection(.assistant)
                setDockPresentation(.expanded)
            },
            onSelect: { selectTopLevelSection($0) }
        )
        // iPhone 窄屏接近全宽；iPad 宽屏最大约 760pt 并居中，不横贯整屏。
        .frame(maxWidth: IOSLayoutMetrics.floatingChromeMaxWidth)
        .frame(maxWidth: .infinity)
    }

    private var dockAnimation: Animation? {
        BottomDockMotion.animation(reduceMotion: reduceMotion)
    }

    private func setDockPresentation(_ presentation: DockPresentation) {
        withAnimation(dockAnimation) {
            homeChromeState.setCollapseProgress(presentation == .compact ? 1 : 0)
        }
    }

    /// 一级分区切换的唯一入口：必须同时清掉浏览详情（NavigationStack 的
    /// navigationDestination item），否则详情仍盖在新分区根页之上，表现为
    /// “歌单/收藏详情里点音乐库/AI 助手跳不过去”；同时重置底部 Dock 的滚动进度。
    private func selectTopLevelSection(_ section: AppSection) {
        model.selectTopLevelSection(section)
        homeChromeState.reset()
    }
    /// 互斥呈现：服务器配置弹窗优先；正在播放 / 浏览详情不会与它同时弹出，
    /// 避免 UIKit "Attempt to present … which is already presenting …" 冲突导致卡顿。
    private var nowPlayingBinding: Binding<Bool> {
        Binding(
            get: { model.isNowPlayingPresented && !model.shouldPresentServerSetup },
            set: { newValue in
                if !newValue {
                    model.isNowPlayingPresented = false
                } else if !model.shouldPresentServerSetup {
                    model.isNowPlayingPresented = true
                }
            }
        )
    }

    private var browseDestinationBinding: Binding<BrowseDestination?> {
        Binding(
            get: { model.shouldPresentServerSetup ? nil : model.browseDestination },
            set: { model.browseDestination = $0 }
        )
    }

}

/// 将 Dock clearance 订阅限制在真正的滚动容器上，避免 NavigationStack、
/// 当前页面和非滚动内容因 collapseProgress 变化而整体重新求值。
private struct BottomDockScrollClearanceHost: View {
    let metrics: BottomChromeMetrics

    var body: some View {
        // 始终预留展开态的最大空间。Dock 自身仍可做视觉 morph，但滚动容器的
        // safe-area 高度不再跟着 0→1 动画逐帧改变，避免每帧重新 layout/measure。
        Color.clear
            .frame(height: metrics.expandedReservation)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 底部安全区的连续变化仍保留原有最终布局，但订阅被限制在当前 SectionContent，
/// 不再使 NavigationStack、弹窗绑定和整个 RootView 跟随滚动重算。
private struct DockReservedSectionContent: View {
    @ObservedObject var model: AuralisAppModel
    @ObservedObject var themeStore: ThemeStore
    let browseTransitionNamespace: Namespace.ID

    var body: some View {
        SectionContent(
            section: model.selectedSection,
            model: model,
            themeStore: themeStore,
            browseTransitionNamespace: browseTransitionNamespace
        )
    }
}

private enum DockPresentation: Equatable {
    case expanded
    case compact
}

/// 应加在真正可纵向滚动的 ScrollView 或 List 上。手势与系统滚动同时识别，
/// 只读取纵向位移来驱动 Dock，不接管列表点击和横向货架。
struct BottomDockScrollReportingModifier: ViewModifier {
    /// 只持有协调器引用；不以 @ObservedObject 订阅每一帧动画。
    @Environment(\.homeChromeState) private var coordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 当前滚动方向的极值锚点。它只在真实反向移动满 44pt 后翻转，
    /// 因此底部 settling / rubber-band 不会让 Dock 连续弹跳。
    @State private var scrollHysteresisAnchor: CGFloat?
    @State private var isUserScrolling = false
    let source: HomeChromeScrollSource

    init(source: HomeChromeScrollSource = .home) {
        self.source = source
    }

    func body(content: Content) -> some View {
        content
            // 始终使用系统 ScrollView/List 的原生橡皮筋。即使内容不足一屏，
            // 向下拉也会与导航标题分离，松手由系统自动回弹。
            .scrollBounceBehavior(.always, axes: .vertical)
            // clearance 必须附着在实际滚动容器上；高度保持稳定，不能再把
            // Dock 的动画进度喂给 safeAreaInset 触发逐帧重排。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let coordinator,
                   BottomDockReservationPolicy.scrollOwnsReservation(for: source) {
                    BottomDockScrollClearanceHost(metrics: coordinator.metrics)
                }
            }
            // 不再向 ScrollView 叠加 DragGesture。原生 ScrollGeometry 只提供
            // 裁掉 rubber-band 后的整点 offset；真正的方向变化由 44pt hysteresis
            // 判定。这样 177→175 这类底部 settling 不会被当成“用户向回滚”。
            .onScrollPhaseChange { _, phase in
                // Lazy content measurement and deceleration settling can move the
                // reported offset without a new user gesture. Only deliberate drag
                // travel may select a Dock endpoint.
                isUserScrolling = phase == .interacting
                if !isUserScrolling { scrollHysteresisAnchor = nil }
            }
            .onScrollGeometryChange(for: Int.self) { geometry in
                let zeroBasedOffset =
                    geometry.contentOffset.y + geometry.contentInsets.top
                let maximumOffset = max(
                    geometry.contentSize.height
                        - geometry.containerSize.height
                        + geometry.contentInsets.top
                        + geometry.contentInsets.bottom,
                    0
                )
                return BottomDockProgressReducer.clampedScrollSample(
                    zeroBasedOffset: zeroBasedOffset,
                    maximumOffset: maximumOffset
                )
            } action: { oldSample, newSample in
                guard let coordinator else { return }
                guard isUserScrolling else {
                    scrollHysteresisAnchor = CGFloat(newSample)
                    return
                }
                let oldOffset = CGFloat(oldSample)
                let newOffset = CGFloat(newSample)
                let step = BottomDockProgressReducer.hysteresisStep(
                    anchor: scrollHysteresisAnchor ?? oldOffset,
                    offset: newOffset,
                    collapseProgress: coordinator.collapseProgress
                )
                scrollHysteresisAnchor = step.anchor
                guard let terminal = step.terminalProgress else { return }

                coordinator.beginInteraction(source: source)
                withAnimation(BottomDockMotion.animation(reduceMotion: reduceMotion)) {
                    coordinator.setCollapseProgress(terminal)
                }
            }
            .onAppear {
                scrollHysteresisAnchor = nil
                coordinator?.beginInteraction(source: source)
            }
            .onDisappear {
                scrollHysteresisAnchor = nil
                coordinator?.endInteraction(source: source)
            }
    }
}

/// 将高频进度订阅限制在 Dock 本身。IOSMusicShell、NavigationStack 和当前页面不再
/// 因为用户滚动一两个像素而整体重新求值。
///
/// `collapseProgress` 是在手势结束时一次性写入的目标端点；如果直接用它做条件分支，
/// `CollapsedDock` 会在动画第一帧就替换掉 Morphing 视觉层。这个桥接 View 让条件分支
/// 读取 SwiftUI 正在插值的进度，因此 Morphing 保持完整动画，终态才切换交互树。
private struct AnimatedDockProgress<Content: View>: View, @preconcurrency Animatable {
    var progress: CGFloat
    private let content: (CGFloat) -> Content

    init(
        progress: CGFloat,
        @ViewBuilder content: @escaping (CGFloat) -> Content
    ) {
        self.progress = progress
        self.content = content
    }

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        content(progress)
    }
}

private struct MorphingBottomDockProgressHost: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let accessory: CollapsedDockAccessory?
    @ObservedObject var coordinator: BottomDockScrollCoordinator
    let nowPlayingTransitionNamespace: Namespace.ID
    let onExpand: () -> Void
    let onAssistant: () -> Void
    let onSelect: (AppSection) -> Void

    var body: some View {
        AnimatedDockProgress(progress: coordinator.collapseProgress) { progress in
            if let accessory,
               BottomDockLayoutMetrics.interactionLayer(for: progress) == .compact {
                CollapsedDock(
                    model: model,
                    theme: theme,
                    accessory: accessory,
                    nowPlayingTransitionNamespace: nowPlayingTransitionNamespace,
                    onHome: onExpand,
                    onAssistant: onAssistant
                )
                .frame(maxWidth: .infinity)
                .frame(
                    height: BottomDockLayoutMetrics.compactInteractionHeight(
                        barHeight: bottomBarHeight,
                        bottomPadding: dockBottomPadding
                    ),
                    alignment: .bottom
                )
            } else {
                MorphingBottomDock(
                    model: model,
                    theme: theme,
                    accessory: accessory,
                    progress: progress,
                    nowPlayingTransitionNamespace: nowPlayingTransitionNamespace,
                    onExpand: onExpand,
                    onAssistant: onAssistant,
                    onSelect: onSelect
                )
                // The Morphing layer is present only during the transition. Keep this
                // explicit so a future overlap change cannot restore the old hit region.
                .allowsHitTesting(
                    accessory == nil
                        || BottomDockLayoutMetrics.interactionLayer(for: progress) == .morphing
                )
            }
        }
    }
}

extension View {
    func reportsBottomDockScroll(source: HomeChromeScrollSource = .home) -> some View {
        modifier(BottomDockScrollReportingModifier(source: source))
    }
}

/// 展开过程仍由同一个 Morphing 视觉层完成；到达终态后由 ProgressHost 切换到
/// 真正 62pt 的 CollapsedDock 交互树，避免移动中的展开态容器继续覆盖旧位置。
private struct MorphingBottomDock: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let accessory: CollapsedDockAccessory?
    let progress: CGFloat
    let nowPlayingTransitionNamespace: Namespace.ID
    let onExpand: () -> Void
    let onAssistant: () -> Void
    let onSelect: (AppSection) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var p: CGFloat { min(max(progress, 0), 1) }
    /// 平滑阶跃：起止柔和、中段移动明确，滚动时不会自行延迟播放。
    private var eased: CGFloat { p * p * (3 - 2 * p) }
    private var chromeFade: CGFloat { smoothstep(from: 0.38, to: 1, value: p) }
    private var itemFade: CGFloat { smoothstep(from: 0.32, to: 0.78, value: p) }

    var body: some View {
        if accessory == nil {
            ExpandedDock(model: model, theme: theme, showsPlayer: false, onSelect: onSelect)
        } else {
            GeometryReader { proxy in
                let height = BottomDockLayoutMetrics.expandedInteractionHeight(
                    barHeight: bottomBarHeight,
                    spacing: dockSpacing,
                    bottomPadding: dockBottomPadding
                )
                let horizontalInset: CGFloat = 16
                let fullWidth = max(proxy.size.width - horizontalInset * 2, 0)
                let navCenterY = height - dockBottomPadding - bottomBarHeight / 2
                let playerCenterY = navCenterY - (bottomBarHeight + dockSpacing) * (1 - eased)
                let playerWidth = BottomDockLayoutMetrics.playerWidth(
                    fullWidth: fullWidth,
                    collapseProgress: p,
                    barHeight: bottomBarHeight
                )
                let playerCenterX = proxy.size.width / 2
                let sections = AppSection.compactDockSections
                let itemWidth = fullWidth / CGFloat(sections.count)

                ZStack {
                    // 完整导航栏的玻璃底板在前半程保持完整，后半程收窄并淡出。
                    MorphingGlassCapsule { Color.clear }
                        .frame(width: fullWidth, height: bottomBarHeight)
                        // 玻璃表面固定布局尺寸，只用渲染变换收缩，避免每帧重建材质纹理。
                        .scaleEffect(x: 1 - 0.16 * chromeFade, y: 1, anchor: .center)
                        .position(x: playerCenterX, y: navCenterY)
                        .opacity(1 - chromeFade)
                        .allowsHitTesting(false)

                    // 迷你播放器只有一个实例：从上层下降并持续缩短，最后抵达三件套的中间。
                    if accessory == .player {
                        ZStack {
                            MorphingGlassCapsule { Color.clear }
                                .frame(width: max(playerWidth, bottomBarHeight), height: bottomBarHeight)
                                .allowsHitTesting(false)
                            MiniPlayerContent(
                                model: model,
                                theme: theme,
                                height: bottomBarHeight,
                                skipControlsVisibility: 1 - smoothstep(from: 0.18, to: 0.58, value: p)
                            )
                            .frame(width: max(playerWidth, bottomBarHeight), height: bottomBarHeight)
                            .clipShape(Capsule(style: .continuous))
                        }
                        // 只让可视胶囊接收点击。外层 fullWidth 仅用于定位 Dock，
                        // 不能成为播放页的透明命中区域。
                        .frame(width: playerWidth, height: bottomBarHeight)
                        .position(x: playerCenterX, y: playerCenterY)
                        .auralisMatchedTransitionSource(
                            id: IOSNowPlayingTransitionID.player,
                            in: nowPlayingTransitionNamespace
                        )
                        .contentShape(Capsule(style: .continuous))
                        .onTapGesture { model.isNowPlayingPresented = true }
                        .accessibilityElement(children: .contain)
                    }

                    ForEach(sections.indices, id: \.self) { index in
                        morphingItem(
                            section: sections[index],
                            index: index,
                            itemWidth: itemWidth,
                            navCenterY: navCenterY,
                            containerWidth: proxy.size.width
                        )
                    }
                }
                .frame(width: proxy.size.width, height: height, alignment: .bottom)
            }
            .frame(maxWidth: .infinity)
            .frame(
                height: BottomDockLayoutMetrics.expandedInteractionHeight(
                    barHeight: bottomBarHeight,
                    spacing: dockSpacing,
                    bottomPadding: dockBottomPadding
                )
            )
        }
    }

    private func morphingItem(
        section: AppSection,
        index: Int,
        itemWidth: CGFloat,
        navCenterY: CGFloat,
        containerWidth: CGFloat
    ) -> some View {
        let inset: CGFloat = 16
        let initialX = inset + itemWidth * (CGFloat(index) + 0.5)
        let terminalX: CGFloat
        switch section {
        case .home:
            terminalX = inset + bottomBarHeight / 2
        case .assistant:
            terminalX = containerWidth - inset - bottomBarHeight / 2
        default:
            terminalX = initialX
        }
        let survives = section == .home || section == .assistant
        let x = survives ? interpolate(initialX, terminalX, eased) : initialX
        let width = survives ? interpolate(itemWidth, bottomBarHeight, eased) : itemWidth
        let opacity = survives ? 1 : 1 - itemFade
        let scale = survives ? 1 : 1 - 0.16 * itemFade
        let titleOpacity = 1 - smoothstep(from: 0.08, to: 0.52, value: p)
        let icon = section == .assistant && p > 0.5 ? "sparkles" : section.symbol
        let usesAccentColor = section == model.selectedSection || (section == .home && p >= 0.8)
        let selectedFill = section == model.selectedSection
            ? Color.primary.opacity((colorScheme == .dark ? 0.17 : 0.09) * (1 - chromeFade))
            : Color.clear

        return Button {
            switch section {
            case .home:
                // 完整导航栏仍是原有的“进入首页”；只有收拢完成后，首页圆按钮才承担展开职责。
                if BottomDockLayoutMetrics.usesCompactInteraction(collapseProgress: p) {
                    onExpand()
                } else {
                    onSelect(.home)
                }
            case .assistant:
                onAssistant()
            default:
                onSelect(section)
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
                Text(section.title)
                    .font(.caption2)
                    .opacity(titleOpacity)
                    .frame(height: titleOpacity > 0.01 ? nil : 0)
            }
            .foregroundStyle(
                usesAccentColor
                    ? theme.colorTokens.accent.color
                    : theme.colorTokens.secondaryText.color
            )
            .frame(width: width, height: bottomBarHeight)
            .background {
                Capsule(style: .continuous)
                    .fill(selectedFill)
                    .opacity(1 - eased)
                // 前半程仍由完整导航玻璃承载；独立圆形玻璃只在分裂阶段才加入，
                // 可把常见滚动区间的玻璃采样层从四层降到两层。
                if survives, p > 0.44 {
                    MorphingGlassCapsule { Color.clear }
                        .frame(width: bottomBarHeight, height: bottomBarHeight)
                        .opacity(smoothstep(from: 0.44, to: 0.82, value: p))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(opacity)
        .scaleEffect(scale)
        .position(x: x, y: navCenterY)
        .allowsHitTesting(opacity > 0.08)
        .accessibilityLabel(section.title)
    }

    private func interpolate(_ start: CGFloat, _ end: CGFloat, _ amount: CGFloat) -> CGFloat {
        start + (end - start) * amount
    }

    private func smoothstep(from start: CGFloat, to end: CGFloat, value: CGFloat) -> CGFloat {
        let t = min(max((value - start) / (end - start), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// 与现有 BottomGlassBarShell 使用相同的液态玻璃材质与描边，只是 frame 由滚动进度连续控制。
private struct MorphingGlassCapsule<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.auralisReduceTransparency) private var reduceTransparency

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        Group {
            if reduceTransparency {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.05), radius: 4, x: 0, y: 2)
            } else {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassEffect(.regular.interactive(), in: Capsule(style: .continuous))
            }
        }
    }
}

/// 展开态：播放附件独立位于四个一级入口上方，和 Apple Music 的常规底栏结构一致。
private struct ExpandedDock: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let showsPlayer: Bool
    let onSelect: (AppSection) -> Void

    var body: some View {
        VStack(spacing: dockSpacing) {
            if showsPlayer {
                BottomGlassBarShell {
                    MiniPlayerContent(model: model, theme: theme, height: bottomBarHeight)
                }
                .frame(maxWidth: .infinity)
                .frame(height: bottomBarHeight)
                .contentShape(Rectangle())
                .onTapGesture { model.isNowPlayingPresented = true }
                .accessibilityElement(children: .contain)
            }

            BottomGlassBarShell {
                MainTabBarContent(model: model, theme: theme, onSelect: onSelect)
            }
            .frame(maxWidth: .infinity)
            .frame(height: bottomBarHeight)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, dockBottomPadding)
    }
}

/// 紧凑态：非当前分区收回到首页入口；AI 助手占用原搜索位置。
/// 首页按钮只负责展开完整 Dock，不改变当前首页/音乐库内容，避免意外跳页。
private enum CollapsedDockAccessory: Equatable {
    case player
    case assistant
}

private struct CollapsedDock: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let accessory: CollapsedDockAccessory
    let nowPlayingTransitionNamespace: Namespace.ID
    let onHome: () -> Void
    let onAssistant: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            CircularDockButton(action: onHome) {
                Image(systemName: "house.fill")
                    .font(.system(size: 19, weight: .semibold))
            }
            .foregroundStyle(theme.colorTokens.accent.color)
            .accessibilityLabel(String(localized: "展开首页、音乐库和设置", bundle: .module))

            Group {
                switch accessory {
                case .player:
                    BottomGlassBarShell {
                        CompactMiniPlayerContent(model: model, theme: theme)
                    }
                    .auralisMatchedTransitionSource(
                        id: IOSNowPlayingTransitionID.player,
                        in: nowPlayingTransitionNamespace
                    )
                    .contentShape(Capsule())
                    .onTapGesture {
                        model.isNowPlayingPresented = true
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("auralis.dock.compactPlayer")
                case .assistant:
                    // AI 页的中间区域由 AssistantView 的真实输入栏占用；
                    // 这里只保留与两端圆形入口等高的透明槽位，不能再叠一层玻璃。
                    Color.clear
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: bottomBarHeight)
            .accessibilityElement(children: accessory == .player ? .contain : .ignore)

            CircularDockButton(action: onAssistant) {
                Image(systemName: "sparkles")
                    .font(.system(size: 21, weight: .semibold))
            }
            .foregroundStyle(theme.colorTokens.primaryText.color)
            .accessibilityLabel(String(localized: "AI 助手", bundle: .module))
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, dockBottomPadding)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("auralis.dock.compact")
    }
}

/// 紧凑态两端的系统玻璃圆形入口。它们与中间胶囊同高，不再让图标直接悬空。
private struct CircularDockButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(\.auralisReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if reduceTransparency {
                button
                    .background(.background, in: Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.05), radius: 4, x: 0, y: 2)
            } else {
                button
                    .glassEffect(.regular.interactive(), in: Circle())
            }
        }
    }

    private var button: some View {
        Button(action: action) {
            label
                .frame(width: bottomBarHeight, height: bottomBarHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// AI 助手输入框（iOS，渲染在助手页底部安全区，取代迷你播放条的位置）。
/// 与迷你播放条共用 BottomGlassBarShell、同一高度与材质；点击发送 / 运行时切换为停止。
/// 焦点由调用方通过 `focus` 传入（助手页用 @FocusState 管理），便于页面在发送 / 点击空白时收起键盘。
struct DockAssistantInputBar: View {
    @ObservedObject var model: AuralisAppModel
    /// 运行状态由 AgentCoordinator 发布；不能只经由 model 的计算属性读取，
    /// 否则 Agent 收尾时 model 本身没有 objectWillChange，底部按钮会残留“停止”。
    @ObservedObject var agent: AgentCoordinator
    let theme: BuiltInTheme
    var focus: FocusState<Bool>.Binding

    var body: some View {
        BottomGlassBarShell {
            HStack(alignment: .center, spacing: AuralisSpacing.medium) {
                Image(systemName: "sparkles")
                    .foregroundStyle(theme.colorTokens.accent.color)
                    .frame(width: 22, height: 22)
                AssistantHorizontalTextField(
                    text: $model.assistantDraft,
                    prompt: String(localized: "描述你想听的音乐，或让我帮你操作", bundle: .module),
                    focus: focus
                ) {
                    model.sendAssistantMessage()
                    focus.wrappedValue = false
                }
                Button {
                    if agent.isRunning {
                        agent.cancel()
                    } else {
                        model.sendAssistantMessage()
                        focus.wrappedValue = false
                    }
                } label: {
                    Image(systemName: agent.isRunning ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(HapticPlainButtonStyle())
                .accessibilityLabel(agent.isRunning ? String(localized: "停止", bundle: .module) : String(localized: "发送", bundle: .module))
                .frame(width: 44, height: 44)
            }
            .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity)
        .frame(height: bottomBarHeight)
        // 与迷你播放条使用完全相同的左右边距（16pt），保证两态 frame 一致、不铺满屏幕。
        .padding(.horizontal, 16)
    }
}

/// 公共液态玻璃外壳：统一负责背景材质、玻璃折射、圆角、边缘高光与阴影。
/// 迷你播放条与主菜单栏都通过它绘制外轮廓，保证尺寸与材质完全一致。
/// 正常模式由系统 glassEffect 自带边缘与阴影；Reduce Transparency 时改为实色背景 + 细描边。
struct BottomGlassBarShell<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.auralisReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if reduceTransparency {
                framedContent
                    .background(.background, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.05), radius: 4, x: 0, y: 2)
            } else {
                framedContent
                    .glassEffect(.regular.interactive(), in: Capsule(style: .continuous))
            }
        }
    }

    private var framedContent: some View {
        content
            .frame(maxWidth: .infinity, minHeight: bottomBarHeight, maxHeight: bottomBarHeight)
    }
}

/// 主菜单栏内部内容：三个主入口等分宽度，图标与文字居中，
/// 选中高亮仅存在于栏内，不改变栏的整体宽度与高度。
private struct MainTabBarContent: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let onSelect: (AppSection) -> Void
    @State private var dragOffset: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let sections = AppSection.compactDockSections
            let itemWidth = proxy.size.width / CGFloat(sections.count)
            // 选中胶囊占满单个 tab 的高度与宽度。首尾时它与外层 Dock 同高、
            // 同半径，圆弧会恰好贴合外框而不是留缝或越界。
            let selectionWidth = itemWidth
            let selectionHeight = proxy.size.height
            let selectedIndex = sections.firstIndex(of: model.selectedSection) ?? 0

            ZStack(alignment: .leading) {
                // 选中块是单一、可拖动的中性胶囊。用动态中性填充而非第二层
                // glassEffect：浅色外观呈图一那种柔和灰色，深色外观保持足够对比。
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.17 : 0.09))
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.18 : 0.05),
                        radius: 7, x: 0, y: 3
                    )
                    .frame(width: selectionWidth, height: selectionHeight)
                    // ZStack 在垂直方向默认居中；只需缩小高度，不能再加 y 偏移，
                    // 否则会让胶囊整体下沉而上下留白不对称。
                    .offset(x: CGFloat(selectedIndex) * itemWidth + dragOffset)
                    .allowsHitTesting(false)

                HStack(spacing: 0) {
                    ForEach(sections) { section in
                        Button {
                            withAnimation(.snappy(duration: 0.30, extraBounce: 0.08)) {
                                dragOffset = 0
                                onSelect(section)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: section.symbol)
                                    .font(.system(size: 19, weight: .medium))
                                Text(section.title)
                                    .font(.caption2)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .foregroundStyle(
                                model.selectedSection == section
                                ? theme.colorTokens.accent.color
                                : theme.colorTokens.secondaryText.color
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(tabSwitchGesture(itemWidth: itemWidth, selectedIndex: selectedIndex, sections: sections))
        }
        .frame(maxHeight: .infinity)
    }

    private func tabSwitchGesture(
        itemWidth: CGFloat,
        selectedIndex: Int,
        sections: [AppSection]
    ) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // 当前手势仅允许挪到相邻入口，避免一次误滑跨过多个 tab。
                let canMoveLeft = selectedIndex < sections.count - 1
                let canMoveRight = selectedIndex > 0
                let requested = value.translation.width
                let limit: ClosedRange<CGFloat>
                if requested < 0, canMoveLeft {
                    limit = -itemWidth ... 0
                } else if requested > 0, canMoveRight {
                    limit = 0 ... itemWidth
                } else {
                    limit = 0 ... 0
                }
                dragOffset = min(max(requested, limit.lowerBound), limit.upperBound)
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else {
                    withAnimation(.snappy(duration: 0.24)) { dragOffset = 0 }
                    return
                }
                let movesToNext = value.translation.width < -itemWidth * 0.32
                let movesToPrevious = value.translation.width > itemWidth * 0.32
                let target: Int
                if movesToNext {
                    target = min(selectedIndex + 1, sections.count - 1)
                } else if movesToPrevious {
                    target = max(selectedIndex - 1, 0)
                } else {
                    target = selectedIndex
                }
                withAnimation(.snappy(duration: 0.32, extraBounce: 0.08)) {
                    onSelect(sections[target])
                    dragOffset = 0
                }
            }
    }
}
#endif

#if !os(iOS)
/// Dock 仅存在于紧凑 iOS 布局；其它平台保留同一调用点但不安装滚动监听。
extension View {
    func reportsBottomDockScroll(source: HomeChromeScrollSource = .home) -> some View { self }
}
#endif

private struct SectionContent: View {
    let section: AppSection
    @ObservedObject var model: AuralisAppModel
    @ObservedObject var themeStore: ThemeStore
    let browseTransitionNamespace: Namespace.ID

    var body: some View {
        page
    }

    @ViewBuilder
    private var page: some View {
        switch section {
        case .home:
            HomeView(
                model: model,
                theme: themeStore.current,
                browseTransitionNamespace: browseTransitionNamespace
            )
        case .library:
            LibraryView(
                model: model,
                theme: themeStore.current,
                browseTransitionNamespace: browseTransitionNamespace
            )
        case .assistant:
            AssistantView(model: model, theme: themeStore.current)
        case .search:
            SearchView(model: model, theme: themeStore.current)
        case .settings:
            SettingsView(model: model, themeStore: themeStore)
        }
    }
}

private struct AuralisReduceTransparencyKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var auralisReduceTransparency: Bool {
        get { self[AuralisReduceTransparencyKey.self] }
        set { self[AuralisReduceTransparencyKey.self] = newValue }
    }
}

/// 底部 Dock 真实占用的纵向高度。由各页面读取，作为底部 safe area inset 的统一来源，
/// 让首页 / 设置 / 音乐库 / 搜索 / 助手页用同一套数字避让悬浮控件（macOS 不渲染 Dock，默认 0）。
private struct BottomDockReservedHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var bottomDockReservedHeight: CGFloat {
        get { self[BottomDockReservedHeightKey.self] }
        set { self[BottomDockReservedHeightKey.self] = newValue }
    }
}

/// 浏览详情弹窗：专辑/艺术家/歌单/收藏/最常听的歌曲清单。
/// 先展示清单，点选单曲才播放；顶部提供「播放全部」作为显式的整列播放入口。
struct BrowseDetailSheet: View {
    private enum PlaylistSortOrder: String, CaseIterable, Identifiable {
        case nameAscending
        case nameDescending
        case recentlyModified

        var id: String { rawValue }
        var title: String {
            switch self {
            case .nameAscending: String(localized: "名称（A 到 Z）", bundle: .module)
            case .nameDescending: String(localized: "名称（Z 到 A）", bundle: .module)
            case .recentlyModified: String(localized: "最近修改", bundle: .module)
            }
        }
    }

    let destination: BrowseDestination
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let showsCloseButton: Bool
    @State private var isConfirmingDownload = false
    @State private var isRenamingCurrentPlaylist = false
    @State private var currentPlaylistRenameText = ""
    @State private var currentPlaylistPendingDeletion: Playlist?
    @State private var isSavingCollectionAsPlaylist = false
    @State private var collectionPlaylistName = ""
    /// 从歌单总览左滑后暂存目标；确认后才会删除服务器歌单。
    @State private var playlistPendingDeletion: Playlist?
    @State private var isManagingPlaylists = false
    @State private var selectedPlaylistIDs: Set<GlobalID> = []
    @State private var playlistSortOrder: PlaylistSortOrder = .nameAscending
    @State private var confirmsBatchPlaylistDeletion = false
    /// 分类详情改为按需解析：路由只携带身份，这里保存解析结果与错误，避免
    /// 一次性快照进入导航值（索引刷新后可重新解析，读库失败能展示错误与重试）。
    @State private var categoryTracks: [Track]?
    @State private var categoryLoadError: String?
    @State private var isDeletingPlaylists = false
    @Environment(\.dismiss) private var dismiss

    init(
        destination: BrowseDestination,
        model: AuralisAppModel,
        theme: BuiltInTheme,
        showsCloseButton: Bool = true
    ) {
        self.destination = destination
        self.model = model
        self.theme = theme
        self.showsCloseButton = showsCloseButton
    }

    private var tracks: [Track] {
        switch destination {
        case let .album(album):
            return model.catalog.tracks.filter { $0.albumID == album.id }
        case let .artist(artist):
            return model.catalog.tracks.filter { $0.artistID == artist.id }
        case let .playlist(playlist):
            // 优先使用从服务器拉取的完整曲目
            if let loaded = model.playlistTracks[GlobalID(serverID: playlist.serverID, remoteID: playlist.id.rawValue)], !loaded.isEmpty {
                return loaded
            }
            return playlist.trackIDs.compactMap { id in model.catalog.tracks.first { $0.id == id && $0.serverID == playlist.serverID } }
            case .favorites:
                return model.homeFavoriteTracks
            case .mostPlayed:
                return model.homeMostPlayedTracks
            case .playlists:
                return []
            case let .genre(genre):
                let local = model.tracks(for: genre)
                return local.isEmpty ? (model.genreTracks ?? []) : local
            case .recommendationCategory:
                return categoryTracks ?? []
            case .random:
                return model.randomTracks
            case .recentlyPlayed:
                return model.homeRecentlyPlayedTracks
            case .recentlyAdded:
                return Array(model.homeRecentlyAddedTracks.prefix(200))
            case .longUnplayed:
                return model.homeLongUnplayedTracks
            case .neverPlayed:
                return model.homeNeverPlayedTracks
            case .favoriteRandom:
                return model.homeFavoriteRandomTracks
            case .downloads:
                return model.downloadedTracks
            case .topArtists, .topAlbums:
                return []
        }
    }

    private var title: String {
        switch destination {
        case let .album(album): album.title
        case let .artist(artist): artist.name
        case let .playlist(playlist): currentPlaylist?.name ?? playlist.name
        case .playlists: String(localized: "歌单", bundle: .module)
        case .favorites: String(localized: "收藏", bundle: .module)
        case .mostPlayed: String(localized: "最常听", bundle: .module)
        case let .genre(genre): GenreLocalization.displayName(for: genre.name)
        case let .recommendationCategory(category): categoryDisplayName(category)
        case .random: String(localized: "随机音乐", bundle: .module)
        case .recentlyPlayed: String(localized: "最近播放", bundle: .module)
        case .recentlyAdded: String(localized: "最近添加", bundle: .module)
        case .longUnplayed: String(localized: "很久没听", bundle: .module)
        case .neverPlayed: String(localized: "从未播放", bundle: .module)
        case .favoriteRandom: String(localized: "收藏里随便听", bundle: .module)
        case .topArtists: String(localized: "常听艺术家", bundle: .module)
        case .topAlbums: String(localized: "常听专辑", bundle: .module)
        case .downloads: String(localized: "下载", bundle: .module)
        }
    }

    private var subtitle: String {
        switch destination {
        case let .album(album): String(localized: "\(album.artistName) · \(tracks.count) 首", bundle: .module)
        case .artist: String(localized: "\(tracks.count) 首歌曲", bundle: .module)
        case let .playlist(playlist): (currentPlaylist ?? playlist).comment ?? String(localized: "\(tracks.count) 首歌曲", bundle: .module)
        case .playlists: String(localized: "\(model.catalog.playlists.count) 个歌单", bundle: .module)
        case .favorites: String(localized: "\(tracks.count) 首喜爱的歌曲", bundle: .module)
        case .mostPlayed: String(localized: "按你的播放次数排序", bundle: .module)
        case let .genre(genre): String(localized: "\(tracks.count) 首 · 按流派「\(GenreLocalization.displayName(for: genre.name))」筛选", bundle: .module)
        case let .recommendationCategory(category): String(localized: "\(tracks.count) 首 · 按分类「\(categoryDisplayName(category))」筛选", bundle: .module)
        case .random: String(localized: "点右上角「换一批」可重新随机", bundle: .module)
        case .recentlyPlayed: String(localized: "\(tracks.count) 首 · 最近播放过的歌曲", bundle: .module)
        case .recentlyAdded: String(localized: "\(tracks.count) 首 · 最近同步进来的歌曲", bundle: .module)
        case .longUnplayed: String(localized: "\(tracks.count) 首 · 播放过但最近没听的歌曲", bundle: .module)
        case .neverPlayed: String(localized: "\(tracks.count) 首 · 还没播放过的歌曲", bundle: .module)
        case .favoriteRandom: String(localized: "点右上角「换一批」可重新随机", bundle: .module)
        case .topArtists: String(localized: "按真实播放次数统计的艺术家", bundle: .module)
        case .topAlbums: String(localized: "按真实播放次数统计的专辑", bundle: .module)
        case .downloads: String(localized: "\(tracks.count) 首 · 已下载到本地的歌曲", bundle: .module)
        }
    }

    private var artworkKey: String? {
        switch destination {
        case let .album(album): album.artworkKey
        case let .artist(artist): artist.artworkKey
        default: nil
        }
    }

    private func categoryDisplayName(_ category: RecommendationIndexCategory) -> String {
        let dimension: String
        switch category.dimension {
        case "mood": dimension = String(localized: "情绪", bundle: .module)
        case "scene": dimension = String(localized: "场景", bundle: .module)
        case "theme": dimension = String(localized: "主题", bundle: .module)
        case "genre": dimension = String(localized: "类型", bundle: .module)
        case "style": dimension = String(localized: "风格", bundle: .module)
        case "vocal": dimension = String(localized: "人声", bundle: .module)
        case "instrument": dimension = String(localized: "乐器", bundle: .module)
        case "texture": dimension = String(localized: "质感", bundle: .module)
        case "rhythm": dimension = String(localized: "节奏", bundle: .module)
        case "energy": dimension = String(localized: "能量", bundle: .module)
        case "tempo": dimension = String(localized: "速度", bundle: .module)
        case "acousticness": dimension = String(localized: "原声感", bundle: .module)
        case "danceability": dimension = String(localized: "舞动性", bundle: .module)
        case "instrumentalness": dimension = String(localized: "器乐性", bundle: .module)
        case "liveness": dimension = String(localized: "现场感", bundle: .module)
        case "speechiness": dimension = String(localized: "人声密度", bundle: .module)
        case "valence": dimension = String(localized: "情感正负", bundle: .module)
        case "complexity": dimension = String(localized: "复杂度", bundle: .module)
        default: dimension = category.dimension
        }
        let value = ["energy": 10, "tempo": 5, "acousticness": 5, "danceability": 5, "instrumentalness": 5, "liveness": 5, "speechiness": 5, "valence": 5, "complexity": 5][category.dimension]
            .map { "\(category.value)/\($0)" } ?? category.value
        return "\(dimension) · \(value)"
    }

    var body: some View {
        Group {
            if showsCloseButton {
                // 作为 sheet 呈现时需要自己的导航容器。
                NavigationStack { navigationContent }
            } else {
                // 作为 navigationDestination 推入时复用外层容器，不能嵌套第二个
                // NavigationStack，否则系统返回手势和后续 NavigationLink 会失效。
                navigationContent
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
        .onAppear {
            if case let .playlist(playlist) = destination {
                model.loadPlaylistTracks(globalID: playlist.globalID)
            } else if case let .genre(genre) = destination, model.tracks(for: genre).isEmpty {
                // 本地按流派筛选为空时，从服务器按流派拉取真实歌曲
                // （Navidrome 等服务器 getGenres 常为空，但按流派列专辑可用）。
                model.loadGenreTracks(genre)
            }
        }
        .task(id: "\(destination.id)|\(model.tagClassificationRefreshID)") {
            if case let .recommendationCategory(category) = destination {
                await loadRecommendationCategoryTracks(category)
            }
        }
        .confirmationDialog(
            String(localized: "下载 \(tracks.count) 首歌曲？", bundle: .module),
            isPresented: $isConfirmingDownload,
            titleVisibility: .visible
        ) {
            Button(String(localized: "开始下载", bundle: .module)) {
                model.downloadAll(tracks)
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "预计约 \(estimatedSizeMB(tracks.count)) MB，下载到本地后可离线播放。已下载的歌曲会自动跳过。", bundle: .module))
        }
        .alert(
            String(localized: "重命名歌单", bundle: .module),
            isPresented: $isRenamingCurrentPlaylist
        ) {
            TextField(String(localized: "歌单名称", bundle: .module), text: $currentPlaylistRenameText)
            Button(String(localized: "保存", bundle: .module)) {
                guard let playlist = currentPlaylist else { return }
                let name = currentPlaylistRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task { _ = await model.renamePlaylist(globalID: playlist.globalID, to: name) }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "修改将同步到服务器。", bundle: .module))
        }
        .alert(
            String(localized: "保存为歌单", bundle: .module),
            isPresented: $isSavingCollectionAsPlaylist
        ) {
            TextField(String(localized: "歌单名称", bundle: .module), text: $collectionPlaylistName)
            Button(String(localized: "创建", bundle: .module)) {
                let name = collectionPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                let trackIDs = model.uniquedTracks(tracks).map(\.id)
                guard !name.isEmpty, !trackIDs.isEmpty else { return }
                Task { _ = await model.createPlaylist(named: name, trackIDs: trackIDs) }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "会在当前音乐服务器上创建一个普通歌单，原集合不会被修改。", bundle: .module))
        }
        .confirmationDialog(
            currentPlaylistPendingDeletion.map {
                String(localized: "删除歌单「\($0.name)」？", bundle: .module)
            } ?? String(localized: "删除歌单？", bundle: .module),
            isPresented: Binding(
                get: { currentPlaylistPendingDeletion != nil },
                set: { if !$0 { currentPlaylistPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除", bundle: .module), role: .destructive) {
                guard let playlist = currentPlaylistPendingDeletion else { return }
                currentPlaylistPendingDeletion = nil
                Task {
                    if await model.deletePlaylist(globalID: playlist.globalID) {
                        dismiss()
                    }
                }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {
                currentPlaylistPendingDeletion = nil
            }
        } message: {
            Text(String(localized: "服务器上的歌单也会被删除，此操作不可撤销。", bundle: .module))
        }
        .confirmationDialog(
            String(localized: "删除选中的 \(selectedPlaylistIDs.count) 个歌单？", bundle: .module),
            isPresented: $confirmsBatchPlaylistDeletion,
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除", bundle: .module), role: .destructive) { deleteSelectedPlaylists() }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "选中的歌单会同时从音乐服务器和本地目录删除，歌曲文件不会被删除。", bundle: .module))
        }
    }

    private var navigationContent: some View {
        content
            .navigationTitle(title)
            #if os(iOS)
            // 一级页面隐藏系统栏，但 push 进入详情后必须恢复系统返回栏。
            .toolbar(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if isRandomDestination {
                        Button {
                            regenerateCurrentSample()
                        } label: {
                            Label(String(localized: "换一批", bundle: .module), systemImage: "arrow.clockwise")
                        }
                    }
                }
                if isPlaylistDestination {
                    ToolbarItem(placement: .primaryAction) {
                        playlistManagementToolbar
                    }
                }
                if showsCloseButton {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "关闭", bundle: .module)) { dismiss() }
                    }
                }
            }
    }

    private var currentPlaylist: Playlist? {
        guard case let .playlist(routePlaylist) = destination else { return nil }
        return model.catalog.playlists.first {
            $0.id == routePlaylist.id && $0.serverID == routePlaylist.serverID
        } ?? routePlaylist
    }

    private var supportsCollectionManagement: Bool {
        switch destination {
        case .album, .artist, .playlist, .genre, .recommendationCategory:
            true
        default:
            false
        }
    }

    @ViewBuilder
    private var collectionManagementMenu: some View {
        switch destination {
        case let .album(album):
            Button {
                model.toggleAlbumFavorite(album)
            } label: {
                Label(
                    model.isAlbumFavorite(album)
                        ? String(localized: "取消收藏专辑", bundle: .module)
                        : String(localized: "收藏专辑", bundle: .module),
                    systemImage: model.isAlbumFavorite(album) ? "heart.slash" : "heart"
                )
            }
            Button {
                model.playShuffledQueue(tracks)
            } label: {
                Label(String(localized: "随机播放专辑", bundle: .module), systemImage: "shuffle")
            }
            Divider()
            Button {
                beginSavingCurrentCollectionAsPlaylist()
            } label: {
                Label(String(localized: "保存为歌单", bundle: .module), systemImage: "music.note.list.badge.plus")
            }

        case let .artist(artist):
            Button {
                model.toggleArtistFavorite(artist)
            } label: {
                Label(
                    model.isArtistFavorite(artist)
                        ? String(localized: "取消收藏艺术家", bundle: .module)
                        : String(localized: "收藏艺术家", bundle: .module),
                    systemImage: model.isArtistFavorite(artist) ? "heart.slash" : "heart"
                )
            }
            Button {
                model.playShuffledQueue(tracks)
            } label: {
                Label(String(localized: "随机播放全部", bundle: .module), systemImage: "shuffle")
            }
            Divider()
            Button {
                beginSavingCurrentCollectionAsPlaylist()
            } label: {
                Label(String(localized: "保存为歌单", bundle: .module), systemImage: "music.note.list.badge.plus")
            }

        case let .playlist(routePlaylist):
            let playlist = currentPlaylist ?? routePlaylist
            Button {
                model.playShuffledQueue(tracks)
            } label: {
                Label(String(localized: "随机播放", bundle: .module), systemImage: "shuffle")
            }
            Button {
                Task { _ = await model.duplicatePlaylist(globalID: playlist.globalID) }
            } label: {
                Label(String(localized: "复制歌单", bundle: .module), systemImage: "plus.square.on.square")
            }

            if playlist.isReadOnly {
                Divider()
                Button {} label: {
                    Label(String(localized: "只读歌单", bundle: .module), systemImage: "lock")
                }
                .disabled(true)
            } else {
                Divider()
                Button {
                    currentPlaylistRenameText = playlist.name
                    isRenamingCurrentPlaylist = true
                } label: {
                    Label(String(localized: "重命名", bundle: .module), systemImage: "pencil")
                }
                Button {
                    Task { await model.removeDuplicateSongs(from: playlist.globalID) }
                } label: {
                    Label(String(localized: "去重歌曲", bundle: .module), systemImage: "sparkles")
                }
                Divider()
                Button(role: .destructive) {
                    currentPlaylistPendingDeletion = playlist
                } label: {
                    Label(String(localized: "删除歌单", bundle: .module), systemImage: "trash")
                }
            }

        case .genre, .recommendationCategory:
            Button {
                model.playShuffledQueue(tracks)
            } label: {
                Label(String(localized: "随机播放", bundle: .module), systemImage: "shuffle")
            }
            Button {
                beginSavingCurrentCollectionAsPlaylist()
            } label: {
                Label(String(localized: "保存为歌单", bundle: .module), systemImage: "music.note.list.badge.plus")
            }

        default:
            EmptyView()
        }
    }

    private func beginSavingCurrentCollectionAsPlaylist() {
        collectionPlaylistName = title
        isSavingCollectionAsPlaylist = true
    }

    private func estimatedSizeMB(_ count: Int) -> Int {
        // 按平均 8 MB/首估算（原始 FLAC 更大、MP3 更小），仅用于下载前容量提示。
        Int((Double(count) * 8 / 1024).rounded())
    }

    private var isPlaylistDestination: Bool {
        if case .playlists = destination { return true }
        return false
    }

    @ViewBuilder
    private var playlistManagementToolbar: some View {
        if isManagingPlaylists {
            HStack(spacing: AuralisSpacing.small) {
                Button(selectedPlaylistIDs.count == sortedPlaylists.count ? String(localized: "取消全选", bundle: .module) : String(localized: "全选", bundle: .module)) {
                    if selectedPlaylistIDs.count == sortedPlaylists.count {
                        selectedPlaylistIDs.removeAll()
                    } else {
                        selectedPlaylistIDs = Set(sortedPlaylists.map(\.globalID))
                    }
                }
                .disabled(sortedPlaylists.isEmpty || isDeletingPlaylists)
                Button(role: .destructive) {
                    confirmsBatchPlaylistDeletion = true
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(selectedPlaylistIDs.isEmpty || isDeletingPlaylists)
                Button(String(localized: "完成", bundle: .module)) {
                    selectedPlaylistIDs.removeAll()
                    isManagingPlaylists = false
                }
                .disabled(isDeletingPlaylists)
            }
        } else {
            Menu {
                Button {
                    isManagingPlaylists = true
                } label: {
                    Label(String(localized: "批量删除", bundle: .module), systemImage: "checkmark.circle")
                }
                Menu(String(localized: "排序", bundle: .module)) {
                    ForEach(PlaylistSortOrder.allCases) { order in
                        Button {
                            playlistSortOrder = order
                        } label: {
                            Label(order.title, systemImage: playlistSortOrder == order ? "checkmark" : "")
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel(String(localized: "歌单管理与排序", bundle: .module))
        }
    }

    private func deleteSelectedPlaylists() {
        let ids = selectedPlaylistIDs
        guard !ids.isEmpty else { return }
        isDeletingPlaylists = true
        Task {
            for id in ids {
                _ = await model.deletePlaylist(globalID: id)
            }
            selectedPlaylistIDs.removeAll()
            isDeletingPlaylists = false
            isManagingPlaylists = false
        }
    }

    private func loadRecommendationCategoryTracks(_ category: RecommendationIndexCategory) async {
        guard let serverID = model.catalog.activeAccount?.id else {
            categoryTracks = []; categoryLoadError = nil; return
        }
        categoryLoadError = nil
        do {
            let loaded = try await model.catalogCoordinator.store.recommendationIndexTracks(
                serverID: serverID, dimension: category.dimension, value: category.value
            )
            guard model.catalog.activeAccount?.id == serverID, !Task.isCancelled else { return }
            categoryTracks = loaded
        } catch {
            guard model.catalog.activeAccount?.id == serverID, !Task.isCancelled else { return }
            categoryLoadError = String(localized: "读取分类歌曲失败：\(error.localizedDescription)", bundle: .module)
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .playlists = destination {
            playlistList
        } else if case .topArtists = destination {
            artistList
        } else if case .topAlbums = destination {
            albumList
        } else if case .recommendationCategory = destination {
            if let categoryLoadError {
                AuralisEmptyState(
                    icon: "exclamationmark.triangle",
                    title: String(localized: "读取分类失败", bundle: .module),
                    message: categoryLoadError,
                    colors: theme.colorTokens
                )
            } else if categoryTracks == nil {
                ProgressView { Text(String(localized: "正在读取分类歌曲…", bundle: .module)) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tracks.isEmpty {
                AuralisEmptyState(
                    icon: "music.note",
                    title: String(localized: "暂无歌曲", bundle: .module),
                    message: String(localized: "这个分类里暂时没有歌曲。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                trackList
            }
        } else if isGenreLoading {
            ProgressView {
                Text(String(localized: "正在从服务器加载「\(currentGenreName)」歌曲…", bundle: .module))
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tracks.isEmpty {
            AuralisEmptyState(
                icon: "music.note",
                title: String(localized: "暂无歌曲", bundle: .module),
                message: emptyMessage,
                colors: theme.colorTokens
            )
        } else {
            trackList
        }
    }

    /// 流派详情正在从服务器加载（本地筛选为空且尚未返回结果）。
    private var isGenreLoading: Bool {
        if case let .genre(genre) = destination,
           model.tracks(for: genre).isEmpty,
           model.loadingGenre?.name == genre.name,
           model.genreTracks == nil {
            return true
        }
        return false
    }

    private var currentGenreName: String {
        if case let .genre(genre) = destination { return genre.name }
        return ""
    }

    private var emptyMessage: String {
        switch destination {
        case .favorites: String(localized: "在播放页或歌曲菜单中点心形收藏后，会出现在这里。", bundle: .module)
        case .mostPlayed: String(localized: "播放过的歌曲会按次数统计在这里。", bundle: .module)
        case .longUnplayed: String(localized: "播放过的歌曲会先出现在「最近播放」，过一段时间没听就会回到这里。", bundle: .module)
        case .neverPlayed: String(localized: "还没有播放记录时，这里暂时为空。", bundle: .module)
        case .favoriteRandom: String(localized: "收藏里的歌曲会随机出现在这里。", bundle: .module)
        case .downloads: String(localized: "下载到本地的歌曲会出现在这里。", bundle: .module)
        case .topArtists: String(localized: "播放过的歌曲会按艺术家统计在这里。", bundle: .module)
        case .topAlbums: String(localized: "播放过的歌曲会按专辑统计在这里。", bundle: .module)
        default: String(localized: "这个清单里暂时没有歌曲。", bundle: .module)
        }
    }

    private var trackList: some View {
        List {
            Section {
                HStack(spacing: AuralisSpacing.medium) {
                    ArtworkView(title: title, artworkKey: artworkKey, colors: theme.colorTokens, size: 88)
                    VStack(alignment: .leading, spacing: AuralisSpacing.xSmall) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(theme.colorTokens.primaryText.color)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                        HStack(spacing: AuralisSpacing.small) {
                            Button {
                                playAll()
                            } label: {
                                Label(String(localized: "播放全部", bundle: .module), systemImage: "play.fill")
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(HapticProminentButtonStyle())
                            .disabled(tracks.isEmpty)
                            Button {
                                isConfirmingDownload = true
                            } label: {
                                Label(String(localized: "下载", bundle: .module), systemImage: "arrow.down.circle")
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(HapticBorderedButtonStyle())
                            .disabled(tracks.isEmpty)

                            if supportsCollectionManagement {
                                Menu {
                                    collectionManagementMenu
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.title3.weight(.semibold))
                                        .frame(minWidth: 36, minHeight: 34)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel(String(localized: "管理", bundle: .module))
                                .disabled(tracks.isEmpty && currentPlaylist == nil)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, AuralisSpacing.xSmall)
            }
            Section(String(localized: "歌曲", bundle: .module)) {
                ForEach(tracks, id: \.globalID) { track in
                    Button {
                        model.queue = model.uniquedTracks(tracks)
                        model.selectAndPlay(track)
                        dismiss()
                    } label: {
                        TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), theme: theme)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(HapticPlainButtonStyle())
                        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
                }
            }
        }
        .listStyle(.plain)
        .reportsBottomDockScroll(source: .browseDetail)
    }

    /// 歌单总览：点选进入歌单内的歌曲清单。
    private var playlistList: some View {
        List(sortedPlaylists, id: \.globalID) { playlist in
            if isManagingPlaylists {
                Button {
                    if selectedPlaylistIDs.contains(playlist.globalID) {
                        selectedPlaylistIDs.remove(playlist.globalID)
                    } else {
                        selectedPlaylistIDs.insert(playlist.globalID)
                    }
                } label: {
                    playlistRow(playlist, showsSelection: true)
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink {
                    PlaylistTracksView(playlist: playlist, model: model, theme: theme)
                } label: {
                    playlistRow(playlist, showsSelection: false)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        playlistPendingDeletion = playlist
                    } label: {
                        Label(String(localized: "删除", bundle: .module), systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .reportsBottomDockScroll(source: .browseDetail)
        .confirmationDialog(
            playlistPendingDeletion.map { String(localized: "删除歌单「\($0.name)」？", bundle: .module) }
                ?? String(localized: "删除歌单？", bundle: .module),
            isPresented: Binding(
                get: { playlistPendingDeletion != nil },
                set: { if !$0 { playlistPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除", bundle: .module), role: .destructive) {
                guard let playlist = playlistPendingDeletion else { return }
                playlistPendingDeletion = nil
                Task { _ = await model.deletePlaylist(globalID: playlist.globalID) }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) { playlistPendingDeletion = nil }
        } message: {
            Text(String(localized: "该歌单会同时从音乐服务器和本地目录删除，歌曲文件不会被删除。", bundle: .module))
        }
        .alert(
            String(localized: "无法删除歌单", bundle: .module),
            isPresented: Binding(
                get: { model.playlistDeletionError != nil },
                set: { if !$0 { model.clearPlaylistDeletionError() } }
            )
        ) {
            Button(String(localized: "知道了", bundle: .module), role: .cancel) { model.clearPlaylistDeletionError() }
        } message: {
            Text(model.playlistDeletionError ?? "")
        }
    }

    private var sortedPlaylists: [Playlist] {
        switch playlistSortOrder {
        case .nameAscending:
            model.catalog.playlists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDescending:
            model.catalog.playlists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .recentlyModified:
            model.catalog.playlists.sorted {
                ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast)
            }
        }
    }

    private func playlistRow(_ playlist: Playlist, showsSelection: Bool) -> some View {
        HStack(spacing: AuralisSpacing.medium) {
            if showsSelection {
                Image(systemName: selectedPlaylistIDs.contains(playlist.globalID) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedPlaylistIDs.contains(playlist.globalID) ? theme.colorTokens.accent.color : theme.colorTokens.secondaryText.color)
            }
            if let coverKey = playlistCoverKey(model, playlist) {
                ArtworkView(title: playlist.name, artworkKey: coverKey, colors: theme.colorTokens, size: 40, serverID: playlist.serverID, cornerRadius: 8)
            } else {
                Image(systemName: "music.note.list")
                    .font(.title3)
                    .foregroundStyle(theme.colorTokens.accent.color)
                    .frame(width: 40, height: 40)
                    .background(theme.colorTokens.surface.color)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            Text(playlist.name)
                .foregroundStyle(theme.colorTokens.primaryText.color)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    /// 随机类浏览页（随机音乐 / 收藏里随便听）：右上角「换一批」本地重采样，不发网络请求。
    private var isRandomDestination: Bool {
        if case .random = destination { return true }
        if case .favoriteRandom = destination { return true }
        return false
    }

    private func regenerateCurrentSample() {
        if case .favoriteRandom = destination {
            model.regenerateFavoriteRandomMusic()
        } else {
            model.regenerateRandomMusic()
        }
    }

    /// 常听艺术家列表：按真实播放次数降序，点选进入艺术家详情。
    private var artistList: some View {
        List(model.homeTopArtists, id: \.globalID) { artist in
            NavigationLink {
                BrowseDetailSheet(
                    destination: .artist(artist),
                    model: model,
                    theme: theme,
                    showsCloseButton: false
                )
            } label: {
                HStack(spacing: AuralisSpacing.medium) {
                    ArtworkView(title: artist.name, artworkKey: artist.artworkKey, colors: theme.colorTokens, size: 44, serverID: artist.serverID, cornerRadius: AuralisRadius.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artist.name)
                            .foregroundStyle(theme.colorTokens.primaryText.color)
                        Text(String(localized: "\(model.homePlayCount(for: artist)) 次播放", bundle: .module))
                            .font(.caption)
                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(HapticPlainButtonStyle())
        }
        .listStyle(.plain)
        .reportsBottomDockScroll(source: .browseDetail)
    }

    /// 常听专辑列表：按真实播放次数降序，点选进入专辑详情。
    private var albumList: some View {
        List(model.homeTopAlbums, id: \.globalID) { album in
            NavigationLink {
                BrowseDetailSheet(
                    destination: .album(album),
                    model: model,
                    theme: theme,
                    showsCloseButton: false
                )
            } label: {
                HStack(spacing: AuralisSpacing.medium) {
                    ArtworkView(title: album.title, artworkKey: album.artworkKey, colors: theme.colorTokens, size: 44, serverID: album.serverID, cornerRadius: AuralisRadius.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(album.title)
                            .foregroundStyle(theme.colorTokens.primaryText.color)
                        Text(album.artistName)
                            .font(.caption)
                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                            .lineLimit(1)
                        Text(String(localized: "\(model.homePlayCount(for: album)) 次播放", bundle: .module))
                            .font(.caption)
                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(HapticPlainButtonStyle())
        }
        .listStyle(.plain)
        .reportsBottomDockScroll(source: .browseDetail)
    }

    private func playAll() {
        guard let first = tracks.first else { return }
        model.queue = tracks
        model.selectAndPlay(first)
        dismiss()
    }
}

/// 歌单内的歌曲清单（从歌单总览推入）。
/// getPlaylists（复数）只返回歌单元数据不含曲目，必须调 getPlaylist（单数）才有完整 entry。
private struct PlaylistTracksView: View {
    let playlist: Playlist
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme

    private var tracks: [Track] {
        // 优先使用从服务器拉取的完整曲目；回退到 catalog 中已缓存的匹配
        if let loaded = model.playlistTracks[GlobalID(serverID: playlist.serverID, remoteID: playlist.id.rawValue)], !loaded.isEmpty {
            return loaded
        }
        return playlist.trackIDs.compactMap { id in model.catalog.tracks.first { $0.id == id && $0.serverID == playlist.serverID } }
    }

    private var isLoading: Bool {
        model.loadingPlaylistIDs.contains(GlobalID(serverID: playlist.serverID, remoteID: playlist.id.rawValue))
    }

    @State private var isRenaming = false
    @State private var renameText = ""
    @State private var isDeleting = false
    @State private var isDuplicating = false
    @Environment(\.dismiss) private var dismiss

    private var playlistTracksList: some View {
        let visibleTracks = tracks
        return List {
            ForEach(visibleTracks.indices, id: \.self) { index in
                playlistTrackRow(visibleTracks[index], index: index, tracks: visibleTracks)
            }
            .onDelete { offsets in
                let ids = visibleTracks.map(\.id)
                Task {
                    _ = await model.removeFromPlaylist(globalID: playlist.globalID, atIndices: Array(offsets), expectedTracks: ids)
                }
            }
        }
        .listStyle(.plain)
        .reportsBottomDockScroll(source: .browseDetail)
    }

    private func playlistTrackRow(_ track: Track, index: Int, tracks: [Track]) -> some View {
        Button {
            model.queue = tracks
            if model.queueStore.count == tracks.count, model.queueStore.entries.indices.contains(index) {
                model.playQueueEntry(id: model.queueStore.entries[index].id)
            } else {
                model.playTrack(track, in: tracks)
            }
        } label: {
            TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), theme: theme)
                .contentShape(Rectangle())
        }
        .buttonStyle(HapticPlainButtonStyle())
        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
    }

    var body: some View {
        Group {
            if isLoading && tracks.isEmpty {
                ProgressView { Text(String(localized: "正在加载歌单…", bundle: .module)) }
            } else if tracks.isEmpty {
                AuralisEmptyState(
                    icon: "music.note.list",
                    title: String(localized: "歌单暂无歌曲", bundle: .module),
                    message: String(localized: "服务器上这个歌单里还没有添加歌曲。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                playlistTracksList
            }
        }
        .navigationTitle(playlist.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        isDuplicating = true
                        Task {
                            _ = await model.duplicatePlaylist(globalID: playlist.globalID)
                            isDuplicating = false
                        }
                    } label: { Label(isDuplicating ? String(localized: "复制中…", bundle: .module) : String(localized: "复制歌单", bundle: .module), systemImage: "plus.square.on.square") }
                    .disabled(isDuplicating)

                    if playlist.isReadOnly {
                        Divider()
                        Button {} label: {
                            Label(String(localized: "只读歌单", bundle: .module), systemImage: "lock")
                        }
                        .disabled(true)
                    } else {
                        Divider()
                        Button {
                            renameText = playlist.name
                            isRenaming = true
                        } label: { Label(String(localized: "重命名", bundle: .module), systemImage: "pencil") }
                        Button {
                            Task { await model.removeDuplicateSongs(from: playlist.globalID) }
                        } label: { Label(String(localized: "去重歌曲", bundle: .module), systemImage: "sparkles") }
                        Divider()
                        Button(role: .destructive) {
                            isDeleting = true
                        } label: { Label(String(localized: "删除歌单", bundle: .module), systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(String(localized: "歌单操作", bundle: .module))
            }
        }
        .alert(String(localized: "重命名歌单", bundle: .module), isPresented: $isRenaming) {
            TextField(String(localized: "歌单名称", bundle: .module), text: $renameText)
            Button(String(localized: "保存", bundle: .module)) {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    Task { _ = await model.renamePlaylist(globalID: playlist.globalID, to: name) }
                }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "修改将同步到服务器。", bundle: .module))
        }
        .confirmationDialog(
            String(localized: "删除歌单「\(playlist.name)」？", bundle: .module),
            isPresented: $isDeleting,
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除", bundle: .module), role: .destructive) {
                Task {
                    _ = await model.deletePlaylist(globalID: playlist.globalID)
                    dismiss()
                }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {}
        } message: {
            Text(String(localized: "服务器上的歌单也会被删除，此操作不可撤销。", bundle: .module))
        }
        .onAppear { model.loadPlaylistTracks(globalID: playlist.globalID) }
    }
}


/// 歌单封面：取歌单内第一首歌曲的封面（同一专辑多首歌曲共享封面）。
@MainActor
private func playlistCoverKey(_ model: AuralisAppModel, _ playlist: Playlist) -> String? {
    guard let firstID = playlist.trackIDs.first else { return nil }
    return model.catalog.tracks.first { $0.id == firstID && $0.serverID == playlist.serverID }?.artworkKey
}
