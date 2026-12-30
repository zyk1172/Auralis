// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AIKit
import AgentKit
import Application
import Combine
import DesignSystem
import LocalCatalog
import Domain
import Foundation
import ImagePipeline
import LyricsKit
import MusicHaptics
import Observability
import OfflineManager
import PlaybackEngine
import SystemMediaIntegration
import os
#if os(macOS)
import AppKit
#elseif os(iOS)
import ActivityKit
import UIKit
import Intents
#endif

private enum MusicHapticsIdentityResolutionOutcome: Sendable {
    case resolved(MusicHapticsIdentity)
    case deadlineExceeded
    case cancelled
}

/// Delivers the first identity-resolution outcome without making a timed-out
/// caller wait for the underlying enrichment request.  The enrichment task is
/// intentionally allowed to finish in the background so MusicBrainz/identity
/// cache warming still benefits the next playback.
private final class MusicHapticsIdentityResolutionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: MusicHapticsIdentityResolutionOutcome?
    private var continuation: CheckedContinuation<MusicHapticsIdentityResolutionOutcome, Never>?

    func wait() async -> MusicHapticsIdentityResolutionOutcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(returning: outcome)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func resolve(_ outcome: MusicHapticsIdentityResolutionOutcome) {
        lock.lock()
        guard self.outcome == nil else {
            lock.unlock()
            return
        }
        self.outcome = outcome
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: outcome)
    }
}

@MainActor
public final class AuralisAppModel: ObservableObject {
    /// App 全局共享实例：快捷指令 / Siri 等系统入口需要访问与界面同一个播放服务。
    /// 视图持有它而非各自新建，保证「统一播放状态」。
    public static let shared = AuralisAppModel()
    @Published public var selectedSection: AppSection = .home
    @Published public internal(set) var tagClassification = TagClassificationState()
    var tagClassificationTask: Task<Void, Never>?
    var tagClassificationDefaults: UserDefaults { defaults }
#if os(iOS)
    var tagClassificationBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    var tagClassificationExecution = TagClassificationExecutionState()
    var tagClassificationProcessingLeaseID: UUID?
#elseif os(macOS)
    var tagClassificationActivity: NSObjectProtocol?
#endif
    public let playbackStore: PlaybackStore
    /// 播放队列展示状态：与高频播放状态分离，上万首队列更新只发布到这里，
    /// 普通播放器控件不再因 queue 变化整体 invalidate。
    public let queueStore = PlaybackQueuePresentationStore()
    // MARK: - Windowed / asynchronously prepared playback context
    // 大上下文长期窗口化；中等上下文会先安装小窗口保证“下一首”立即可用，
    // 再在后台完成完整队列构建，避免在 MainActor 上创建数百个 QueueEntry。
    private var largeLogicalContext: [Track]? = nil
    private var largeLogicalWindowStart: Int? = nil // 窗口在 logical 中的起始下标
    private var largeLogicalNextIndex: Int? = nil // 下一次可物化的 logical 起始下标
    private var contextPreparationGeneration: UInt64 = 0
    private let largeContextThreshold = 500
    private let synchronousContextThreshold = 64
    private let provisionalContextWindow = 24
    private let largeWindowInitial = 256
    private let largeWindowRefillThreshold = 48
    private let largeWindowRefillBatch = 192

    private var largeLogicalCurrentIndex: Int? {
        guard largeLogicalContext != nil, let start = largeLogicalWindowStart, let cur = queueStore.currentIndex else { return nil }
        return start + cur
    }

    /// 持久化与完整队列操作使用逻辑上下文；窗口只负责 SwiftUI 展示和播放热路径。
    var logicalQueueTracks: [Track] {
        largeLogicalContext ?? queueStore.tracks
    }

    var logicalQueueCurrentIndex: Int? { largeLogicalCurrentIndex ?? queueStore.currentIndex }
    var queueWindowStart: Int { largeLogicalWindowStart ?? 0 }
    var isQueueWindowed: Bool { largeLogicalContext != nil }

    /// 安装一个大队列的可见窗口，并把当前项精确定位到 logical occurrence。
    /// 不能只按 GlobalID 选第一项：同一首歌可能在逻辑队列中出现多次。
    private func installLargeLogicalContext(
        _ logical: [Track],
        currentIndex: Int,
        prepared: PlaybackQueuePresentationStore.PreparedQueue? = nil,
        preparedWindowStart: Int? = nil
    ) {
        guard !logical.isEmpty else {
            largeLogicalContext = nil
            largeLogicalWindowStart = nil
            largeLogicalNextIndex = nil
            queueStore.replace([], currentTrackID: nil)
            syncRemoteCommandCapabilities()
            return
        }
        let clampedIndex = min(max(currentIndex, 0), logical.count - 1)
        // A detached preparation may already have selected a window start. Keep
        // that start in sync with the prepared entries; otherwise a current item
        // near the middle of a large context would be reported at the wrong
        // logical index after installation.
        let start = preparedWindowStart.map {
            max(0, min($0, logical.count - 1))
        } ?? max(0, min(clampedIndex - 64, logical.count - largeWindowInitial))
        let defaultEnd = min(start + largeWindowInitial, logical.count)
        let window = Array(logical[start..<defaultEnd])
        let selectedID = queueIdentity(logical[clampedIndex])
        let resolvedPrepared = prepared ?? PlaybackQueuePresentationStore.prepare(
            tracks: window,
            selectedTrackID: selectedID,
            selectedLocalIndex: clampedIndex - start
        )
        // prepared 可能是“即时可用”的小窗口，也可能是后台构建的完整 256 窗口。
        // 下一次补窗位置必须按真实 entries 数量计算，不能硬编码 256。
        let installedEnd = min(start + resolvedPrepared.entries.count, logical.count)
        largeLogicalContext = logical
        largeLogicalWindowStart = start
        largeLogicalNextIndex = installedEnd
        queueStore.installPreparedQueue(resolvedPrepared)
        syncRemoteCommandCapabilities()
    }

    private func refillLargeWindowIfNeeded() {
        guard let logical = largeLogicalContext, let nextIdx = largeLogicalNextIndex else { return }
        let remaining = queueStore.count - (queueStore.currentIndex ?? -1) - 1
        guard remaining <= largeWindowRefillThreshold else { return }
        guard nextIdx < logical.count else { return }
        let end = min(nextIdx + largeWindowRefillBatch, logical.count)
        let batch = Array(logical[nextIdx..<end])
        guard !batch.isEmpty else { return }
        queueStore.append(batch, currentTrackID: queueIdentity(currentTrack))
        largeLogicalNextIndex = end
        syncRemoteCommandCapabilities()
        AuralisLog.playback.debug("LARGE_WINDOW_REFILL appended=\(batch.count, privacy: .public) remaining=\(remaining, privacy: .public) nextIdx=\(end, privacy: .public)")
        schedulePlaybackSessionPersistence()
    }

    private func ensureLargeWindowContains(logicalIndex: Int) {
        guard let logical = largeLogicalContext, var nextIdx = largeLogicalNextIndex, let start = largeLogicalWindowStart else { return }
        let windowEnd = start + queueStore.count
        guard logicalIndex >= windowEnd else { return }
        // 需要追加到包含目标索引
        while nextIdx <= logicalIndex && nextIdx < logical.count {
            let end = min(nextIdx + largeWindowRefillBatch, logical.count)
            let batch = Array(logical[nextIdx..<end])
            queueStore.append(batch, currentTrackID: queueIdentity(currentTrack))
            nextIdx = end
            largeLogicalNextIndex = nextIdx
            syncRemoteCommandCapabilities()
            if end > logicalIndex { break }
        }
    }

    private func rebuildLargeWindow(around logicalIndex: Int) {
        guard let logical = largeLogicalContext else { return }
        let start = max(0, min(logicalIndex - 64, logical.count - largeWindowInitial))
        let end = min(start + largeWindowInitial, logical.count)
        let window = Array(logical[start..<end])
        let selID = queueIdentity(logical[logicalIndex])
        let prepared = PlaybackQueuePresentationStore.prepare(
            tracks: window,
            selectedTrackID: selID,
            selectedLocalIndex: logicalIndex - start
        )
        largeLogicalWindowStart = start
        largeLogicalNextIndex = end
        queueStore.installPreparedQueue(prepared)
        syncRemoteCommandCapabilities()
        AuralisLog.playback.debug("LARGE_WINDOW_REBUILT around=\(logicalIndex, privacy: .public) start=\(start, privacy: .public) count=\(window.count, privacy: .public)")
    }

    /// 在逻辑队列上做一次编辑，再围绕当前 occurrence 重建展示窗口。
    /// 展示窗口只是缓存，不能作为大队列编辑的权威数据源。
    @discardableResult
    private func mutateLargeLogicalQueue(_ mutation: (inout [(token: Int, track: Track)], inout Int) -> Void) -> Bool {
        guard let logical = largeLogicalContext,
              let current = largeLogicalCurrentIndex else { return false }
        // 逻辑队列发生真实编辑后，任何基于编辑前 snapshot 的后台 prepare 都必须失效，
        // 否则完成较晚的旧结果会把“下一首播放 / 删除 / 移动”等用户操作覆盖掉。
        contextPreparationGeneration &+= 1
        var items = logical.enumerated().map { (token: $0.offset, track: $0.element) }
        var currentToken = current
        mutation(&items, &currentToken)
        guard !items.isEmpty else {
            shufflePlayedLogicalIDs.removeAll()
            largeLogicalContext = nil
            largeLogicalWindowStart = nil
            largeLogicalNextIndex = nil
            queueStore.replace([Track](), currentTrackID: nil)
            syncRemoteCommandCapabilities()
            return true
        }
        let newIndex = items.firstIndex { $0.token == currentToken }
            ?? min(current, items.count - 1)
        // Any queue edit starts a new logical shuffle round. Index-based history
        // cannot safely survive insertion, removal, or reordering.
        shufflePlayedLogicalIDs.removeAll()
        installLargeLogicalContext(items.map(\.track), currentIndex: newIndex)
        return true
    }
    /// 领域状态由独立 Store 持有；AppModel 保留兼容门面与跨领域编排。
    let homeStore: HomeStore
    let libraryStore: LibraryStore
    let serverStore: ServerStore
    let downloadStore: DownloadStore
    private let liveActivityManager = LiveActivityManager.shared
    private var childStoreSubscriptions: Set<AnyCancellable> = []

    /// 子 Store 可能在一次逻辑更新中连续发布多次（例如 HomeStore.apply 依次写 12 个 @Published）。
    /// 兼容旧的全局 model 观察方式，但必须：
    ///
    /// 1. 延迟到当前 SwiftUI 更新事务结束以后；
    /// 2. 同一个 RunLoop 中合并为一次全局 invalidation。
    ///
    /// 否则 HomeStore.apply 等批量更新会在 SwiftUI body/update
    /// 尚未结束时同步触发 AuralisAppModel.objectWillChange，
    /// 导致：
    /// "Publishing changes from within view updates is not allowed"
    private var childStoreInvalidationScheduled = false

    private func scheduleChildStoreInvalidation() {
        guard !childStoreInvalidationScheduled else { return }
        childStoreInvalidationScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.childStoreInvalidationScheduled = false
                self.objectWillChange.send()
            }
        }
    }
    public var currentTrack: Track {
        get { playbackStore.currentTrack }
        set {
            guard playbackStore.currentTrack != newValue else { return }
            playbackStore.currentTrack = newValue
            queueStore.updateCurrentIndex(currentTrackID: queueIdentity(newValue))
            syncRemoteCommandCapabilities()
        }
    }
    /// 仅在需要「切换当前曲目但不马上在旧队列里定位」时使用（上下文播放的 deferred 路径）。
    /// 旧队列 10000 首扫描由新队列安装统一处理，避免双击时的 O(N) 扫描与 O(N) 队首插入。
    private func setCurrentTrackWithoutQueueUpdate(_ track: Track) {
        guard playbackStore.currentTrack != track else { return }
        playbackStore.currentTrack = track
    }
    /// AI 助手输入框的草稿文本。提升到模型层是为了让底部 Dock（iOS）
    /// 与助手页面（macOS）共用同一份输入，避免嵌套 safeAreaInset 造成的布局重叠。
    @Published public var assistantDraft: String = ""
    /// “不喜欢”状态的内存镜像（SQLite disliked_tracks 是唯一权威）。
    /// 用于同步 UI 读取；启动/同步/变更时从目录刷新。
    @Published public private(set) var dislikedTrackIDs: Set<GlobalID> = []
    /// 内存镜像所属的服务器。异步刷新完成后必须匹配当前服务器，避免切服时旧结果反扑。
    private var dislikedStateServerID: ServerID?
    /// 搜索不再是主导航页；系统入口需要搜索时由 AI 助手展示本地/服务器搜索兜底页。
    @Published public var shouldPresentAssistantSearch = false
    /// 桌面版仅在已有实际播放项目时显示底部迷你播放器；iPhone 的 Dock 则在首页和
    /// 音乐库固定显示，未播放时使用“未在播放”的紧凑内容。
    public var hasCurrentTrack: Bool { currentTrack.id.rawValue != "placeholder" }
    public var playbackState: PlaybackState {
        get { playbackStore.state }
        set {
            guard playbackStore.state != newValue else { return }
            playbackStore.state = newValue
        }
    }
    /// Position ticks are intentionally published only by `PlaybackStore`.
    /// Publishing them through the global model used to redraw every screen
    /// twice per second while music was playing.
    public var playbackPosition: TimeInterval {
        get { playbackStore.position }
        set { playbackStore.position = newValue }
    }
    /// 播放队列（只读视图）。R05：队列项身份是 QueueEntry.id（UUID），歌曲身份
    /// 与队列项身份分离——同一首歌允许出现多次。SwiftUI 渲染必须使用
    /// `queueStore.entries`（entry.id 作身份），不能用这首歌的 TrackID。
    public var queue: [Track] {
        get { queueStore.tracks }
        set {
            // 显式替换队列会使任何尚未完成的上下文后台准备失效。
            contextPreparationGeneration &+= 1
            // 大队列保护：>500 时仅物化窗口
            if newValue.count > largeContextThreshold {
                shufflePlayedEntryIDs.removeAll()
                shufflePlayedLogicalIDs.removeAll()
                let selectedIndex = newValue.firstIndex { queueIdentity($0) == queueIdentity(currentTrack) } ?? 0
                installLargeLogicalContext(newValue, currentIndex: selectedIndex)
                schedulePlaybackSessionPersistence()
                schedulePreparedNext()
                return
            }
            largeLogicalContext = nil
            largeLogicalWindowStart = nil
            largeLogicalNextIndex = nil
            shufflePlayedLogicalIDs.removeAll()
            // 内容级防重（避免相同赋值反复重建 entry）：不再按歌曲去重。
            guard queueStore.tracks != newValue else { return }
            // 每首歌曲包成独立 QueueEntry（新 UUID），允许重复歌曲进入队列。
            // R05：若当前曲目在新队列中，保留其 entry UUID——否则 setter 重建
            // entry 会让 currentEntryID 失效、回退到 firstIndex 匹配，导致
            // [A, B, A] 播放第二个 A 时下标漂移到第一个 A。
            let currentEntryID = queueStore.currentEntryID
            var rebuilt = newValue.map { QueueEntry(track: $0) }
            if let currentEntryID,
               let currentEntry = queueStore.entries.first(where: { $0.id == currentEntryID }),
               let newIndex = rebuilt.firstIndex(where: { queueIdentity($0.track) == queueIdentity(currentEntry.track) }) {
                rebuilt[newIndex] = QueueEntry(id: currentEntryID, track: newValue[newIndex])
            }
            queueStore.replace(entries: rebuilt, currentTrackID: queueIdentity(currentTrack))
            syncRemoteCommandCapabilities()
            // 队列变更：开启新一轮随机（避免旧轮次的“已播放”标记污染新队列）。
            shufflePlayedEntryIDs.removeAll()
            // 队列是播放会话的一部分：变更即持久化（按服务器隔离），
            // 进程重启后可恢复上次的队列与当前曲目。
            // 用 debounce 调度（350ms 合并 + utility 后台），禁止在队列 setter
            // 里同步 JSON encode + UserDefaults 写大队列。
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
        }
    }
    /// 队列项（带独立 UUID 身份）：SwiftUI ForEach / List 渲染用这里的 id。
    public var queueEntries: [QueueEntry] {
        get { queueStore.entries }
        set {
            guard queueStore.entries != newValue else { return }
            contextPreparationGeneration &+= 1
            queueStore.replace(entries: newValue, currentTrackID: queueIdentity(currentTrack))
            syncRemoteCommandCapabilities()
            shufflePlayedEntryIDs.removeAll()
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
        }
    }
    @Published public var isNowPlayingPresented = false
    @Published public var shouldPresentServerSetup = false
    @Published public var browseDestination: BrowseDestination?
    /// 首页布局偏好（模块显示 / 排序）。持久化到 UserDefaults（HomeLayoutStore），
    /// App 完全退出重开仍保留；「恢复默认布局」只重置这一份偏好，不删任何数据。
    public var homeLayout: HomeLayoutPreference { homeStore.layout }
    @Published public var inspector: InspectorSection = .queue
    public private(set) var serverConnectionState: ServerConnectionViewState {
        get { serverStore.connectionState }
        set { serverStore.connectionState = newValue }
    }
    /// 服务器认证是否可能已失效（流播放返回 authorizationFailed 时置位，
    /// 成功连接 / 切换服务器后清除）。用于提示用户重新登录。
    public private(set) var serverAuthenticationFailed: Bool {
        get { serverStore.authenticationFailed }
        set { serverStore.authenticationFailed = newValue }
    }
    public private(set) var serverCapabilities: ServerCapabilities {
        get { serverStore.capabilities }
        set { serverStore.capabilities = newValue }
    }
    public private(set) var catalog: LibraryCatalog {
        get { libraryStore.catalog }
        set {
            libraryStore.catalog = newValue
            catalogRevision &+= 1
        }
    }
    /// O(1) 的目录内容修订号。只在 catalog 替换/实体内容改变时递增；播放进度 tick 不变。
    @Published public private(set) var catalogRevision: UInt64 = 0
    /// 当前 item 的真实时长（秒），由引擎按需回报；目录元数据时长可能不准，
    /// 播放页进度条、控制中心与 Live Activity 以此为准（真机反馈：进度条到头仍在播）。
    /// 真实时长由 PlaybackStore 持有，避免全局 AppModel 的额外 invalidate。
    public var actualDuration: TimeInterval? {
        get { playbackStore.actualDuration }
        set { playbackStore.actualDuration = newValue }
    }
    /// apply() 排队的后台派生任务（首页货架 / 随机音乐 / library-added 对齐）。
    /// 生产首帧不等待它；测试通过 `awaitPendingApplyDerivations()` 确定性等待。
    private var pendingApplyDerivations: Task<Void, Never>?
    /// apply 派生代际计数：快速切换服务器/连续 apply 时，旧代际后台任务完成后
    /// 必须被丢弃，避免旧服务器/旧目录的派生结果覆盖新状态（P1-3）。
    private var applyGeneration: UInt64 = 0
    /// O(1) 的歌曲行元数据修订号。播放次数或首次入库日期改变时递增；播放进度 tick 不变。
    @Published public private(set) var libraryRowMetadataRevision: UInt64 = 0
    /// O(1) 的「不喜欢」集合修订号：dislikedTrackIDs 内容变化时递增。
    @Published public private(set) var dislikedRevision: UInt64 = 0
    /// O(1) 的「最近播放」修订号：播放记录变化时递增（驱动最近播放 Table 重建）。
    @Published public private(set) var recentlyPlayedRevision: UInt64 = 0
    /// O(1) 的「收藏」修订号：歌曲收藏状态变化时递增（驱动收藏 Table 重建）。
    @Published public private(set) var favoritesRevision: UInt64 = 0
    /// O(1) 的「已下载集合」修订号：只在已下载歌曲集合本身变化时递增
    /// （下载进度等高频状态不递增，避免下载中反复重建歌曲 Table）。
    public var downloadsRevision: UInt64 {
        downloadStore.downloadedContentRevision
    }
    /// 最近一次「测试连接 / 连接」的客观诊断快照（DEBUG 网络诊断页使用）。
    @Published public private(set) var connectionDiagnostics: ConnectionDiagnosticsSnapshot?

    /// 连接诊断快照：记录最近一次测试/连接的客观事实，不伪造权限状态。
    public struct ConnectionDiagnosticsSnapshot: Sendable, Equatable {
        public let timestamp: Date
        public let host: String?
        public let isPrivateLAN: Bool
        public let scheme: String?
        public let requestAttempted: Bool
        public let nsErrorDomain: String?
        public let nsErrorCode: Int?
        public let nsErrorDescription: String?
        public let failingURL: String?
        public let underlyingError: String?
        public let mappedMessage: String

        public init(
            timestamp: Date = .now,
            host: String?,
            isPrivateLAN: Bool,
            scheme: String?,
            requestAttempted: Bool,
            nsErrorDomain: String? = nil,
            nsErrorCode: Int? = nil,
            nsErrorDescription: String? = nil,
            failingURL: String? = nil,
            underlyingError: String? = nil,
            mappedMessage: String
        ) {
            self.timestamp = timestamp
            self.host = host
            self.isPrivateLAN = isPrivateLAN
            self.scheme = scheme
            self.requestAttempted = requestAttempted
            self.nsErrorDomain = nsErrorDomain
            self.nsErrorCode = nsErrorCode
            self.nsErrorDescription = nsErrorDescription
            self.failingURL = failingURL
            self.underlyingError = underlyingError
            self.mappedMessage = mappedMessage
        }
    }

    /// 记录连接诊断快照；DEBUG 下同时输出原始 NSError 层级信息（domain/code/failingURL/underlying）。
    private func recordConnectionDiagnostics(
        host: String?, url: URL?, error: Error?, message: String, requestAttempted: Bool
    ) {
        let ns = error as NSError?
        let failing = (error as? URLError)?.failingURL?.absoluteString
        // URLError 没有公开的 .underlying；从 NSError userInfo 提取底层错误。
        let underlyingError = ns?.userInfo["NSUnderlyingError"] as? Error
        let underlying = underlyingError.map {
            ($0 as? LocalizedError)?.errorDescription ?? $0.localizedDescription
        }
        connectionDiagnostics = ConnectionDiagnosticsSnapshot(
            host: host ?? url?.host,
            isPrivateLAN: (host ?? url?.host).map(ServerURLPolicy.isPrivateOrLocal) ?? false,
            scheme: url?.scheme?.lowercased(),
            requestAttempted: requestAttempted,
            nsErrorDomain: ns?.domain,
            nsErrorCode: ns?.code,
            nsErrorDescription: (error as? LocalizedError)?.errorDescription ?? error?.localizedDescription,
            failingURL: failing,
            underlyingError: underlying,
            mappedMessage: message
        )
        #if DEBUG
        if let error {
            NSLog("[Auralis] 连接诊断 host=%@ url=%@ domain=%@ code=%ld desc=%@ failingURL=%@ underlying=%@ mapped=%@",
                  host ?? "?", url?.absoluteString ?? "?", ns?.domain ?? "?", ns?.code ?? -1,
                  error.localizedDescription, failing ?? "?", underlying ?? "?", message)
        } else {
            NSLog("[Auralis] 连接诊断 host=%@ url=%@ 成功 mapped=%@", host ?? "?", url?.absoluteString ?? "?", message)
        }
        #endif
    }

    /// 独立封面管线与有界内存缓存。ArtworkView 直接依赖它，不再观察整个 AppModel。
    let artworkStore: ArtworkStore
    /// 循环模式，持久化到 UserDefaults。
    @Published public var repeatMode: RepeatMode {
        didSet {
            defaults.set(repeatMode.rawValue, forKey: Self.repeatModeDefaultsKey)
            mediaIntegration.modeChanged(isShuffled: isShuffled, repeatMode: repeatMode)
            schedulePreparedNext()
        }
    }
    /// 播放速度 0.5...2.0（默认 1.0），持久化到 UserDefaults。
    @Published public private(set) var playbackRate: Float = 1.0
    private static let playbackRateDefaultsKey = "auralis.playbackRate"
    /// Playback-page representation of the effective per-track Haptics state.
    /// The persisted value remains the three-state TrackHapticsPreference.
    @Published public private(set) var currentMusicHapticsEnabled = false
    /// Apple identity preparation gets its own bounded budget. It is longer
    /// than the algorithm warm-up because a MusicBrainz search can be a real
    /// network round trip, while the analysis warm-up remains 350 ms.
    private static let hapticsIdentityPreparationDeadline: Duration = .milliseconds(900)
    /// 播放器音量 0...1，持久化到 UserDefaults。
    @Published public private(set) var volume: Float
    @Published public private(set) var replayGainSettings: ReplayGainSettings
    private var prepareNextTask: Task<Void, Never>?
    /// Audio preloading has its own generation. Haptics preference changes
    /// must never invalidate or remove an already prepared AVPlayerItem.
    private var audioPreparationGeneration = 0
    /// Identity of the Haptics sidecar still resolving for the prepared audio
    /// item. The audio queue may advance before this task returns; in that
    /// case the boundary handler lets this task finish so it can rebase the
    /// sidecar onto the now-current item.
    private var preparingNextHapticsCandidateIdentity: GlobalID?
    /// Haptics configuration revision owned by the in-flight sidecar. A
    /// queue boundary may preserve this task only while the revision still
    /// matches; a Haptics-only preference change must not make the boundary
    /// wait for a stale sidecar before preloading the following audio item.
    private var preparingNextHapticsConfigurationRevision: Int?
    private var preparingNextHapticsTaskID: UUID?
    private struct CurrentHapticsContext {
        let trackIdentity: GlobalID
        let playableTrack: Track
        let hapticsIdentity: MusicHapticsIdentity
        let duration: TimeInterval
        let favorite: Bool
    }

    /// Process-lifetime context for re-enabling the sidecar without
    /// recreating or seeking the AVPlayer item.
    private var currentHapticsContext: CurrentHapticsContext?
    /// Continues a first-play identity lookup after the bounded preparation
    /// deadline. When it resolves, only the Haptics sidecar may be replaced;
    /// the already-playing AVPlayerItem remains authoritative.
    private var currentHapticsIdentityUpgradeTask: Task<Void, Never>?
    private var hapticsToggleTask: Task<Void, Never>?
    private var hapticsEffectiveStateTask: Task<Void, Never>?
    private var hapticsPreferenceRevision = 0
    /// Invalidates only Haptics sidecars (current and prepared-next). It is
    /// intentionally independent from the audio preloading generation above.
    private var hapticsConfigurationRevision = 0
    /// Sidecar-only refresh for an already inserted prepared audio item.
    private var preparedNextHapticsRefreshTask: Task<Void, Never>?
    /// The plan/sink resolved for the item currently being prepared by the
    /// AVQueuePlayer. It is transferred to the engine together with the
    /// prepared item, then consumed by the seamless transition callback.
    private var preparedMusicHapticsPreparation: MusicHapticsPlaybackPreparation?
    /// 本次随机播放轮次中已随机播放过的曲目（TrackID）。
    /// 随机 + 不循环：一轮随机播完即停；随机 + 列表循环：一轮播完重置继续。
    /// 队列变更 / 重新开启随机时清空，避免旧轮次污染新队列。
    /// 随机模式下本轮已随机播放过的队列项（R05：按 entry UUID 记录）。
    /// 重复歌曲是独立队列项——[A₁, B, A₂, C] 随机播过 A₁ 后，A₂ 仍可被选中。
    private var shufflePlayedEntryIDs: Set<UUID> = []
    /// 大上下文窗口化时的已播集合（按 logical occurrence 下标）。同一首歌的重复
    /// occurrence 必须独立计数，不能按 GlobalID 去重。
    private var shufflePlayedLogicalIDs: Set<Int> = []
    /// macOS 侧边栏搜索框的查询词（搜索页实时使用）。
    @Published public var macSearchQuery: String = ""
    /// 播放历史与单次播放达标状态由独立组件管理，避免“点选即计数”。
    private var playbackHistoryStore: PlaybackHistoryStore

    public var playCountStorage: [String: Int] { playbackHistoryStore.counts }

    /// 当前活跃服务器下的播放次数（trackID → 次数）。跨服务器查询时为空。
    public var playCounts: [TrackID: Int] {
        guard let serverID = catalog.activeServerID else { return [:] }
        return playbackHistoryStore.counts(for: serverID)
    }

    /// Row cache 的读取必须由 Track 的服务器身份决定，不能把不同服务器的相同 TrackID 混用。
    public func playCount(for track: Track) -> Int {
        playbackHistoryStore.count(for: GlobalID(serverID: track.serverID, remoteID: track.id.rawValue))
    }
    /// 已下载到本地的歌曲。
    public var downloadedTrackIDs: Set<GlobalID> { downloadStore.downloadedTrackIDs }
    /// 正在下载的歌曲。
    public var downloadingTrackIDs: Set<GlobalID> { downloadStore.downloadingTrackIDs }
    /// 全部服务器作用域的下载进度（0...1）。
    public var downloadingProgressByGlobalID: [GlobalID: Double] { downloadStore.progress }
    /// 排队、传输、失败与完成状态的完整快照。下载页用它保留失败原因并提供重试。
    public var downloadRecords: [GlobalID: DownloadTaskInfo] { downloadStore.records }
    public var lastDownloadOperationError: String? { downloadStore.lastOperationError }
    public var downloadedAudioBytes: Int64 {
        downloadStore.cachedEntries.values.reduce(into: Int64(0)) { $0 += $1.byteCount }
    }
    /// 当前活跃服务器的兼容投影；内部状态始终使用 GlobalID，避免同 TrackID 跨服务器碰撞。
    public var downloadingProgress: [TrackID: Double] {
        guard let serverID = catalog.activeServerID else { return [:] }
        return Dictionary(uniqueKeysWithValues: downloadStore.progress.compactMap { globalID, value in
            guard globalID.serverID == serverID else { return nil }
            return (TrackID(rawValue: globalID.remoteID), value)
        })
    }
    /// 随机播放模式，持久化到 UserDefaults。
    @Published public private(set) var isShuffled: Bool {
        didSet {
            defaults.set(isShuffled, forKey: Self.shuffleDefaultsKey)
            mediaIntegration.modeChanged(isShuffled: isShuffled, repeatMode: repeatMode)
            if isShuffled {
                // 重新开启随机：新一轮；当前队列项计入本轮已播放（R05：按 entry UUID）。
                shufflePlayedEntryIDs.removeAll()
                if currentTrack.id.rawValue != "placeholder", let entryID = queueStore.currentEntryID {
                    shufflePlayedEntryIDs.insert(entryID)
                }
            }
            schedulePreparedNext()
        }
    }
    /// 最近播放的曲目 ID（最近在前），持久化到 UserDefaults，驱动首页「最近播放」。
    /// 最近播放的曲目组合键（"serverID:trackID"，最近在前），按服务器隔离持久化。
    /// 最近播放的曲目 ID（最近在前，按当前服务器过滤，避免两台服务器同 ID 歌曲混在一起）。
    public var recentlyPlayedIDs: [TrackID] {
        guard let serverID = catalog.activeServerID else { return [] }
        return playbackHistoryStore.recentIDs(for: serverID)
    }

    /// 播放会话持久化快照（按服务器隔离，存 UserDefaults）：当前曲目、队列、进度。
    /// 故意不保存「正在播放」标记——进程重启后恢复为暂停，由用户点击播放继续。
    /// R05：额外保存 currentQueueIndex——重复歌曲 [A, B, A, C] 当前播第二个 A 时，
    /// 只存 currentTrackID 无法区分是 index 0 还是 index 2 的 A；恢复时用下标精确定位
    /// 队列项，重启/Handoff 后不丢失 occurrence。
    private struct PlaybackSessionSnapshot: Codable, Sendable, Equatable {
        var currentTrackID: String?
        var queueTrackIDs: [String]
        var position: TimeInterval
        var currentQueueIndex: Int?
        var updatedAt: Date
        var currentGlobalID: String?
        var queueGlobalIDs: [String]?

        init(
            currentTrackID: String?,
            queueTrackIDs: [String],
            position: TimeInterval,
            currentQueueIndex: Int? = nil,
            updatedAt: Date = .now
        ) {
            self.currentTrackID = currentTrackID
            self.queueTrackIDs = queueTrackIDs
            self.position = position
            self.currentQueueIndex = currentQueueIndex
            self.updatedAt = updatedAt
        }
    }
    /// 已缓存歌单的完整曲目（按歌单 ID 索引），从服务器按需拉取。
    public private(set) var playlistTracks: [GlobalID: [Track]] {
        get { libraryStore.playlistTracks }
        set { libraryStore.playlistTracks = newValue }
    }
    /// 正在加载曲目的歌单 ID。
    public private(set) var loadingPlaylistIDs: Set<GlobalID> {
        get { libraryStore.loadingPlaylistIDs }
        set { libraryStore.loadingPlaylistIDs = newValue }
    }
    /// 服务器列表显示该歌单已有更新、但 getPlaylists 不含完整 entry 时，
    /// 需要随后通过 getPlaylist 拉取最新曲目顺序的歌单。
    private var playlistIDsNeedingContentRefresh: Set<GlobalID> = []
    /// 当前进程内已成功删除的歌单。屏蔽并发请求里携带的过期列表，直到下次冷启动。
    private var deletedPlaylistIDs: Set<GlobalID> = []
    /// 删除请求被服务器明确拒绝或验证仍存在时的可展示提示，避免 UI 静默失败。
    public private(set) var playlistDeletionError: String? {
        get { libraryStore.playlistDeletionError }
        set { libraryStore.playlistDeletionError = newValue }
    }
    /// 随机音乐（首页「随机音乐」货架）：资料库载入时随机采样一次，避免界面频繁重排。
    public var randomTracks: [Track] { homeStore.randomTracks }
    /// 首页「收藏 / 最常听 / 最近播放 / 最近添加」货架快照。
    /// 只在数据真正变化时刷新（资料库同步 / 播放记录 / 收藏切换），
    /// 避免滚动等场景下每次 body 重算都全库过滤 + 排序一遍——大曲库时
    /// 这是首页上下滑动卡顿的重要来源之一。
    public var homeFavoriteTracks: [Track] { homeStore.favorites }
    public var homeMostPlayedTracks: [Track] { homeStore.mostPlayed }
    public var homeRecentlyPlayedTracks: [Track] { homeStore.recentlyPlayed }
    public var homeRecentlyAddedTracks: [Track] { homeStore.recentlyAdded }
    /// 首页「很久没听」：播放过但较久未播放（快照，见 refreshHomeSnapshots 的规则注释）。
    public var homeLongUnplayedTracks: [Track] { homeStore.longUnplayed }
    /// 首页「从未播放」：播放次数为 0 且不在播放历史（快照）。
    public var homeNeverPlayedTracks: [Track] { homeStore.neverPlayed }
    /// 首页「收藏里随便听」：从真实收藏随机采样（刷新时采样一次，换一批时重新采样）。
    public var homeFavoriteRandomTracks: [Track] { homeStore.favoriteRandom }
    /// 首页「最近添加」：近 30 天真正新增的歌曲（数量显示「近30天新增 N 首」，而非全库总数）。
    public var homeRecentlyAdded30DaysTracks: [Track] { homeStore.recentlyAdded30Days }
    /// 首页「常听艺术家 / 常听专辑」：按真实播放次数聚合（仅含播放过的）。
    public var homeTopArtists: [Artist] { homeStore.topArtists }
    public var homeTopAlbums: [Album] { homeStore.topAlbums }
    /// 常听艺术家 / 常听专辑的累计播放次数（供详情页显示「N 次播放」）。
    public var homeTopArtistPlayCounts: [ArtistID: Int] {
        Dictionary(uniqueKeysWithValues: homeStore.artistPlayCounts.compactMap { id, count in
            guard id.serverID == catalog.account.id else { return nil }
            return (ArtistID(rawValue: id.remoteID), count)
        })
    }
    public var homeTopAlbumPlayCounts: [AlbumID: Int] {
        Dictionary(uniqueKeysWithValues: homeStore.albumPlayCounts.compactMap { id, count in
            guard id.serverID == catalog.account.id else { return nil }
            return (AlbumID(rawValue: id.remoteID), count)
        })
    }
    func homePlayCount(for artist: Artist) -> Int { homeStore.artistPlayCounts[artist.globalID] ?? 0 }
    func homePlayCount(for album: Album) -> Int { homeStore.albumPlayCounts[album.globalID] ?? 0 }
    /// 流派详情从服务器按需拉取的歌曲（本地按曲目标签筛选为空时回退到服务器）。
    public private(set) var genreTracks: [Track]? {
        get { libraryStore.genreTracks }
        set { libraryStore.genreTracks = newValue }
    }
    /// 当前正在按流派从服务器加载的流派；为 nil 表示没有进行中的加载。
    public private(set) var loadingGenre: Genre? {
        get { libraryStore.loadingGenre }
        set { libraryStore.loadingGenre = newValue }
    }
    /// 播放错误（streamURL 为 nil 等），供 UI 展示提示。
    @Published public private(set) var playbackError: PlaybackError? = nil
    /// 首次入库时间按 GlobalID 隔离，并由独立组件执行线性 reconcile / 迁移。
    private var libraryAddedTracker: LibraryAddedTracker

    /// 系统媒体集成（Now Playing / 远程命令 / 中断与路由）。
    public let mediaIntegration = SystemMediaIntegrationController()
    /// Haptics is an optional sidecar: it never owns playback or alters audio output.
    public let musicHaptics = MusicHapticsCoordinator()

    /// 本地音乐目录（SQLite + FTS5）与同步生命周期。首次访问时惰性创建。
    /// 曲库分类索引文件（Agent 按需读取；同步完成后刷新）。
    public private(set) lazy var libraryCatalogIndex = LibraryCatalogIndexStore(
        directoryURL: LibraryCatalogIndexStore.defaultDirectory()
    )
    public private(set) lazy var catalogCoordinator: CatalogCoordinator = {
        let coordinator: CatalogCoordinator
        if let runtimeCatalogStore {
            coordinator = CatalogCoordinator(
                connector: connector,
                store: runtimeCatalogStore,
                trackCache: cacheStore,
                lyricsCache: lyricsCache
            )
        } else {
            // 自定义 connector 的测试/预览便利路径；生产一定走上面的共享 store。
            coordinator = CatalogCoordinator(
                connector: connector,
                storeURL: storeURL,
                trackCache: cacheStore,
                lyricsCache: lyricsCache
            )
        }
        // 同步完成后刷新曲库分类索引文件，让 Agent 始终能读到最新元数据；
        // 并把内存目录从本地 SQLite 重建出来，让首页「最近添加」与音乐库立刻反映
        // 新下载到服务器的曲目（此前只刷索引文件，内存目录要等用户重连/重启 apply() 才更新）。
        coordinator.onSyncCompleted = { [weak self] serverID, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.libraryCatalogIndex.refresh(
                    serverID: serverID,
                    catalog: self.catalogCoordinator.store
                )
                await self.refreshCatalogFromStore(serverID: serverID)
                await self.musicHaptics.reconcile(
                    self.catalog.tracks.map { MusicHapticsIdentity(track: $0) },
                    authoritative: true
                )
                // 同步完成后补缓存歌单曲目，保证 Agent 能读到歌单里的歌。
                self.cachePlaylistContentsInBackground()
            }
        }
        return coordinator
    }()
    /// App 级公开音乐资料服务：歌曲信息 UI、Agent、无歌词补全共用同一实例。
    public private(set) lazy var musicEnrichment = MusicEnrichmentService(catalog: catalogCoordinator.store)
    /// AI 助手运行时（会话 / 工具调用 / 确认 / 操作日志 / 偏好）。
    private(set) var agentCoordinatorWasInitialized = false
    public private(set) lazy var agentCoordinator: AgentCoordinator = {
        agentCoordinatorWasInitialized = true
        return AgentCoordinator(
            model: self,
            coordinator: catalogCoordinator,
            musicEnrichment: musicEnrichment
        )
    }()

    private let engine: any PlaybackControlling
    private let connector: any ServerConnecting
    /// 生产 composition root 创建的唯一目录 actor；Connector/Coordinator/Agent 共用。
    private let runtimeCatalogStore: LocalCatalogStore?
    /// 目录 SQLite 是否发生过降级（临时文件/内存库）。为 true 时设置页会展示提示，
    /// 避免「目录库打不开」被静默吞掉、用户只看到空资料库。
    @Published public private(set) var catalogFallbackUsed: Bool = false
    private let cacheStore: TrackCacheStore
    /// 封面磁盘缓存：冷启动直接读本地，不再每次打开 App 都重下全部封面。
    public let artworkCache: ArtworkDiskCache
    /// 歌词磁盘缓存（含「确认无歌词」负缓存），避免重复空跑请求。
    public let lyricsCache: LyricsDiskCache
    private let defaults: UserDefaults
    private let storeURL: URL?
    private var attemptedRestore = false
    private var applicationLaunchTask: Task<Void, Never>?
    /// 上一次 apply() 时的服务器 ID，用于判断是「同一台服务器的增量刷新」
    /// 还是「切换到另一台服务器」。只有后者才需要清空封面 / 歌词缓存。
    private var progressTimer: Timer?
    private var lyricsInFlight: Set<GlobalID> = []
    private var lyricsUnavailable: Set<GlobalID> = []
    /// R04：歌词加载结果三态，区分「成功 / 服务器确认无歌词 / 网络等失败」，
    /// 避免临时网络错误被写成负缓存导致永久不再请求。
    private enum LyricsLoadOutcome {
        case loaded(LyricsDocument)
        case notFound
        case failed
    }
    private var lyricsLoadTasks: [GlobalID: Task<LyricsLoadOutcome, Never>] = [:]
    /// 当前播放任务，用于取消之前的播放操作（快速切歌时避免竞态条件）。
    private var playbackTask: Task<Void, Never>?
    private var playbackRecoveryTask: Task<Void, Never>?
    private(set) var playbackIntentGeneration: UInt64 = 0
    var receiptPlaybackEngine: AVFoundationPlaybackEngine? { engine as? AVFoundationPlaybackEngine }
    let playbackIntentUpdates = PassthroughSubject<Void, Never>()
    private(set) var settledSelectionGeneration: UInt64?
    private(set) var lastSeekExecution: Task<Bool, Never>?

    private func invalidatePlaybackIntent() {
        playbackIntentGeneration &+= 1
        playbackIntentUpdates.send()
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = nil
    }

    private func playbackIntentIsCurrent(_ generation: UInt64, track: Track) -> Bool {
        !Task.isCancelled && playbackIntentGeneration == generation && currentTrack.isSame(as: track)
    }
    /// Handoff 活动：把当前播放（歌曲/队列/进度）接力到其他 Apple 设备。
    /// 只携带必要标识（serverID + trackID + 队列 ID + 进度），不含凭据 / 地址 / 文件路径。
    private static let handoffActivityType = "com.auralis.player.playback"
    private var handoffActivity: NSUserActivity?
    /// 当前曲目流地址失败重试次数（selectAndPlay 时清零），避免无限重试。
    private var streamRetryAttempts: [GlobalID: Int] = [:]
    private static let maxStreamRetryAttempts = 2
    /// 睡眠定时模式。
    public enum SleepTimerMode: String, Codable, Sendable, CaseIterable {
        case off
        case afterMinutes
        case afterCurrentTrack
        case afterCurrentAlbum
        case afterCurrentQueue

        public var title: String {
            switch self {
            case .off: String(localized: "关闭", bundle: .module)
            case .afterMinutes: String(localized: "若干分钟后停止", bundle: .module)
            case .afterCurrentTrack: String(localized: "当前歌曲结束后停止", bundle: .module)
            case .afterCurrentAlbum: String(localized: "当前专辑结束后停止", bundle: .module)
            case .afterCurrentQueue: String(localized: "当前队列结束后停止", bundle: .module)
            }
        }
    }

    /// 睡眠定时状态（内存态，不持久化；进程重启后不自动触发）。
    @Published public private(set) var sleepTimerMode: SleepTimerMode = .off
    /// 倒计时模式的结束时间（当前时间之前的时刻表示已过期）。
    @Published public private(set) var sleepTimerEndsAt: Date?
    private var sleepTimerTask: Task<Void, Never>?
    /// 最近一次播放停止原因（持久化，供诊断与后台播放审计）。
    @Published public private(set) var lastStopReason: PlaybackStopReason = .unknown
    private static let lastStopReasonDefaultsKey = "auralis.lastStopReason"
    /// 搜索历史（最近在前，最多 10 条），供搜索页快捷回填。
    @Published public private(set) var recentSearches: [String] = []
    private static let recentSearchesDefaultsKey = "auralis.recentSearches"

    /// 本地首次见到该曲目的时间（有真实数据时返回；否则 nil，不伪造）。
    public func addedDate(for track: Track) -> Date? {
        libraryAddedTracker.date(for: track)
    }
    /// Siri / URL Scheme 传入的待播放请求（歌曲名/歌手名；空字符串表示「播放音乐」）。
    /// 资料库尚未恢复（冷启动）时先暂存，待 apply() 恢复资料库后再消费，
    /// 避免找不到曲目。
    private var pendingSiriQuery: String?
    /// Siri 媒体项携带的精确 GlobalID（Intents 扩展从共享资料库解析而来）。
    private var pendingSiriGlobalID: GlobalID?
    /// Siri 只说「播放音乐」时携带的占位媒体项（Intents 扩展的 `auralis-play-all`）。
    private var pendingSiriPlayAll = false

    /// Siri / 快捷指令路径的诊断日志。播放失败必须留下可核对的记录，
    /// 不能静默丢弃请求（否则 Siri 侧只是「没有声音」，无从定位）。
    private static let siriLog = os.Logger(subsystem: "com.auralis.player.ios", category: "siri")

    private static let playCountsDefaultsKey = "auralis.playCounts"
    private static let volumeDefaultsKey = "auralis.volume"
    private static let replayGainModeDefaultsKey = "auralis.replayGain.mode"
    private static let replayGainPreampDefaultsKey = "auralis.replayGain.preampDB"
    private static let replayGainPeakProtectionDefaultsKey = "auralis.replayGain.peakProtection"
    private static let repeatModeDefaultsKey = "auralis.repeatMode"
    private static let shuffleDefaultsKey = "auralis.isShuffled"
    private static let legacyLastTrackDefaultsKey = "auralis.lastTrackID"
    private static func lastTrackKey(_ serverID: ServerID) -> String {
        "auralis.lastTrackID.\(serverID.rawValue)"
    }
    private static let recentlyPlayedDefaultsKey = "auralis.recentlyPlayed"
    private static let libraryAddedDefaultsKey = "auralis.libraryAdded"
    private static func playbackSessionKey(_ serverID: ServerID) -> String {
        "auralis.playbackSession.\(serverID.rawValue)"
    }

    /// 上次活跃服务器 ID（UserDefaults），用于冷启动与切换服务器时恢复正确的资料库。
    private static let enabledServersKey = "auralis.enabledServers"
    private var serverGenres: [ServerID: [Genre]] = [:]
    private var serverConnectionDetails: [ServerID: ServerConnectionResultMetadata] = [:]
    private var serverSelectionRevision: [ServerID: UUID] = [:]
    private var loadedLyrics: [GlobalID: LyricsDocument] = [:]

    private struct ServerConnectionResultMetadata {
        let capabilities: ServerCapabilities
        let type: String?
        let version: String?
    }

    private static let lastActiveServerKey = "auralis.lastActiveServer"

    public init(
        catalog: LibraryCatalog = .empty,
        engine: any PlaybackControlling = AVFoundationPlaybackEngine(),
        connector: (any ServerConnecting)? = nil,
        cacheStore: TrackCacheStore = TrackCacheStore(),
        artworkCache: ArtworkDiskCache = ArtworkDiskCache(),
        lyricsCache: LyricsDiskCache = LyricsDiskCache(),
        defaults: UserDefaults = .standard,
        storeURL: URL? = nil,
        catalogStore: LocalCatalogStore? = nil
    ) {
        let appModelInitStartedAt = ContinuousClock.now
        let runtime: ApplicationRuntimeDependencies?
        if connector == nil {
            if let catalogStore {
                runtime = ApplicationComposition.makeRuntimeDependencies(catalogStore: catalogStore)
            } else {
                runtime = ApplicationComposition.makeRuntimeDependencies(catalogStoreURL: storeURL)
            }
        } else {
            runtime = nil
        }
        let resolvedConnector = connector ?? runtime!.connector
        let resolvedCatalogStore = catalogStore ?? runtime?.catalogStore
        let initialTrack = catalog.tracks.first ?? Track(
            id: "placeholder", serverID: "local",
            albumID: "placeholder", artistID: "placeholder",
            title: String(localized: "请先连接服务器", bundle: .module), artistName: "", albumTitle: "", duration: 0
        )
        self.playbackStore = PlaybackStore(currentTrack: initialTrack)
        self.homeStore = HomeStore(defaults: defaults)
        self.libraryStore = LibraryStore(catalog: catalog)
        self.serverStore = ServerStore()
        self.downloadStore = DownloadStore(connector: resolvedConnector, cacheStore: cacheStore)
        self.engine = engine
        self.connector = resolvedConnector
        self.runtimeCatalogStore = resolvedCatalogStore
        self.catalogFallbackUsed = runtime?.catalogFallbackUsed ?? false
        self.cacheStore = cacheStore
        self.artworkCache = artworkCache
        self.artworkStore = ArtworkStore(
            connector: resolvedConnector,
            diskCache: artworkCache,
            initialServerID: catalog.activeServerID?.rawValue ?? catalog.tracks.first?.serverID.rawValue
        )
        self.lyricsCache = lyricsCache
        self.defaults = defaults
        self.storeURL = storeURL
        let storedRate = defaults.object(forKey: Self.playbackRateDefaultsKey) as? Double
        self.playbackRate = Float(min(max(storedRate ?? 1.0, 0.5), 2.0))
        let storedVolume = defaults.object(forKey: Self.volumeDefaultsKey) as? Double
        self.volume = Float(storedVolume ?? 0.8)
        let storedReplayGainMode = ReplayGainMode(
            rawValue: defaults.string(forKey: Self.replayGainModeDefaultsKey) ?? ""
        ) ?? .off
        let storedPreamp = defaults.object(forKey: Self.replayGainPreampDefaultsKey) as? Double ?? 0
        let storedPeakProtection = defaults.object(forKey: Self.replayGainPeakProtectionDefaultsKey) as? Bool ?? true
        self.replayGainSettings = ReplayGainSettings(
            mode: storedReplayGainMode,
            preampDB: storedPreamp,
            peakProtection: storedPeakProtection
        )
        let storedCounts = defaults.dictionary(forKey: Self.playCountsDefaultsKey) as? [String: Int] ?? [:]
        self.lastStopReason = PlaybackStopReason(
            rawValue: defaults.string(forKey: Self.lastStopReasonDefaultsKey) ?? ""
        ) ?? .unknown
        self.recentSearches = defaults.array(forKey: Self.recentSearchesDefaultsKey) as? [String] ?? []
        self.repeatMode = RepeatMode(rawValue: defaults.string(forKey: Self.repeatModeDefaultsKey) ?? "") ?? .off
        self.isShuffled = defaults.bool(forKey: Self.shuffleDefaultsKey)
        // 最近播放按「serverID:trackID」组合键存储；旧格式（纯 trackID，无冒号）无法归属服务器，直接丢弃。
        let storedRecent = defaults.array(forKey: Self.recentlyPlayedDefaultsKey) as? [String] ?? []
        let legacyHistoryServerID = defaults.string(forKey: Self.lastActiveServerKey).map(ServerID.init(rawValue:))
        self.playbackHistoryStore = PlaybackHistoryStore(
            counts: storedCounts,
            recentKeys: storedRecent,
            legacyServerID: legacyHistoryServerID
        )
        let storedAdded = defaults.dictionary(forKey: Self.libraryAddedDefaultsKey) as? [String: Double] ?? [:]
        let legacyAddedServerID = legacyHistoryServerID
        self.libraryAddedTracker = LibraryAddedTracker(stored: storedAdded, legacyServerID: legacyAddedServerID)
        self.musicHaptics.setAnalysisSourceProvider(
            AuralisMusicHapticsAnalysisSourceProvider(connector: resolvedConnector)
        )
        self.artworkStore.onArtworkLoaded = { [weak self] key, data in
            guard let self, key == self.currentTrack.artworkKey else { return }
            self.mediaIntegration.artworkLoaded(
                data,
                position: self.playbackPosition,
                isPlaying: self.playbackState == .playing
            )
        }

        // 安装崩溃日志处理器（仅首次）
        CrashLog.shared.installHandlers()
        if let previousSession = PlaybackTerminationDiagnostics.shared.beginLaunch().logMessage {
            CrashLog.shared.log(previousSession)
        }
        let activity = NSUserActivity(activityType: Self.handoffActivityType)
        activity.title = String(localized: "Auralis 播放", bundle: .module)
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.requiredUserInfoKeys = ["serverID", "currentTrackID", "queueTrackIDs", "position"]
        handoffActivity = activity
        startMediaIntegration()
        // 兼容现有观察模型的视图：领域 Store 在变更前转发一次全局失效通知。
        // 新视图可以直接观察具体 Store，逐步缩小重绘范围；这里不复制任何状态。
        homeStore.objectWillChange
            .sink { [weak self] _ in self?.scheduleChildStoreInvalidation() }
            .store(in: &childStoreSubscriptions)
        libraryStore.objectWillChange
            .sink { [weak self] _ in self?.scheduleChildStoreInvalidation() }
            .store(in: &childStoreSubscriptions)
        serverStore.objectWillChange
            .sink { [weak self] _ in self?.scheduleChildStoreInvalidation() }
            .store(in: &childStoreSubscriptions)
        downloadStore.objectWillChange
            .sink { [weak self] _ in
                self?.scheduleChildStoreInvalidation()
            }
            .store(in: &childStoreSubscriptions)

        // 下载地址用活动连接器获取；等待期间服务器切换时按此判断放弃（P1-2）。
        self.downloadStore.canDownloadFromServer = { [weak self] serverID in
            self?.catalog.isServerEnabled(serverID) == true
        }
        Task { [self] in
            await engine.setVolume(volume)
            await engine.setRate(playbackRate)
            await engine.configureReplayGain(replayGainSettings)
            await engine.setTrackEndedHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleTrackEnded()
                }
            }
            // 播放中途失败（流地址失效 / 解码失败 / 网络错误）：
            // 刷新流地址重试；重试耗尽后自动下一首或提示。
            await engine.setPlaybackFailureHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleStreamFailure()
                }
            }
            await engine.setPlaybackTimingHandler { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.handlePlaybackTimingUpdate(update)
                }
            }
            await engine.setPreparedTrackStartedHandler { [weak self] track in
                Task { @MainActor [weak self] in
                    self?.handlePreparedTrackStarted(track)
                }
            }
            if let serverID = catalog.activeServerID {
                await cacheStore.migrateLegacyEntries(to: serverID)
                await lyricsCache.migrateLegacyEntries(to: serverID)
                // R09：旧版有损文件名（safeEncode 碰撞）迁移到无损 percent-encoding 文件名。
                await lyricsCache.migrateLegacyFilenames(to: serverID)
            }
            await downloadStore.restoreCachedIDs()
        }
        StartupPerformanceTrace.record(.appModelInit, since: appModelInitStartedAt)
    }

    /// 确保音频会话保持激活（进入后台/返回前台/输出设备切换时调用，防后台停止）。
    public func keepAudioSessionActive() async {
        await mediaIntegration.audioSession.activate()
    }

    /// AVPlayer timeControlStatus and periodic position samples are the
    /// authoritative playback signal for Music Haptics. UI progress remains a
    /// fallback display tick; it is not used to decide whether future
    /// haptics may be committed while background audio is active.
    private func handlePlaybackTimingUpdate(_ update: PlaybackTimingUpdate) {
        // A periodic sample that was queued immediately before a pause must
        // not resurrect the paused state or sidecar. State transitions are
        // delivered separately and remain authoritative for pause/buffering.
        if !update.isStateTransition {
            guard update.state == .playing, playbackState == .playing else { return }
        }
        if let position = update.position {
            playbackPosition = position
            // UI progress deliberately stops in the background, but AVPlayer's
            // timing callback continues to be the authoritative haptics clock
            // while background audio is active.
            musicHaptics.updatePlaybackPosition(
                position,
                isPlaying: update.state == .playing,
                rate: Double(update.rate),
                source: .playbackEngine,
                sampledUptime: update.sampledUptime
            )
        }
        guard update.isStateTransition else { return }
        switch update.state {
        case .buffering, .stalled:
            playbackState = update.state == .buffering ? .buffering : .stalled
            musicHaptics.buffering()
            if update.state == .stalled {
                recordPlaybackTerminationDiagnostic(.playbackStall)
            }
        case .playing:
            playbackState = .playing
            musicHaptics.audioResumed(position: playbackPosition, rate: Double(update.rate))
        case .paused:
            playbackState = .paused
            musicHaptics.pause()
            schedulePlaybackSessionPersistence(immediate: true)
        }
        syncProgressTimer()
        updateTagClassificationExecutionForPlayback()
    }

    /// Scene lifecycle boundary. The coordinator preserves analysis state in
    /// the background and rebases custom haptics only after an authoritative
    /// AVPlayer position is available again.
    public func applicationDidEnterBackground() {
        isInBackground = true
        tagClassificationDidEnterBackground()
        // UI position publishing is not needed to keep AVPlayer alive. Stop
        // the RunLoop timer before the scene is suspended so it cannot keep
        // waking the MainActor while audio continues in the background.
        stopProgressTimer()
        musicHaptics.applicationDidEnterBackground()
        lastPlaybackPersistAt = .now
        schedulePlaybackSessionPersistence(immediate: true)
        recordPlaybackTerminationDiagnostic(.background)
    }

    public func applicationDidBecomeActive() async {
        isInBackground = false
        tagClassificationDidBecomeActive()
        await keepAudioSessionActive()
        let state = await engine.state()
        let position = await engine.currentPosition() ?? playbackPosition
        playbackState = state
        playbackPosition = max(0, position)
        musicHaptics.applicationDidBecomeActive(
            position: playbackPosition,
            isPlaying: state == .playing,
            rate: Double(playbackRate)
        )
        syncProgressTimer()
        recordPlaybackTerminationDiagnostic(.foreground)
    }

    /// UIKit forwards memory pressure here so the next-launch diagnostic can
    /// distinguish an unexplained end from a run that first received a memory
    /// warning. This is evidence only; iOS does not expose a Jetsam verdict to
    /// the app sandbox.
    public func applicationDidReceiveMemoryWarning() {
        recordPlaybackTerminationDiagnostic(.memoryWarning)
    }

    /// `applicationWillTerminate` is not guaranteed for background kills, but
    /// when iOS does call it this marker prevents a clean foreground shutdown
    /// from being reported as unexplained on the next launch.
    public func applicationWillTerminate() {
        PlaybackTerminationDiagnostics.shared.markNormalTermination()
    }

    private enum PlaybackTerminationDiagnosticEvent {
        case background
        case foreground
        case playbackStall
        case audioInterruption
        case memoryWarning
    }

    private func recordPlaybackTerminationDiagnostic(
        _ event: PlaybackTerminationDiagnosticEvent
    ) {
        let trackIdentity = queueIdentity(currentTrack).description
        let playbackState: String = switch self.playbackState {
        case .idle: "idle"
        case .preparing: "preparing"
        case .buffering: "buffering"
        case .playing: "playing"
        case .paused: "paused"
        case .stalled: "stalled"
        case .failed: "failed"
        }
        let audioSessionActive = mediaIntegration.audioSession.isActive
        let hapticsEnabled = currentMusicHapticsEnabled

        Task { @MainActor [weak self] in
            guard let self else { return }
            let haptics = await self.musicHaptics.diagnostics()
            let context = PlaybackTerminationDiagnostics.Context(
                trackIdentity: trackIdentity,
                playbackState: playbackState,
                audioSessionActive: audioSessionActive,
                musicHapticsEnabled: hapticsEnabled,
                musicHapticsAnalysisMode: haptics.analysisMode.rawValue,
                musicHapticsAnalysisLeadSeconds: haptics.analysisLeadSeconds
            )
            switch event {
            case .background:
                PlaybackTerminationDiagnostics.shared.recordBackground(context: context)
            case .foreground:
                PlaybackTerminationDiagnostics.shared.recordForeground(context: context)
            case .playbackStall:
                PlaybackTerminationDiagnostics.shared.recordPlaybackStall(context: context)
            case .audioInterruption:
                PlaybackTerminationDiagnostics.shared.recordAudioInterruption(context: context)
            case .memoryWarning:
                PlaybackTerminationDiagnostics.shared.recordMemoryWarning(context: context)
            }
        }
    }

    // MARK: - 灵动岛（Live Activity）

    // MARK: - 睡眠定时

    /// 设置睡眠定时。mode=off 取消；afterMinutes 立即开始倒计时；
    /// afterCurrentTrack/Album/Queue 在当前歌曲/专辑/队列结束时停止（不自动出声恢复）。
    public func setSleepTimer(mode: SleepTimerMode, minutes: TimeInterval = 30) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerMode = mode
        sleepTimerEndsAt = nil
        guard mode != .off else {
            schedulePreparedNext()
            return
        }
        if mode == .afterMinutes {
            let duration = max(minutes, 0.1)
            sleepTimerEndsAt = Date().addingTimeInterval(duration * 60)
            sleepTimerTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration * 60))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.stopForSleepTimer(reason: .userStopped) }
            }
        }
        schedulePreparedNext()
    }

    /// 取消睡眠定时。
    public func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerMode = .off
        sleepTimerEndsAt = nil
        schedulePreparedNext()
    }

    /// 当前睡眠定时的剩余描述（用于 Agent / UI 展示）。
    public func sleepTimerStatus() -> (mode: SleepTimerMode, remaining: TimeInterval) {
        if let endsAt = sleepTimerEndsAt {
            return (sleepTimerMode, max(endsAt.timeIntervalSinceNow, 0))
        }
        return (sleepTimerMode, 0)
    }

    /// 曲目自然结束时由 handleTrackEnded 调用：按睡眠模式决定「继续切歌」还是「停止」。
    /// 返回 true 表示已处理（停止），调用方不再继续切歌。
    private func applySleepTimerAtTrackEnd() -> Bool {
        switch sleepTimerMode {
        case .off:
            return false
        case .afterMinutes:
            return false
        case .afterCurrentTrack:
            stopForSleepTimer(reason: .userStopped)
            return true
        case .afterCurrentAlbum:
            if let index = currentQueueIndex,
               let next = queueStore.track(at: index + 1),
               next.albumID == currentTrack.albumID {
                return false
            }
            stopForSleepTimer(reason: .queueEnded)
            return true
        case .afterCurrentQueue:
            if hasNext {
                return false
            }
            stopForSleepTimer(reason: .queueEnded)
            return true
        }
    }

    private func stopForSleepTimer(reason: PlaybackStopReason) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerMode = .off
        sleepTimerEndsAt = nil
        lastStopReason = reason
        hapticsToggleTask?.cancel()
        hapticsToggleTask = nil
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil
        cancelCurrentHapticsIdentityUpgrade()
        preparedNextHapticsRefreshTask?.cancel()
        preparedNextHapticsRefreshTask = nil
        audioPreparationGeneration &+= 1
        prepareNextTask?.cancel()
        prepareNextTask = nil
        hapticsPreferenceRevision &+= 1
        currentHapticsContext = nil
        currentMusicHapticsEnabled = false
        playbackPosition = 0
        playbackTask?.cancel()
        invalidatePlaybackIntent()
        Task { @MainActor in
            await self.engine.stop()
            self.playbackState = await self.engine.state()
            self.syncProgressTimer()
            self.mediaIntegration.stop()
            self.schedulePlaybackSessionPersistence()
        }
    }

    // MARK: - System media integration

    /// 注册远程命令回调：控制中心、锁屏、耳机线控、媒体键都从这里进来。
    private func startMediaIntegration() {
        mediaIntegration.start(
            handlers: RemoteCommandHandlers(
                onPlay: { [weak self] in self?.resumePlayback() },
                onPause: { [weak self] in self?.pausePlayback() },
                onToggle: { [weak self] in self?.togglePlayback() },
                onPrevious: { [weak self] in self?.previous() },
                onNext: { [weak self] in self?.next() },
                onSeek: { [weak self] position in
                    guard let self, self.effectivePlaybackDuration > 0 else { return }
                    self.seek(toProgress: position / self.effectivePlaybackDuration)
                },
                onShuffle: { [weak self] enabled in self?.setShuffle(enabled) },
                onRepeatMode: { [weak self] mode in self?.setRepeatMode(mode) }
            ),
            // 区分「系统中断暂停」与「用户暂停 / 设备断开」，用于正确记录停止原因。
            onInterruptionBegan: { [weak self] in
                self?.recordPlaybackTerminationDiagnostic(.audioInterruption)
                self?.pausePlayback(reason: .audioSessionInterrupted)
            },
            onInterruptionShouldResume: { [weak self] in self?.resumePlayback() },
            onOutputDetached: { [weak self] in self?.pausePlayback(reason: .outputDisconnected) },
            onRouteChanged: { [weak self] in
                // 新设备（蓝牙/AirPlay/有线）接入后重新激活会话，确保后台持续输出。
                Task { @MainActor in await self?.keepAudioSessionActive() }
            }
        )
        mediaIntegration.modeChanged(isShuffled: isShuffled, repeatMode: repeatMode)
        syncRemoteCommandCapabilities()
    }

    // MARK: - Siri / URL Scheme 播放请求

    /// 处理来自 `auralis://play?q=<名称>` URL Scheme 的播放请求。
    /// 资料库未恢复时先触发恢复，恢复完成后由 apply() 末尾的 processSiriPlayRequest() 消费。
    public func handleIncomingURL(_ url: URL) {
        guard url.scheme == "auralis", url.host == "play" else { return }
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "q" })?.value?
            .removingPercentEncoding
        let query = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pendingSiriQuery = query.isEmpty ? nil : query
        Task { [weak self] in
            await self?.restorePersistedLibrary()
            self?.processSiriPlayRequest()
        }
    }

    /// 登记一次「播放音乐」请求（Siri 只说「播放音乐」时走这里）。
    /// 与 `handleSiriUserActivity` 解耦，便于单元测试验证这条路不会被静默丢弃。
    func enqueueSiriPlayAllRequest() {
        pendingSiriPlayAll = true
        pendingSiriGlobalID = nil
        pendingSiriQuery = nil
    }

    /// 处理 Siri 经 continueUserActivity 交还的 INPlayMediaIntent（播放某首歌 / 播放音乐）。
    public func handleSiriUserActivity(_ userActivity: NSUserActivity) {
        #if os(iOS)
        var title: String
        if let intent = userActivity.interaction?.intent as? INPlayMediaIntent,
           let item = intent.mediaItems?.first {
            // Intents 扩展已从共享资料库解析出精确媒体项：identifier 形如「服务器ID:歌曲ID」。
            if item.identifier == SiriMediaIdentifier.playAll {
                // 「播放音乐」：扩展返回的占位项，交给统一的 .playMusic 分支。
                enqueueSiriPlayAllRequest()
            } else if let identifier = item.identifier, let gid = GlobalID(identifier) {
                pendingSiriGlobalID = gid
                pendingSiriQuery = nil
                pendingSiriPlayAll = false
            } else {
                title = item.title ?? item.identifier ?? ""
                let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingSiriQuery = query.isEmpty ? nil : query
                pendingSiriGlobalID = nil
                pendingSiriPlayAll = false
            }
        } else {
            title = userActivity.title ?? ""
            let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingSiriQuery = query.isEmpty ? nil : query
            pendingSiriGlobalID = nil
            pendingSiriPlayAll = false
        }
        #else
        let query = (userActivity.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        pendingSiriQuery = query.isEmpty ? nil : query
        pendingSiriGlobalID = nil
        pendingSiriPlayAll = false
        #endif
        Task { [weak self] in
            await self?.restorePersistedLibrary()
            self?.processSiriPlayRequest()
        }
    }

    /// 处理 Spotlight 搜索结果打开：`auralis://track|album|artist|playlist/<serverID>:<id>`。
    public func handleSpotlightIdentifier(_ identifier: String) {
        guard let components = URLComponents(string: identifier),
              components.scheme == "auralis", let host = components.host
        else { return }
        let ref = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let gid = GlobalID(ref) else { return }
        switch host {
        case "track":
            if let track = catalog.tracks.first(where: { $0.id.rawValue == gid.remoteID && $0.serverID == gid.serverID }) {
                selectAndPlay(track)
            }
        case "album":
            if let album = catalog.albums.first(where: { $0.id.rawValue == gid.remoteID && $0.serverID == gid.serverID }) {
                browseDestination = .album(album)
            }
        case "artist":
            if let artist = catalog.artists.first(where: { $0.id.rawValue == gid.remoteID && $0.serverID == gid.serverID }) {
                browseDestination = .artist(artist)
            }
        case "playlist":
            if let playlist = catalog.playlists.first(where: { $0.id.rawValue == gid.remoteID && $0.serverID == gid.serverID }) {
                browseDestination = .playlist(playlist)
            }
        default:
            break
        }
    }

    /// 执行待处理的 Siri 播放请求。资料库为空（未连接服务器 / 尚未同步）时不发起播放，
    /// 并留下诊断日志——不能假装已经在播。
    /// 优先使用本地持久化资料库匹配；唯一匹配直接播放，多匹配按类型与文本相似度选择最接近的。
    public func processSiriPlayRequest() {
        // 「播放音乐」：扩展返回的占位项，直接走统一的 playMusic 分支。
        if pendingSiriPlayAll {
            pendingSiriPlayAll = false
            pendingSiriGlobalID = nil
            pendingSiriQuery = nil
            guard !catalog.tracks.isEmpty else {
                Self.siriLog.error("Siri「播放音乐」未执行：本地资料库为空（未连接服务器或尚未完成同步）")
                return
            }
            Task { @MainActor in
                await self.executeSiriIntent("")
            }
            return
        }
        // 优先精确 GlobalID（来自共享资料库的 Siri 媒体解析）。
        if let gid = pendingSiriGlobalID {
            pendingSiriGlobalID = nil
            guard !catalog.tracks.isEmpty else {
                Self.siriLog.error("Siri 精确曲目未播放：本地资料库为空，globalID=\(gid.description, privacy: .public)")
                return
            }
            if let track = catalog.tracks.first(where: {
                $0.id.rawValue == gid.remoteID && $0.serverID == gid.serverID
            }) {
                playTracks([track])
                return
            }
            Self.siriLog.error("Siri 精确曲目未播放：本地资料库中找不到 globalID=\(gid.description, privacy: .public)")
        }
        guard let query = pendingSiriQuery else { return }
        guard !catalog.tracks.isEmpty else {
            Self.siriLog.error("Siri 请求「\(query, privacy: .public)」未执行：本地资料库为空")
            return
        }
        pendingSiriQuery = nil
        Task { @MainActor in
            await self.executeSiriIntent(query)
        }
    }

    /// Siri 意图的分类。
    private enum SiriControl: Sendable {
        case pause, resume, previous, next, toggleShuffle, toggleRepeat
    }

    /// 把语音请求解析为具体播放意图（中文语义优先，其次关键词）。
    private func parseSiriIntent(_ raw: String) -> SiriIntentKind {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = query.lowercased()
        if query.isEmpty { return .playMusic }
        // 以下关键词是「代理内部固定的语音/命令匹配令牌」（中文源语言），用于把用户/语音原文
        // 映射到意图，不属于用户可见 UI 文案，不随界面语言翻译——否则英文环境下 Siri 匹配会失效。
        // i18n:ignore - 以下为 Siri/语音命令内部匹配令牌（中文源语言），不随界面语言翻译
        if lower.contains("暂停") { return .control(.pause) }
        if lower.contains("继续") { return .control(.resume) }
        if lower.contains("上一首") || lower.contains("上首") { return .control(.previous) }
        if lower.contains("下一首") || lower.contains("下首") { return .control(.next) }
        if lower.contains("切换随机") || (lower.contains("随机") && lower.contains("播放")) { return .control(.toggleShuffle) }
        if lower.contains("切换循环") || (lower.contains("循环") && lower.contains("播放")) { return .control(.toggleRepeat) }
        if lower.contains("收藏") { return .playFavorites }
        if lower.contains("最近") || lower.contains("听过") { return .playRecent }
        if lower.contains("随机") { return .playRandom }
        if lower.contains("流派") || lower.contains("风格") {
            let name = Self.extractName(query, markers: ["播放", "流派", "风格", "的", "音乐", "歌"])
            return .playGenre(name.isEmpty ? query : name)
        }
        if lower.contains("歌单") {
            let name = Self.extractName(query, markers: ["播放", "歌单", "的", "音乐"])
            return .playPlaylist(name.isEmpty ? query : name)
        }
        if lower.contains("专辑") {
            let name = Self.extractName(query, markers: ["播放", "专辑", "的", "音乐"])
            return .playAlbum(name.isEmpty ? query : name)
        }
        if lower.contains("的歌") || lower.contains("的歌曲") || lower.contains("歌手") {
            let name = Self.extractName(query, markers: ["播放", "的歌曲", "的歌", "歌手", "音乐"])
            return .playArtist(name.isEmpty ? query : name)
        }
        return .playSong(query)
    }

    private enum SiriIntentKind: Sendable {
        case playMusic
        case control(SiriControl)
        case playFavorites
        case playRecent
        case playRandom
        case playGenre(String)
        case playPlaylist(String)
        case playAlbum(String)
        case playArtist(String)
        case playSong(String)
    }

    /// 从语音串里提取目标名称：去掉语气/类型词。
    private static func extractName(_ query: String, markers: [String]) -> String {
        var value = query
        for marker in markers where !marker.isEmpty {
            value = value.replacingOccurrences(of: marker, with: " ")
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 执行解析后的 Siri 意图。所有分支都落到同一个播放服务（AppModel），
    /// 控制中心 / 锁屏 / 迷你播放条自动同步。
    func executeSiriIntent(_ raw: String) async {
        // 自动选歌前刷新 dislike 镜像：Siri/快捷指令必须遵循 Hard Exclusion。
        await refreshDislikedState()
        switch parseSiriIntent(raw) {
        case .playMusic:
            if playbackState == .playing { return }
            if currentTrack.id.rawValue != "placeholder" {
                togglePlayback()
            } else if let first = queueStore.firstTrack ?? autoCandidate(catalog.tracks).first {
                selectAndPlay(first)
            }
        case let .control(action):
            switch action {
            case .pause: pausePlayback()
            case .resume: resumePlayback()
            case .previous: previous()
            case .next: next()
            case .toggleShuffle: setShuffle(!isShuffled)
            case .toggleRepeat: setRepeatMode(repeatMode.next)
            }
        case .playFavorites:
            let favorites = favoriteTracks
            if favorites.isEmpty {
                let list = catalog.tracks.filter(\.isFavorite)
                playTracks(list.isEmpty ? autoCandidate(catalog.tracks).prefix(20).map { $0 } : list)
            } else {
                playTracks(favorites)
            }
        case .playRecent:
            let recent = recentlyPlayedTracks
            if recent.isEmpty {
                // 没有最近播放记录时退到收藏 / 随机，避免 Siri 报失败；自动兜底排除 disliked。
                let favorites = favoriteTracks
                playTracks(favorites.isEmpty ? autoCandidate(catalog.tracks).prefix(20).map { $0 } : favorites)
            } else {
                playTracks(recent)
            }
        case .playRandom:
            // 整库随机统一取 24 首，与首页「随机音乐」和「收藏里随便听」的
            // 首页批次大小保持一致；自动发现仍排除 disliked。
            playTracks(autoCandidate(catalog.tracks).shuffled().prefix(24).map { $0 })
        case let .playGenre(name):
            let tracks = tracks(for: Genre(name: name, songCount: 0))
            if tracks.isEmpty {
                // 本地流派为空时按需从服务器拉取该流派歌曲。
                if let serverID = catalog.activeServerID,
                   let serverTracks = try? await connector.tracks(byGenre: name, serverID: serverID) {
                    playTracks(serverTracks)
                }
            } else {
                playTracks(tracks)
            }
        case let .playPlaylist(name):
            await playPlaylistNamed(name)
        case let .playAlbum(title):
            playAlbumTitled(title)
        case let .playArtist(name):
            playArtistNamed(name)
        case let .playSong(title):
            playSongMatching(title)
        }
    }

    /// 自动选歌候选：硬排除“不喜欢”（Siri 兜底 / 随机等自动发现路径专用；
    /// 用户明确指定歌曲/专辑/歌单/艺术家不经过这里）。
    private func autoCandidate(_ tracks: [Track]) -> [Track] {
        tracks.filter { !dislikedTrackIDs.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)) }
    }

    /// 快捷指令 / Siri 通用播放入口：把用户语音/快捷指令文本交给统一的意图引擎执行，
    /// 保证所有入口（页面、控制中心、锁屏、Siri、快捷指令）操作同一个播放服务。
    public func handlePlaybackCommand(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor in
            await self.executeSiriIntent(trimmed)
        }
    }

    /// 所有入口（页面、控制中心、Siri）最终都经过这里与 selectAndPlay，状态天然一致。
    public func playTracks(_ tracks: [Track]) {
        let orderedTracks = tracks
        guard !orderedTracks.isEmpty else { return }
        if orderedTracks.count > largeContextThreshold {
            let first = orderedTracks[0]
            selectAndPlay(first, reconcileQueue: false)
            let snapshot = orderedTracks
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await Task.detached(priority: .userInitiated) { () -> (PlaybackQueuePresentationStore.PreparedQueue, [Track]) in
                    let windowEnd = min(256, snapshot.count)
                    let window = Array(snapshot[0..<windowEnd])
                    let prepared = PlaybackQueuePresentationStore.prepare(
                        tracks: window,
                        selectedTrackID: GlobalID(serverID: window[0].serverID, remoteID: window[0].id.rawValue),
                        selectedLocalIndex: 0
                    )
                    return (prepared, snapshot)
                }.value
                guard self.queueIdentity(self.currentTrack) == self.queueIdentity(first) else { return }
                self.installLargeLogicalContext(result.1, currentIndex: 0, prepared: result.0)
                self.shufflePlayedEntryIDs.removeAll()
                self.shufflePlayedLogicalIDs.removeAll()
                self.schedulePlaybackSessionPersistence()
                self.schedulePreparedNext()
            }
            return
        }
        largeLogicalContext = nil
        largeLogicalWindowStart = nil
        largeLogicalNextIndex = nil
        queue = orderedTracks
        selectAndPlay(orderedTracks[0])
    }

    /// 播放名为 name 的歌单：本地 trackIDs 优先，必要时按需拉取歌单详情。
    private func playPlaylistNamed(_ name: String) async {
        guard let playlist = catalog.playlists.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
            ?? catalog.playlists.first(where: { $0.name.localizedCaseInsensitiveContains(name) })
        else {
            playSongMatching(name)
            return
        }
        // 优先使用已缓存的歌单详情，其次用 catalog 内解析，最后按需拉取。
        var ids = playlist.trackIDs
        if ids.isEmpty, let loaded = playlistTracks[playlistIdentity(playlist)] {
            ids = loaded.map(\.id)
        }
        if !ids.isEmpty {
            let tracks = ids.compactMap { id in catalog.tracks.first(where: { $0.id == id && $0.serverID == playlist.serverID }) }
            if !tracks.isEmpty { playTracks(tracks); return }
        }
        // 歌单详情尚未加载：拉取后播放。
        // fetchPlaylistTracks 已改为 throws：拉取失败按空处理（与下方两处调用一致），不打断自然语言播放。
        let revision = playlistSessionRevision
        guard let fetched = try? await connector.fetchPlaylistTracks(serverID: playlist.serverID, playlistID: playlist.id),
              playlistSessionIsCurrent(revision, serverID: playlist.serverID) else { return }
        playTracks(fetched)
    }

    /// 播放标题为 title 的专辑（该专辑全部曲目）。
    private func playAlbumTitled(_ title: String) {
        guard let album = catalog.albums.first(where: { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame })
            ?? catalog.albums.first(where: { $0.title.localizedCaseInsensitiveContains(title) })
        else {
            playSongMatching(title)
            return
        }
        let tracks = catalog.tracks.filter { $0.albumID == album.id }
        if !tracks.isEmpty {
            playTracks(tracks)
        } else {
            playSongMatching(title)
        }
    }

    /// 播放名为 name 的艺术家（该艺术家全部曲目）。
    private func playArtistNamed(_ name: String) {
        let tracks = catalog.tracks.filter {
            $0.artistName.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        if !tracks.isEmpty {
            playTracks(tracks)
        } else {
            let contains = catalog.tracks.filter { $0.artistName.localizedCaseInsensitiveContains(name) }
            if !contains.isEmpty {
                playTracks(contains)
            } else {
                playSongMatching(name)
            }
        }
    }

    /// 播放标题匹配的歌曲：精确 > 前缀 > 包含 > 歌手精确 > 歌手包含，取最接近的确定结果。
    private func playSongMatching(_ title: String) {
        let candidates = catalog.tracks
        if let exact = candidates.first(where: { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
            selectAndPlay(exact)
        } else if let prefix = candidates.first(where: { $0.title.lowercased().hasPrefix(title.lowercased()) }) {
            selectAndPlay(prefix)
        } else if let contains = candidates.first(where: { $0.title.localizedCaseInsensitiveContains(title) }) {
            selectAndPlay(contains)
        } else if let artistExact = candidates.first(where: { $0.artistName.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
            selectAndPlay(artistExact)
        } else if let artistContains = candidates.first(where: { $0.artistName.localizedCaseInsensitiveContains(title) }) {
            selectAndPlay(artistContains)
        } else {
            // 找不到明确匹配：不随意播放错误内容。
            return
        }
    }

    /// 当前曲目的封面数据（用于 Now Playing），未加载时为 nil。
    /// R01：按 currentTrack.serverID 取封面——播 A 浏览 B 时，Now Playing 必须拿 A
    /// 的封面（缓存键落在 A 命名空间），不能因为浏览服务器是 B 而串用 B 的同名封面。
    /// 已改为直接复用管线返回的原始 encodedData（JPEG/PNG），避免在双击热路径上
    /// 同步执行 NSImage → TIFF → PNG 的编解码；未命中则返回 nil，待
    /// artworkStore.onArtworkLoaded 异步补齐。
    private func currentArtworkData() -> Data? {
        guard let key = currentTrack.artworkKey else { return nil }
        return artworkStore.encodedData(remoteKey: key, serverID: currentTrack.serverID)
    }

    /// 切歌后同步 Now Playing 全量信息（含队列位置 / 总数，控制中心可显示）。
    private func syncNowPlayingTrack() {
        syncRemoteCommandCapabilities()
        let queueIndex = largeLogicalCurrentIndex ?? currentQueueIndex
        mediaIntegration.trackChanged(
            currentTrack,
            position: playbackPosition,
            isPlaying: playbackState == .playing,
            artworkData: currentArtworkData(),
            queueIndex: queueIndex,
            queueCount: largeLogicalContext?.count ?? queueStore.count,
            rate: playbackState == .playing ? playbackRate : 0,
            duration: effectivePlaybackDuration
        )
        // 灵动岛 / 锁屏实时活动与「正在播放」小组件（P1-4）。
        let content = liveActivityContent()
        Task { await liveActivityManager.updatePlayback(content, reason: .trackChanged) }
        updateHandoffActivity()
    }

    private func syncRemoteCommandCapabilities() {
        mediaIntegration.queueCapabilitiesChanged(canPrevious: canGoPrevious, canNext: canGoNext)
    }

    /// 构建 Live Activity 展示内容（不含凭据/地址/路径）。
    /// R01：serverID 必须是「当前播放歌曲」的服务器，而不是当前浏览服务器——
    /// 播放 A 的歌、浏览 B 时，锁屏控件点封面要能回到 A。
    private func liveActivityContent() -> PlaybackActivityAttributes.ContentState {
        PlaybackActivityAttributes.ContentState(
            title: currentTrack.id.rawValue == "placeholder" ? "" : currentTrack.title,
            artist: currentTrack.artistName,
            album: currentTrack.albumTitle,
            artworkKey: currentTrack.artworkKey,
            serverID: currentTrack.serverID.rawValue,
            trackID: currentTrack.id.rawValue,
            duration: effectivePlaybackDuration,
            position: playbackPosition,
            isPlaying: playbackState == .playing
        )
    }

    /// 更新实时活动为当前状态（暂停/继续/停止时显式刷新）。
    private func syncLiveActivity() {
        if playbackState == .idle {
            Task { await liveActivityManager.endPlayback() }
        } else if case .failed = playbackState {
            Task { await liveActivityManager.endPlayback() }
        } else {
            let content = liveActivityContent()
            Task { await liveActivityManager.updatePlayback(content, reason: .playbackStateChanged) }
        }
    }

    /// 更新 Handoff 活动：把当前播放接力到其他设备（不自动出声，由接收端用户点击播放）。
    /// R01：serverID 记录「当前播放歌曲」的服务器，接收端据此在对应服务器曲库中恢复。
    private func updateHandoffActivity() {
        guard currentTrack.id.rawValue != "placeholder",
              let activity = handoffActivity
        else { return }
        activity.title = "\(currentTrack.title) · \(currentTrack.artistName)"
        activity.userInfo = [
            "serverID": currentTrack.serverID.rawValue,
            "currentTrackID": currentTrack.id.rawValue,
            "queueTrackIDs": queueStore.persistenceTrackIDs,
            "queueGlobalIDs": logicalQueueTracks.map { $0.globalID.description },
            "currentGlobalID": currentTrack.globalID.description,
            "position": playbackPosition,
            // R05：记录当前队列项下标，接收端恢复重复歌曲时不丢失 occurrence。
            "currentQueueIndex": queueStore.currentIndex as Any,
        ]
        activity.becomeCurrent()
    }

    /// 处理来自其他设备的 Handoff 活动：恢复歌曲 / 队列 / 进度（不自动播放）。
    public func handleHandoffActivity(_ activity: NSUserActivity) {
        guard activity.activityType == Self.handoffActivityType,
              let info = activity.userInfo,
              let serverIDRaw = info["serverID"] as? String,
              canUseSource(ServerID(rawValue: serverIDRaw))
        else { return }
        let trackByID = Dictionary(uniqueKeysWithValues: catalog.tracks.map { ($0.globalID.description, $0) })
        let source = ServerID(rawValue: serverIDRaw)
        let ids = info["queueGlobalIDs"] as? [String] ?? (info["queueTrackIDs"] as? [String] ?? []).map {
            GlobalID(serverID: source, remoteID: $0).description
        }
        let selected = info["currentGlobalID"] as? String ?? (info["currentTrackID"] as? String).map {
            GlobalID(serverID: source, remoteID: $0).description
        }
        var restoredQueue: [Track] = []
        // R05：Handoff 队列不去重——源设备 [A, B, A] 跨设备后必须仍是 [A, B, A]，
        // 重复歌曲是队列的合法状态（每次都是独立队列项）。
        // 同时做 source-index → restored-index 映射：接收端曲库可能缺失源队列中
        // 的某些项目（服务器删除/未同步），跳过后下标错位——用映射后的下标定位当前项。
        let handoffIndex = info["currentQueueIndex"] as? Int
        var restoredCurrentIndex: Int?
        for (originalIndex, id) in ids.enumerated() {
            guard let track = trackByID[id] else { continue }
            if originalIndex == handoffIndex { restoredCurrentIndex = restoredQueue.count }
            restoredQueue.append(track)
        }
        guard !restoredQueue.isEmpty else { return }
        queue = restoredQueue
        // R05：优先用「映射后的」下标定位队列项（重复歌曲 [A,B,A] 恢复后仍指
        // 第二个 A，缺失项目导致的下标错位也被修正）；无下标或越界时回退按
        // currentTrackID 匹配第一个。
        if let restoredCurrentIndex,
           queueStore.entries.indices.contains(restoredCurrentIndex) {
            let entry = queueStore.entries[restoredCurrentIndex]
            _ = queueStore.play(entryID: entry.id)
            currentTrack = entry.track
        } else if let selected, let current = trackByID[selected] {
            if !queue.contains(where: { queueIdentity($0) == queueIdentity(current) }) { queue.insert(current, at: 0) }
            currentTrack = current
        } else {
            currentTrack = restoredQueue[0]
        }
        let position = (info["position"] as? Double) ?? 0
        // 不按 metadata 时长截断保存位置：metadata 可能比真实音频短，
        // 截断会把“已听到 243s”的会话退回 240s。真实时长由引擎解析后校正。
        playbackPosition = max(position, 0)
        playbackState = .idle
        loadLyricsIfNeeded(for: currentTrack)
        schedulePlaybackSessionPersistence()
    }

    public var currentLyrics: LyricsDocument? { lyrics(for: currentTrack) }

    public func lyrics(for track: Track) -> LyricsDocument? {
        loadedLyrics[track.globalID] ?? (track.serverID == LocalCatalogOverlay.localServerID
            ? LocalCatalogOverlay.snapshot().lyrics[track.id] : nil)
    }

    /// 确保当前曲目歌词已按需加载（播放器/歌词面板打开时调用）。
    public func ensureLyricsLoadedForCurrentTrack() {
        loadLyricsIfNeeded(for: currentTrack)
    }

    /// 读取指定歌曲的歌词，供信息面板等非当前播放曲目使用；结果只属于传入的 GlobalID。
    /// R04：网络/认证/解析失败绝不写入「无歌词」负缓存——只有服务器明确确认无歌词
    /// 才标记 unavailable，避免 Wi-Fi 抖动一次就永久不再请求歌词。
    public func loadLyrics(for track: Track) async -> LyricsDocument? {
        let globalID = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        if let lyrics = lyrics(for: track) { return lyrics }
        if lyricsUnavailable.contains(globalID) { return nil }
        if let task = lyricsLoadTasks[globalID] {
            switch await task.value {
            case let .loaded(lyrics): return lyrics
            case .notFound, .failed: return nil
            }
        }

        lyricsInFlight.insert(globalID)
        let task = Task<LyricsLoadOutcome, Never> { [connector, lyricsCache] in
            if let cached = await lyricsCache.document(forServer: track.serverID, trackID: track.id) {
                return .loaded(cached)
            }
            if await lyricsCache.isKnownMissing(serverID: track.serverID, trackID: track.id) {
                return .notFound
            }
            // R01：歌词按 track.serverID 路由（fetchLyrics 内部用 clients[track.serverID]），
            // 与当前浏览服务器无关——播放 A 的歌、切到 B 浏览时，A 的歌词照常加载。
            // 磁盘缓存键也按 track.serverID 隔离，旧任务不会污染新服务器的键。
            // R04：用 throwing fetchLyrics 区分「失败」与「服务器无歌词」。
            let document: LyricsDocument?
            do {
                document = try await connector.fetchLyrics(for: track)
            } catch is CancellationError {
                return .failed
            } catch {
                AuralisLog.network.error("歌词拉取失败（不写负缓存）: \(error.localizedDescription)")
                return .failed
            }
            if let document {
                await lyricsCache.store(document, forServer: track.serverID, trackID: track.id)
                return .loaded(document)
            } else {
                // 只有这里（服务器明确返回无歌词）才写负缓存。
                await lyricsCache.markMissing(serverID: track.serverID, trackID: track.id)
                return .notFound
            }
        }
        lyricsLoadTasks[globalID] = task
        let outcome = await task.value
        lyricsLoadTasks[globalID] = nil
        lyricsInFlight.remove(globalID)

        switch outcome {
        case let .loaded(document):
            // catalog 当前仅展示活动服务器；切服后的旧任务不能回写到新服务器的 TrackID 键。
            if catalog.isServerEnabled(track.serverID) {
                loadedLyrics[globalID] = document
                catalogRevision &+= 1
            }
            return document
        case .notFound:
            lyricsUnavailable.insert(globalID)
            Task.detached(priority: .utility) { [musicEnrichment] in
                _ = await musicEnrichment.prefetchForMissingLyrics(track: track)
            }
            return nil
        case .failed:
            // 失败不写 unavailable：保留「未知」状态，下次调用会重新请求。
            return nil
        }
    }

    /// Agent 歌词状态查询：区分“有歌词 / 已确认无歌词 / 尚未确认”，
    /// 不把“还没查”误报成“没有歌词”。
    func lyricsAvailability(for globalID: GlobalID) -> AgentLyricsState {
        if loadedLyrics[globalID] != nil || (globalID.serverID == LocalCatalogOverlay.localServerID
            && LocalCatalogOverlay.snapshot().lyrics[TrackID(rawValue: globalID.remoteID)] != nil) { return .available }
        if lyricsUnavailable.contains(globalID) { return .unavailable }
        return .unknown
    }

    /// 唯一时长事实源：优先引擎解析出的真实 item 时长；否则 metadata 时长。
    /// 两种情况下都保证分母不小于真实 position：
    /// - 真实时长已解析：返回 max(actualDuration, position)；
    /// - 真实时长尚未解析而 position 已超过 metadata（metadata 偏短的真实播放）：
    ///   动态扩容为 position + 1，进度条比例 < 1，不会“提前到头”；
    /// - metadata 缺失（0/未知）时以当前位置兜底并留 1 秒余量。
    public var effectivePlaybackDuration: TimeInterval {
        if let actualDuration, actualDuration.isFinite, actualDuration > 0 {
            return max(actualDuration, playbackPosition)
        }
        let metadata = max(currentTrack.duration, 0)
        if playbackPosition > metadata {
            return playbackPosition + 1
        }
        return metadata
    }

    /// 0...1 playback progress of the current track。
    public var playbackProgress: Double {
        get {
            let duration = effectivePlaybackDuration
            guard duration > 0 else { return 0 }
            return min(max(playbackPosition / duration, 0), 1)
        }
        set { seek(toProgress: newValue) }
    }

    /// 物理队列中是否存在相邻的下一首（不包含 shuffle / repeat 语义）。
    public var hasNext: Bool {
        if let logical = largeLogicalContext, let lIdx = largeLogicalCurrentIndex {
            return lIdx + 1 < logical.count
        }
        guard let index = currentQueueIndex else { return false }
        return queueStore.track(at: index + 1) != nil
    }

    /// 用户当前是否可以执行“下一首”动作。
    /// 除物理相邻项外，shuffle 模式下 next() 会从队列随机选一首非当前曲目，
    /// 列表循环到队尾也能绕回第一首——这些都必须反映在 capability 里。
    public var canGoNext: Bool {
        guard hasCurrentTrack else { return false }
        if isShuffled {
            // 随机模式下以“本轮随机候选池”为准（物理相邻项不代表随机可继续）：
            // 随机 + 不循环：本轮随机已播完则不能再“下一首”；
            // 随机 + 列表循环：可以继续随机。
            let total = largeLogicalContext?.count ?? queueStore.count
            guard total > 1 else { return false }
            if repeatMode == .off, shuffleRemainingPool.isEmpty { return false }
            return true
        }
        if hasNext { return true }
        let total = largeLogicalContext?.count ?? queueStore.count
        if repeatMode == .all && total > 1 { return true }
        return false
    }

    /// 随机模式下尚未在本轮播放过的候选池（排除当前队列项与已随机播放过的队列项）。
    /// R05：按 entry UUID 判定——重复歌曲 A₁ 播过后 A₂ 仍是候选。
    /// 大上下文窗口化时，候选池基于 logicalContext（避免仅在 256 窗口内随机）。
    private var shuffleRemainingPool: [Track] {
        if let logical = largeLogicalContext {
            let currentIndex = largeLogicalCurrentIndex
            return logical.enumerated()
                .filter { index, _ in
                    index != currentIndex && !shufflePlayedLogicalIDs.contains(index)
                }
                .map(\.element)
        }
        let currentEntryID = queueStore.currentEntryID
        return queueStore.entries
            .filter { $0.id != currentEntryID && !shufflePlayedEntryIDs.contains($0.id) }
            .map(\.track)
    }

    /// 物理队列中是否存在相邻的上一首（不包含 repeat 语义）。
    public var hasPrevious: Bool {
        if largeLogicalContext != nil, let lIdx = largeLogicalCurrentIndex {
            return lIdx > 0
        }
        guard let index = currentQueueIndex else { return false }
        return queueStore.track(at: index - 1) != nil
    }

    /// 用户当前是否可以执行“上一首”动作：只要有正在播放的曲目，
    /// previous() 要么回本曲开头、要么去物理上一首、要么列表循环绕回队尾，总是可执行。
    public var canGoPrevious: Bool {
        hasCurrentTrack
    }

    /// 播放一组曲目（用于 macOS 表格「播放全部」等）。
    /// 大队列（>500）自动窗口化，仅物化前 256。
    public func playQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if tracks.count > largeContextThreshold {
            let first = tracks[0]
            selectAndPlay(first, reconcileQueue: false)
            let snapshot = tracks
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await Task.detached(priority: .userInitiated) { () -> (PlaybackQueuePresentationStore.PreparedQueue, [Track]) in
                    let windowEnd = min(256, snapshot.count)
                    let window = Array(snapshot[0..<windowEnd])
                    let prepared = PlaybackQueuePresentationStore.prepare(
                        tracks: window,
                        selectedTrackID: GlobalID(serverID: window[0].serverID, remoteID: window[0].id.rawValue),
                        selectedLocalIndex: 0
                    )
                    return (prepared, snapshot)
                }.value
                guard self.queueIdentity(self.currentTrack) == self.queueIdentity(first) else { return }
                self.installLargeLogicalContext(result.1, currentIndex: 0, prepared: result.0)
                self.shufflePlayedEntryIDs.removeAll()
                self.shufflePlayedLogicalIDs.removeAll()
                self.schedulePlaybackSessionPersistence()
                self.schedulePreparedNext()
            }
            return
        }
        largeLogicalContext = nil
        largeLogicalWindowStart = nil
        largeLogicalNextIndex = nil
        queue = tracks
        selectAndPlay(tracks[0])
    }

    /// 在指定上下文内播放某一首歌曲（macOS 表格双击等）。
    /// 原则：**当前歌曲立即播放**优先于「建立完整播放上下文」——
    /// 大 context（如全库 10000 首）先去重/准备放后台，不再同步阻塞双击事件；
    /// 后台准备完成后校验当前歌曲未变，再替换播放队列。
    /// 大上下文（>500）自动进入窗口化：仅物化 256 首，剩余按需后台追加，避免一次创建 10000 QueueEntry。
    public func playTrack(_ track: Track, in context: [Track]) {
        // 每次新的“在某个上下文中播放”都拥有独立 generation。
        // 后台完整队列准备只能回写到创建它的那一轮上下文。
        contextPreparationGeneration &+= 1
        let preparationGeneration = contextPreparationGeneration

        if context.isEmpty {
            selectAndPlay(track)
            largeLogicalContext = nil
            largeLogicalWindowStart = nil
            largeLogicalNextIndex = nil
            return
        }
        let expectedID = queueIdentity(track)
        AuralisLog.playback.debug("PLAY_REQUEST_RECEIVED contextCount=\(context.count, privacy: .public)")
        // 1) 第一优先级：立即开始播放当前歌曲（UI 立即切换，engine 不等待大队列）。
        #if DEBUG
        let selectStarted = ContinuousClock.now
        #endif
        selectAndPlay(track, reconcileQueue: false)
        #if DEBUG
        let selectMs = durationMs(selectStarted.duration(to: .now))
        AuralisLog.playback.debug("PLAY_SELECT_DISPATCHED id=\(expectedID.description, privacy: .public) duration_ms=\(selectMs, privacy: .public)")
        #endif
        // 大上下文（例如上万首资料库）先同步安装一个极小的“可操作窗口”，
        // 保证用户打开播放页后立刻点“下一首”就能切歌；后台再准备 256 首标准窗口。
        if context.count > largeContextThreshold {
            let contextSnapshot = context
            let selectedIndex = contextSnapshot.firstIndex {
                GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue) == expectedID
            } ?? 0
            let provisionalEnd = min(selectedIndex + 8, contextSnapshot.count)
            let provisionalWindow = Array(contextSnapshot[selectedIndex..<provisionalEnd])
            let provisionalPrepared = PlaybackQueuePresentationStore.prepare(
                tracks: provisionalWindow,
                selectedTrackID: expectedID,
                selectedLocalIndex: 0
            )
            installLargeLogicalContext(
                contextSnapshot,
                currentIndex: selectedIndex,
                prepared: provisionalPrepared,
                preparedWindowStart: selectedIndex
            )
            // 新上下文 = 新一轮随机语义。deferred selectAndPlay 当时没有 entry，
            // 因此必须在窗口安装后补记当前 occurrence。
            shufflePlayedEntryIDs.removeAll()
            shufflePlayedLogicalIDs.removeAll()
            if isShuffled {
                shufflePlayedLogicalIDs.insert(selectedIndex)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let prepareStarted = ContinuousClock.now
                let result = await Task.detached(priority: .userInitiated) { () -> (PlaybackQueuePresentationStore.PreparedQueue, [Track], Int, Int) in
                    let start = selectedIndex
                    let end = min(start + 256, contextSnapshot.count)
                    let window = Array(contextSnapshot[start..<end])
                    let prepared = PlaybackQueuePresentationStore.prepare(
                        tracks: window,
                        selectedTrackID: expectedID,
                        selectedLocalIndex: 0
                    )
                    return (prepared, contextSnapshot, start, end)
                }.value
                let prepareMs = self.durationMs(prepareStarted.duration(to: .now))
                AuralisLog.playback.debug("LARGE_WINDOW_PREPARED logicalCount=\(result.1.count, privacy: .public) windowCount=\(result.0.entries.count, privacy: .public) duration_ms=\(prepareMs, privacy: .public)")
                // 如果开始了新的上下文、或用户已经编辑过逻辑队列，旧 snapshot
                // 绝不能再覆盖；若只是点了“下一首”，当前曲目变化也保留即时窗口。
                guard self.contextPreparationGeneration == preparationGeneration,
                      self.queueIdentity(self.currentTrack) == expectedID
                else { return }
                let installStarted = ContinuousClock.now
                self.installLargeLogicalContext(
                    result.1,
                    currentIndex: result.2,
                    prepared: result.0,
                    preparedWindowStart: result.2
                )
                let installMs = self.durationMs(installStarted.duration(to: .now))
                AuralisLog.playback.debug("LARGE_WINDOW_INSTALL_FINISHED windowCount=\(result.0.entries.count, privacy: .public) logicalNext=\(result.3, privacy: .public) duration_ms=\(installMs, privacy: .public)")
                self.schedulePlaybackSessionPersistence()
                self.schedulePreparedNext()
            }
            return
        }

        // 2) 很小的上下文直接同步安装，成本有限；中等上下文不再在 MainActor
        // 一次性创建几百个 QueueEntry。先装一个 24 首 provisional window，
        // 让当前曲目 / 上一首 / 下一首立即可用，再在 detached 线程准备完整队列。
        if context.count <= synchronousContextThreshold {
            largeLogicalContext = nil
            largeLogicalWindowStart = nil
            largeLogicalNextIndex = nil
            let prepared = PlaybackQueuePresentationStore.prepare(
                tracks: context,
                selectedTrackID: expectedID
            )
            queueStore.installPreparedQueue(prepared)
            shufflePlayedEntryIDs.removeAll()
            shufflePlayedLogicalIDs.removeAll()
            if isShuffled, let entryID = queueStore.currentEntryID {
                shufflePlayedEntryIDs.insert(entryID)
            }
            syncRemoteCommandCapabilities()
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
            return
        }

        let contextSnapshot = context
        let selectedIndex = contextSnapshot.firstIndex {
            GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue) == expectedID
        } ?? 0
        let maximumStart = max(contextSnapshot.count - provisionalContextWindow, 0)
        let provisionalStart = min(max(selectedIndex - 4, 0), maximumStart)
        let provisionalEnd = min(
            provisionalStart + provisionalContextWindow,
            contextSnapshot.count
        )
        let provisionalTracks = Array(
            contextSnapshot[provisionalStart..<provisionalEnd]
        )
        let provisionalPrepared = PlaybackQueuePresentationStore.prepare(
            tracks: provisionalTracks,
            selectedTrackID: expectedID,
            selectedLocalIndex: selectedIndex - provisionalStart
        )
        installLargeLogicalContext(
            contextSnapshot,
            currentIndex: selectedIndex,
            prepared: provisionalPrepared,
            preparedWindowStart: provisionalStart
        )
        shufflePlayedEntryIDs.removeAll()
        shufflePlayedLogicalIDs.removeAll()
        if isShuffled {
            shufflePlayedLogicalIDs.insert(selectedIndex)
        }
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
        schedulePreparedNext()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let prepared = await Task.detached(priority: .userInitiated) {
                PlaybackQueuePresentationStore.prepare(
                    tracks: contextSnapshot,
                    selectedTrackID: expectedID,
                    selectedLocalIndex: selectedIndex
                )
            }.value

            // 新的 playTrack / 显式 queue replacement 已经发生时，禁止旧结果覆盖。
            guard self.contextPreparationGeneration == preparationGeneration,
                  self.largeLogicalContext != nil
            else { return }

            // provisional 阶段用户可能已经点过“下一首”甚至随机跳转。
            // 以当前 logical occurrence 重定向完整 prepared queue，而不是退回最初曲目。
            guard let logicalIndex = self.largeLogicalCurrentIndex,
                  contextSnapshot.indices.contains(logicalIndex),
                  self.queueIdentity(self.currentTrack)
                    == self.queueIdentity(contextSnapshot[logicalIndex]),
                  prepared.entries.indices.contains(logicalIndex)
            else { return }

            let retargeted = PlaybackQueuePresentationStore.PreparedQueue(
                entries: prepared.entries,
                currentIndex: logicalIndex,
                currentEntryID: prepared.entries[logicalIndex].id,
                persistenceTrackIDs: prepared.persistenceTrackIDs,
                indexByEntryID: prepared.indexByEntryID,
                firstIndexByGlobalID: prepared.firstIndexByGlobalID
            )
            // The provisional queue tracks shuffle history by logical occurrence.
            // Translate it before replacing the window with fresh entry UUIDs.
            self.shufflePlayedEntryIDs = Set(self.shufflePlayedLogicalIDs.compactMap { index in
                prepared.entries.indices.contains(index) ? prepared.entries[index].id : nil
            })
            self.shufflePlayedLogicalIDs.removeAll()
            self.largeLogicalContext = nil
            self.largeLogicalWindowStart = nil
            self.largeLogicalNextIndex = nil
            self.queueStore.installPreparedQueue(retargeted)
            self.syncRemoteCommandCapabilities()
            self.schedulePlaybackSessionPersistence()
            self.schedulePreparedNext()
        }
    }

    /// 在用户明确选择的集合内随机播放（最近播放 / 最近添加 / 收藏等页面）。
    /// 只随机传入的集合，绝不回退到整库 discovery playRandom()。
    public func playShuffledQueue(_ tracks: [Track]) {
        playQueue(Array(tracks.shuffled()))
    }

    /// 随机播放指定数量的歌曲。整库随机属于自动发现：必须排除“不喜欢”的歌曲。
    /// 返回真正加入队列的数量，供 Agent 只在播放器已收到歌曲时报告成功。
    @discardableResult
    public func playRandom(limit: Int = 24) -> Int {
        let candidates = catalog.tracks.filter { !isDisliked($0) }
        let tracks = Array(candidates.shuffled().prefix(max(1, limit)))
        guard !tracks.isEmpty else { return 0 }
        queue = tracks
        selectAndPlay(tracks[0])
        return tracks.count
    }

    /// GlobalID → 内存 catalog 中 Track 的统一解析：必须同时匹配 serverID 与 remoteID。
    /// 禁止 API 声明 GlobalID、内部却只按 remoteID（TrackID）查找导致跨服务器误匹配。
    public func track(for globalID: GlobalID) -> Track? {
        libraryStore.track(for: globalID)
    }

    private func queueIdentity(_ track: Track) -> GlobalID {
        GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
    }

    /// ContinuousClock 耗时 → 毫秒（Double）。日志统一 `duration_ms=` 而非秒。
    private func durationMs(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1_000_000_000_000_000
    }

    /// 把歌曲加入队列末尾（macOS 表格右键 / 双击等）。
    /// R05：允许同一首歌加入多次（每次独立队列项）。
    public func addToQueue(globalID: GlobalID) {
        guard let track = track(for: globalID) else { return }
        if largeLogicalContext != nil {
            _ = mutateLargeLogicalQueue { items, _ in
                let nextToken = (items.map(\.token).max() ?? -1) + 1
                items.append((token: nextToken, track: track))
            }
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
            return
        }
        queueStore.append([track], currentTrackID: queueIdentity(currentTrack))
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
        schedulePreparedNext()
    }

    /// R05：追加单曲到队尾——queueStore.append 直调，**不重建 entry UUID**。
    /// 队列 [A, B, A, C] 当前播第二个 A 时，Agent/UI 追加 D，currentEntryID
    /// 不会被 queue setter 的 firstIndex 匹配漂回第一个 A；下一首仍是 C。
    public func appendToQueue(_ track: Track) {
        if largeLogicalContext != nil {
            _ = mutateLargeLogicalQueue { items, _ in
                let nextToken = (items.map(\.token).max() ?? -1) + 1
                items.append((token: nextToken, track: track))
            }
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
            return
        }
        queueStore.append([track], currentTrackID: queueIdentity(currentTrack))
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
        schedulePreparedNext()
    }

    /// 下一首播放：插入到当前歌曲之后（新队列项；重复歌曲不被移除）。
    public func playNext(globalID: GlobalID) {
        guard let track = track(for: globalID) else { return }
        _ = playNext(tracks: [track])
    }

    /// 原子批量下一首：一次修改逻辑队列、一次重建/安装窗口、一次持久化与预加载调度。
    /// 插入数组保持输入顺序，重复 Track 仍然创建独立 occurrence，且不改变当前 entry。
    @discardableResult
    public func playNext(tracks: [Track]) -> Bool {
        guard !tracks.isEmpty else { return false }
        if largeLogicalContext != nil {
            let didMutate = mutateLargeLogicalQueue { items, currentToken in
                guard let currentIndex = items.firstIndex(where: { $0.token == currentToken }) else { return }
                let nextToken = (items.map(\.token).max() ?? -1) + 1
                let inserted = tracks.enumerated().map { offset, track in
                    (token: nextToken + offset, track: track)
                }
                items.insert(contentsOf: inserted, at: currentIndex + 1)
            }
            guard didMutate else { return false }
            schedulePlaybackSessionPersistence()
            schedulePreparedNext()
            return true
        }

        queueStore.playNext(tracks, currentTrackID: queueIdentity(currentTrack))
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
        schedulePreparedNext()
        return true
    }

    public func selectAndPlay(_ track: Track) {
        selectAndPlay(track, reconcileQueue: true)
    }

    private func selectAndPlay(_ track: Track, reconcileQueue: Bool) {
        guard ToolExecutionContext.permitsMutationCommit else { return }
        invalidatePlaybackIntent()
        CrashLog.shared.log("selectAndPlay 开始: \(track.title) (id=\(track.id.rawValue))")
        cancelCurrentHapticsIdentityUpgrade()
        hapticsToggleTask?.cancel()
        hapticsToggleTask = nil
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil
        preparedNextHapticsRefreshTask?.cancel()
        preparedNextHapticsRefreshTask = nil
        audioPreparationGeneration &+= 1
        prepareNextTask?.cancel()
        prepareNextTask = nil
        preparingNextHapticsCandidateIdentity = nil
        preparingNextHapticsConfigurationRevision = nil
        preparingNextHapticsTaskID = nil
        hapticsPreferenceRevision &+= 1
        currentHapticsContext = nil
        currentMusicHapticsEnabled = false
        musicHaptics.finishPartial(reason: .trackSwitch)
        if let prepared = preparedMusicHapticsPreparation {
            musicHaptics.discardPreparedAnalysis(prepared)
        }
        preparedMusicHapticsPreparation = nil
        // A cancelled preparation task must not leave a plan for the old
        // track waiting in the engine's pre-play slot.
        if let avEngine = engine as? AVFoundationPlaybackEngine {
            avEngine.setMusicHapticsPlaybackPreparation(nil)
        }
        // Do not leave the previous recording's ISRC attached while the new
        // track is still resolving its trusted LocalCatalog metadata.
        mediaIntegration.setInternationalStandardRecordingCode(nil)
        actualDuration = nil
        streamRetryAttempts.removeValue(forKey: queueIdentity(track))
        playbackHistoryStore.resetSelection()
        if reconcileQueue {
            currentTrack = track
        } else {
            // 上下文播放的 deferred 路径：新队列即将后台构建并整体安装，
            // 不在此扫描旧队列的 10000 首定位/插入，避免双击的 O(N) 热路径。
            setCurrentTrackWithoutQueueUpdate(track)
        }
        // 随机模式下记录“本轮已播放”：保证随机 + 不循环时每首只播一次，播完即停。
        // R05：按队列项 UUID 记录——重复歌曲是两个独立 occurrence，播过 A₁ 不误伤 A₂。
        // deferred 路径下当前 entry 尚未安装，暂缓记录。
        if reconcileQueue, isShuffled, let entryID = queueStore.currentEntryID {
            shufflePlayedEntryIDs.insert(entryID)
        }
        playbackPosition = 0
        if reconcileQueue {
            // 当前歌曲立即落进队列（避免旧逻辑的 queue getter 完整 map + contains）。
            // deferred 路径下新队列即将整体安装，不扫描/插入旧队列。
            let trackGID = queueIdentity(track)
            if !queueStore.contains(globalID: trackGID) {
                queueStore.insertAtFront(track, currentTrackID: trackGID)
            }
        }
        // 播放时自动缓存：当前歌曲的歌词 + 专辑封面（loadArtwork 在 UI 请求时落盘），
        // 并预缓存队列接下来几首的封面缩略图与歌词（写磁盘，不占内存）。
        loadLyricsIfNeeded(for: track)
        scheduleCurrentMusicHapticsEffectiveState(
            for: track,
            revision: hapticsPreferenceRevision
        )

        // ── 关键安全守卫 ──
        // 手势回调可能在 com.apple.uikit.eventdispatch 队列上执行。
        // AVPlayer / MPNowPlayingInfoCenter 等框架断言必须在主线程运行，
        // 因此后续媒体操作通过 Task { @MainActor in } 显式跳回主线程
        // （历史注释中的 DispatchQueue.main.async 现已由 Task @MainActor 替代）。
        //
        // 快速切歌时取消之前的播放任务，避免多个 engine.play() 并发导致竞态条件和卡死。
        playbackTask?.cancel()
        CrashLog.shared.log("取消之前的播放任务，创建新任务")
        let selectionGeneration = playbackIntentGeneration
        playbackTask = Task { @MainActor in
            defer {
                if self.playbackIntentGeneration == selectionGeneration {
                    self.settledSelectionGeneration = selectionGeneration
                    self.playbackIntentUpdates.send()
                }
            }
            // 先立即同步控制中心 / 锁屏 / 灵动岛：即使歌曲还在缓冲，也先显示歌曲信息，
            // 避免「播放了但控制中心看不到」。播放成功后再刷新进度。
            self.syncNowPlayingTrack()

            // 已下载文件 → 现有 URL → 按需刷新，所有播放入口共用同一解析规则。
            guard var playable = await self.resolvePlayableTrack(track) else {
                guard !Task.isCancelled, ToolExecutionContext.permitsMutationCommit else { return }
                self.playbackError = .engineFailure(String(localized: "无法取得可播放地址", bundle: .module))
                self.playbackState = .failed(.engineFailure(String(localized: "无法取得可播放地址", bundle: .module)))
                self.syncProgressTimer()
                return
            }
            var hapticsPreparation: MusicHapticsPlaybackPreparation?
            let hapticsPreparationRevision = self.hapticsPreferenceRevision
            guard !Task.isCancelled,
                  self.queueIdentity(self.currentTrack) == self.queueIdentity(track) else { return }
            do {
                // Resolve the one Haptics plan before AVPlayerItem insertion.
                // Remote lookahead owns an independent sidecar, while its
                // realtime fallback must be attached before player.play() so
                // a decoder failure never requires a hot AVAudioMix insert.
                // The sidecar decoder itself starts only after audio is live;
                // only lightweight plan/identity resolution is on this gate.
                hapticsPreparation = try await self.playWithMusicHaptics(
                    track: playable,
                    favorite: playable.isFavorite,
                    duration: max(playable.duration, track.duration)
                )
                self.playbackError = nil
                CrashLog.shared.log("engine.play 成功")
            } catch is CancellationError {
                // 被新的切歌取消，忽略
                CrashLog.shared.log("播放任务被取消 (CancellationError)")
                return
            } catch {
                // 自动兜底：本地记录的流地址缺失/失效时，先自动从服务器刷新流地址重播一次，
                // 仍失败再用服务器最新曲目（getSong + 补流地址）在线流播一次；
                // 都失败才弹出提示。避免「Agent 播放 → 弹『需要重试』→ 手动点重试才正常」。
                CrashLog.shared.log("engine.play 失败，尝试自动兜底: \(error)")
                var finalError: Error = error
                var autoSucceeded = false

                // 尝试 1：刷新流地址后重播。
                if self.catalog.activeServerID != nil,
                   let freshURL = await self.connector.refreshStreamURL(
                    serverID: track.serverID,
                    trackID: track.id,
                    forceEndpointResolution: true
                   ) {
                    playable.streamURL = freshURL
                    do {
                        hapticsPreparation = try await self.playWithMusicHaptics(
                            track: playable,
                            favorite: playable.isFavorite,
                            duration: max(playable.duration, track.duration)
                        )
                        self.playbackError = nil
                        CrashLog.shared.log("自动刷新流地址后播放成功")
                        autoSucceeded = true
                    } catch is CancellationError {
                        return
                    } catch {
                        finalError = error
                        CrashLog.shared.log("自动刷新流地址后仍失败: \(error)")
                    }
                }

                // 尝试 2：直接取服务器最新曲目（含新流地址）在线流播。
                if !autoSucceeded, self.catalog.activeServerID != nil,
                   let fresh = try? await self.connector.serverTrack(serverID: track.serverID, trackID: track.id) {
                    do {
                        hapticsPreparation = try await self.playWithMusicHaptics(
                            track: fresh,
                            favorite: fresh.isFavorite,
                            duration: max(fresh.duration, track.duration)
                        )
                        self.playbackError = nil
                        CrashLog.shared.log("服务器在线曲目兜底播放成功")
                        autoSucceeded = true
                    } catch is CancellationError {
                        return
                    } catch {
                        finalError = error
                        CrashLog.shared.log("服务器在线曲目兜底仍失败: \(error)")
                    }
                }

                if !autoSucceeded {
                    self.playbackError = finalError as? PlaybackError
                    switch finalError as? PlaybackError {
                    case .networkUnavailable: self.lastStopReason = .networkInterrupted
                    case .unsupportedFormat: self.lastStopReason = .decodeFailed
                    case .authorizationFailed:
                        self.lastStopReason = .serverDisconnected
                        self.serverAuthenticationFailed = true
                    case .engineFailure: self.lastStopReason = .streamExpired
                    case nil: self.lastStopReason = .unknown
                    }
                }
            }
            self.playbackState = await self.engine.state()
            CrashLog.shared.log("播放状态: \(String(describing: self.playbackState))")
            self.syncProgressTimer()
            self.syncNowPlayingTrack()
            if self.playbackState == .playing
                || self.playbackState == .buffering
                || self.playbackState == .paused {
                let authoritativePosition = await self.engine.currentPosition() ?? self.playbackPosition
                self.playbackPosition = max(0, authoritativePosition)
                if let hapticsPreparation,
                   self.hapticsPreferenceRevision == hapticsPreparationRevision,
                   self.queueIdentity(self.currentTrack) == self.queueIdentity(track) {
                    self.musicHaptics.activate(
                        hapticsPreparation,
                        position: self.playbackPosition,
                        rate: Double(self.playbackRate),
                        isPlaying: self.playbackState == .playing
                    )
                    self.scheduleLateCurrentMusicHapticsIdentityUpgrade(
                        for: track,
                        fallbackPreparation: hapticsPreparation,
                        revision: hapticsPreparationRevision
                    )
                } else if let hapticsPreparation {
                    // A toggle may have invalidated the sidecar after audio
                    // started. Do not activate the stale plan; the toggle
                    // task owns the replacement while audio keeps running.
                    self.musicHaptics.discardPreparedAnalysis(hapticsPreparation)
                }
            }
        }
    }

    // MARK: - Repeat / Shuffle / Volume

    public func cycleRepeatMode() {
        repeatMode = repeatMode.next
    }

    public func setRepeatMode(_ mode: RepeatMode) {
        repeatMode = mode
    }

    /// 组合播放模式：单个按钮完整覆盖顺序、随机、列表循环与单曲循环。
    /// 旧实现把所有非关闭的 RepeatMode 都压成同一个 `.loop`，导致 `.one`
    /// 无法从播放界面进入，看起来就像循环按钮没有真正工作。
    public var playMode: PlayMode {
        if isShuffled { return .shuffle }
        switch repeatMode {
        case .off: return .list
        case .all: return .repeatAll
        case .one: return .repeatOne
        }
    }

    /// 切换播放模式：列表 → 随机 → 列表循环 → 单曲循环 → 列表。
    public func cyclePlayMode() {
        applyPlayMode(playMode.next())
    }

    private func applyPlayMode(_ mode: PlayMode) {
        switch mode {
        case .list:
            isShuffled = false
            repeatMode = .off
        case .shuffle:
            isShuffled = true
            repeatMode = .off
        case .repeatAll:
            isShuffled = false
            repeatMode = .all
        case .repeatOne:
            isShuffled = false
            repeatMode = .one
        }
    }

    public func setShuffle(_ enabled: Bool) {
        isShuffled = enabled
    }

    public func setVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        // 变化阈值：Slider 拖动/进度回调可能高频带几乎相同的值，
        // 值没实际变化时不 publish、不写 defaults、不创建引擎 Task。
        guard abs(clamped - volume) > 0.0005 else { return }
        volume = clamped
        defaults.set(Double(clamped), forKey: Self.volumeDefaultsKey)
        Task { [engine] in
            await engine.setVolume(clamped)
        }
    }

    public func setReplayGainMode(_ mode: ReplayGainMode) {
        var settings = replayGainSettings
        settings.mode = mode
        updateReplayGainSettings(settings)
    }

    public func setReplayGainPreamp(_ decibels: Double) {
        var settings = replayGainSettings
        settings.preampDB = min(max(decibels.isFinite ? decibels : 0, -12), 12)
        updateReplayGainSettings(settings)
    }

    public func setReplayGainPeakProtection(_ enabled: Bool) {
        var settings = replayGainSettings
        settings.peakProtection = enabled
        updateReplayGainSettings(settings)
    }

    private func updateReplayGainSettings(_ settings: ReplayGainSettings) {
        replayGainSettings = settings
        defaults.set(settings.mode.rawValue, forKey: Self.replayGainModeDefaultsKey)
        defaults.set(settings.preampDB, forKey: Self.replayGainPreampDefaultsKey)
        defaults.set(settings.peakProtection, forKey: Self.replayGainPeakProtectionDefaultsKey)
        Task { await engine.configureReplayGain(settings) }
    }

    /// 设置播放速度（0.5x–2.0x），同步控制中心速率与本地持久化。
    public func setPlaybackRate(_ rate: Float) {
        let clamped = min(max(rate, 0.5), 2.0)
        playbackRate = clamped
        defaults.set(Double(clamped), forKey: Self.playbackRateDefaultsKey)
        Task {
            await engine.setRate(clamped)
            let authoritativePosition = await engine.currentPosition() ?? self.playbackPosition
            self.playbackPosition = max(0, authoritativePosition)
            self.musicHaptics.updatePlaybackPosition(
                authoritativePosition,
                isPlaying: self.playbackState == .playing,
                rate: Double(clamped),
                source: .playbackEngine
            )
            mediaIntegration.playbackStateChanged(
                isPlaying: playbackState == .playing,
                position: playbackPosition,
                rate: playbackState == .playing ? clamped : 0
            )
        }
    }

    /// 重新随机抽取一批随机音乐，供首页「随机音乐」点开后的「换一批」使用。
    public func regenerateRandomMusic() {
        let tracks = catalog.tracks
        guard !tracks.isEmpty else { return }
        homeStore.regenerateRandom(from: tracks, dislikedTrackIDs: dislikedTrackIDs)
    }


    // MARK: - 首页布局偏好（可编辑首页）

    /// 开启 / 关闭某个首页模块。只改布局偏好，不删除任何数据 / 缓存 / 播放记录。
    /// 关闭的模块首页完全不渲染；「用户关闭」与「当前无数据」在渲染层区分：
    /// 这里只记录用户开关，数据为空时由 HomeView 暂不渲染但保持本配置开启。
    public func setHomeModuleVisible(_ moduleID: String, isVisible: Bool) {
        guard HomeModuleRegistry.module(forID: moduleID) != nil else { return }
        homeStore.setModuleVisible(moduleID, isVisible: isVisible)
    }

    /// 拖动排序：把分组内 fromOffsets 位置的模块移动到 toOffset。顺序立即生效并持久化。
    /// 语义与 SwiftUI List.onMove 的 Array.move(fromOffsets:toOffset:) 一致：
    /// 目标下标按「先移除再插入」调整，避免 onMove 与自实现位移不一致导致排序错乱。
    public func moveHomeModule(in group: HomeModuleGroup, fromOffsets: IndexSet, toOffset: Int) {
        homeStore.moveModule(in: group, fromOffsets: fromOffsets, toOffset: toOffset)
    }

    /// 编辑页整组写回首页布局（本地数组为权威，排序与开关一次提交）。
    /// 编辑页的 List 以本地 @State 数组为数据源，拖动/开关后整组提交，
    /// 避免 onMove 期间增量写 @Published 与 SwiftUI 集合视图移动事务竞争导致的崩溃。
    public func replaceHomeLayout(quickEntries: [HomeModulePreference], contentModules: [HomeModulePreference]) {
        homeStore.replaceLayout(quickEntries: quickEntries, contentModules: contentModules)
    }

    /// 恢复默认布局：仅重置首页布局偏好（HomeLayoutStore 键），不删任何数据 / 缓存 / 播放记录。
    public func resetHomeLayout() {
        homeStore.resetLayout()
    }

    /// 重新采样「收藏里随便听」：只在本机收藏里本地随机，不发网络请求、不重新下载服务器资料。
    public func regenerateFavoriteRandomMusic() {
        homeStore.regenerateFavoriteRandom(from: catalog.tracks, dislikedTrackIDs: dislikedTrackIDs)
    }

    /// 清除播放错误（供 UI 在展示后调用）。
    /// 播放失败后重试：刷新流地址（若可用）并重新播放当前曲目。
    public func retryPlayback() {
        dismissPlaybackError()
        let selected = currentTrack
        guard selected.id.rawValue != "placeholder" else { return }
        invalidatePlaybackIntent()
        let generation = playbackIntentGeneration
        playbackRecoveryTask = Task { @MainActor in
            let resolved = await self.resolvePlayableTrack(selected, forceRefresh: true)
            guard self.playbackIntentIsCurrent(generation, track: selected) else { return }
            guard let resolved else {
                self.playbackError = .engineFailure(String(localized: "无法取得可播放地址", bundle: .module))
                return
            }
            self.selectAndPlay(resolved)
        }
    }

    /// 清除播放错误（供 UI 在展示后调用）。
    /// 注意：`.alert` 的 isPresented 绑定 setter（点外部 / 系统收起）与按钮动作会在
    /// SwiftUI 视图更新事务内同步执行，此时直接写 `@Published playbackError` 会触发
    /// "Publishing changes from within view updates is not allowed" 断言。
    /// 因此把写操作推迟到下一轮 RunLoop，待当前视图更新提交完成后再清除；
    /// alert 由绑定 getter（playbackError != nil）在下一帧自然收起，无可见差异。
    public func dismissPlaybackError() {
        Task { @MainActor in
            playbackError = nil
        }
    }

    // MARK: - AI 助手输入

    /// 发送助手草稿：清理首尾空白后交给 Agent，并清空草稿。
    /// 服务器在线搜索结果（本地无结果时使用）。
    @Published public private(set) var serverSearchResults: [Track] = []
    @Published public private(set) var isServerSearching = false
    /// 结果绑定的查询词；UI 不得把旧查询的结果拼到新查询上。
    @Published public private(set) var serverSearchQuery = ""
    private var serverSearchTask: Task<Void, Never>?
    private var serverSearchGeneration: UInt64 = 0

    /// 在服务器上在线搜索歌曲（search3）；本地离线搜索无结果时调用。
    public func searchOnServer(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        serverSearchTask?.cancel()
        serverSearchGeneration &+= 1
        let generation = serverSearchGeneration
        serverSearchQuery = trimmed
        serverSearchResults = []
        guard !trimmed.isEmpty, catalog.isConnected else {
            isServerSearching = false
            return
        }
        isServerSearching = true
        serverSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let results = await self.searchOnServerAwaiting(query: trimmed, limit: 50)
            guard !Task.isCancelled, self.serverSearchGeneration == generation else { return }
            self.serverSearchResults = results
            self.isServerSearching = false
            self.serverSearchTask = nil
        }
    }

    public func clearServerSearch() {
        serverSearchTask?.cancel()
        serverSearchTask = nil
        serverSearchGeneration &+= 1
        serverSearchResults = []
        isServerSearching = false
        serverSearchQuery = ""
    }

    /// 服务器在线搜索的可等待版本（Agent 工具用）：直接返回结果，不写 @Published 状态。
    /// 失败返回空数组（Agent 侧统一按“无结果”处理，不抛给工具调用）。
    public func searchOnServerAwaiting(query: String, limit: Int) async -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = min(max(limit, 1), 100)
        let ids = catalog.enabledAccounts.map(\.id)
        let results = await Self.collectServerTracks(ids) { [connector] serverID in
            try await connector.serverSearch(query: trimmed, limit: limit, serverID: serverID)
        }
        return Array(uniquedTracks(results.filter { catalog.isServerEnabled($0.serverID) }).prefix(limit))
    }

    private nonisolated static func collectServerTracks(
        _ ids: [ServerID],
        load: @escaping @Sendable (ServerID) async throws -> [Track]
    ) async -> [Track] {
        await withTaskGroup(of: (ServerID, [Track]).self) { group in
            for id in ids {
                group.addTask { (id, (try? await load(id)) ?? []) }
            }
            var byServer: [ServerID: [Track]] = [:]
            for await (id, tracks) in group { byServer[id] = tracks }
            // Interleave results so a large library cannot take the entire result limit.
            let count = byServer.values.map(\.count).max() ?? 0
            return (0..<count).flatMap { index in
                ids.compactMap { id in
                    guard let tracks = byServer[id], tracks.indices.contains(index) else { return nil }
                    return tracks[index]
                }
            }
        }
    }

    /// 记录一条搜索历史（去重、最近在前、最多 10 条）。
    public func recordSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > 10 { list = Array(list.prefix(10)) }
        recentSearches = list
        defaults.set(list, forKey: Self.recentSearchesDefaultsKey)
    }

    /// 清空搜索历史。
    public func clearSearchHistory() {
        recentSearches = []
        defaults.set([String](), forKey: Self.recentSearchesDefaultsKey)
    }

    public func sendAssistantMessage() {
        let text = assistantDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !agentCoordinator.isRunning else { return }
        assistantDraft = ""
        agentCoordinator.send(text)
    }

    /// 一级分区切换（iPhone CompactShell 唯一入口，iPad 通过 selection onChange 复用同一
    /// 语义）：必须同时清掉浏览详情，否则 NavigationStack 的 navigationDestination(item:)
    /// 详情仍盖在新分区之上，表现为“歌单/收藏详情里点音乐库/AI 助手跳不过去”。
    /// 纯状态操作，可单测；UI 层（Dock 滚动复位等）由调用方负责。
    public func selectTopLevelSection(_ section: AppSection) {
        browseDestination = nil
        selectedSection = section
    }

#if os(iOS)
    /// UI smoke 专用的确定性目录：让首页和音乐库真正渲染可滚动内容，
    /// 不依赖开发机上是否残留服务器账户或本地数据库。生产启动路径不会调用。
    func installDockClearanceUISmokeCatalog() {
        let serverID: ServerID = "dock-clearance-smoke"
        let artistID: ArtistID = "dock-clearance-artist"
        let albumID: AlbumID = "dock-clearance-album"
        let account = ServerAccount(id: serverID, displayName: "Dock clearance smoke")
        let tracks = (1...36).map { (index: Int) in
            Track(
                id: TrackID(rawValue: "dock-clearance-track-\(index)"),
                serverID: serverID,
                albumID: albumID,
                artistID: artistID,
                title: "Dock clearance track \(index)",
                artistName: "Dock clearance artist",
                albumTitle: "Dock clearance album",
                duration: 180,
                trackNumber: index,
                genres: ["Smoke"],
                isFavorite: true
            )
        }

        resetHomeLayout()
        catalog = LibraryCatalog(
            account: account,
            artists: [Artist(id: artistID, serverID: serverID, name: "Dock clearance artist", albumCount: 1)],
            albums: [Album(
                id: albumID,
                serverID: serverID,
                artistID: artistID,
                title: "Dock clearance album",
                artistName: "Dock clearance artist",
                genre: "Smoke",
                songCount: tracks.count
            )],
            tracks: tracks,
            genres: [Genre(name: "Smoke", songCount: tracks.count)],
            playlists: [Playlist(
                id: "dock-clearance-playlist",
                serverID: serverID,
                name: "Dock clearance playlist",
                trackIDs: tracks.map(\.id)
            )],
            history: [],
            downloads: [],
            lyrics: [:],
            recommendations: []
        )
        reconcileLibraryAddedDates(tracks: tracks, serverID: serverID)
        refreshHomeSnapshots()
    }

    /// Now Playing 控件 UI smoke：构造一个无需网络/音频引擎即可切换的三首队列。
    /// 只验证 UI → AppModel → QueueStore 的同步控制路径。
    func installNowPlayingControlsUISmokeFixture(withLyrics: Bool = false) {
        let serverID: ServerID = "now-playing-smoke"
        let albumID: AlbumID = "now-playing-smoke-album"
        let artistID: ArtistID = "now-playing-smoke-artist"
        // Transport actions use the real engine. A nil stream URL raises a playback
        // alert over the player, so supply deterministic local audio as well as metadata.
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("auralis-now-playing-smoke.wav")
        let sampleCount: UInt32 = 8_000 * 180
        var wave = Data("RIFF".utf8)
        func appendUInt32(_ value: UInt32) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { wave.append(contentsOf: $0) }
        }
        appendUInt32(36 + sampleCount)
        wave.append(Data("WAVEfmt ".utf8))
        appendUInt32(16)
        wave.append(contentsOf: [1, 0, 1, 0]) // PCM, mono
        appendUInt32(8_000)
        appendUInt32(8_000)
        wave.append(contentsOf: [1, 0, 8, 0]) // block alignment, 8-bit samples
        wave.append(Data("data".utf8))
        appendUInt32(sampleCount)
        wave.append(Data(repeating: 128, count: Int(sampleCount)))
        do {
            try wave.write(to: audioURL, options: .atomic)
        } catch {
            assertionFailure("Unable to install Now Playing smoke audio: \(error)")
            return
        }
        // A cached, high-contrast cover makes inset shadow cuts and neighbouring
        // page bleed observable without network or a developer's music library.
        let edgeArtworkKey = CommandLine.arguments.contains("-auralis-ui-smoke-player-edges")
            ? "now-playing-edge-cover" : nil
        if let edgeArtworkKey {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: format).image { context in
                UIColor(red: 0.10, green: 0.07, blue: 0.05, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
                UIColor(red: 0.58, green: 0.28, blue: 0.12, alpha: 1).setFill()
                context.fill(CGRect(x: 120, y: 0, width: 160, height: 512))
            }
            for size in [64, 96, 160, 256, 384, 512, 768, 1024, 1536, 2048] {
                if let key = artworkStore.requestIdentifier(remoteKey: edgeArtworkKey, targetPixelSize: size, serverID: serverID) {
                    artworkStore.setImage(image, forKey: key)
                }
            }
        }
        let tracks = ["A", "B", "C"].map { suffix in
            Track(
                id: TrackID(rawValue: "now-playing-smoke-\(suffix.lowercased())"),
                serverID: serverID,
                albumID: albumID,
                artistID: artistID,
                title: "Now Playing Smoke \(suffix)",
                artistName: "Smoke Artist",
                albumTitle: "Smoke Album",
                duration: 180,
                artworkKey: edgeArtworkKey,
                streamURL: audioURL
            )
        }

        if withLyrics {
            for track in tracks {
                loadedLyrics[track.globalID] = LyricsDocument(
                    trackID: track.id,
                    lines: (0..<180).map { index in
                        TimedLyricLine(
                            startTime: Double(index),
                            text: "Smoke lyric \(String(format: "%02d", index + 1)) — 顺滑滚动"
                        )
                    },
                    isSynced: true
                )
            }
        }

        // UI smoke 必须与开发机 / 模拟器之前持久化的播放模式完全隔离。
        // 若残留 shuffle，点击一次“下一首”可能合法地跳到 C，测试却会误报按钮失效。
        setShuffle(false)
        setRepeatMode(.off)
        largeLogicalContext = nil
        largeLogicalWindowStart = nil
        largeLogicalNextIndex = nil
        queue = tracks
        currentTrack = tracks[0]
        playbackPosition = 0
        // 引擎尚未加载这段本地音频；必须走 idle → play，而不是对空引擎 resume。
        playbackState = .idle
    }

#endif

    /// 测试钩子：确定性等待 apply() 排队的后台派生（首页货架 / 随机音乐 /
    /// library-added 对齐）完成。生产 UI 首帧不等待它（首屏只依赖 catalog 本身）。
    func awaitPendingApplyDerivations() async {
        await pendingApplyDerivations?.value
        pendingApplyDerivations = nil
    }

    /// Compatibility entry point; classification is owned by the app, never the chat session.
    public func startOrContinueRecommendationIndex() {
        startTagClassification()
    }

    /// 助手是否正在运行（输入框按钮在「发送 / 停止」之间切换）。
    public var assistantIsRunning: Bool { agentCoordinator.isRunning }

    /// 手动刷新曲库分类索引文件（同步完成后也会自动刷新）。
    public func refreshLibraryCatalogIndex() async {
        guard let serverID = catalog.activeServerID else { return }
        try? await libraryCatalogIndex.refresh(serverID: serverID, catalog: catalogCoordinator.store)
    }

    /// Siri / 快捷指令入口：把请求交给 App 内 AI 助手执行并等待结果（无界面模式）。
    /// 返回助手本轮最终文本回复；没有可用回复时返回空字符串。
    /// 会先确保本地资料库恢复完成，再交给 Agent 运行，避免冷启动时找不到曲目。
    @discardableResult
    public func askAssistant(_ text: String) async -> String {
        await restorePersistedLibrary()
        return await agentCoordinator.sendAndWait(text)
    }

    /// 停止助手当前任务。
    public func cancelAssistant() {
        agentCoordinator.cancel()
    }

    // MARK: - Play counts / collections

    private func recordPlaybackStarted(for track: Track) {
        guard track.id.rawValue != "placeholder" else { return }
        let globalID = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        let recentChanged = playbackHistoryStore.markStarted(globalID)
        let recentRaw = playbackHistoryStore.encodedRecentKeys
        let trackID = track.id.rawValue
        Task { @Sendable [defaults] in
            defaults.set(recentRaw, forKey: Self.recentlyPlayedDefaultsKey)
            defaults.set(trackID, forKey: Self.lastTrackKey(track.serverID))
        }
        if recentChanged {
            recentlyPlayedRevision &+= 1
            refreshHomeSnapshots()
        }
    }

    private func qualifyCurrentPlaybackIfNeeded(force: Bool = false) {
        let track = currentTrack
        guard track.id.rawValue != "placeholder" else { return }
        let globalID = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        guard playbackHistoryStore.qualifyIfNeeded(
            globalID: globalID,
            position: playbackPosition,
            duration: effectivePlaybackDuration,
            force: force
        ) else { return }
        libraryRowMetadataRevision &+= 1
        let storedCounts = playbackHistoryStore.encodedCounts
        Task { @Sendable [defaults, catalogStore = catalogCoordinator.store] in
            defaults.set(storedCounts, forKey: Self.playCountsDefaultsKey)
            try? await catalogStore.recordPlay(globalID, completed: false)
        }
        refreshHomeSnapshots()
    }

    // MARK: - Playback session persistence

    /// 播放会话持久化任务（debounce）：队列/进度变更不立即同步落盘，
    /// 350ms 合并 + utility 后台执行 JSON encode 与 UserDefaults 写入。
    /// 连续变更只保存最后一次；大队列（如 10000 首）不再阻塞双击事件同步链。
    private var playbackSessionPersistenceTask: Task<Void, Never>?

    private func schedulePlaybackSessionPersistence(immediate: Bool = false) {
        playbackSessionPersistenceTask?.cancel()
        guard let serverID = catalog.activeServerID else { return }
        let logicalQueue = logicalQueueTracks
        var snapshot = PlaybackSessionSnapshot(
            currentTrackID: currentTrack.id.rawValue == "placeholder" ? nil : currentTrack.id.rawValue,
            // 大队列不能只保存当前 256 项窗口，否则冷启动后会静默丢掉剩余队列。
            queueTrackIDs: largeLogicalContext?.map { $0.id.rawValue } ?? queueStore.persistenceTrackIDs,
            position: playbackPosition,
            // R05：记录当前队列项下标，重复歌曲恢复时不丢失 occurrence。
            currentQueueIndex: largeLogicalCurrentIndex ?? queueStore.currentIndex
        )
        if catalog.enabledAccounts.count > 1 || logicalQueue.contains(where: { $0.serverID != serverID }) {
            snapshot.currentGlobalID = currentTrack.globalID.description
            snapshot.queueGlobalIDs = logicalQueue.map { $0.globalID.description }
        }
        let snapshotToWrite = snapshot
        let qCount = logicalQueue.count
        let qRevision = queueStore.revision
        AuralisLog.playback.debug("SESSION_SNAPSHOT_SCHEDULED queue_count=\(qCount, privacy: .public) revision=\(qRevision, privacy: .public) reuse_persistence_ids=true")
        let defaults = self.defaults
        let key = Self.playbackSessionKey(serverID)
        playbackSessionPersistenceTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            // JSON encode 在 detached 后台做（只捕获 Sendable 快照）；
            // UserDefaults 写入回到 MainActor。
            let data = await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(snapshotToWrite)
            }.value
            guard let data, !Task.isCancelled else { return }
            defaults.set(data, forKey: key)
        }
    }

    /// 从本地恢复上次播放会话（当前曲目、队列、进度）。返回是否成功恢复。
    /// 只恢复展示状态：playbackState 置为 .idle，不自动播放，由用户点击播放后从该进度继续。
    @discardableResult
    private func restorePlaybackSession(from tracks: [Track], serverID: ServerID) -> Bool {
        guard let data = defaults.data(forKey: Self.playbackSessionKey(serverID)),
              let snapshot = try? JSONDecoder().decode(PlaybackSessionSnapshot.self, from: data)
        else { return false }
        let trackByID = Dictionary(tracks.map { ($0.globalID.description, $0) }, uniquingKeysWith: { first, _ in first })
        let queueIDs = snapshot.queueGlobalIDs ?? snapshot.queueTrackIDs.map {
            GlobalID(serverID: serverID, remoteID: $0).description
        }
        let currentID = snapshot.currentGlobalID ?? snapshot.currentTrackID.map {
            GlobalID(serverID: serverID, remoteID: $0).description
        }
        var restoredQueue: [Track] = []
        // R05：会话恢复不去重——保存时队列可能含重复歌曲（每次独立队列项），
        // 恢复后必须保持原样 [A, B, A]，不能折叠成 [A, B]。
        // 同时做 source-index → restored-index 映射：保存的 currentQueueIndex 是
        // 源队列下标，恢复过程中被跳过的项目（服务器已删除）会让下标错位——
        // [A, X, A, C] 保存 index 2（第二个 A），X 缺失后恢复成 [A, A, C]，
        // 必须定位到新的 index 1，而不是原 index 2（那会是 C）。
        var restoredCurrentIndex: Int?
        for (originalIndex, id) in queueIDs.enumerated() {
            guard let track = trackByID[id] else { continue }
            if originalIndex == snapshot.currentQueueIndex {
                restoredCurrentIndex = restoredQueue.count
            }
            restoredQueue.append(track)
        }
        guard !restoredQueue.isEmpty else { return false }
        let current: Track
        if let currentID, let track = trackByID[currentID] {
            current = track
        } else {
            current = restoredQueue[0]
        }
        // R05：优先用「映射后的」下标精确定位队列项——重复歌曲 [A, B, A, C] 保存时
        // 是 index 2 的 A，恢复后必须仍是第二个 A，next() 才正确走到 C。
        // 大队列恢复时不能先把窗口当成完整 queue 再用 queue.insert，否则会丢掉
        // logical context；直接围绕目标 occurrence 安装窗口。
        let fallbackIndex = restoredQueue.firstIndex { queueIdentity($0) == queueIdentity(current) } ?? 0
        let targetIndex = restoredCurrentIndex ?? fallbackIndex
        if restoredQueue.count > largeContextThreshold {
            installLargeLogicalContext(restoredQueue, currentIndex: targetIndex)
            if let localIndex = queueStore.currentIndex, queueStore.entries.indices.contains(localIndex) {
                setCurrentTrackWithoutQueueUpdate(queueStore.entries[localIndex].track)
            } else {
                setCurrentTrackWithoutQueueUpdate(current)
            }
        } else {
            queue = restoredQueue
            if queueStore.entries.indices.contains(targetIndex) {
                let entry = queueStore.entries[targetIndex]
                _ = queueStore.play(entryID: entry.id)
                setCurrentTrackWithoutQueueUpdate(entry.track)
            } else {
                setCurrentTrackWithoutQueueUpdate(current)
            }
        }
        // 不按 metadata 时长截断保存位置：metadata 可能比真实音频短，
        // 截断会把“已听到 243s”的会话退回 240s。真实时长由引擎解析后校正。
        playbackPosition = max(snapshot.position, 0)
        playbackState = .idle
        loadLyricsIfNeeded(for: current)
        // 有持久化播放会话但此前没有显式停止记录 → 进程被系统终止（诊断用启发式）。
        if lastStopReason == .unknown {
            lastStopReason = .processTerminated
        }
        return true
    }

    /// 已收藏（喜爱）的歌曲。
    public var favoriteTracks: [Track] {
        catalog.tracks.filter(\.isFavorite)
    }

    /// 按本地播放次数降序的「最常听」。
    public var mostPlayedTracks: [Track] {
        // playCounts 是计算属性（每次访问都要从 playCountStorage 重建字典）；
        // 先取一次局部快照，避免 filter/sort 的每次比较都重建 → 从 O(n·m) 降到 O(n log n)。
        let counts = playbackHistoryStore.counts
        return catalog.tracks
            .filter { (counts[$0.globalID.description] ?? 0) > 0 }
            .sorted { (counts[$0.globalID.description] ?? 0) > (counts[$1.globalID.description] ?? 0) }
    }

    /// 最近播放（曲目列表，最近在前）。
    public var recentlyPlayedTracks: [Track] {
        let byID = Dictionary(uniqueKeysWithValues: catalog.tracks.map { ($0.globalID.description, $0) })
        return playbackHistoryStore.recentKeys.compactMap { byID[$0] }
    }

    /// 最近添加（按首次进入本地目录的时间倒序）。服务端不提供「添加时间」时，
    /// 以本机首次见到该曲目的时间作为代理，新同步进来的曲目自然排在最前。
    /// 最近 N 天内添加的歌曲（按添加时间倒序）。
    public func recentlyAddedTracks(inLastDays days: Int) -> [Track] {
        guard days > 0 else { return [] }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        return catalog.tracks
            .filter { libraryAddedTracker.date(for: $0).map { $0 >= cutoff } ?? false }
            .sorted { (libraryAddedTracker.date(for: $0) ?? .distantPast) > (libraryAddedTracker.date(for: $1) ?? .distantPast) }
    }

    public var recentlyAddedTracks: [Track] {
        return catalog.tracks.sorted {
            (libraryAddedTracker.date(for: $0) ?? .distantPast) > (libraryAddedTracker.date(for: $1) ?? .distantPast)
        }
    }

    private func reconcileLibraryAddedDates(tracks: [Track], serverID: ServerID) {
        guard libraryAddedTracker.reconcile(tracks: tracks, serverID: serverID) else { return }
        libraryRowMetadataRevision &+= 1
        let stored = libraryAddedTracker.encoded
        Task { @Sendable [defaults] in
            defaults.set(stored, forKey: Self.libraryAddedDefaultsKey)
        }
    }

    /// 刷新首页货架快照。保持与旧计算属性一致的过滤 / 排序语义。
    /// 只在数据真正变化时调用（资料库同步 / 播放记录 / 收藏切换 / 服务器收藏合并），
    /// 不在 body 里做任何 O(n) 计算，避免首页滚动卡顿与重复全表遍历。
    /// 各模块数据规则：
    /// - 很久没听：播放过（playCount>0）但不在最近播放历史里。当前只有播放次数与最近播放顺序、
    ///   没有「每首歌最后播放时间戳」，因此以「不在最近 50 首播放记录内」（recentlyPlayedIDs 上限 50）
    ///   作为「较久未播放」的产品定义；按播放次数降序展示（更常听但很久没听的最靠前）。
    /// - 从未播放：播放次数为 0 且不在播放历史（定义不依赖添加时间；展示排序用入库时间倒序，
    ///   让「最新入库但还没听过」的排前面）。
    /// - 最近添加：近 30 天真正新增的歌曲，标题显示「近30天新增 N 首」。
    /// - 收藏里随便听：从真实收藏随机采样 24 首，刷新时采样一次，换一批时重新采样（不发网络请求）。
    /// - 常听艺术家 / 常听专辑：按真实播放次数聚合统计，仅包含播放过的。
    private func refreshHomeSnapshots() {
        homeStore.refresh(
            catalog: catalog,
            playCounts: playbackHistoryStore.counts,
            recentIDs: playbackHistoryStore.recentKeys,
            addedDates: libraryAddedTracker.dates,
            dislikedTrackIDs: dislikedTrackIDs
        )
    }

    /// 按流派筛选：返回属于指定流派的曲目（名称大小写不敏感）。
    public func tracks(for genre: Genre) -> [Track] {
        let name = genre.name
        return catalog.tracks.filter { track in
            track.genres.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
        }
    }

    /// 进入「流派」页时若本地流派为空，重新向服务器拉取一次（getGenres）。
    public func refreshGenres() {
        let revision = playlistSessionRevision
        for account in catalog.enabledAccounts {
            let serverID = account.id
            Task { [weak self, connector] in
                guard let genres = try? await connector.genres(serverID: serverID), !genres.isEmpty,
                      let self, self.playlistSessionIsCurrent(revision, serverID: serverID) else { return }
                serverGenres[serverID] = genres
                rebuildGenres()
            }
        }
    }

    /// Loads remote genre tracks when the catalog has no matching songs.
    public func loadGenreTracks(_ genre: Genre) {
        guard loadingGenre?.name != genre.name, catalog.isConnected else { return }
        loadingGenre = genre
        genreTracks = nil
        let revision = playlistSessionRevision
        let ids = catalog.enabledAccounts.map(\.id)
        Task { [weak self, connector] in
            let tracks = await Self.collectServerTracks(ids) { serverID in
                try await connector.tracks(byGenre: genre.name, serverID: serverID)
            }
            guard let self, self.playlistSessionRevision == revision, loadingGenre?.name == genre.name else { return }
            genreTracks = uniquedTracks(tracks.filter { catalog.isServerEnabled($0.serverID) })
            loadingGenre = nil
        }
    }

    /// 保持顺序、按 GlobalID 去重。服务端偶发会对同一首歌返回重复条目，
    /// 若直接喂给 SwiftUI 的 ForEach / List，会因 duplicate ID 在运行期 fatal error 崩溃。
    /// 全链路（队列、随机货架、最近添加、流派筛选）统一在此收敛，避免重复 ID 进入界面。
    func uniquedTracks(_ tracks: [Track]) -> [Track] {
        CatalogEntityUniquing.uniquedTracks(tracks)
    }

    // MARK: - Downloads

    /// Track 的 TrackCacheStore 组合键（等价于 GlobalID.description）。
    private func cacheID(for track: Track) -> TrackCacheStore.TrackCacheID {
        TrackCacheStore.TrackCacheID(serverID: track.serverID, trackID: track.id)
    }

    /// 唯一的可播放曲目解析入口：本地下载优先，其次复用仍可用的 URL，最后只为
    /// 当前需要播放/预载的单曲向 connector 解析 URL。目录本身允许 streamURL 为 nil。
    private func resolvePlayableTrack(
        _ track: Track,
        forceRefresh: Bool = false
    ) async -> Track? {
        if let localURL = await cacheStore.cachedFileURL(for: cacheID(for: track)) {
            var playable = track
            playable.streamURL = localURL
            // 不记录本地文件路径（隐私：完整路径不得进日志/诊断）。
            CrashLog.shared.log("使用本地缓存播放")
            return playable
        }
        if !forceRefresh, let url = track.streamURL,
           url.isFileURL || canUseSource(track.serverID) || serverSelectionRevision[track.serverID] == nil {
            return track
        }
        // 跨服务器安全（P0-1/P1-1）：非活动服务器的曲目不得用活动连接器刷新流地址，
        // 否则旧服务器的同 TrackID 会被解析成新服务器的音频。本地缓存与既有 URL 仍可用。
        guard catalog.isServerEnabled(track.serverID) else {
            guard let url = track.streamURL, url.isFileURL || serverSelectionRevision[track.serverID] == nil else { return nil }
            return track
        }
        if let refreshedURL = await connector.refreshStreamURL(
            serverID: track.serverID,
            trackID: track.id,
            forceEndpointResolution: forceRefresh
           ) {
            var playable = track
            playable.streamURL = refreshedURL
            return playable
        }
        // 无活动服务器的测试/本地来源仍可继续使用已有 URL；forceRefresh 只要求
        // 服务器曲目刷新，不能让本地独立 URL 因没有服务器而失效。
        return track.streamURL == nil ? nil : track
    }

    /// Resolves the Haptics plan before AVPlayerItem insertion for every source.
    /// Remote lookahead gets a pre-play PCM tap here, so a sidecar decoder
    /// failure can fall back without mutating the item that is already playing.
    /// The sidecar itself remains independent and never blocks on AVAssetReader
    /// metadata or changes the authoritative audio URL.
    private func playWithMusicHaptics(
        track: Track,
        favorite: Bool,
        duration: TimeInterval,
        lease: ToolExecutionLease? = ToolExecutionContext.lease
    ) async throws -> MusicHapticsPlaybackPreparation? {
        let preparationRevision = hapticsPreferenceRevision
        guard !Task.isCancelled, lease?.isValidSnapshot != false,
              queueIdentity(currentTrack) == queueIdentity(track)
        else { throw CancellationError() }

        let preparationTask = Task { @MainActor [weak self] in
            guard let self else { return nil as MusicHapticsPlaybackPreparation? }
            let identity = await self.prioritizedMusicHapticsIdentity(for: track)
            guard !Task.isCancelled, lease?.isValidSnapshot != false,
                  self.hapticsPreferenceRevision == preparationRevision,
                  self.queueIdentity(self.currentTrack) == self.queueIdentity(track)
            else { return nil }
            self.mediaIntegration.setInternationalStandardRecordingCode(identity.isrc)
            return await self.musicHaptics.preparePlayback(
                identity: identity,
                favorite: favorite,
                duration: duration,
                playbackURL: track.streamURL
            )
        }

        let preparationBeforeAudioStart = await withTaskCancellationHandler(operation: {
            await preparationTask.value
        }, onCancel: {
            preparationTask.cancel()
        })
        // The app's unstructured playback task outlives the assistant's waiting task.
        // Recheck the original lease after preparation, at the actual player boundary.
        guard !Task.isCancelled, lease?.isValidSnapshot != false else {
            if let preparationBeforeAudioStart {
                musicHaptics.discardPreparedAnalysis(preparationBeforeAudioStart)
            }
            throw CancellationError()
        }
        if let preparationBeforeAudioStart,
           let avEngine = engine as? AVFoundationPlaybackEngine {
            avEngine.setMusicHapticsPlaybackPreparation(preparationBeforeAudioStart)
        }

        do {
            try await withTaskCancellationHandler(operation: {
                try await engine.play(track: track)
            }, onCancel: {
                preparationTask.cancel()
            })
        } catch {
            preparationTask.cancel()
            throw error
        }

        // Publish the real player state before waiting for enrichment. This
        // keeps the UI and Now Playing path responsive even when MusicBrainz
        // or system Music Haptics availability is slow.
        playbackState = await engine.state()
        syncProgressTimer()

        // Audio preloading starts as soon as the main player has accepted the
        // current item.  It is deliberately independent from the Haptics
        // identity/plan task below, including its system-availability lookup.
        if playbackState == .playing || playbackState == .buffering {
            schedulePreparedNext()
        }

        guard !Task.isCancelled else {
            preparationTask.cancel()
            throw CancellationError()
        }
        guard preparationRevision == hapticsPreferenceRevision else {
            // The audio item is already playing. A Haptics-only preference
            // change invalidates this sidecar, but it is not an audio failure
            // and must never enter stream-URL recovery or replay the song.
            preparationTask.cancel()
            return nil
        }
        let preparation = await withTaskCancellationHandler(operation: { () -> MusicHapticsPlaybackPreparation? in
            if let preparationBeforeAudioStart {
                return preparationBeforeAudioStart
            }
            return await preparationTask.value
        }, onCancel: {
            preparationTask.cancel()
        })
        guard !Task.isCancelled else {
            throw CancellationError()
        }
        guard let preparation else {
            // A cancelled/stale Haptics sidecar is a valid audio success.
            // The toggle task will prepare the new sidecar when appropriate.
            return nil
        }
        guard !Task.isCancelled,
              preparationRevision == hapticsPreferenceRevision,
              queueIdentity(currentTrack) == queueIdentity(track)
        else {
            musicHaptics.discardPreparedAnalysis(preparation)
            return nil
        }
        if let avEngine = engine as? AVFoundationPlaybackEngine {
            guard avEngine.installActiveMusicHapticsPlaybackPreparation(preparation) else {
                // The current item is already running and cannot safely accept
                // a new AVAudioMix. Keep audio successful and discard only the
                // late, disposable realtime-analysis sidecar.
                musicHaptics.discardPreparedAnalysis(preparation)
                return nil
            }
        }
        currentHapticsContext = CurrentHapticsContext(
            trackIdentity: queueIdentity(track),
            playableTrack: track,
            hapticsIdentity: preparation.identity,
            duration: duration,
            favorite: favorite
        )
        currentMusicHapticsEnabled = musicHaptics.effectiveEnabled(for: preparation)
        return preparation
    }

    private func cachedMusicHapticsIdentity(for track: Track) async -> MusicHapticsIdentity {
        let globalID = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        let external = try? await catalogCoordinator.store.externalMusicIdentity(for: globalID)
        let trusted = external?.isTrustedForCurrentMatcher == true
        return MusicHapticsIdentity(
            track: track,
            isrc: trusted ? external?.isrc : nil,
            recordingMBID: trusted ? external?.recordingMBID : nil,
            identityMatchMethod: trusted ? external?.matchMethod.rawValue : nil,
            identityMatchConfidence: trusted ? external?.matchConfidence : nil,
            identityMatcherRevision: trusted ? external?.matcherRevision : nil
        )
    }

    /// Updates the playback-page toggle from the persisted effective setting
    /// without participating in audio startup.  A sidecar may still be
    /// resolving when the user opens the menu, so the toggle must not use the
    /// eventual plan kind as its setting value.
    private func scheduleCurrentMusicHapticsEffectiveState(
        for track: Track,
        revision: Int
    ) {
        let requestedIdentity = queueIdentity(track)
        hapticsEffectiveStateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let identity = await self.cachedMusicHapticsIdentity(for: track)
            let enabled = await self.musicHaptics.effectiveEnabled(for: identity)
            guard !Task.isCancelled,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else { return }
            self.currentMusicHapticsEnabled = enabled
        }
    }

    /// Uses only the lightweight identity resolver for the missing-ISRC path.
    /// Its result is deliberately not trusted directly: LocalCatalog is read
    /// again and the same >= 0.90 stable-identity threshold remains the only
    /// authority passed to System Music Haptics.
    private func prioritizedMusicHapticsIdentity(
        for track: Track,
        deadline: Duration? = hapticsIdentityPreparationDeadline
    ) async -> MusicHapticsIdentity {
        let cached = await cachedMusicHapticsIdentity(for: track)
        guard cached.isrc == nil, !Task.isCancelled else { return cached }
        let globalID = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        let gate = MusicHapticsIdentityResolutionGate()

        // Keep enriching after the current preparation budget expires. The
        // result warms LocalCatalog for the next playback, while the current
        // song immediately falls through to cached custom/realtime Haptics.
        Task { @MainActor [weak self] in
            guard let self else {
                gate.resolve(.cancelled)
                return
            }
            _ = await self.musicEnrichment.resolveIdentityForSystemHaptics(
                track: track,
                globalID: globalID
            )
            let enriched = await self.cachedMusicHapticsIdentity(for: track)
            gate.resolve(.resolved(enriched))
        }

        let timeoutTask: Task<Void, Never>?
        if let deadline {
            timeoutTask = Task {
                do {
                    try await Task.sleep(for: deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                gate.resolve(.deadlineExceeded)
            }
        } else {
            timeoutTask = nil
        }

        let outcome = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            gate.resolve(.cancelled)
        })
        timeoutTask?.cancel()

        switch outcome {
        case let .resolved(identity):
            return identity
        case .deadlineExceeded, .cancelled:
            if case .deadlineExceeded = outcome {
                // A timeout is an expected latency outcome: audio continues
                // with the fallback sidecar and a late upgrade may follow.
                AuralisLog.playback.debug("MUSIC_HAPTICS_IDENTITY source=identity_timeout")
            }
            return cached
        }
    }

    /// Replaces only a fallback Haptics sidecar when the trusted ISRC arrives
    /// after the first-play deadline. The audio item, playback position and
    /// rate are never recreated or changed by this path.
    private func scheduleLateCurrentMusicHapticsIdentityUpgrade(
        for track: Track,
        fallbackPreparation: MusicHapticsPlaybackPreparation,
        revision: Int
    ) {
        guard fallbackPreparation.identity.isrc == nil,
              fallbackPreparation.plan.kind != .disabled,
              hapticsPreferenceRevision == revision,
              queueIdentity(currentTrack) == queueIdentity(track) else { return }

        cancelCurrentHapticsIdentityUpgrade()
        let requestedIdentity = queueIdentity(track)
        currentHapticsIdentityUpgradeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolved = await self.musicEnrichment.resolveIdentityForSystemHaptics(
                track: track,
                globalID: requestedIdentity
            )
            guard !Task.isCancelled,
                  resolved?.isrc != nil,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity,
                  self.currentHapticsContext?.trackIdentity == requestedIdentity,
                  self.currentHapticsContext?.hapticsIdentity == fallbackPreparation.identity
            else { return }

            guard let context = self.currentHapticsContext else { return }
            let identity = await self.cachedMusicHapticsIdentity(for: track)
            guard identity.isrc != nil else { return }
            let preparation = await self.musicHaptics.preparePlayback(
                identity: identity,
                favorite: context.favorite,
                duration: context.duration,
                playbackURL: context.playableTrack.streamURL
            )
            guard !Task.isCancelled,
                  preparation.plan.kind == .system,
                  preparation.systemAvailability.canUseTimeline,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity,
                  self.currentHapticsContext?.hapticsIdentity == fallbackPreparation.identity
            else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            let position = await self.engine.currentPosition() ?? self.playbackPosition
            guard !Task.isCancelled,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity,
                  self.currentHapticsContext?.hapticsIdentity == fallbackPreparation.identity
            else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            if let avEngine = self.engine as? AVFoundationPlaybackEngine,
               !avEngine.installActiveMusicHapticsPlaybackPreparation(preparation) {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }
            self.playbackPosition = max(0, position)
            self.currentHapticsContext = CurrentHapticsContext(
                trackIdentity: requestedIdentity,
                playableTrack: context.playableTrack,
                hapticsIdentity: preparation.identity,
                duration: context.duration,
                favorite: context.favorite
            )
            self.currentMusicHapticsEnabled = self.musicHaptics.effectiveEnabled(for: preparation)
            self.mediaIntegration.setInternationalStandardRecordingCode(preparation.identity.isrc)
            self.musicHaptics.activate(
                preparation,
                position: self.playbackPosition,
                rate: Double(self.playbackRate),
                isPlaying: self.playbackState == .playing
            )
            AuralisLog.playback.debug(
                "MUSIC_HAPTICS_IDENTITY_LATE_UPGRADE track=\(requestedIdentity.description, privacy: .public) source=system_isrc"
            )
        }
    }

    private func cancelCurrentHapticsIdentityUpgrade() {
        currentHapticsIdentityUpgradeTask?.cancel()
        currentHapticsIdentityUpgradeTask = nil
    }

    /// 已下载到本地的曲目（首页「下载」快捷入口与下载浏览页的数据源）。
    public var downloadedTracks: [Track] {
        catalog.tracks.filter { downloadStore.isDownloaded($0) }
    }

    public func isDownloaded(_ track: Track) -> Bool { downloadStore.isDownloaded(track) }

    /// 当前本地缓存中的全部曲目 ID（供缓存维护 / 陈旧缓存检测）。
    public func allCachedTrackIDs() async -> Set<GlobalID> {
        await downloadStore.allCachedTrackIDs()
    }
    public func isDownloading(_ track: Track) -> Bool { downloadStore.isDownloading(track) }

    public func downloadInfo(for track: Track) -> DownloadTaskInfo? {
        downloadStore.info(for: track)
    }

    public func downloadedEntry(for track: Track) -> TrackCacheStore.CachedTrackEntry? {
        downloadStore.cachedEntry(for: track)
    }

    public var activeDownloadTracks: [Track] {
        catalog.tracks.filter {
            guard let status = downloadStore.info(for: $0)?.status else { return false }
            return status == .queued || status == .downloading
        }
    }

    public var failedDownloadTracks: [Track] {
        catalog.tracks.filter { downloadStore.info(for: $0)?.status == .failed }
    }

    /// 下载歌曲到本地缓存；完成后该歌曲优先本地播放。
    public func download(_ track: Track) {
        downloadStore.download(track)
    }

    /// 后台下载会话事件转发（系统在后台恢复下载后调用）。
    public func handleBackgroundDownloadEvents(identifier: String, completion: @escaping () -> Void) {
        // delegate 队列是主队列，completion 在 urlSessionDidFinishEvents 时直接调用。
        downloadStore.handleBackgroundEvents(identifier: identifier, completion: completion)
    }

    /// 取消正在进行的下载。
    public func cancelDownload(_ track: Track) {
        downloadStore.cancel(track)
    }

    public func retryDownload(_ track: Track) {
        downloadStore.retry(track)
    }

    public func cancelAllDownloads() {
        downloadStore.cancelAll()
    }

    public func clearDownloadOperationError() {
        downloadStore.clearOperationError()
    }

    /// 删除本地缓存文件。
    /// 批量下载：跳过已下载 / 正在下载的曲目。用于专辑 / 歌单 / 艺术家整批离线。
    public func downloadAll(_ tracks: [Track]) {
        for track in tracks {
            if !isDownloaded(track), !isDownloading(track) {
                download(track)
            }
        }
    }

    public func removeDownload(_ track: Track) {
        Task { await downloadStore.remove(track) }
    }

    public func removeAllDownloads() async {
        await downloadStore.removeAll()
    }

    // MARK: - Playlists

    private let playlistOperations = PlaylistOperationCoordinator()
    private var playlistSessionRevision: UInt64 = 0

    private func playlistIdentity(_ playlist: Playlist) -> GlobalID {
        GlobalID(serverID: playlist.serverID, remoteID: playlist.id.rawValue)
    }

    private func playlistIndex(_ id: GlobalID) -> Int? {
        catalog.playlists.firstIndex { playlistIdentity($0) == id }
    }

    private func playlistSessionIsCurrent(_ revision: UInt64, serverID: ServerID) -> Bool {
        !Task.isCancelled && playlistSessionRevision == revision && catalog.isServerEnabled(serverID)
    }

    func fetchPlaylistSnapshot(_ id: GlobalID) async throws -> Playlist? {
        guard catalog.isServerEnabled(id.serverID) else { throw ServerConnectionError.serverUnavailable }
        return try await connector.fetchPlaylistSnapshot(serverID: id.serverID, playlistID: PlaylistID(rawValue: id.remoteID))
    }

    private func submitPlaylistMutation(_ revision: UInt64, serverID: ServerID) async -> Bool {
        guard ToolExecutionContext.permitsMutationCommit else { return false }
        await ToolExecutionContext.reportSubmission("歌单操作已提交，正在核验服务器结果。")
        return playlistSessionIsCurrent(revision, serverID: serverID) && ToolExecutionContext.permitsMutationCommit
    }

    /// 把歌曲追加到服务器歌单，成功后同步更新本地歌单缓存。
    @discardableResult
    public func addToPlaylist(_ playlist: Playlist, track: Track) async -> Bool {
        await addTracksToPlaylist(playlist, tracks: [track])
    }

    /// 批量追加歌曲：一次连接器调用、一次本地目录更新和一次持久化。
    /// 这是 Agent 与 UI 共用的批量提交边界，不能在上层逐首循环。
    @discardableResult
    public func addTracksToPlaylist(_ playlist: Playlist, tracks: [Track]) async -> Bool {
        let gid = playlistIdentity(playlist)
        let revision = playlistSessionRevision
        await playlistOperations.acquire(gid)
        defer { playlistOperations.release(gid) }
        guard playlistSessionIsCurrent(revision, serverID: gid.serverID),
              let index = playlistIndex(gid), !catalog.playlists[index].isReadOnly,
              tracks.allSatisfy({ $0.serverID == gid.serverID }) else { return false }
        guard !tracks.isEmpty else { return true }
        guard await submitPlaylistMutation(revision, serverID: gid.serverID) else { return false }
        let succeeded = await connector.addTracksToPlaylist(
            serverID: gid.serverID, playlistID: playlist.id, trackIDs: tracks.map(\.id)
        )
        guard succeeded, playlistSessionIsCurrent(revision, serverID: gid.serverID),
              let currentIndex = playlistIndex(gid) else { return succeeded }
        catalog.playlists[currentIndex].trackIDs.append(contentsOf: tracks.map(\.id))
        catalog.playlists[currentIndex].modifiedAt = Date()
        if playlistTracks[gid] != nil { playlistTracks[gid]?.append(contentsOf: tracks) }
        persistServerPlaylists(catalog.playlists, serverID: gid.serverID)
        return true
    }

    /// 新建歌单（服务器侧创建，成功后写入本地 catalog）。
    @discardableResult
    public func createPlaylist(named name: String, trackIDs: [TrackID] = [], serverID target: ServerID? = nil) async -> Playlist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let serverID = target ?? catalog.activeServerID, catalog.isServerEnabled(serverID) else { return nil }
        let revision = playlistSessionRevision
        guard await submitPlaylistMutation(revision, serverID: serverID) else { return nil }
        guard let playlist = await connector.createPlaylist(serverID: serverID, name: trimmed, trackIDs: trackIDs) else { return nil }
        guard playlistSessionIsCurrent(revision, serverID: serverID) else { return playlist }
        if let index = playlistIndex(playlistIdentity(playlist)) {
            catalog.playlists[index] = playlist
        } else {
            catalog.playlists.append(playlist)
        }
        // 新歌单立即可见：写入 SQLite，后续「把歌曲加入这个歌单」才能解析到该歌单 ID。
        persistServerPlaylists(catalog.playlists, serverID: serverID)
        return playlist
    }

    /// 重命名歌单。
    @discardableResult
    public func renamePlaylist(id: PlaylistID, to name: String) async -> Bool {
        guard let serverID = catalog.activeServerID else { return false }
        return await renamePlaylist(globalID: GlobalID(serverID: serverID, remoteID: id.rawValue), to: name)
    }

    public func renamePlaylist(globalID gid: GlobalID, to name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let serverID = gid.serverID
        let id = PlaylistID(rawValue: gid.remoteID)
        let revision = playlistSessionRevision
        await playlistOperations.acquire(gid)
        defer { playlistOperations.release(gid) }
        guard playlistSessionIsCurrent(revision, serverID: gid.serverID),
              let index = playlistIndex(gid) else { return false }
        let playlist = catalog.playlists[index]
        // R06：readonly 歌单禁止修改。
        guard !playlist.isReadOnly else { return false }
        guard await submitPlaylistMutation(revision, serverID: serverID) else { return false }
        let succeeded = await connector.renamePlaylist(serverID: serverID, playlistID: id, name: trimmed)
        if succeeded, playlistSessionIsCurrent(revision, serverID: gid.serverID), let index = playlistIndex(gid) {
            catalog.playlists[index].name = trimmed
            catalog.playlists[index].modifiedAt = Date()
            persistServerPlaylists(catalog.playlists, serverID: serverID)
        }
        return succeeded
    }

    /// 按下标批量移除歌单中的曲目（曲目本身仍留在音乐库）。
    @discardableResult
    public func removeFromPlaylist(id: PlaylistID, atIndices indices: [Int]) async -> Bool {
        guard let serverID = catalog.activeServerID else { return false }
        return await removeFromPlaylist(globalID: GlobalID(serverID: serverID, remoteID: id.rawValue), atIndices: indices, expectedTracks: nil)
    }

    func removeFromPlaylist(globalID gid: GlobalID, atIndices indices: [Int], expectedTracks: [TrackID]?) async -> Bool {
        guard !indices.isEmpty else { return false }
        let serverID = gid.serverID
        let id = PlaylistID(rawValue: gid.remoteID)
        let revision = playlistSessionRevision
        await playlistOperations.acquire(gid)
        defer { playlistOperations.release(gid) }
        guard playlistSessionIsCurrent(revision, serverID: gid.serverID),
              let index = playlistIndex(gid) else { return false }
        let playlist = catalog.playlists[index]
        // R06：readonly 歌单禁止修改。
        guard !playlist.isReadOnly,
              expectedTracks.map({ $0 == playlist.trackIDs }) ?? true,
              await submitPlaylistMutation(revision, serverID: serverID) else { return false }
        let succeeded = await connector.removeFromPlaylist(serverID: serverID, playlistID: id, indices: indices)
        if succeeded, playlistSessionIsCurrent(revision, serverID: gid.serverID),
           let index = playlistIndex(gid) {
            do {
                for offset in Set(indices).sorted(by: >)
                where catalog.playlists[index].trackIDs.indices.contains(offset) {
                    catalog.playlists[index].trackIDs.remove(at: offset)
                }
                catalog.playlists[index].modifiedAt = Date()
                persistServerPlaylists(catalog.playlists, serverID: serverID)
            }
            // 同步刷新歌单详情已加载的曲目缓存，让 UI（滑动删除）立即反映删除结果。
            if var loaded = playlistTracks[gid] {
                for offset in Set(indices).sorted(by: >) where loaded.indices.contains(offset) {
                    loaded.remove(at: offset)
                }
                playlistTracks[gid] = loaded
            }
        }
        return succeeded
    }

    /// 调整歌单内曲目顺序（R02：单请求整表替换，避免「清空→追加」的数据丢失窗口）。
    @discardableResult
    public func reorderPlaylist(id: PlaylistID, from: Int, to: Int) async -> Bool {
        guard let serverID = catalog.activeServerID else { return false }
        return await reorderPlaylist(globalID: GlobalID(serverID: serverID, remoteID: id.rawValue), from: from, to: to, expectedTracks: nil)
    }

    func reorderPlaylist(globalID gid: GlobalID, from: Int, to: Int, expectedTracks: [TrackID]?) async -> Bool {
        let serverID = gid.serverID
        let id = PlaylistID(rawValue: gid.remoteID)
        let revision = playlistSessionRevision
        await playlistOperations.acquire(gid)
        defer { playlistOperations.release(gid) }
        guard playlistSessionIsCurrent(revision, serverID: gid.serverID),
              let index = playlistIndex(gid) else { return false }
        let playlist = catalog.playlists[index]
        // R06：readonly 歌单禁止修改。
        guard !playlist.isReadOnly, expectedTracks.map({ $0 == playlist.trackIDs }) ?? true else { return false }
        var ids = playlist.trackIDs
        guard ids.indices.contains(from) else { return false }
        let moved = ids.remove(at: from)
        ids.insert(moved, at: min(max(to, 0), ids.count))
        guard await submitPlaylistMutation(revision, serverID: serverID) else { return false }
        let succeeded = await connector.replacePlaylistTracks(serverID: serverID, playlistID: id, trackIDs: ids)
        if succeeded, playlistSessionIsCurrent(revision, serverID: gid.serverID),
           let index = playlistIndex(gid) {
            catalog.playlists[index].trackIDs = ids
            catalog.playlists[index].modifiedAt = Date()
            if var loaded = playlistTracks[gid], loaded.indices.contains(from) {
                let movedTrack = loaded.remove(at: from)
                loaded.insert(movedTrack, at: min(max(to, 0), loaded.count))
                playlistTracks[gid] = loaded
            }
            persistServerPlaylists(catalog.playlists, serverID: serverID)
        }
        return succeeded
    }

    public func duplicatePlaylist(id: PlaylistID) async -> Playlist? {
        guard let serverID = catalog.activeServerID else { return nil }
        return await duplicatePlaylist(globalID: GlobalID(serverID: serverID, remoteID: id.rawValue))
    }

    public func duplicatePlaylist(globalID: GlobalID) async -> Playlist? {
        guard let index = playlistIndex(globalID) else { return nil }
        let source = catalog.playlists[index]
        let byID = Dictionary(uniqueKeysWithValues: catalog.tracks.filter { $0.serverID == source.serverID }.map { ($0.id, $0) })
        let tracks = source.trackIDs.compactMap { byID[$0] }
        guard tracks.count == source.trackIDs.count else { return nil }
        return await createPlaylist(
            named: String(localized: "\(source.name) 副本", bundle: .module),
            trackIDs: tracks.map(\.id),
            serverID: source.serverID
        )
    }

    public func deletePlaylist(id: PlaylistID) async -> Bool {
        guard let serverID = catalog.activeServerID else { return false }
        return await deletePlaylist(globalID: GlobalID(serverID: serverID, remoteID: id.rawValue))
    }

    public func deletePlaylist(globalID: GlobalID) async -> Bool {
        playlistDeletionError = nil
        let playlistID = PlaylistID(rawValue: globalID.remoteID)
        let revision = playlistSessionRevision
        await playlistOperations.acquire(globalID)
        defer { playlistOperations.release(globalID) }
        guard playlistSessionIsCurrent(revision, serverID: globalID.serverID) else { return false }
        guard let playlist = catalog.playlists.first(where: {
            $0.id == playlistID && $0.serverID == globalID.serverID
        }) else {
            playlistDeletionError = String(localized: "无法定位歌单所属服务器。", bundle: .module)
            return false
        }
        // R06：readonly 歌单禁止删除。
        guard !playlist.isReadOnly else {
            playlistDeletionError = String(localized: "该歌单为只读歌单，无法删除。", bundle: .module)
            return false
        }
        guard await submitPlaylistMutation(revision, serverID: globalID.serverID) else { return false }
        let succeeded = await connector.deletePlaylist(serverID: globalID.serverID, playlistID: playlistID)
        guard succeeded else {
            playlistDeletionError = String(localized: "服务器未确认删除。请检查网络与歌单权限后重试。", bundle: .module)
            return false
        }
        if playlistSessionIsCurrent(revision, serverID: globalID.serverID) {
            deletedPlaylistIDs.insert(globalID)
            catalog.playlists.removeAll { playlistIdentity($0) == globalID }
            playlistTracks.removeValue(forKey: globalID)
            playlistIDsNeedingContentRefresh.remove(globalID)
            if case let .playlist(shown) = browseDestination, playlistIdentity(shown) == globalID {
                browseDestination = .playlists
            }
        }
        try? await catalogCoordinator.store.deletePlaylist(globalID)
        return true
    }

    public func clearPlaylistDeletionError() {
        playlistDeletionError = nil
    }

    /// 按需从服务器拉取歌单内的完整曲目列表并缓存。
    /// getPlaylists（复数）只返回歌单元数据不含 entry，必须调 getPlaylist（单数）才有曲目。
    public func loadPlaylistTracks(playlistID: PlaylistID) {
        guard let serverID = catalog.activeServerID else { return }
        loadPlaylistTracks(globalID: GlobalID(serverID: serverID, remoteID: playlistID.rawValue))
    }

    public func loadPlaylistTracks(globalID gid: GlobalID) {
        guard let index = playlistIndex(gid) else { return }
        let playlist = catalog.playlists[index]
        guard playlistTracks[gid] == nil, !loadingPlaylistIDs.contains(gid) else { return }
        let revision = playlistSessionRevision
        loadingPlaylistIDs.insert(gid)
        Task { await fetchAndCachePlaylist(playlist, revision: revision) }
    }

    /// Used by both detail loading and background refresh. Failed reads preserve
    /// the last valid contents and remain retryable; a successful empty result clears them.
    func fetchAndCachePlaylist(_ playlist: Playlist, revision: UInt64? = nil) async {
        let revision = revision ?? playlistSessionRevision
        let gid = playlistIdentity(playlist)
        await playlistOperations.acquire(gid)
        defer {
            playlistOperations.release(gid)
            if playlistSessionRevision == revision { loadingPlaylistIDs.remove(gid) }
        }
        guard playlistSessionIsCurrent(revision, serverID: gid.serverID), playlistIndex(gid) != nil else { return }
        do {
            let tracks = try await connector.fetchPlaylistTracks(serverID: gid.serverID, playlistID: playlist.id)
            guard playlistSessionIsCurrent(revision, serverID: gid.serverID),
                  let index = playlistIndex(gid) else { return }
            playlistTracks[gid] = tracks
            catalog.playlists[index].trackIDs = tracks.map(\.id)
            // Persist the valid empty result as well; upsert alone intentionally preserves old entries.
            try await catalogCoordinator.store.upsertPlaylist(catalog.playlists[index], serverID: gid.serverID)
            try await catalogCoordinator.store.setPlaylistTracks(
                gid, trackGIDs: tracks.map { GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue) }
            )
            guard playlistSessionIsCurrent(revision, serverID: gid.serverID) else { return }
            playlistIDsNeedingContentRefresh.remove(gid)
        } catch {
            // Do not cache a failure as [], and do not clear its refresh marker.
        }
    }

    private var playlistCachingTask: Task<Void, Never>?

    public func cachePlaylistContentsInBackground() {
        guard playlistCachingTask == nil else { return }
        let pending = catalog.playlists.filter {
            $0.trackIDs.isEmpty || playlistIDsNeedingContentRefresh.contains(playlistIdentity($0))
        }
        guard !pending.isEmpty else { return }
        let revision = playlistSessionRevision
        playlistCachingTask = Task { @MainActor in
            defer {
                if self.playlistSessionRevision == revision { self.playlistCachingTask = nil }
            }
            for playlist in pending {
                guard self.playlistSessionIsCurrent(revision, serverID: playlist.serverID) else { return }
                await self.fetchAndCachePlaylist(playlist, revision: revision)
            }
        }
    }

    private func invalidatePlaylistSession() {
        playlistSessionRevision &+= 1
        playlistCachingTask?.cancel()
        playlistCachingTask = nil
    }

    // MARK: - Annotations

    @Published private var favoriteCollectionsRevision = 0

    private static func favoriteAlbumsKey(_ serverID: ServerID) -> String { "auralis.favAlbums.\(serverID.rawValue)" }
    private static func favoriteArtistsKey(_ serverID: ServerID) -> String { "auralis.favArtists.\(serverID.rawValue)" }

    public func isAlbumFavorite(_ album: Album) -> Bool {
        defaults.stringArray(forKey: Self.favoriteAlbumsKey(album.serverID))?.contains(album.id.rawValue) ?? false
    }

    public func isArtistFavorite(_ artist: Artist) -> Bool {
        defaults.stringArray(forKey: Self.favoriteArtistsKey(artist.serverID))?.contains(artist.id.rawValue) ?? false
    }

    public func toggleAlbumFavorite(_ album: Album) {
        let favorite = !isAlbumFavorite(album)
        Task { _ = await setAlbumFavorite(globalID: album.globalID, isFavorite: favorite) }
    }

    public func toggleArtistFavorite(_ artist: Artist) {
        let favorite = !isArtistFavorite(artist)
        Task { _ = await setArtistFavorite(globalID: artist.globalID, isFavorite: favorite) }
    }

    /// 去除歌单内重复曲目（保留首次出现），同步服务器。
    public func removeDuplicateSongs(from playlistID: PlaylistID) async {
        guard let serverID = catalog.activeServerID else { return }
        await removeDuplicateSongs(from: GlobalID(serverID: serverID, remoteID: playlistID.rawValue))
    }

    public func removeDuplicateSongs(from globalID: GlobalID) async {
        guard let index = playlistIndex(globalID) else { return }
        let playlist = catalog.playlists[index]
        var seen = Set<TrackID>()
        var duplicates: [Int] = []
        for (index, trackID) in playlist.trackIDs.enumerated() {
            if !seen.insert(trackID).inserted { duplicates.append(index) }
        }
        guard !duplicates.isEmpty else { return }
        _ = await removeFromPlaylist(globalID: globalID, atIndices: duplicates, expectedTracks: playlist.trackIDs)
    }

    public func setAlbumFavorite(globalID: GlobalID, isFavorite: Bool) async -> Bool {
        guard catalog.isServerEnabled(globalID.serverID),
              await connector.setAlbumFavorite(
                  serverID: globalID.serverID, albumID: AlbumID(rawValue: globalID.remoteID), isFavorite: isFavorite
              ) else { return false }
        updateFavoriteCollection(globalID.remoteID, key: Self.favoriteAlbumsKey(globalID.serverID), isFavorite: isFavorite)
        return true
    }

    public func setArtistFavorite(globalID: GlobalID, isFavorite: Bool) async -> Bool {
        guard catalog.isServerEnabled(globalID.serverID),
              await connector.setArtistFavorite(
                  serverID: globalID.serverID, artistID: ArtistID(rawValue: globalID.remoteID), isFavorite: isFavorite
              ) else { return false }
        updateFavoriteCollection(globalID.remoteID, key: Self.favoriteArtistsKey(globalID.serverID), isFavorite: isFavorite)
        return true
    }

    private func updateFavoriteCollection(_ id: String, key: String, isFavorite: Bool) {
        var ids = Set(defaults.stringArray(forKey: key) ?? [])
        if isFavorite { ids.insert(id) } else { ids.remove(id) }
        defaults.set(Array(ids), forKey: key)
        favoriteCollectionsRevision &+= 1
    }

    public func setRating(globalID: GlobalID, rating: Int) async -> Bool {
        let clamped = min(max(rating, 0), 5)
        guard catalog.isServerEnabled(globalID.serverID) else { return false }
        if let index = catalog.tracks.firstIndex(where: { $0.globalID == globalID }) {
            catalog.tracks[index].rating = clamped == 0 ? nil : clamped
            if currentTrack.globalID == globalID { currentTrack = catalog.tracks[index] }
        }
        return await connector.setRating(serverID: globalID.serverID, trackID: TrackID(rawValue: globalID.remoteID), rating: clamped)
    }

    // MARK: - Server lifecycle

    public func testActiveServerConnection() async -> Bool {
        guard let serverID = catalog.activeServerID else { return false }
        return await testServerConnection(serverID: serverID)
    }

    public func testServerConnection(serverID: ServerID) async -> Bool {
        guard (try? await catalogCoordinator.store.listServers())?.contains(where: { $0.id == serverID }) == true else {
            return false
        }
        return await connector.ping(serverID: serverID)
    }

    /// Selects the default for actions that do not already have a server.
    @discardableResult
    public func switchServer(serverID: ServerID) async -> Bool {
        guard await setServerEnabled(true, serverID: serverID) else { return false }
        catalog.selectPrimaryServer(serverID)
        persistServerSelection()
        updatePrimaryServerState()
        await refreshDislikedState()
        return catalog.activeServerID == serverID
    }

    @discardableResult
    public func setServerEnabled(_ enabled: Bool, serverID: ServerID) async -> Bool {
        let revision = UUID()
        serverSelectionRevision[serverID] = revision
        if !enabled {
            disableServer(serverID)
            return true
        }
        guard !catalog.isServerEnabled(serverID) else { return true }
        do {
            guard let result = try await connector.restoreConnection(serverID: serverID),
                  result.account.id == serverID,
                  serverSelectionRevision[serverID] == revision else { return false }
            apply(result)
            persistServerSelection()
            return true
        } catch {
            guard serverSelectionRevision[serverID] == revision else { return false }
            serverConnectionState = .failed(ConnectionErrorDescription.describe(error))
            return false
        }
    }

    func sourceLabel(for serverID: ServerID) -> String? {
        guard catalog.enabledAccounts.count > 1 else { return nil }
        if serverID == LocalCatalogOverlay.localServerID { return String(localized: "本地音乐", bundle: .module) }
        return catalog.enabledAccounts.first { $0.id == serverID }?.displayName
    }

    func canUseSource(_ serverID: ServerID) -> Bool {
        serverID == LocalCatalogOverlay.localServerID || catalog.isServerEnabled(serverID)
    }

    private func persistServerSelection() {
        defaults.set(catalog.enabledAccounts.map { $0.id.rawValue }, forKey: Self.enabledServersKey)
        defaults.set(catalog.activeServerID?.rawValue, forKey: Self.lastActiveServerKey)
    }

    private func updatePrimaryServerState() {
        guard let account = catalog.activeAccount else {
            artworkStore.setServerID(nil)
            serverCapabilities = ServerCapabilities()
            serverAuthenticationFailed = false
            serverConnectionState = .idle
            return
        }
        artworkStore.setServerID(account.id.rawValue)
        let details = serverConnectionDetails[account.id]
        serverCapabilities = details?.capabilities ?? ServerCapabilities()
        serverAuthenticationFailed = false
        serverConnectionState = .connected(
            account: account,
            serverType: details?.type,
            serverVersion: details?.version,
            trackCount: catalog.tracks.lazy.filter { $0.serverID == account.id }.count
        )
    }

    private func disableServer(_ serverID: ServerID) {
        guard catalog.isServerEnabled(serverID) else { return }
        let wasPrimary = catalog.activeServerID == serverID
        cancelServerWork(serverID)
        if currentTrack.serverID == serverID {
            stopPlayback()
            lastStopReason = .serverDisconnected
            currentTrack = Track(
                id: "placeholder", serverID: LibraryCatalog.placeholderServerID,
                albumID: "placeholder", artistID: "placeholder",
                title: String(localized: "请先连接服务器", bundle: .module), artistName: "", albumTitle: "", duration: 0
            )
            actualDuration = nil
        }
        let previousQueue = logicalQueueTracks
        if previousQueue.contains(where: { $0.serverID == serverID }) {
            let selected = logicalQueueCurrentIndex
            let remaining = previousQueue.filter { $0.serverID != serverID }
            if let selected, previousQueue.indices.contains(selected), previousQueue[selected].serverID != serverID {
                let position = previousQueue.prefix(selected).count { $0.serverID != serverID }
                if remaining.count > largeContextThreshold {
                    contextPreparationGeneration &+= 1
                    installLargeLogicalContext(remaining, currentIndex: position)
                } else {
                    queue = remaining
                    if queueStore.entries.indices.contains(position) {
                        _ = queueStore.play(entryID: queueStore.entries[position].id)
                    }
                }
            } else {
                queue = remaining
            }
        }
        let previousCatalog = catalog
        catalog = catalog.removingServer(serverID)
        if currentTrack.id.rawValue == "placeholder", let track = queue.first ?? catalog.tracks.first {
            currentTrack = track
            loadLyricsIfNeeded(for: track)
        }
        SpotlightIndexer.remove(
            tracks: previousCatalog.tracks.filter { $0.serverID == serverID },
            albums: previousCatalog.albums.filter { $0.serverID == serverID },
            artists: previousCatalog.artists.filter { $0.serverID == serverID },
            playlists: previousCatalog.playlists.filter { $0.serverID == serverID }
        )
        serverGenres.removeValue(forKey: serverID)
        serverConnectionDetails.removeValue(forKey: serverID)
        loadedLyrics = loadedLyrics.filter { $0.key.serverID != serverID }
        dislikedTrackIDs = dislikedTrackIDs.filter { $0.serverID != serverID }
        playlistTracks = playlistTracks.filter { $0.key.serverID != serverID }
        playlistIDsNeedingContentRefresh = playlistIDsNeedingContentRefresh.filter { $0.serverID != serverID }
        deletedPlaylistIDs = deletedPlaylistIDs.filter { $0.serverID != serverID }
        if case let .playlist(shown) = browseDestination, shown.serverID == serverID { browseDestination = .playlists }
        persistServerSelection()
        if wasPrimary { updatePrimaryServerState() }
        schedulePlaybackSessionPersistence()
        schedulePreparedNext()
        rebuildGenres()
        homeStore.regenerateRandom(from: catalog.tracks, dislikedTrackIDs: dislikedTrackIDs)
        refreshHomeSnapshots()
    }

    private func cancelServerWork(_ serverID: ServerID) {
        catalogCoordinator.disableSync(serverID: serverID)
        invalidatePlaylistSession()
        loadingPlaylistIDs = []
        clearServerSearch()
        loadingGenre = nil
        genreTracks = nil
    }

    /// 修改服务器显示名称（持久化到本地库与 SQLite 目录，不影响凭据 / 连接 / 资料库）。
    public func renameServer(serverID: ServerID, to name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let account = (try? await catalogCoordinator.store.listServers())?
            .first(where: { $0.id == serverID })
        else { return false }
        var updated = account
        updated.displayName = trimmed
        guard await connector.updateServerDisplayName(serverID: serverID, displayName: trimmed) else { return false }
        try? await catalogCoordinator.store.upsertServer(updated)
        if catalog.isServerEnabled(serverID) {
            catalog.updateAccount(updated)
            if catalog.activeServerID == serverID { updatePrimaryServerState() }
        }
        return true
    }

    /// 只更新外网降级地址；内网主地址、服务器身份和 Keychain 凭据保持不变。
    public func updateServerExternalBaseURL(serverID: ServerID, to url: URL?) async -> Bool {
        guard let account = (try? await catalogCoordinator.store.listServers())?
            .first(where: { $0.id == serverID })
        else { return false }
        var updated = account
        updated.externalBaseURL = url
        guard await connector.updateServerExternalBaseURL(serverID: serverID, externalBaseURL: url) else { return false }
        try? await catalogCoordinator.store.upsertServer(updated)
        if catalog.isServerEnabled(serverID) {
            catalog.updateAccount(updated)
            if catalog.activeServerID == serverID { updatePrimaryServerState() }
        }
        return true
    }

    public func updateServerConfiguration(serverID: ServerID, update: ServerConfigurationUpdate) async -> Bool {
        guard let updated = await connector.updateServerConfiguration(serverID: serverID, update: update) else { return false }
        try? await catalogCoordinator.store.upsertServer(updated)
        if catalog.isServerEnabled(serverID) {
            catalog.updateAccount(updated)
            if catalog.activeServerID == serverID { updatePrimaryServerState() }
        }
        return true
    }

    /// 备份恢复：把服务器账号与登录凭据写回本地（不联网、不触发资料同步）。
    /// 仅登记账号信息，不会自动下载 / 同步音乐资料库。
    /// 关键写入失败必须抛出，禁止「界面显示恢复成功、实际凭据没写进去」（P2-4）。
    public func restoreServerAccountFromBackup(_ account: ServerAccount, secret: String?) async throws {
        try await connector.restoreAccountFromBackup(account, secret: secret)
    }

    /// Removes the server account and its local data.
    public func removeServerLocally(serverID: ServerID) async {
        serverSelectionRevision[serverID] = UUID()
        disableServer(serverID)
        await catalogCoordinator.purgeLocalData(serverID: serverID)
        await connector.forgetServer(serverID: serverID)
        await downloadStore.restoreCachedIDs()
    }

    // MARK: - Lyrics

    /// 按需从服务器拉取歌词并写入 catalog，播放页与检查器会自动刷新。
    /// 拉取过（无论成败）的曲目不会重复请求。
    private func loadLyricsIfNeeded(for track: Track) {
        let globalID = queueIdentity(track)
        guard lyrics(for: track) == nil,
              !lyricsUnavailable.contains(globalID),
              !lyricsInFlight.contains(globalID)
        else { return }
        Task { [weak self] in
            _ = await self?.loadLyrics(for: track)
        }
    }

    // MARK: - Artwork

    /// 已缓存的封面图；未加载时返回 nil，视图应展示占位封面并调用 loadArtwork。
    /// R01：播放器/当前曲目场景必须显式传 serverID（currentTrack.serverID）——
    /// 浏览型调用（专辑页等）不传，按当前浏览服务器兜底。
    public func artworkImage(key: String?, targetPixelSize: Int, serverID: ServerID? = nil) -> PlatformImage? {
        artworkStore.image(remoteKey: key, targetPixelSize: targetPixelSize, serverID: serverID)
    }

    /// 兼容非 SwiftUI 调用者；磁盘、网络、请求去重与后台解码均由独立管线负责。
    public func loadArtwork(key: String?, targetPixelSize: Int) {
        Task { [artworkStore] in
            _ = await artworkStore.load(remoteKey: key, targetPixelSize: targetPixelSize)
        }
    }

    public func togglePlayback() {
        let lease = ToolExecutionContext.lease
        guard lease?.isValidSnapshot != false else { return }
        invalidatePlaybackIntent()
        let generation = playbackIntentGeneration
        if playbackState == .playing || playbackState == .buffering || playbackState == .stalled {
            playbackTask?.cancel()
        }
        // 与 selectAndPlay 同理：按钮点击在 eventdispatch 队列上，
        // engine.play() / engine.pause() 内部触发 FIG/MediaRemote 断言，必须 defer 到主线程。
        DispatchQueue.main.async {
            Task { @MainActor in
                guard self.playbackIntentGeneration == generation,
                      lease?.isValidSnapshot != false else { return }
                var restoredHapticsPreparation: MusicHapticsPlaybackPreparation?
                let restoredHapticsRevision = self.hapticsPreferenceRevision
                if self.playbackState == .playing
                    || self.playbackState == .buffering
                    || self.playbackState == .stalled {
                    self.lastStopReason = .userPaused
                    await self.engine.pause()
                } else if self.playbackState == .preparing {
                    // The player has not reached an actionable pause/resume
                    // state yet; keep the loading presentation stable.
                    return
                } else if case .failed = self.playbackState {
                    // 失败态：重新起播（刷新流地址并重试），不要 resume——
                    // 对已失败的 AVPlayer resume 会静默无声（F16）。
                    self.retryPlayback()
                } else {
                    do {
                        if self.playbackState == .idle {
                            // 进程重启恢复后引擎没有加载曲目：直接从头播放并 seek 到保存的进度。
                            guard let playable = await self.resolvePlayableTrack(self.currentTrack) else {
                                throw PlaybackError.engineFailure(String(localized: "无法取得可播放地址", bundle: .module))
                            }
                            guard !Task.isCancelled, self.playbackIntentGeneration == generation else { return }
                            restoredHapticsPreparation = try await self.playWithMusicHaptics(
                                track: playable,
                                favorite: playable.isFavorite,
                                duration: max(playable.duration, self.currentTrack.duration),
                                lease: lease
                            )
                            if self.playbackPosition > 0 {
                                await self.engine.seek(to: self.playbackPosition)
                            }
                        } else {
                            try await self.engine.resume()
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        guard lease?.isValidSnapshot != false else { return }
                        self.playbackState = .failed(.engineFailure(error.localizedDescription))
                    }
                }
                let updatedState = await self.engine.state()
                guard self.playbackIntentGeneration == generation else { return }
                self.playbackState = updatedState
                if self.playbackState == .playing {
                    // A restored idle player has no active haptics plan yet;
                    // normal resume keeps using the already active plan.
                    if let restoredHapticsPreparation,
                       self.hapticsPreferenceRevision == restoredHapticsRevision {
                        self.playbackPosition = await self.engine.currentPosition() ?? self.playbackPosition
                        self.musicHaptics.activate(
                            restoredHapticsPreparation,
                            position: self.playbackPosition,
                            rate: Double(self.playbackRate)
                        )
                        self.scheduleLateCurrentMusicHapticsIdentityUpgrade(
                            for: self.currentTrack,
                            fallbackPreparation: restoredHapticsPreparation,
                            revision: restoredHapticsRevision
                        )
                    } else if self.hapticsPreferenceRevision == restoredHapticsRevision {
                        self.musicHaptics.resume(
                            position: self.playbackPosition,
                            rate: Double(self.playbackRate)
                        )
                    }
                } else {
                    self.musicHaptics.pause()
                }
                self.syncProgressTimer()
                self.schedulePlaybackSessionPersistence()
                self.mediaIntegration.playbackStateChanged(
                    isPlaying: self.playbackState == .playing,
                    position: self.playbackPosition,
                    rate: self.playbackState == .playing ? self.playbackRate : 0
                )
                self.syncLiveActivity()
            }
        }
    }

    /// 远程命令专用：仅在暂停时恢复。
    public func resumePlayback() {
        if playbackState != .playing { togglePlayback() }
    }

    /// 远程命令专用：仅在播放时暂停。reason 用于区分用户暂停 / 系统中断 / 设备断开。
    public func pausePlayback(reason: PlaybackStopReason = .userPaused) {
        lastStopReason = reason
        if playbackState == .playing || playbackState == .buffering || playbackState == .stalled {
            togglePlayback()
        }
    }

    /// 用户明确停止整个播放会话：停止引擎、清除系统正在播放信息、记录停止原因。
    /// 队列保留，用户可随时继续播放；系统信息只在此时清空（符合「仅用户主动停止才清空」）。
    public func stopPlayback() {
        invalidatePlaybackIntent()
        let generation = playbackIntentGeneration
        guard currentTrack.id.rawValue != "placeholder" else { return }
        lastStopReason = .userStopped
        playbackState = .idle
        hapticsToggleTask?.cancel()
        hapticsToggleTask = nil
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil
        cancelCurrentHapticsIdentityUpgrade()
        preparedNextHapticsRefreshTask?.cancel()
        preparedNextHapticsRefreshTask = nil
        audioPreparationGeneration &+= 1
        prepareNextTask?.cancel()
        prepareNextTask = nil
        hapticsPreferenceRevision &+= 1
        currentHapticsContext = nil
        currentMusicHapticsEnabled = false
        playbackPosition = 0
        playbackTask?.cancel()
        handoffActivity?.invalidate()
        schedulePlaybackSessionPersistence()
        Task { @MainActor in
            guard self.playbackIntentGeneration == generation else { return }
            await self.engine.stop()
            guard self.playbackIntentGeneration == generation else { return }
            self.musicHaptics.stop()
            let state = await self.engine.state()
            guard self.playbackIntentGeneration == generation else { return }
            self.playbackState = state
            self.syncProgressTimer()
            self.mediaIntegration.stop()
        }
    }

    /// 向前跳转（默认 30 秒）。
    public func skipForward(seconds: TimeInterval = 30) {
        let duration = effectivePlaybackDuration
        let target = duration > 0 ? min(playbackPosition + seconds, duration) : playbackPosition + seconds
        seekToAbsolute(target)
    }

    /// 向后跳转（默认 15 秒）。
    public func skipBackward(seconds: TimeInterval = 15) {
        seekToAbsolute(max(playbackPosition - seconds, 0))
    }

    @discardableResult
    func seekToAbsolute(_ position: TimeInterval) -> Task<Bool, Never> {
        playbackPosition = position
        schedulePlaybackSessionPersistence()
        let track = currentTrack
        let generation = playbackIntentGeneration
        let task = Task {
            // seek 竞态防护（P2-18）：执行前若已切歌则放弃旧 seek，避免落到新曲目。
            // 用 GlobalID 比较，切换服务器后同 TrackID 不会误通过。
            guard self.playbackIntentIsCurrent(generation, track: track),
                  ToolExecutionContext.permitsMutationCommit else { return false }
            await engine.seek(to: position)
            guard self.playbackIntentIsCurrent(generation, track: track) else { return false }
            musicHaptics.seek(
                position: position,
                playing: playbackState == .playing,
                rate: Double(playbackRate)
            )
            mediaIntegration.seekCompleted(position: position, isPlaying: playbackState == .playing, rate: playbackState == .playing ? playbackRate : 0)
            let actualPosition = await engine.currentPosition()
            guard self.playbackIntentIsCurrent(generation, track: track) else { return false }
            let content = liveActivityContent()
            Task { await liveActivityManager.updatePlayback(content, reason: .seek) }
            return actualPosition.map { abs($0 - position) <= 1 } == true
        }
        lastSeekExecution = task
        return task
    }

    public func next() {
        if isShuffled {
            playRandomFromQueue()
            return
        }
        if let logical = largeLogicalContext, let lIdx = largeLogicalCurrentIndex {
            // 大窗口：基于 logical 索引推进
            if lIdx + 1 < logical.count {
                let target = lIdx + 1
                ensureLargeWindowContains(logicalIndex: target)
                if let next = queueStore.advanceForward() {
                    shufflePlayedLogicalIDs.insert(target)
                    selectAndPlay(next)
                    refillLargeWindowIfNeeded()
                    return
                }
                // 兜底：窗口未包含时直接播 logical 下一首并重建窗口
                let track = logical[target]
                rebuildLargeWindow(around: target)
                // 重建后 current 已按 occurrence 精确选中；不要按 GlobalID 回查重复歌曲。
                selectAndPlay(track, reconcileQueue: false)
                return
            } else if repeatMode == .all, logical.count > 1 {
                // 绕回首首：重置窗口到 0
                let first = logical[0]
                rebuildLargeWindow(around: 0)
                selectAndPlay(first, reconcileQueue: false)
                return
            }
            return
        }
        // 普通队列
        // R05：队列推进用 queueStore.advanceForward()——currentIndex 是权威状态，
        // 绝不从歌曲 TrackID 反推：重复歌曲不会回退到第一个匹配，
        // 例如 [A, B, A, C] 播放第二个 A 时，next() 正确走到 C。
        if let next = queueStore.advanceForward() {
            selectAndPlay(next)
        } else if repeatMode == .all, queueStore.count > 1, let firstEntry = queueStore.entries.first {
            // 列表循环：到队尾绕回第一首（用队首 entry 定位，保持 index 语义）。
            _ = queueStore.play(entryID: firstEntry.id)
            selectAndPlay(firstEntry.track)
        }
    }

    /// 只随机尚未播放的剩余队列（当前曲目之后），保持已播放部分顺序不变。
    /// R05：在 entry 层面 shuffle（保留 UUID）——当前项身份不因重建而丢失，
    /// 重复歌曲播放第二个 A 时 currentIndex 不会漂移到第一个 A。
    public func shuffleRemainingInQueue() {
        if largeLogicalContext != nil {
            let didMutate = mutateLargeLogicalQueue { items, currentToken in
                guard let currentIndex = items.firstIndex(where: { $0.token == currentToken }) else { return }
                let tailStart = currentIndex + 1
                guard items.count - tailStart > 1 else { return }
                items[tailStart...].shuffle()
            }
            if didMutate { schedulePlaybackSessionPersistence() }
            return
        }
        guard let index = currentQueueIndex, queueStore.entries.indices.contains(index) else { return }
        let tailCount = queueStore.count - (index + 1)
        guard tailCount > 1 else { return }
        let entries = queueStore.entries
        let head = Array(entries.prefix(index + 1))
        let tail = Array(entries.suffix(tailCount)).shuffled()
        queueStore.replace(entries: head + tail, currentTrackID: queueIdentity(currentTrack))
        schedulePlaybackSessionPersistence()
    }

    /// 把当前播放队列保存为服务器歌单；失败返回 false。
    public func saveQueueAsPlaylist(named name: String) async -> Bool {
        let tracks = logicalQueueTracks
        guard let serverID = tracks.first?.serverID, catalog.isServerEnabled(serverID),
              tracks.allSatisfy({ $0.serverID == serverID }) else { return false }
        return await createPlaylist(named: name, trackIDs: tracks.map(\.id), serverID: serverID) != nil
    }

    /// 随机模式：从队列里随机挑一首尚未在本轮随机中播放过的非当前队列项。
    /// R05：随机池与「已播放」记录都用 QueueEntry（UUID）——重复歌曲是两个独立
    /// occurrence，选中 A₂ 就播 A₂（play(entryID:)），而不是只能表达「A」。
    /// 返回 false 表示本轮随机已播完（且不循环）或队列不足，由调用方决定暂停/重播。
    @discardableResult
    private func playRandomFromQueue() -> Bool {
        if let logical = largeLogicalContext {
            guard logical.count > 1 else { return false }
            let currentIndex = largeLogicalCurrentIndex
            var pool = logical.indices.filter { index in
                index != currentIndex && !shufflePlayedLogicalIDs.contains(index)
            }
            if pool.isEmpty {
                if repeatMode == .all {
                    shufflePlayedLogicalIDs.removeAll()
                    pool = logical.indices.filter { $0 != currentIndex }
                } else {
                    return false
                }
            }
            guard let index = pool.randomElement() else { return false }
            let track = logical[index]
            shufflePlayedLogicalIDs.insert(index)
            if let start = largeLogicalWindowStart, !(start..<(start + queueStore.count)).contains(index) {
                rebuildLargeWindow(around: index)
            } else if largeLogicalWindowStart == nil {
                rebuildLargeWindow(around: index)
            } else if let start = largeLogicalWindowStart {
                // window 内也必须按 logical occurrence 定位，不能按 GlobalID 找第一个重复项。
                let localIndex = index - start
                if queueStore.entries.indices.contains(localIndex) {
                    _ = queueStore.play(entryID: queueStore.entries[localIndex].id)
                }
            }
            selectAndPlay(track, reconcileQueue: false)
            return true
        }
        guard queueStore.entries.count > 1 else { return false }
        let currentEntryID = queueStore.currentEntryID
        var pool = queueStore.entries.filter {
            $0.id != currentEntryID && !shufflePlayedEntryIDs.contains($0.id)
        }
        if pool.isEmpty {
            if repeatMode == .all {
                // 列表循环 + 随机：一轮播完，重置后继续随机。
                shufflePlayedEntryIDs.removeAll()
                pool = queueStore.entries.filter { $0.id != currentEntryID }
            } else {
                // 随机 + 不循环：一轮播完即停（不把“随机”当成隐式循环）。
                return false
            }
        }
        guard let entry = pool.randomElement() else { return false }
        shufflePlayedEntryIDs.insert(entry.id)
        _ = queueStore.play(entryID: entry.id)
        selectAndPlay(entry.track)
        return true
    }

    /// 切换曲目的收藏状态，并同步到服务器（star/unstar）。
    public func toggleFavorite(_ track: Track) {
        Task { @MainActor [weak self] in
            _ = await self?.toggleFavoritePersisted(track)
        }
    }

    public func setMusicHapticsPreference(_ preference: TrackHapticsPreference) {
        musicHaptics.setPreference(preference)
    }

    public func setMusicHapticsEnabled(_ enabled: Bool) {
        hapticsConfigurationRevision &+= 1
        let configurationRevision = hapticsConfigurationRevision
        hapticsPreferenceRevision &+= 1
        cancelCurrentHapticsIdentityUpgrade()
        hapticsToggleTask?.cancel()
        hapticsToggleTask = nil
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil

        let wasCurrentEffectiveEnabled = musicHaptics.currentEffectiveEnabled()
        musicHaptics.setGlobalEnabled(enabled)
        let isCurrentEffectiveEnabled = musicHaptics.currentEffectiveEnabled()

        if !enabled {
            // The global value is only the default for `.inherit`.  An
            // explicit `.enabled` current track keeps its sidecar running;
            // only the effective-off case stops output.  In both cases the
            // prepared audio item remains untouched.
            let currentEffectiveEnabled = isCurrentEffectiveEnabled
            if let prepared = preparedMusicHapticsPreparation,
               !musicHaptics.effectiveEnabled(for: prepared) {
                musicHaptics.discardPreparedAnalysis(prepared)
                preparedMusicHapticsPreparation = nil
                if let avEngine = engine as? AVFoundationPlaybackEngine {
                    avEngine.discardPreparedMusicHapticsPlaybackPreparation()
                }
            }
            preparedNextHapticsRefreshTask?.cancel()
            preparedNextHapticsRefreshTask = nil
            currentMusicHapticsEnabled = currentEffectiveEnabled
            if !currentEffectiveEnabled {
                mediaIntegration.setInternationalStandardRecordingCode(nil)
            }
            scheduleCurrentMusicHapticsEffectiveState(
                for: currentTrack,
                revision: hapticsPreferenceRevision
            )
            // If the next sidecar was still in flight, the configuration
            // revision above invalidated it. Recreate only that sidecar so a
            // next track with an explicit `.enabled` override still works
            // while the global default is off; the prepared audio item stays.
            if preparedMusicHapticsPreparation == nil {
                refreshPreparedNextHapticsIfNeeded(
                    configurationRevision: configurationRevision
                )
            }
            // If a current sidecar was already effective, a global change
            // cannot change its runtime meaning for this track: `.enabled`
            // remains enabled, while `.inherit` was stopped above. Preserve
            // the existing sidecar in both cases. When no effective sidecar
            // exists, resolve once so an explicit `.enabled` override that
            // was still preparing is not lost.
            if !wasCurrentEffectiveEnabled {
                reprepareCurrentMusicHapticsIfNeeded(
                    configurationRevision: configurationRevision
                )
            }
            return
        }

        // The playback-page Toggle represents the effective setting, not
        // whether the replacement sidecar has finished preparing. Refresh it
        // independently so enabling the global setting is reflected at once
        // even if system lookup or analysis is still in flight.
        scheduleCurrentMusicHapticsEffectiveState(
            for: currentTrack,
            revision: hapticsPreferenceRevision
        )

        // Re-enable only the Haptics sidecars. Neither path recreates the
        // current AVPlayer item or calls prepareNext(track: nil).
        if !wasCurrentEffectiveEnabled {
            reprepareCurrentMusicHapticsIfNeeded(configurationRevision: configurationRevision)
        }
        refreshPreparedNextHapticsIfNeeded(configurationRevision: configurationRevision)
    }

    /// Playback-page single-level toggle. The persisted value remains a
    /// three-state override, while the active Haptics sidecar is updated in
    /// place without restarting, seeking, or replacing the audio player.
    public func setCurrentTrackMusicHapticsEnabled(_ enabled: Bool) {
        guard MusicHapticsPlatformPolicy.isFeatureAvailable,
              currentTrack.id.rawValue != "placeholder"
        else { return }

        hapticsToggleTask?.cancel()
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil
        cancelCurrentHapticsIdentityUpgrade()
        hapticsConfigurationRevision &+= 1
        let configurationRevision = hapticsConfigurationRevision
        hapticsPreferenceRevision &+= 1
        let revision = hapticsPreferenceRevision
        let requestedIdentity = queueIdentity(currentTrack)
        let requestedTrack = currentTrack
        currentMusicHapticsEnabled = enabled

        // A per-track preference invalidates only the prepared Haptics
        // sidecar.  The AVPlayerItem already buffered for the next queue
        // occurrence is deliberately retained for gapless audio.
        preparedNextHapticsRefreshTask?.cancel()
        preparedNextHapticsRefreshTask = nil
        if let prepared = preparedMusicHapticsPreparation {
            musicHaptics.discardPreparedAnalysis(prepared)
            preparedMusicHapticsPreparation = nil
        }
        if let avEngine = engine as? AVFoundationPlaybackEngine {
            avEngine.discardPreparedMusicHapticsPlaybackPreparation()
        }

        if !enabled {
            // Stop output before any identity lookup so a slow enrichment
            // request can never delay the user's explicit off action.
            musicHaptics.disableCurrentOutput()
            mediaIntegration.setInternationalStandardRecordingCode(nil)
            currentMusicHapticsEnabled = false
        }

        hapticsToggleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let diagnostics = await self.musicHaptics.diagnostics()
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else { return }

            let preference = TrackHapticsPreference.preference(
                for: enabled,
                globalEnabled: diagnostics.globalEnabled
            )
            // Turning Haptics off is deliberately network-free.  The store
            // also records a GlobalID alias, so this immediate preference is
            // still honored if a later playback enriches the recording with
            // an ISRC and changes its stable cache key.
            let identity: MusicHapticsIdentity
            if enabled {
                identity = await self.prioritizedMusicHapticsIdentity(for: requestedTrack)
            } else {
                identity = await self.cachedMusicHapticsIdentity(for: requestedTrack)
            }
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else { return }
            await self.musicHaptics.persistPreference(preference, for: identity)
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else { return }

            // Rebuild only the Haptics sidecar for the already prepared next
            // audio item after the new preference is durable.  This also
            // handles [A, A, B]: the second A cannot reuse A1's old plan.
            self.refreshPreparedNextHapticsIfNeeded(
                configurationRevision: configurationRevision
            )

            guard enabled else { return }
            let context = self.currentHapticsContext?.trackIdentity == requestedIdentity
                ? self.currentHapticsContext
                : nil
            let playableTrack = context?.playableTrack ?? requestedTrack
            let duration = context?.duration ?? max(playableTrack.duration, requestedTrack.duration)
            let favorite = context?.favorite ?? playableTrack.isFavorite
            let preparation = await self.musicHaptics.preparePlayback(
                identity: identity,
                favorite: favorite,
                duration: duration,
                playbackURL: playableTrack.streamURL
            )
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            let position = await self.engine.currentPosition() ?? self.playbackPosition
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == revision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            if let avEngine = self.engine as? AVFoundationPlaybackEngine {
                avEngine.installActiveMusicHapticsPlaybackPreparation(preparation)
            }
            let isPlaying = self.playbackState == .playing
            self.musicHaptics.activate(
                preparation,
                position: position,
                rate: Double(self.playbackRate),
                isPlaying: isPlaying
            )
            self.currentHapticsContext = CurrentHapticsContext(
                trackIdentity: requestedIdentity,
                playableTrack: playableTrack,
                hapticsIdentity: preparation.identity,
                duration: duration,
                favorite: favorite
            )
            self.currentMusicHapticsEnabled = self.musicHaptics.effectiveEnabled(
                for: preparation
            )
            self.mediaIntegration.setInternationalStandardRecordingCode(identity.isrc)
        }
    }

    /// Rebuilds only the current Haptics sidecar after the global setting is
    /// enabled again. The existing AVPlayer item and its playback position
    /// remain authoritative throughout this task.
    private func reprepareCurrentMusicHapticsIfNeeded(configurationRevision: Int) {
        guard MusicHapticsPlatformPolicy.isFeatureAvailable,
              currentTrack.id.rawValue != "placeholder" else { return }

        let requestedIdentity = queueIdentity(currentTrack)
        let context = currentHapticsContext?.trackIdentity == requestedIdentity
            ? currentHapticsContext
            : nil
        let playableTrack = context?.playableTrack ?? currentTrack
        let duration = context?.duration ?? max(playableTrack.duration, currentTrack.duration)
        let favorite = context?.favorite ?? playableTrack.isFavorite
        let preferenceRevision = hapticsPreferenceRevision

        hapticsToggleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Re-enabling the global default uses the same bounded ISRC-first
            // path as normal playback.  This is still sidecar work and never
            // delays or recreates the current AVPlayer item.
            let identity = await self.prioritizedMusicHapticsIdentity(for: playableTrack)
            let effectiveEnabled = await self.musicHaptics.effectiveEnabled(for: identity)
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == preferenceRevision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else { return }
            self.currentMusicHapticsEnabled = effectiveEnabled
            guard effectiveEnabled else { return }

            let preparation = await self.musicHaptics.preparePlayback(
                identity: identity,
                favorite: favorite,
                duration: duration,
                playbackURL: playableTrack.streamURL
            )
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == preferenceRevision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            let position = await self.engine.currentPosition() ?? self.playbackPosition
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision,
                  self.hapticsPreferenceRevision == preferenceRevision,
                  self.queueIdentity(self.currentTrack) == requestedIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            if let avEngine = self.engine as? AVFoundationPlaybackEngine {
                avEngine.installActiveMusicHapticsPlaybackPreparation(preparation)
            }
            self.currentHapticsContext = CurrentHapticsContext(
                trackIdentity: requestedIdentity,
                playableTrack: playableTrack,
                hapticsIdentity: preparation.identity,
                duration: duration,
                favorite: favorite
            )
            self.currentMusicHapticsEnabled = self.musicHaptics.effectiveEnabled(
                for: preparation
            )
            self.mediaIntegration.setInternationalStandardRecordingCode(identity.isrc)
            self.musicHaptics.activate(
                preparation,
                position: max(0, position),
                rate: Double(self.playbackRate),
                isPlaying: self.playbackState == .playing
            )
        }
    }

    /// Re-resolves only the Haptics sidecar for an already inserted next item.
    /// In particular, this method never calls `prepareNext(track: nil)` or
    /// recreates the prepared AVPlayerItem.
    private func refreshPreparedNextHapticsIfNeeded(configurationRevision: Int) {
        preparedNextHapticsRefreshTask?.cancel()
        preparedNextHapticsRefreshTask = nil
        guard MusicHapticsPlatformPolicy.isFeatureAvailable,
              let target = seamlessNextTarget(),
              playbackState == .playing || playbackState == .buffering || playbackState == .preparing,
              let avEngine = engine as? AVFoundationPlaybackEngine else { return }

        let currentIdentity = queueIdentity(currentTrack)
        let candidate = target.track
        let candidateIdentity = queueIdentity(candidate)
        let audioGeneration = audioPreparationGeneration

        preparedNextHapticsRefreshTask = Task { @MainActor [weak self, avEngine] in
            guard let self else { return }
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision else { return }
            guard let playable = await self.resolvePlayableTrack(candidate) else { return }
            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision else { return }

            // The next audio item is already buffered independently. Give its
            // identity resolver the full preload window so a two-step
            // MusicBrainz search/lookup is not cut off at the first-play 900ms
            // budget.
            let identity = await self.prioritizedMusicHapticsIdentity(
                for: candidate,
                deadline: nil
            )
            let preparation = await self.musicHaptics.preparePlayback(
                identity: identity,
                favorite: playable.isFavorite,
                duration: max(playable.duration, candidate.duration),
                playbackURL: playable.streamURL
            )

            guard !Task.isCancelled,
                  self.hapticsConfigurationRevision == configurationRevision else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }

            // The queue may have advanced while the sidecar was resolving.
            // It is safe to install on that existing current item, but never
            // to replace whichever audio preparation a newer generation owns.
            if self.queueIdentity(self.currentTrack) == candidateIdentity {
                let position = await self.engine.currentPosition() ?? self.playbackPosition
                guard !Task.isCancelled,
                      self.hapticsConfigurationRevision == configurationRevision,
                      self.queueIdentity(self.currentTrack) == candidateIdentity else {
                    self.musicHaptics.discardPreparedAnalysis(preparation)
                    return
                }
                avEngine.installActiveMusicHapticsPlaybackPreparation(preparation)
                self.currentHapticsContext = CurrentHapticsContext(
                    trackIdentity: candidateIdentity,
                    playableTrack: playable,
                    hapticsIdentity: preparation.identity,
                    duration: max(playable.duration, candidate.duration),
                    favorite: playable.isFavorite
                )
                self.currentMusicHapticsEnabled = self.musicHaptics.effectiveEnabled(
                    for: preparation
                )
                self.mediaIntegration.setInternationalStandardRecordingCode(identity.isrc)
                self.musicHaptics.activate(
                    preparation,
                    position: max(0, position),
                    rate: Double(self.playbackRate),
                    isPlaying: self.playbackState == .playing
                )
                return
            }

            guard self.audioPreparationGeneration == audioGeneration,
                  self.queueIdentity(self.currentTrack) == currentIdentity,
                  self.seamlessNextCandidate().map(self.queueIdentity) == candidateIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }
            self.musicHaptics.startPreparedAnalysis(preparation)
            guard avEngine.installPreparedMusicHapticsPlaybackPreparation(preparation) else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                return
            }
            self.preparedMusicHapticsPreparation = preparation
        }
    }

    /// Returns Haptics provenance for exactly the requested track. Runtime
    /// state is used only when the request still names the current song;
    /// otherwise the coordinator reads that track's persisted identity/cache.
    public func musicHapticsAssetInfo(for track: Track) async -> MusicHapticsAssetInfo {
        let requestedIdentity = queueIdentity(track)
        if requestedIdentity == queueIdentity(currentTrack) {
            let cachedIdentity = await cachedMusicHapticsIdentity(for: track)
            let runtimeInfo = await musicHaptics.currentAssetInfo(for: cachedIdentity)
            guard requestedIdentity == queueIdentity(currentTrack) else {
                return await musicHaptics.assetInfo(for: cachedIdentity)
            }
            if let runtimeInfo {
                return runtimeInfo
            }
            return await musicHaptics.assetInfo(for: cachedIdentity)
        }
        let identity = await cachedMusicHapticsIdentity(for: track)
        return await musicHaptics.assetInfo(for: identity)
    }

    /// 可等待的收藏切换（含与不喜欢的互斥）；测试直接调用以同步断言。
    func toggleFavoritePersisted(_ track: Track) async -> Bool {
        // 收藏与不喜欢互斥：点击收藏时若歌曲处于“不喜欢”，先取消不喜欢再收藏。
        let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        if dislikedTrackIDs.contains(gid) {
            dislikedTrackIDs.remove(gid)
            dislikedRevision &+= 1
            try? await catalogCoordinator.store.setDisliked(gid, value: false, source: "user")
            refreshHomeSnapshots()
        }
        // 曲目可能不在本地目录（例如刚由「服务器在线流播」播放、尚未同步的歌曲）：
        // 先翻转本地副本，再同步到目录（若在）与服务器，保证播放页红心即时响应。
        var updated = track
        updated.isFavorite.toggle()
        if let index = catalog.tracks.firstIndex(where: { $0.globalID == track.globalID }) {
            catalog.tracks[index].isFavorite = updated.isFavorite
        }
        favoritesRevision &+= 1
        let hapticsIdentity = await cachedMusicHapticsIdentity(for: updated)
        musicHaptics.favoriteChanged(updated.isFavorite, identity: hapticsIdentity)
        if currentTrack.isSame(as: track) {
            currentTrack = updated
        }
        refreshHomeSnapshots()
        return await connector.setFavorite(serverID: updated.serverID, trackID: updated.id, isFavorite: updated.isFavorite)
    }

    /// 是否“不喜欢”：只影响自动推荐/发现；搜索、浏览与显式播放不受影响。
    public func isDisliked(_ track: Track) -> Bool {
        dislikedTrackIDs.contains(GlobalID(serverID: track.serverID, remoteID: track.id.rawValue))
    }

    /// 从 SQLite 权威状态刷新“不喜欢”内存镜像。
    /// 读取失败视为“权威数据暂不可用”：保留现有内存状态并记录错误，
    /// 绝不因为一次数据库读取失败就把用户的不喜欢列表清空（P1-4）。
    public func refreshDislikedState() async {
        let servers = catalog.enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        let revision = playlistSessionRevision
        var updated = dislikedTrackIDs.filter { servers.contains($0.serverID) }
        for serverID in servers {
            if let loaded = await loadDislikedTrackIDs(serverID: serverID) {
                updated = updated.filter { $0.serverID != serverID }.union(loaded)
            }
        }
        guard playlistSessionRevision == revision, catalog.enabledServerIDs.union([LocalCatalogOverlay.localServerID]) == servers else { return }
        dislikedTrackIDs = updated
        dislikedStateServerID = catalog.activeServerID
        dislikedRevision &+= 1
    }

    /// 读取指定服务器的不喜欢状态，不触碰当前内存镜像。
    private func loadDislikedTrackIDs(serverID: ServerID) async -> Set<GlobalID>? {
        do {
            return try await catalogCoordinator.store.dislikedTrackIDs(serverID: serverID)
        } catch {
            AuralisLog.library.error("读取 dislikedTrackIDs 失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 设置/取消“不喜欢”。产品规则：
    /// - 设置不喜欢时若当前已收藏，先取消收藏（收藏与不喜欢互斥）；
    /// - 取消不喜欢不会恢复旧收藏；
    /// - 不改变当前播放、不改变队列、不跳歌、不删除任何内容。
    public func setDisliked(_ track: Track, value: Bool, source: String? = nil) {
        Task { @MainActor [weak self] in
            await self?.persistDisliked(track, value: value, source: source)
        }
    }

    public func toggleDisliked(_ track: Track) {
        setDisliked(track, value: !isDisliked(track), source: "user")
    }

    /// 可等待的 dislike 持久化（UI 通过 setDisliked 触发；测试直接调用以同步断言）。
    func persistDisliked(_ track: Track, value: Bool, source: String?) async {
        let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
        dislikedStateServerID = track.serverID
        if value == dislikedTrackIDs.contains(gid) { return }
        if value {
            dislikedTrackIDs.insert(gid)
            if track.isFavorite {
                // 复用现有收藏取消实现，不重新实现一套 OpenSubsonic favorite API。
                await unfavoriteTrack(track)
            }
        } else {
            dislikedTrackIDs.remove(gid)
        }
        dislikedRevision &+= 1
        refreshHomeSnapshots()
        try? await catalogCoordinator.store.setDisliked(gid, value: value, source: source)
    }

    /// 取消收藏（供 dislike 互斥复用）。收藏状态本地与服务器同步。
    private func unfavoriteTrack(_ track: Track) async {
        var updated = track
        updated.isFavorite = false
        favoritesRevision &+= 1
        if let index = catalog.tracks.firstIndex(where: { $0.globalID == track.globalID }) {
            catalog.tracks[index].isFavorite = false
        }
        if currentTrack.isSame(as: track) { currentTrack = updated }
        let hapticsIdentity = await cachedMusicHapticsIdentity(for: updated)
        musicHaptics.favoriteChanged(false, identity: hapticsIdentity)
        refreshHomeSnapshots()
        _ = await connector.setFavorite(serverID: updated.serverID, trackID: updated.id, isFavorite: false)
    }

    /// 跳到上一首；播放已超过 3 秒时先回到本曲开头（主流播放器的习惯行为）。
    public func previous() {
        if playbackPosition > 3 {
            // 超过 3 秒：回到本曲开头——真实 seek 引擎并同步控制中心/锁屏（P2-10）。
            seekToAbsolute(0)
            return
        }
        guard currentQueueIndex != nil else {
            seekToAbsolute(0)
            return
        }
        if let logical = largeLogicalContext, let lIdx = largeLogicalCurrentIndex {
            if lIdx > 0 {
                let target = lIdx - 1
                if let start = largeLogicalWindowStart, target < start {
                    rebuildLargeWindow(around: target)
                    // rebuildLargeWindow 已按 logical occurrence 选中目标项；不要再
                    // 通过 GlobalID 回查，否则重复歌曲会漂回窗口中的第一个 occurrence。
                    selectAndPlay(logical[target], reconcileQueue: false)
                    return
                }
                if let previous = queueStore.advanceBackward() {
                    selectAndPlay(previous)
                    return
                }
                selectAndPlay(logical[target])
                return
            } else if repeatMode == .all, logical.count > 1 {
                let lastIdx = logical.count - 1
                rebuildLargeWindow(around: lastIdx)
                selectAndPlay(logical[lastIdx], reconcileQueue: false)
                return
            } else {
                seekToAbsolute(0)
                return
            }
        }
        // R05：队列回退用 queueStore.advanceBackward()，重复歌曲不串位。
        if let previous = queueStore.advanceBackward() {
            selectAndPlay(previous)
        } else if repeatMode == .all, let lastEntry = queueStore.entries.last {
            // 列表循环：队首回绕到队尾最后一首，而不是停在原曲（P2-10）。
            _ = queueStore.play(entryID: lastEntry.id)
            selectAndPlay(lastEntry.track)
        } else {
            // 没有上一首：回到本曲开头，真实 seek 引擎（P2-10）。
            seekToAbsolute(0)
        }
    }

    /// 拖动进度：同时更新 UI 位置、驱动引擎真实 seek，并同步锁屏进度。
    public func seek(toProgress progress: Double) {
        playbackPosition = min(max(progress, 0), 1) * effectivePlaybackDuration
        let position = playbackPosition
        let identity = queueIdentity(currentTrack)
        schedulePlaybackSessionPersistence()
        Task {
            // seek 竞态防护（P2-18）：执行前若已切歌则放弃旧 seek，避免落到新曲目。
            guard queueIdentity(self.currentTrack) == identity else { return }
            await engine.seek(to: position)
            mediaIntegration.seekCompleted(position: position, isPlaying: playbackState == .playing, rate: playbackState == .playing ? playbackRate : 0)
            let content = liveActivityContent()
            await liveActivityManager.updatePlayback(content, reason: .seek)
        }
    }

    // MARK: - Queue editing

    /// 当前曲目在播放队列中的下标（O(1)，由 queueStore 维护）。
    public var currentQueueIndex: Int? {
        queueStore.currentIndex
    }

    /// 待播队列：当前曲目之后的部分。只映射 upcoming 切片，不复制完整队列。
    public var upcomingTracks: [Track] {
        queueStore.entries(after: currentQueueIndex).map(\.track)
    }

    /// 清空待播队列：保留当前曲目，不删除队列里正在播放的歌曲。
    public func clearUpcoming() {
        if largeLogicalContext != nil {
            if mutateLargeLogicalQueue({ items, currentToken in
                guard let index = items.firstIndex(where: { $0.token == currentToken }), index + 1 < items.count else { return }
                items.removeSubrange((index + 1)...)
            }) {
                schedulePlaybackSessionPersistence()
            }
            return
        }
        guard let index = currentQueueIndex else { return }
        queueStore.removeUpcoming(from: index, currentTrackID: queueIdentity(currentTrack))
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
    }

    /// 拖动调整队列顺序：保持当前曲目位置，移动后持久化播放会话。
    /// 按队列项 id 移动（R05），重复歌曲互不干扰。
    public func moveQueue(from source: IndexSet, to destination: Int) {
        if let logical = largeLogicalContext,
           let windowStart = largeLogicalWindowStart {
            let logicalOffsets = source.compactMap { offset -> Int? in
                let index = windowStart + offset
                return logical.indices.contains(index) ? index : nil
            }
            guard !logicalOffsets.isEmpty else { return }
            let logicalDestination = windowStart + destination
            if mutateLargeLogicalQueue({ items, currentToken in
                let movingTokens = Set(logicalOffsets.compactMap { index in
                    items.indices.contains(index) ? items[index].token : nil
                })
                let moving = items.filter { movingTokens.contains($0.token) }
                for index in logicalOffsets.sorted(by: >) where items.indices.contains(index) {
                    items.remove(at: index)
                }
                let insertion = min(
                    max(0, logicalDestination - logicalOffsets.filter { $0 < logicalDestination }.count),
                    items.count
                )
                items.insert(contentsOf: moving, at: insertion)
                // currentToken is carried by the tuple and therefore remains exact even
                // when a duplicate track ID is moved across another occurrence.
                _ = currentToken
            }) {
                schedulePlaybackSessionPersistence()
            }
            return
        }
        queueStore.move(from: source, to: destination, currentTrackID: queueIdentity(currentTrack))
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
    }

    public func removeFromQueue(atOffsets offsets: IndexSet) {
        if let logical = largeLogicalContext,
           let windowStart = largeLogicalWindowStart,
           let currentLogicalIndex = largeLogicalCurrentIndex {
            let logicalOffsets = offsets.compactMap { offset -> Int? in
                let index = windowStart + offset
                return logical.indices.contains(index) ? index : nil
            }
            guard !logicalOffsets.isEmpty else { return }
            let currentToken = currentLogicalIndex
            var removedCurrent = false
            var replacementTrack: Track?
            let didMutate = mutateLargeLogicalQueue { items, currentTokenInOut in
                let movingTokens = Set(logicalOffsets.compactMap { index in
                    items.indices.contains(index) ? items[index].token : nil
                })
                removedCurrent = movingTokens.contains(currentToken)
                for index in logicalOffsets.sorted(by: >) where items.indices.contains(index) {
                    items.remove(at: index)
                }
                if removedCurrent, !items.isEmpty {
                    // `currentLogicalIndex` is an index in the pre-edit array.  Once
                    // entries before the current occurrence have been removed, using
                    // it as an index again can skip the real successor (for example,
                    // deleting A + current C from [A, B, C, D, E] used to select E).
                    // Tokens are the original occurrence positions, so choose the
                    // first surviving occurrence after the current one and fall back
                    // to the nearest surviving predecessor at the end of the queue.
                    let replacement = items.first(where: { $0.token > currentToken })
                        ?? items.last(where: { $0.token < currentToken })
                    if let replacement {
                        currentTokenInOut = replacement.token
                        replacementTrack = replacement.track
                    }
                }
            }
            guard didMutate else { return }
            schedulePlaybackSessionPersistence()
            if removedCurrent {
                if let replacementTrack {
                    selectAndPlay(replacementTrack)
                } else {
                    playbackPosition = 0
                    Task { @MainActor in
                        await self.engine.stop()
                        self.musicHaptics.stop()
                        self.playbackState = await self.engine.state()
                        self.syncProgressTimer()
                        self.mediaIntegration.stop()
                    }
                }
            }
            return
        }
        // R05：按队列项 id 移除——重复歌曲只移除被滑动的具体那一项。
        let entryIDs = offsets.compactMap { queueStore.entries.indices.contains($0) ? queueStore.entries[$0].id : nil }
        guard !entryIDs.isEmpty else { return }
        let removedEntryIDs = Set(entryIDs)
        let currentEntryID = queueStore.currentEntryID
        let currentIndex = queueStore.currentIndex ?? currentEntryID.flatMap { entryID in
            queueStore.entries.firstIndex { $0.id == entryID }
        }
        let removedCurrent = currentEntryID.map(removedEntryIDs.contains) ?? false

        // Capture the replacement before mutating the store.  The current occurrence
        // is authoritative by UUID; TrackID cannot distinguish [A₁, ..., A₂].
        let replacement: QueueEntry? = {
            guard removedCurrent, let currentIndex else { return nil }
            if let successor = queueStore.entries.dropFirst(currentIndex + 1)
                .first(where: { !removedEntryIDs.contains($0.id) }) {
                return successor
            }
            return queueStore.entries.prefix(currentIndex).reversed()
                .first(where: { !removedEntryIDs.contains($0.id) })
        }()

        for entryID in entryIDs {
            queueStore.remove(entryID: entryID, currentTrackID: queueIdentity(currentTrack))
        }
        syncRemoteCommandCapabilities()
        schedulePlaybackSessionPersistence()
        guard removedCurrent else { return }
        // 删除正在播放的曲目时自动切到下一首；队列清空后回到空闲状态。
        if let replacement,
           queueStore.play(entryID: replacement.id) != nil {
            selectAndPlay(replacement.track)
        } else {
            playbackPosition = 0
            Task {
                await engine.stop()
                playbackState = await engine.state()
                syncProgressTimer()
                // 队列清空、播放停止：清理系统 Now Playing 与灵动岛
                mediaIntegration.stop()
            }
        }
    }

    /// 从队列移除曲目。删除正在播放的曲目时自动切到下一首；
    /// 队列清空后回到空闲状态。曲目仍保留在音乐库中。
    public func removeFromQueue(_ track: Track) {
        guard let entry = queueStore.entries.first(where: { queueIdentity($0.track) == queueIdentity(track) }) else { return }
        removeQueueEntry(id: entry.id)
    }

    /// 按队列项 id 移除（R05）：重复歌曲只移除指定那一项。
    /// 删除正在播放的曲目时自动切到下一首；队列清空后回到空闲状态。
    public func removeQueueEntry(id: UUID) {
        // Route both public deletion entry points through the same exact-occurrence
        // implementation.  This keeps UUID identity and successor selection in sync
        // for duplicate songs and for batch deletion.
        guard let localIndex = queueStore.entries.firstIndex(where: { $0.id == id }) else { return }
        removeFromQueue(atOffsets: IndexSet(integer: localIndex))
    }

    /// 播放队列中的指定项（用户点击队列 UI）。R05：以队列项 UUID 定位——
    /// 重复歌曲点击第二个 A 就播第二个 A，不会误播第一个匹配项。
    public func playQueueEntry(id: UUID) {
        guard let track = queueStore.play(entryID: id) else { return }
        selectAndPlay(track)
    }

    // MARK: - Progress timer

    private func syncProgressTimer() {
        if playbackState == .playing, !isInBackground {
            recordPlaybackStarted(for: currentTrack)
            startProgressTimer()
        } else {
            stopProgressTimer()
        }
    }

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.advanceProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    /// 进度刷新：优先采用引擎（AVPlayer）真实位置；取不到才按计时器估算，
    /// 估算模式下播完由这里兜底检测（真实模式下由引擎的播完通知驱动）。
    /// 同时以低频节流把播放位置写入本地，进程终止后能恢复进度。
    private var isInBackground = false
    private var lastPlaybackPersistAt: Date = .distantPast
    /// 进度 tick 合并：`advanceProgress` 每 0.5 秒触发一次；若上一次的引擎位置查询
    /// 还没返回，跳过本次，避免 Task 叠加（P2-4）。
    private var isAdvancingProgress = false
    private func advanceProgress() {
        guard playbackState == .playing, !isAdvancingProgress else { return }
        isAdvancingProgress = true
        Task { @MainActor in
            defer { self.isAdvancingProgress = false }
            // A timer tick may already be awaiting AVPlayer when the scene
            // enters background. Do not publish a stale UI position or start
            // any sidecar work after that boundary.
            guard !self.isInBackground else { return }
            // 时长只读缓存：引擎按 item 解析一次/变化时更新，tick 不做重负载读取。
            if let realDuration = await self.engine.currentDuration() {
                self.actualDuration = realDuration
            }
            // 只显示/持久化位置；不把真实位置 clamp 回可能偏短的 metadata 时长。
            if let real = await self.engine.currentPosition() {
                self.playbackPosition = max(real, 0)
            } else {
                self.playbackPosition += 0.5
            }
            // The scene or player state may have changed while the AVPlayer
            // query was suspended. Do not publish a tick that crossed either
            // lifecycle boundary.
            guard !self.isInBackground, self.playbackState == .playing else { return }
            self.musicHaptics.updatePlaybackPosition(
                self.playbackPosition,
                isPlaying: self.playbackState == .playing,
                rate: Double(self.playbackRate),
                source: .uiEstimate
            )
            // 注意：不在这里宣布“歌曲播完”。自然结束的唯一权威事件是
            // AVPlayerItemDidPlayToEndTime + PlayerItemBoundaryCoordinator。
            self.qualifyCurrentPlaybackIfNeeded()
            // 前台每 12 秒落盘一次进度；进入后台时只做一次立即 flush，
            // 不让进度 timer 在后台持续制造唤醒和 UserDefaults 写入。
            if !self.isInBackground,
               Date().timeIntervalSince(self.lastPlaybackPersistAt) >= 12 {
                self.lastPlaybackPersistAt = .now
                self.schedulePlaybackSessionPersistence()
            }
        }
    }

    /// 曲目播完：按循环/随机模式决定重播、切下一首、绕回队首或暂停。
    /// 睡眠定时优先：当前歌曲/专辑/队列结束时停止而不是继续切歌。
    public func handleTrackEnded() {
        finalizeCompletedTrack(currentTrack)
        if applySleepTimerAtTrackEnd() { return }
        switch repeatMode {
        case .one:
            selectAndPlay(currentTrack)
        case .all:
            if isShuffled {
                if !playRandomFromQueue(), queueStore.count == 1 {
                    // 单曲队列 + 随机：与 .one 一致，循环播放当前曲目。
                    selectAndPlay(currentTrack)
                }
            } else if hasNext {
                next()
            } else if queueStore.count == 1 {
                // 单曲队列：与 .one 一致，循环播放当前曲目（F15）。
                selectAndPlay(currentTrack)
            } else if let first = queueStore.firstTrack {
                selectAndPlay(first)
            } else {
                pauseAtQueueEnd()
            }
        case .off:
            if isShuffled {
                if !playRandomFromQueue() {
                    // 随机 + 不循环：本轮随机已播完，停止而不是继续隐式循环。
                    pauseAtQueueEnd()
                }
            } else if hasNext {
                next()
            } else {
                pauseAtQueueEnd()
            }
        }
    }

    private enum SeamlessNextTarget {
        case queueEntry(id: UUID, track: Track)
        case logical(index: Int, track: Track)

        var track: Track {
            switch self {
            case let .queueEntry(_, track), let .logical(_, track): track
            }
        }
    }

    /// Resolve the next *queue occurrence*, not merely the next Track identity.
    /// Consecutive duplicate tracks have the same GlobalID, so a Track-only
    /// lookup cannot distinguish A1 from A2 in `[A, A, B]`.
    private func seamlessNextTarget() -> SeamlessNextTarget? {
        guard !isShuffled, repeatMode != .one else { return nil }
        if sleepTimerMode == .afterCurrentTrack { return nil }

        if let logical = largeLogicalContext, let current = largeLogicalCurrentIndex {
            let targetIndex: Int
            if current + 1 < logical.count {
                targetIndex = current + 1
            } else if repeatMode == .all, !logical.isEmpty {
                targetIndex = 0
            } else {
                return nil
            }
            let target = logical[targetIndex]
            if sleepTimerMode == .afterCurrentAlbum, target.albumID != currentTrack.albumID { return nil }
            if sleepTimerMode == .afterCurrentQueue, targetIndex == 0 { return nil }
            return .logical(index: targetIndex, track: target)
        }

        guard let current = currentQueueIndex else { return nil }
        let targetEntry: QueueEntry
        if queueStore.entries.indices.contains(current + 1) {
            targetEntry = queueStore.entries[current + 1]
        } else if repeatMode == .all, let first = queueStore.entries.first {
            targetEntry = first
        } else {
            return nil
        }
        if sleepTimerMode == .afterCurrentAlbum, targetEntry.track.albumID != currentTrack.albumID { return nil }
        if sleepTimerMode == .afterCurrentQueue, current + 1 >= queueStore.count { return nil }
        return .queueEntry(id: targetEntry.id, track: targetEntry.track)
    }

    /// Advance the authoritative queue cursor to a previously resolved target.
    /// The player has already switched audio items, so this method deliberately
    /// does not call `selectAndPlay`.
    private func activateSeamlessTarget(_ target: SeamlessNextTarget) -> Track? {
        switch target {
        case let .queueEntry(id, _):
            return queueStore.play(entryID: id)
        case let .logical(index, track):
            guard let logical = largeLogicalContext,
                  logical.indices.contains(index),
                  queueIdentity(logical[index]) == queueIdentity(track) else { return nil }
            if let start = largeLogicalWindowStart {
                let localIndex = index - start
                if queueStore.entries.indices.contains(localIndex) {
                    return queueStore.play(entryID: queueStore.entries[localIndex].id)
                }
            }
            rebuildLargeWindow(around: index)
            return queueStore.currentTrack
        }
    }

    /// AVQueuePlayer has already advanced into this item. Update only model,
    /// history and platform metadata; calling selectAndPlay here would tear
    /// down the prebuffered player and reintroduce the gap we just removed.
    private func handlePreparedTrackStarted(_ prepared: Track) {
        cancelCurrentHapticsIdentityUpgrade()
        let preparedHaptics = preparedMusicHapticsPreparation
        let preserveInFlightHaptics = preparedHaptics == nil
            && preparingNextHapticsCandidateIdentity == queueIdentity(prepared)
            && preparingNextHapticsConfigurationRevision == hapticsConfigurationRevision
        preparedMusicHapticsPreparation = nil
        // gapless A→B：B 的前几个 UI tick 不得沿用 A 的真实时长。
        actualDuration = nil
        let finished = currentTrack
        finalizeCompletedTrack(finished)
        if applySleepTimerAtTrackEnd() { return }

        // 单曲循环下不应存在预载下一首；若模式切换竞态导致旧预载项被引擎自动推进，
        // 回到单曲循环语义：重播当前曲目，而不是被旧预载项带跑（避免“单曲循环不起作用”）。
        if repeatMode == .one {
            selectAndPlay(currentTrack)
            return
        }

        guard let target = seamlessNextTarget(),
              queueIdentity(target.track) == queueIdentity(prepared),
              let canonical = activateSeamlessTarget(target) else {
            // Queue changed at the boundary after preparation. Stop the stale
            // transition and let the current queue policy choose deterministically.
            if let expected = seamlessNextTarget(),
               let expectedTrack = activateSeamlessTarget(expected) {
                selectAndPlay(expectedTrack, reconcileQueue: false)
            } else {
                pauseAtQueueEnd()
            }
            return
        }
        playbackHistoryStore.resetSelection()
        // The queue cursor was advanced above by entry UUID / logical index.
        // Avoid `currentTrack`'s Track-equality guard and TrackID reverse lookup:
        // both are intentionally unable to distinguish duplicate occurrences.
        setCurrentTrackWithoutQueueUpdate(canonical)
        playbackPosition = 0
        playbackState = .playing
        // A seamless boundary is also a Haptics-track transition.  Advance
        // the sidecar revision without touching the audio generation, then
        // derive the Toggle from B's persisted effective preference rather
        // than from whether B's Haptics plan has finished preparing.
        hapticsPreferenceRevision &+= 1
        hapticsEffectiveStateTask?.cancel()
        hapticsEffectiveStateTask = nil
        scheduleCurrentMusicHapticsEffectiveState(
            for: canonical,
            revision: hapticsPreferenceRevision
        )
        if let preparedHaptics {
            currentHapticsContext = CurrentHapticsContext(
                trackIdentity: queueIdentity(canonical),
                playableTrack: prepared,
                hapticsIdentity: preparedHaptics.identity,
                duration: max(prepared.duration, canonical.duration),
                favorite: prepared.isFavorite
            )
            currentMusicHapticsEnabled = musicHaptics.effectiveEnabled(
                for: preparedHaptics
            )
            mediaIntegration.setInternationalStandardRecordingCode(preparedHaptics.identity.isrc)
            musicHaptics.activate(preparedHaptics, position: 0, rate: Double(playbackRate))
        } else {
            // A prepared AV item without a corresponding plan is an invalid
            // integration state. Stop the previous sidecar rather than
            // letting haptics for A continue into B.
            musicHaptics.finishPartial(reason: .trackSwitch)
            currentHapticsContext = nil
        }
        loadLyricsIfNeeded(for: canonical)
        refillLargeWindowIfNeeded()
        syncProgressTimer()
        syncNowPlayingTrack()
        schedulePlaybackSessionPersistence()
        if preserveInFlightHaptics {
            // The prepared audio item is now current, but its sidecar may
            // still be waiting on identity enrichment. Let that task finish
            // and install/rebase its result before starting the next preload.
            schedulePreparedNext(preservingInFlightHapticsFor: queueIdentity(prepared))
        } else {
            schedulePreparedNext()
        }
    }

    private func finalizeCompletedTrack(_ finished: Track) {
        // 短曲也必须在真正播完时记一次合格播放；选择或播放失败仍不会计数。
        qualifyCurrentPlaybackIfNeeded(force: true)
        // Navidrome 只在 scrobble(submission=true) 时记录播放次数，stream 不会标记。
        // 曲目自然播完即上报当前曲目，保持服务器端播放计数与本地一致。
        // 仅在当前曲目属于活动服务器时上报，避免跨服务器串库。
        if finished.id.rawValue != "placeholder",
           catalog.isServerEnabled(finished.serverID) {
            let connector = self.connector
            let store = catalogCoordinator.store
            let globalID = GlobalID(serverID: finished.serverID, remoteID: finished.id.rawValue)
            Task {
                await connector.scrobble(serverID: finished.serverID, trackID: finished.id, submission: true)
                try? await store.markPlayCompleted(globalID)
            }
        }
    }

    private func schedulePreparedNext(preservingInFlightHapticsFor preservedIdentity: GlobalID? = nil) {
        let currentIdentity = queueIdentity(currentTrack)
        let preserveInFlightHaptics = preservedIdentity == currentIdentity
            && preparingNextHapticsCandidateIdentity == currentIdentity
            && preparingNextHapticsConfigurationRevision == hapticsConfigurationRevision
            && prepareNextTask != nil
        if preserveInFlightHaptics {
            return
        }
        audioPreparationGeneration &+= 1
        let audioGeneration = audioPreparationGeneration
        prepareNextTask?.cancel()
        prepareNextTask = nil
        preparingNextHapticsCandidateIdentity = nil
        preparingNextHapticsConfigurationRevision = nil
        preparingNextHapticsTaskID = nil
        if let prepared = preparedMusicHapticsPreparation {
            musicHaptics.discardPreparedAnalysis(prepared)
        }
        preparedMusicHapticsPreparation = nil
        let target = seamlessNextTarget()
        guard let target,
              playbackState == .playing || playbackState == .buffering || playbackState == .preparing
        else {
            if let avEngine = engine as? AVFoundationPlaybackEngine {
                avEngine.prepareNext(track: nil, musicHapticsPreparation: nil)
            } else {
                prepareNextTask = Task { [engine] in await engine.prepareNext(track: nil) }
            }
            return
        }
        let candidate = target.track
        let candidateIdentity = queueIdentity(candidate)
        let preparationTaskID = UUID()
        preparingNextHapticsCandidateIdentity = candidateIdentity
        preparingNextHapticsTaskID = preparationTaskID
        prepareNextTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let playable = await resolvePlayableTrack(candidate) else {
                guard self.audioPreparationGeneration == audioGeneration,
                      self.queueIdentity(self.currentTrack) == currentIdentity,
                      self.seamlessNextCandidate().map(self.queueIdentity) == candidateIdentity else {
                    self.finishPreparedNextHapticsTask(preparationTaskID)
                    return
                }
                if let avEngine = self.engine as? AVFoundationPlaybackEngine {
                    avEngine.prepareNext(track: nil, musicHapticsPreparation: nil)
                } else {
                    await self.engine.prepareNext(track: nil)
                }
                self.finishPreparedNextHapticsTask(preparationTaskID)
                return
            }
            guard !Task.isCancelled,
                  audioPreparationGeneration == audioGeneration,
                  queueIdentity(currentTrack) == currentIdentity,
                  seamlessNextCandidate().map(queueIdentity) == candidateIdentity,
                  playable.streamURL != nil else {
                finishPreparedNextHapticsTask(preparationTaskID)
                return
            }

            // Insert the original audio item before any identity enrichment or
            // system Music Haptics lookup. Haptics is a sidecar and may be
            // attached to this already-buffering item once preparation ends.
            let avEngine = self.engine as? AVFoundationPlaybackEngine
            if let avEngine {
                avEngine.prepareNext(track: playable, musicHapticsPreparation: nil)
            } else {
                await self.engine.prepareNext(track: playable)
            }

            guard !Task.isCancelled,
                  audioPreparationGeneration == audioGeneration,
                  queueIdentity(currentTrack) == currentIdentity,
                  seamlessNextCandidate().map(queueIdentity) == candidateIdentity else {
                // A newer audio-generation may already own a different
                // prepared item. Never clear it from this stale task. The
                // current generation's scheduler owns any intentional audio
                // invalidation.
                self.finishPreparedNextHapticsTask(preparationTaskID)
                return
            }

            let hapticsConfigurationRevision = self.hapticsConfigurationRevision
            self.preparingNextHapticsConfigurationRevision = hapticsConfigurationRevision
            // Preloading has no first-play deadline: finish the lightweight
            // identity round in the background before selecting the sidecar.
            let hapticsIdentity = await self.prioritizedMusicHapticsIdentity(
                for: candidate,
                deadline: nil
            )
            let preparation = await self.musicHaptics.preparePlayback(
                identity: hapticsIdentity,
                favorite: playable.isFavorite,
                duration: max(playable.duration, candidate.duration),
                playbackURL: playable.streamURL
            )

            let candidateIsCurrent = queueIdentity(self.currentTrack) == candidateIdentity
            guard !Task.isCancelled,
                  audioPreparationGeneration == audioGeneration,
                  hapticsConfigurationRevision == self.hapticsConfigurationRevision,
                  candidateIsCurrent || (
                      queueIdentity(self.currentTrack) == currentIdentity
                          && self.seamlessNextCandidate().map(self.queueIdentity) == candidateIdentity
                  ) else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                self.finishPreparedNextHapticsTask(preparationTaskID)
                return
            }

            // The audio item can cross the queue boundary while identity
            // enrichment is still in flight. If this candidate is already the
            // current item, install the late sidecar on that existing item and
            // rebase it to the authoritative player position.
            if queueIdentity(currentTrack) == candidateIdentity {
                await self.installLatePreparedMusicHaptics(
                    preparation,
                    track: playable,
                    favorite: playable.isFavorite,
                    duration: max(playable.duration, candidate.duration),
                    revision: self.hapticsPreferenceRevision
                )
                let stillCurrent = !Task.isCancelled
                    && audioPreparationGeneration == audioGeneration
                    && hapticsConfigurationRevision == self.hapticsConfigurationRevision
                    && queueIdentity(currentTrack) == candidateIdentity
                self.finishPreparedNextHapticsTask(preparationTaskID)
                if stillCurrent {
                    self.schedulePreparedNext()
                }
                return
            }

            guard queueIdentity(currentTrack) == currentIdentity,
                  seamlessNextCandidate().map(queueIdentity) == candidateIdentity else {
                self.musicHaptics.discardPreparedAnalysis(preparation)
                self.finishPreparedNextHapticsTask(preparationTaskID)
                return
            }
            self.preparedMusicHapticsPreparation = preparation
            self.musicHaptics.startPreparedAnalysis(preparation)
            if let avEngine {
                guard avEngine.installPreparedMusicHapticsPlaybackPreparation(preparation) else {
                    self.musicHaptics.discardPreparedAnalysis(preparation)
                    self.preparedMusicHapticsPreparation = nil
                    self.finishPreparedNextHapticsTask(preparationTaskID)
                    return
                }
            }
            self.finishPreparedNextHapticsTask(preparationTaskID)
        }
    }

    private func finishPreparedNextHapticsTask(_ taskID: UUID) {
        guard preparingNextHapticsTaskID == taskID else { return }
        preparingNextHapticsTaskID = nil
        preparingNextHapticsCandidateIdentity = nil
        preparingNextHapticsConfigurationRevision = nil
        prepareNextTask = nil
    }

    /// Finishes a prepared-next Haptics request that returned after the AV
    /// queue had already advanced. This path only installs the sidecar on the
    /// existing current item; it never recreates, seeks, or replaces audio.
    private func installLatePreparedMusicHaptics(
        _ preparation: MusicHapticsPlaybackPreparation,
        track: Track,
        favorite: Bool,
        duration: TimeInterval,
        revision: Int
    ) async {
        guard !Task.isCancelled,
              hapticsPreferenceRevision == revision,
              queueIdentity(currentTrack) == queueIdentity(track) else {
            musicHaptics.discardPreparedAnalysis(preparation)
            return
        }

        let position = await engine.currentPosition() ?? playbackPosition
        guard !Task.isCancelled,
              hapticsPreferenceRevision == revision,
              queueIdentity(currentTrack) == queueIdentity(track) else {
            musicHaptics.discardPreparedAnalysis(preparation)
            return
        }

        if let avEngine = engine as? AVFoundationPlaybackEngine {
            avEngine.installActiveMusicHapticsPlaybackPreparation(preparation)
        }
        playbackPosition = max(0, position)
        currentHapticsContext = CurrentHapticsContext(
            trackIdentity: queueIdentity(track),
            playableTrack: track,
            hapticsIdentity: preparation.identity,
            duration: duration,
            favorite: favorite
        )
        currentMusicHapticsEnabled = musicHaptics.effectiveEnabled(for: preparation)
        mediaIntegration.setInternationalStandardRecordingCode(preparation.identity.isrc)
        musicHaptics.activate(
            preparation,
            position: playbackPosition,
            rate: Double(playbackRate),
            isPlaying: playbackState == .playing
        )
    }

    private func seamlessNextCandidate() -> Track? {
        seamlessNextTarget()?.track
    }

    private func pauseAtQueueEnd() {
        lastStopReason = .queueEnded
        cancelCurrentHapticsIdentityUpgrade()
        playbackPosition = 0
        actualDuration = nil
        musicHaptics.finishPartial(reason: .naturalEnd)
        Task { await liveActivityManager.endPlayback() }
        Task {
            await engine.pause()
            playbackState = await engine.state()
            syncProgressTimer()
            mediaIntegration.playbackStateChanged(isPlaying: false, position: 0, rate: 0)
        }
    }

    /// 播放中途失败（流地址失效 / 解码失败 / 网络错误）：
    /// 1. 刷新流地址并重试（最多 Self.maxStreamRetryAttempts 次，不无限重试）；
    /// 2. 重试耗尽后，若队列有下一首则自动切下一首，否则保留失败状态并提示用户。
    private func handleStreamFailure() {
        // A failure event already queued before stop/pause is no longer a play request.
        guard playbackState != .idle, playbackState != .paused else { return }
        let track = currentTrack
        guard track.id.rawValue != "placeholder" else { return }
        // 重试预算按 GlobalID 隔离：切换服务器后即使远端 TrackID 相同也不会串扰。
        let gid = queueIdentity(track)
        let attempts = streamRetryAttempts[gid, default: 0]
        guard attempts < Self.maxStreamRetryAttempts else {
            streamRetryAttempts[gid] = 0
            lastStopReason = .streamExpired
            playbackError = .engineFailure(String(localized: "流地址失效，已重试仍无法播放", bundle: .module))
            playbackState = .failed(.engineFailure(String(localized: "流地址失效，已重试仍无法播放", bundle: .module)))
            syncProgressTimer()
            // 统一用 canGoNext（含列表循环绕回、shuffle 剩余候选），而不是物理队列 hasNext：
            // repeat all 队尾可绕回；repeat off 队尾停止；不产生 fail→repeat→fail 自旋。
            if canGoNext {
                next()
            }
            return
        }
        streamRetryAttempts[gid] = attempts + 1
        playbackState = .buffering
        CrashLog.shared.log("流地址失效，刷新后重试（第 \(attempts + 1) 次）")
        let generation = playbackIntentGeneration
        let recoveryPosition = playbackPosition
        playbackRecoveryTask?.cancel()
        playbackRecoveryTask = Task { @MainActor in
            let refreshed = await resolvePlayableTrack(track, forceRefresh: true)
            guard self.playbackIntentIsCurrent(generation, track: track) else { return }
            guard let refreshed else {
                // 无法获取新流地址（服务器离线等）：按重试耗尽处理，自动下一首或提示。
                self.streamRetryAttempts[gid] = Self.maxStreamRetryAttempts
                self.handleStreamFailure()
                return
            }
            do {
                let hapticsPreparationRevision = self.hapticsPreferenceRevision
                let hapticsPreparation = try await self.playWithMusicHaptics(
                    track: refreshed,
                    favorite: refreshed.isFavorite,
                    duration: max(refreshed.duration, track.duration)
                )
                guard self.playbackIntentIsCurrent(generation, track: track) else { return }
                if recoveryPosition > 0 { await self.engine.seek(to: recoveryPosition) }
                guard self.playbackIntentIsCurrent(generation, track: track) else { return }
                self.playbackError = nil
                let state = await self.engine.state()
                guard self.playbackIntentIsCurrent(generation, track: track) else { return }
                self.playbackState = state
                if let hapticsPreparation,
                   self.hapticsPreferenceRevision == hapticsPreparationRevision,
                   self.currentTrack.isSame(as: track),
                   self.playbackState == .playing || self.playbackState == .buffering {
                    let authoritativePosition = await self.engine.currentPosition() ?? self.playbackPosition
                    self.playbackPosition = max(0, authoritativePosition)
                    self.musicHaptics.activate(
                        hapticsPreparation,
                        position: self.playbackPosition,
                        rate: Double(self.playbackRate)
                    )
                    self.scheduleLateCurrentMusicHapticsIdentityUpgrade(
                        for: refreshed,
                        fallbackPreparation: hapticsPreparation,
                        revision: hapticsPreparationRevision
                    )
                }
                self.syncProgressTimer()
                self.syncNowPlayingTrack()
            } catch is CancellationError {
                // Cancellation belongs to the playback task lifecycle (for
                // example a newer track selection), not stream recovery.
                return
            } catch {
                guard self.playbackIntentIsCurrent(generation, track: track) else { return }
                self.handleStreamFailure()
            }
        }
    }

    public func connect(to input: ServerConnectionInput) async {
        serverConnectionState = .connecting(.validating)
        do {
            try ServerURLPolicy.validate(input.baseURL)
            guard !input.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ServerConnectionError.missingDisplayName
            }
            guard !input.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ServerConnectionError.missingUsername
            }
            guard !input.password.isEmpty else { throw ServerConnectionError.missingCredential }
            let result = try await connector.connect(input) { [weak self] stage in
                await MainActor.run { [weak self] in
                    self?.serverConnectionState = .connecting(stage)
                }
            }
            guard !result.tracks.isEmpty else { throw ServerConnectionError.emptyLibrary }
            apply(result)
            persistServerSelection()
            resumeRequestedTagClassification()
            recordConnectionDiagnostics(host: input.baseURL.host, url: input.baseURL, error: nil, message: String(localized: "连接成功", bundle: .module), requestAttempted: true)
        } catch is CancellationError {
            serverConnectionState = .failed(ServerConnectionError.cancelled.localizedDescription)
        } catch {
            // 统一分类错误文案（地址/认证/超时/局域网权限/ATS/非 OpenSubsonic 等），
            // 不把所有失败都显示成笼统的"连接未完成"。
            let message = ConnectionErrorDescription.describe(error)
            recordConnectionDiagnostics(host: input.baseURL.host, url: input.baseURL, error: error, message: message, requestAttempted: true)
            serverConnectionState = .failed(message)
        }
    }

    /// 连接测试结果（可安全展示的文本）。
    public enum ConnectionTestOutcome: Sendable {
        case success(String)
        case failure(String)
    }

    /// 用「用户当前输入」执行一次真实连接测试（不保存、不同步、不关闭配置界面）。
    /// 返回 .success(可展示的服务器信息) 或 .failure(分类错误文案)。
    public func testServerConnectionWithInput(_ input: ServerConnectionInput) async -> ConnectionTestOutcome {
        do {
            try ServerURLPolicy.validate(input.baseURL)
            guard !input.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(ServerConnectionError.missingUsername.localizedDescription)
            }
            guard !input.password.isEmpty else {
                return .failure(ServerConnectionError.missingCredential.localizedDescription)
            }
            let result = try await connector.testConnection(input)
            var parts: [String] = []
                parts.append(String(localized: "服务器可连接", bundle: .module))
                if let type = result.serverType { parts.append(String(localized: "软件：\(type)", bundle: .module)) }
                if let version = result.serverVersion { parts.append(String(localized: "版本：\(version)", bundle: .module)) }
                if let api = result.apiVersion { parts.append(String(localized: "协议：\(api)", bundle: .module)) }
                parts.append(String(localized: "认证成功（\(result.username ?? String(localized: "当前用户", bundle: .module))）", bundle: .module))
            let message = parts.joined(separator: " · ")
            recordConnectionDiagnostics(host: input.baseURL.host, url: input.baseURL, error: nil, message: message, requestAttempted: true)
            return .success(message)
        } catch {
            let message = ConnectionErrorDescription.describe(error)
            recordConnectionDiagnostics(host: input.baseURL.host, url: input.baseURL, error: error, message: message, requestAttempted: true)
            return .failure(message)
        }
    }

    public func restorePersistedLibrary() async {
        guard !attemptedRestore else { return }
        attemptedRestore = true
        let restoreStartedAt = ContinuousClock.now
        do {
            let configured = defaults.stringArray(forKey: Self.enabledServersKey)
            let lastID = defaults.string(forKey: Self.lastActiveServerKey)
            var results: [ServerConnectionResult] = []
            if let configured {
                let ids = configured.sorted { ($0 == lastID ? 0 : 1) < ($1 == lastID ? 0 : 1) }
                for rawID in ids {
                    let id = ServerID(rawValue: rawID)
                    guard serverSelectionRevision[id] == nil else { continue }
                    if let restored = try? await connector.restoreConnection(serverID: id),
                       restored.account.id == id, serverSelectionRevision[id] == nil {
                        results.append(restored)
                    }
                }
            } else {
                // Older installations stored only the last selected server.
                var restored: ServerConnectionResult?
                if let lastID {
                    restored = try? await connector.restoreConnection(serverID: ServerID(rawValue: lastID))
                }
                if restored == nil { restored = try await connector.restoreLastConnection() }
                if let restored { results = [restored] }
            }
            guard let result = results.first else {
                shouldPresentServerSetup = configured?.isEmpty != true
                return
            }
            for restored in results where serverSelectionRevision[restored.account.id] == nil {
                apply(restored)
            }
            if configured == nil { persistServerSelection() }
            if playbackState == .idle, let primary = catalog.activeServerID {
                _ = restorePlaybackSession(from: catalog.tracks, serverID: primary)
            }
            let startupMetadata = StartupPerformanceTrace.Metadata(
                entityCount: result.tracks.count,
                serverIDHash: StartupPerformanceTrace.redactedServerID(result.account.id.rawValue)
            )
            StartupPerformanceTrace.record(
                .localCatalogReady,
                since: restoreStartedAt,
                metadata: startupMetadata
            )
            StartupPerformanceTrace.record(
                .serverConnectionStateConnected,
                since: restoreStartedAt,
                metadata: startupMetadata
            )
            schedulePostRestoreMaintenance()
            resumeRequestedTagClassification()
        } catch {
            // 持久化状态是增强功能；恢复失败时弹出服务器配置让用户重新连接
            serverConnectionState = .idle
            shouldPresentServerSetup = true
        }
    }

    /// Performs process-wide warm-up and restores critical local app state
    /// once. The launch overlay awaits this task together with its minimum
    /// display duration; catalog refresh and other network maintenance remain
    /// outside this critical path.
    public func prepareForApplicationLaunch() async {
        if let applicationLaunchTask {
            await applicationLaunchTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.musicHaptics.warmUpIfNeeded()
            Haptics.prepare()
            await self.restorePersistedLibrary()
            await self.agentCoordinator.bootstrapIfNeeded()
        }
        applicationLaunchTask = task
        await task.value
    }

    /// 本地目录已可见后再执行完整性检查与旧 dislike 迁移。Agent 在此之前完全不会
    /// 初始化；utility task 也先让出首帧，避免与窗口首次交互竞争主线程/磁盘。
    private func schedulePostRestoreMaintenance() {
        let store = catalogCoordinator.store
        Task.detached(priority: .utility) { [weak self, store] in
            try? await Task.sleep(for: .seconds(2))
            do {
                try await store.verifyIntegrityIfDue()
            } catch {
                // 完整性检查失败是数据库损坏信号，必须留痕；不阻塞本地目录继续使用。
                AuralisLog.library.error("catalog integrity check failed: \(error.localizedDescription)")
            }
            await self?.performDeferredAgentMaintenance()
        }
    }

    private func performDeferredAgentMaintenance() async {
        let startedAt = ContinuousClock.now
        await agentCoordinator.migrateLegacyDislikedIfNeeded()
        StartupPerformanceTrace.record(.restoreDislikeMigration, since: startedAt)
        await refreshDislikedState()
    }

    private func apply(_ result: ServerConnectionResult) {
        let serverID = result.account.id
        serverConnectionDetails[serverID] = .init(
            capabilities: result.capabilities, type: result.serverType, version: result.serverVersion
        )
        if let primary = catalog.activeServerID, primary != serverID {
            applyAdditionalServer(result)
            updatePrimaryServerState()
            return
        }
        serverAuthenticationFailed = false
        serverCapabilities = result.capabilities
        let serverHash = StartupPerformanceTrace.redactedServerID(result.account.id.rawValue)
        // 全链路以去重后的曲目为准，避免服务端返回的重复 ID 进入界面导致 ForEach 崩溃。
        let dedupeStartedAt = ContinuousClock.now
        let tracks = uniquedTracks(result.tracks)
        // Artist / Album 同样按 GlobalID 去重：跨服务器相同 remoteID 或服务端重复条目
        // 会让 ForEach(id: \.macGlobalID) 产生 duplicate identity，Mac 艺术家页会崩溃。
        let artists = CatalogEntityUniquing.uniquedArtists(result.artists)
        let albums = CatalogEntityUniquing.uniquedAlbums(result.albums)
        StartupPerformanceTrace.record(
            .appApplyDedupe,
            since: dedupeStartedAt,
            metadata: .init(entityCount: tracks.count, serverIDHash: serverHash)
        )
        defaults.set(result.account.id.rawValue, forKey: Self.lastActiveServerKey)
        if playbackHistoryStore.reconcileLegacy(serverID: result.account.id) {
            libraryRowMetadataRevision &+= 1
            defaults.set(playbackHistoryStore.encodedCounts, forKey: Self.playCountsDefaultsKey)
            defaults.set(playbackHistoryStore.encodedRecentKeys, forKey: Self.recentlyPlayedDefaultsKey)
        }
        artworkStore.setServerID(result.account.id.rawValue)
        let migrationServerID = result.account.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.cacheStore.migrateLegacyEntries(to: migrationServerID)
            await self.lyricsCache.migrateLegacyEntries(to: migrationServerID)
            await self.downloadStore.restoreCachedIDs()
        }
        serverGenres[serverID] = result.genres
        catalog = catalog.replacingServer(
            result.account, artists: artists, albums: albums, tracks: tracks, playlists: result.playlists
        )
        let genresStartedAt = ContinuousClock.now
        rebuildGenres()
        StartupPerformanceTrace.record(
            .appApplyGenres, since: genresStartedAt,
            metadata: .init(entityCount: catalog.genres.count, serverIDHash: serverHash)
        )
        artworkStore.clearUnavailable()
        lyricsUnavailable = []
        let wasPlaying = playbackState == .playing || playbackState == .paused || playbackState == .buffering || playbackState == .stalled
        if !wasPlaying {
            queue = Array(catalog.tracks.prefix(30))
        }
        // 重要：catalog 更新绝不调用 mediaIntegration.stop()——
        // 那会停用 AVAudioSession 并清空 MPNowPlayingInfoCenter，导致后台播放被杀、
        // 控制中心丢失歌曲信息。正在播放时只更新目录，音频与系统信息保持不变。

        // 派生任务（P1-2/3/4）：
        // - 先刷新权威「不喜欢」状态（SQLite），再基于其派生一次，避免随机货架
        //   使用旧服务器/空集合；
        // - library-added 对齐与随机采样在 utility 后台任务计算（不再阻塞 MainActor）；
        // - cancel + applyGeneration 代际守卫：连续 apply / 快速切服时，旧代际结果作废。
        applyGeneration &+= 1
        let generation = applyGeneration
        let tracksSnapshot = tracks
        let serverIDSnapshot = result.account.id
        let trackerSnapshot = libraryAddedTracker
        let serverHashForTrace = serverHash
        pendingApplyDerivations?.cancel()
        pendingApplyDerivations = Task { [weak self] in
            guard let self else { return }
            let libraryAddedStartedAt = ContinuousClock.now
            // 1) 读取这次同步对应服务器的权威状态，避免异步切服后旧结果反扑。
            let loadedDisliked = await self.loadDislikedTrackIDs(serverID: serverIDSnapshot)
            guard !Task.isCancelled else { return }
            guard self.applyGeneration == generation else { return }
            guard self.catalog.activeServerID == serverIDSnapshot else { return }
            let dislikedSnapshot: Set<GlobalID>
            if let loadedDisliked {
                dislikedSnapshot = loadedDisliked
            } else if self.dislikedStateServerID == serverIDSnapshot {
                dislikedSnapshot = self.dislikedTrackIDs
            } else {
                dislikedSnapshot = []
            }

            // 2) 真正的后台计算（utility）：library-added 对齐 + 随机采样。
            let derived = await Task.detached(priority: .utility) {
                LibraryDerivedBuilder.build(
                    tracks: tracksSnapshot,
                    serverID: serverIDSnapshot,
                    dislikedTrackIDs: dislikedSnapshot,
                    tracker: trackerSnapshot
                )
            }.value
            guard !Task.isCancelled else { return }

            // 3) 仅当代际仍为当前时才应用结果，否则静默丢弃（旧任务反扑防护）。
            await MainActor.run {
                // self 在上方已强捕获（guard let self），这里只做代际校验。
                guard self.applyGeneration == generation else { return }
                guard self.catalog.activeServerID == serverIDSnapshot else { return }
                if let loadedDisliked {
                    self.dislikedTrackIDs = self.dislikedTrackIDs.filter { $0.serverID != serverIDSnapshot }
                        .union(loadedDisliked)
                    self.dislikedStateServerID = serverIDSnapshot
                }
                if derived.addedDatesChanged {
                    self.reconcileLibraryAddedDates(tracks: tracksSnapshot, serverID: serverIDSnapshot)
                }
                StartupPerformanceTrace.record(
                    .appApplyLibraryAdded,
                    since: libraryAddedStartedAt,
                    metadata: .init(entityCount: tracksSnapshot.count, serverIDHash: serverHashForTrace)
                )
                // 随机音乐：使用后台已算好的采样（保持稳定，不二次 shuffle）。
                let homeSnapshotStartedAt = ContinuousClock.now
                if self.catalog.enabledAccounts.count == 1 {
                    self.homeStore.applyRandomSample(derived.randomTracks)
                }
                // 资料库就绪：刷新首页货架快照（收藏 / 最常听 / 最近播放 / 最近添加）。
                self.refreshHomeSnapshots()
                StartupPerformanceTrace.record(
                    .appApplyHomeSnapshot,
                    since: homeSnapshotStartedAt,
                    metadata: .init(entityCount: tracksSnapshot.count, serverIDHash: serverHashForTrace)
                )
            }
        }

        // 仅在未播放时恢复「上次播放会话」（队列 + 当前曲目 + 进度），
        // 不自动播放，由用户点击播放后从保存的进度继续；
        // 正在播放时保留当前曲目、队列与进度，增量同步不打断播放。
        if !wasPlaying {
            // 优先恢复按服务器隔离的播放会话快照；无快照时回退到「上次收听曲目」。
            if !restorePlaybackSession(from: result.tracks, serverID: result.account.id) {
                // 恢复上次收听的那一首（若仍存在于新目录），否则取队列首；
                // 这样「继续聆听 / 播放条」在重新打开时显示的是上次听过的曲目，而非目录第一首。
                let lastID = defaults.string(forKey: Self.lastTrackKey(result.account.id))
                    ?? defaults.string(forKey: Self.legacyLastTrackDefaultsKey)
                if let id = lastID, let restored = result.tracks.first(where: { $0.id.rawValue == id }) {
                    defaults.set(id, forKey: Self.lastTrackKey(result.account.id))
                    currentTrack = restored
                    loadLyricsIfNeeded(for: restored)
                    // 恢复曲目可能位于队列前 30 首之外，确保它进入队列，避免上一首/下一首静默失效。
                    if !queue.contains(where: { queueIdentity($0) == queueIdentity(restored) }) {
                        queue.insert(restored, at: 0)
                    }
                } else if let first = queue.first {
                    currentTrack = first
                    loadLyricsIfNeeded(for: first)
                }
                playbackPosition = 0
            }
        }
        serverConnectionState = .connected(
            account: result.account,
            serverType: result.serverType,
            serverVersion: result.serverVersion,
            // 用去重后的曲目数：catalog.tracks 是 uniquedTracks(result.tracks)，
            // 若同步结果含重复 TrackID（旧快照 / 同一首歌在多张专辑），
            // 用 result.tracks.count 会导致「设置-服务器 已同步」与「音乐库 歌曲数」不一致。
            trackCount: tracks.count
        )
        registerEnabledServer(result.account)
        processSiriPlayRequest()
    }

    private func applyAdditionalServer(_ result: ServerConnectionResult) {
        let id = result.account.id
        let tracks = uniquedTracks(result.tracks)
        serverGenres[id] = result.genres
        catalog = catalog.replacingServer(
            result.account,
            artists: CatalogEntityUniquing.uniquedArtists(result.artists),
            albums: CatalogEntityUniquing.uniquedAlbums(result.albums),
            tracks: tracks,
            playlists: result.playlists
        )
        rebuildGenres()
        reconcileLibraryAddedDates(tracks: tracks, serverID: id)
        homeStore.regenerateRandom(from: catalog.tracks, dislikedTrackIDs: dislikedTrackIDs)
        refreshHomeSnapshots()
        registerEnabledServer(result.account)
    }

    private func reindexSpotlight(serverID: ServerID) {
        Task { @MainActor [weak self] in
            guard let self, catalog.isServerEnabled(serverID) else { return }
            SpotlightIndexer.reindex(
                artists: catalog.artists.filter { $0.serverID == serverID },
                albums: catalog.albums.filter { $0.serverID == serverID },
                tracks: catalog.tracks.filter { $0.serverID == serverID },
                playlists: catalog.playlists.filter { $0.serverID == serverID },
                dislikedTrackIDs: dislikedTrackIDs
            )
        }
    }

    private func registerEnabledServer(_ account: ServerAccount) {
        let id = account.id
        catalogCoordinator.enableSync(serverID: id)
        let revision = playlistSessionRevision
        Task { [weak self] in
            guard let self, self.playlistSessionIsCurrent(revision, serverID: id) else { return }
            await self.catalogCoordinator.registerAndSync(account: account)
        }
        refreshAuxiliaryDataInBackground(serverID: id)
        persistServerPlaylists(catalog.playlists, serverID: id)
        reindexSpotlight(serverID: id)

        // 冷启动回填本地评分：从 SQLite 读回该服务器的评分并写回内存 catalog，
        // 让「评分」在重启后仍然可见（Agent 与后续 UI 共用同一数据）。
        let ratingServerID = id
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ratings = (try? await self.catalogCoordinator.store.ratings(serverID: ratingServerID)) ?? [:]
            guard self.playlistSessionIsCurrent(revision, serverID: ratingServerID) else { return }
            if let disliked = await self.loadDislikedTrackIDs(serverID: ratingServerID),
               self.playlistSessionIsCurrent(revision, serverID: ratingServerID) {
                self.dislikedTrackIDs = self.dislikedTrackIDs.filter { $0.serverID != ratingServerID }.union(disliked)
                self.refreshHomeSnapshots()
            }
            guard !ratings.isEmpty, self.playlistSessionIsCurrent(revision, serverID: ratingServerID) else { return }
            var changed = false
            for index in self.catalog.tracks.indices {
                let gid = self.catalog.tracks[index].globalID
                guard gid.serverID == ratingServerID else { continue }
                if let value = ratings[gid], self.catalog.tracks[index].rating != value {
                    self.catalog.tracks[index].rating = value
                    changed = true
                }
            }
            if changed,
               self.currentTrack.id.rawValue != "placeholder",
               let index = self.catalog.tracks.firstIndex(where: { $0.globalID == self.currentTrack.globalID }) {
                self.currentTrack = self.catalog.tracks[index]
            }
        }
    }

    /// 同步完成后把内存目录从本地 SQLite 重建出来（同库刷新，不切换服务器）。
    ///
    /// 后台/增量同步（CatalogCoordinator.backgroundRefresh → startSync(.incremental)）把
    /// 新下载到服务器的歌写进本地 SQLite 后，这里把目录从 store 读回内存，让首页
    /// 「最近添加」与音乐库立刻更新，而不是等用户重连/重启（apply()）。
    /// 逻辑对齐 apply() 的「同库刷新」分支：
    /// - 保留当前歌词（catalog.lyrics）、playlistTracks 与正在播放的上下文
    ///   （currentTrack / queue / 进度）不被清掉；
    /// - 更新按 GlobalID 隔离的首次入库时间，并异步持久化到 UserDefaults；
    /// - 重建 catalog 并调用 refreshHomeSnapshots()。
    func refreshCatalogFromStore(serverID: ServerID) async {
        let refreshStartedAt = ContinuousClock.now
        var refreshedTrackCount = 0
        defer {
            StartupPerformanceTrace.record(
                .refreshCatalogFromStore,
                since: refreshStartedAt,
                metadata: .init(
                    entityCount: refreshedTrackCount,
                    serverIDHash: StartupPerformanceTrace.redactedServerID(serverID.rawValue)
                )
            )
        }
        // 防呆：尚未 apply（或已切到其它服务器）时忽略本次刷新。
        guard catalog.isServerEnabled(serverID) else { return }
        let revision = playlistSessionRevision
        let store = catalogCoordinator.store
        let fetchedTracks: [Track]
        let fetchedAlbums: [Album]
        let fetchedArtists: [Artist]
        do {
            let snapshot = try await store.catalogSnapshot(serverID: serverID)
            fetchedTracks = snapshot.tracks
            fetchedAlbums = snapshot.albums
            fetchedArtists = snapshot.artists
            refreshedTrackCount = snapshot.tracks.count
        } catch {
            // 读库失败：保持现有目录，等下次同步 / apply() 再试。
            return
        }
        // await 期间用户可能已切换服务器：再校验一次，避免把旧库写回新库。
        guard catalog.isServerEnabled(serverID) else { return }

        let tracks = uniquedTracks(fetchedTracks)
        let artists = CatalogEntityUniquing.uniquedArtists(fetchedArtists)
        let albums = CatalogEntityUniquing.uniquedAlbums(fetchedAlbums)
        // 同步不落 genres 表，按 apply() 的做法从曲目标签派生。
        let playlists = await mergePlaylistsFromStore(serverID: serverID, existing: catalog.playlists)
        guard playlistSessionIsCurrent(revision, serverID: serverID),
              let account = catalog.enabledAccounts.first(where: { $0.id == serverID }) else { return }

        catalog = catalog.replacingServer(
            account, artists: artists, albums: albums, tracks: tracks, playlists: playlists
        )
        rebuildGenres()
        // 同库刷新：只清理「本次失败」的负缓存，已拿到的图片与歌词原样保留
        // （与 apply() 的非切库分支一致）。
        artworkStore.clearUnavailable()
        lyricsUnavailable = []

        // 正在播放上下文原样保留：不碰 currentTrack / queue / playbackPosition / engine。

        reconcileLibraryAddedDates(tracks: tracks, serverID: serverID)

        // 资料库就绪：刷新首页货架快照（收藏 / 最常听 / 最近播放 / 最近添加）。
        refreshHomeSnapshots()
    }

    /// 以本地 SQLite 歌单为基准合并内存 catalog 歌单：
    /// store 有曲目顺序时以 store 为准，否则保留内存里已加载的 trackIDs；
    /// 服务器已删除的歌单随之移除，本地尚未同步的歌单保留。
    private func mergePlaylistsFromStore(serverID: ServerID, existing: [Playlist]) async -> [Playlist] {
        let storePlaylists = (try? await catalogCoordinator.store.listPlaylists(serverID: serverID)) ?? []
        var byID: [PlaylistID: Playlist] = [:]
        for playlist in existing where playlist.serverID == serverID { byID[playlist.id] = playlist }
        for summary in storePlaylists {
            let id = PlaylistID(rawValue: summary.globalID.remoteID)
            let trackIDs = summary.trackIDs.map { TrackID(rawValue: $0.remoteID) }
            if var existing = byID[id] {
                if !trackIDs.isEmpty { existing.trackIDs = trackIDs }
                if let modifiedAt = summary.modifiedAt { existing.modifiedAt = modifiedAt }
                byID[id] = existing
            } else {
                byID[id] = Playlist(
                    id: id,
                    serverID: serverID,
                    name: summary.name,
                    trackIDs: trackIDs,
                    modifiedAt: summary.modifiedAt
                )
            }
        }
        return byID.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 手动触发一次增量同步（快捷指令「同步音乐库」入口）。
    func requestManualLibrarySync() {
        for account in catalog.enabledAccounts {
            catalogCoordinator.manualRefresh(serverID: account.id)
        }
    }

    public func syncLibraryNow() async {
        await refreshCatalogInBackground()
    }

    public func refreshCatalogInBackground() async {
        for account in catalog.enabledAccounts where catalog.isServerEnabled(account.id) {
            await catalogCoordinator.backgroundRefresh(serverID: account.id)
            if catalog.isServerEnabled(account.id) { refreshAuxiliaryDataInBackground(serverID: account.id) }
        }
    }

    /// Refreshes each enabled source independently and keeps its cached data on failure.
    public func refreshAuxiliaryDataInBackground() {
        for account in catalog.enabledAccounts { refreshAuxiliaryDataInBackground(serverID: account.id) }
    }

    private func refreshAuxiliaryDataInBackground(serverID: ServerID) {
        let revision = playlistSessionRevision
        Task { [weak self, connector] in
            guard let refreshed = await connector.refreshAuxiliaryData(serverID: serverID),
                  let self, self.playlistSessionIsCurrent(revision, serverID: serverID) else { return }
            mergeServerPlaylists(refreshed.playlists, isAuthoritative: refreshed.playlistsAreAuthoritative, serverID: serverID)
            mergeServerFavorites(refreshed.favoriteTrackIDs, isAuthoritative: refreshed.favoriteTrackIDsAreAuthoritative, serverID: serverID)
            if !refreshed.genres.isEmpty {
                serverGenres[serverID] = refreshed.genres
                rebuildGenres()
            }
            persistServerPlaylists(catalog.playlists, serverID: serverID)
            cachePlaylistContentsInBackground()
        }
    }

    /// 把歌单写入本地 SQLite（Agent / 搜索的 listPlaylists 与「播放歌单」直接读这里）。
    /// 与 auxiliaryCache(JSON) 双写：JSON 服务冷启动 UI，SQLite 服务 Agent 结构化查询，
    /// 避免 Agent 查询返回 0 个歌单（此前 SQLite 从未写入歌单）。
    private func persistServerPlaylists(_ playlists: [Playlist], serverID: ServerID) {
        let revision = playlistSessionRevision
        let ids = playlists.filter { $0.serverID == serverID }.map(playlistIdentity)
        Task { @MainActor [weak self] in
            guard let self else { return }
            for gid in ids {
                await self.playlistOperations.acquire(gid)
                if self.playlistSessionIsCurrent(revision, serverID: serverID),
                   !self.deletedPlaylistIDs.contains(gid), let index = self.playlistIndex(gid) {
                    // Read the latest value under the same gate, never an old captured snapshot.
                    try? await self.catalogCoordinator.store.upsertPlaylist(self.catalog.playlists[index], serverID: serverID)
                }
                self.playlistOperations.release(gid)
            }
        }
    }

    /// 合并服务器与本地歌单，按 OpenSubsonic `changed` 执行“最近修改优先”。
    ///
    /// getPlaylists 只返回歌单壳，因此当服务器元数据较新时保留旧的曲目列表作
    /// 临时展示，并标记为需要再调 getPlaylist 拉取；这既避免列表闪空，也不会把
    /// 旧的本地曲目顺序永久当作最新内容。
    private func mergeServerPlaylists(_ serverPlaylists: [Playlist], isAuthoritative: Bool, serverID: ServerID) {
        let existing = catalog.playlists.filter { $0.serverID == serverID }
        var merged: [Playlist] = []
        var seen = Set<PlaylistID>()
        for server in serverPlaylists where server.serverID == serverID {
            // 删除请求完成后，可能仍有一轮更早发出的刷新携带旧歌单；绝不能让它复活。
            guard !deletedPlaylistIDs.contains(playlistIdentity(server)) else { continue }
            var value = server
            if let local = existing.first(where: { $0.id == server.id }) {
                let serverIsNewer = shouldUseServerPlaylist(server, over: local)
                if serverIsNewer {
                    // 列表接口通常不带 entry；完整内容由后续 getPlaylist 刷新。
                    if server.trackIDs.isEmpty, !local.trackIDs.isEmpty {
                        value.trackIDs = local.trackIDs
                    }
                    if server.modifiedAt != nil,
                       server.modifiedAt != local.modifiedAt {
                        playlistIDsNeedingContentRefresh.insert(playlistIdentity(server))
                    }
                } else {
                    value = local
                }
            }
            merged.append(value)
            seen.insert(server.id)
        }
        if isAuthoritative {
            // getPlaylists 成功返回完整集合时，缺失项才是真正的服务器删除。
            // 失败时给的是旧缓存，必须保留现有本地目录，不能误删。
            deletedPlaylistIDs.formUnion(
                existing.filter { !seen.contains($0.id) }.map(playlistIdentity)
            )
        } else {
            // 服务器尚未返回完整列表时保留本地歌单，避免离线刷新把列表清空。
            for local in existing
            where !seen.contains(local.id) && !deletedPlaylistIDs.contains(playlistIdentity(local)) {
                merged.append(local)
            }
        }
        catalog.playlists = catalog.playlists.filter { $0.serverID != serverID } + merged
        let currentIDs = Set(catalog.playlists.map(playlistIdentity))
        playlistTracks = playlistTracks.filter { currentIDs.contains($0.key) }
    }

    /// 时间缺失的旧服务器不具备可靠冲突依据，保持既有的“服务器列表优先”兼容行为；
    /// 两侧都有时间时，时间相同也选服务器，作为确定性的并发冲突裁决。
    private func shouldUseServerPlaylist(_ server: Playlist, over local: Playlist) -> Bool {
        guard let serverModifiedAt = server.modifiedAt else { return true }
        guard let localModifiedAt = local.modifiedAt else { return true }
        return serverModifiedAt >= localModifiedAt
    }

    /// 仅在 getStarred2 成功后以完整结果覆盖本地收藏；请求失败时保留原状，
    /// 避免把离线状态误写成“服务器没有任何收藏”。
    private func mergeServerFavorites(_ favoriteTrackIDs: [String], isAuthoritative: Bool, serverID: ServerID) {
        guard isAuthoritative else { return }
        let favoriteSet = Set(favoriteTrackIDs)
        var changed = false
        for index in catalog.tracks.indices where catalog.tracks[index].serverID == serverID {
            let shouldBeFavorite = favoriteSet.contains(catalog.tracks[index].id.rawValue)
            guard catalog.tracks[index].isFavorite != shouldBeFavorite else { continue }
            catalog.tracks[index].isFavorite = shouldBeFavorite
            changed = true
        }
        if changed,
           currentTrack.id.rawValue != "placeholder",
           let index = catalog.tracks.firstIndex(where: { $0.globalID == currentTrack.globalID }) {
            currentTrack = catalog.tracks[index]
        }
        if changed {
            refreshHomeSnapshots()
        }
        let store = catalogCoordinator.store
        Task {
            try? await store.replaceFavoriteTracks(
                favoriteTrackIDs.map { GlobalID(serverID: serverID, remoteID: $0) },
                serverID: serverID
            )
        }
    }

    func refreshLocalCatalogOverlay(previous: LocalCatalogOverlaySnapshot) {
        catalog.refreshLocalOverlay(previous: previous)
        refreshHomeSnapshots()
    }

    private func rebuildGenres() {
        var byServer: [ServerID: [String: Genre]] = [:]
        for track in catalog.tracks where track.serverID != LocalCatalogOverlay.localServerID {
            for name in track.genres {
                let key = name.lowercased()
                byServer[track.serverID, default: [:]][key, default: Genre(name: name, songCount: 0)].songCount += 1
            }
        }
        for (serverID, genres) in serverGenres where catalog.isServerEnabled(serverID) {
            for genre in genres {
                let key = genre.name.lowercased()
                if genre.songCount >= (byServer[serverID]?[key]?.songCount ?? 0) {
                    byServer[serverID, default: [:]][key] = genre
                }
            }
        }
        let remote = catalog.enabledAccounts.flatMap { Array(byServer[$0.id, default: [:]].values) }
        catalog.genres = LocalCatalogOverlay.mergedGenres(remote: remote)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - 缓存管理（设置页）

    /// 各类本地缓存的用量快照，供设置页展示。
    public struct CacheUsage: Sendable, Equatable {
        public var artworkBytes: Int64 = 0
        public var artworkCount: Int = 0
        public var lyricsBytes: Int64 = 0
        public var lyricsCount: Int = 0
        public var audioBytes: Int64 = 0
        public var audioCount: Int = 0
        /// 元数据目录（catalog.sqlite）体积。
        public var catalogBytes: Int64 = 0
    }

    /// 统计三类缓存（封面 / 歌词 / 音频）与元数据目录的占用。
    public func cacheUsage() async -> CacheUsage {
        var usage = CacheUsage()
        usage.artworkBytes = await artworkCache.totalBytes()
        usage.artworkCount = await artworkCache.fileCount()
        usage.lyricsBytes = await lyricsCache.totalBytes()
        usage.lyricsCount = await lyricsCache.documentCount()
        usage.audioBytes = await cacheStore.totalBytes()
        usage.audioCount = downloadedTrackIDs.count
        let catalogURL = storeURL ?? CatalogCoordinator.defaultStoreURL()
        usage.catalogBytes = Int64(
            (try? catalogURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        )
        return usage
    }

    /// 清空封面缓存（仅本机文件，服务器不受影响）。
    public func clearArtworkCache() async {
        await artworkCache.clear()
        artworkStore.reset()
    }

    /// 清空歌词缓存。
    public func clearLyricsCache() async {
        await lyricsCache.clear()
        loadedLyrics = [:]
        catalog.lyrics = [:]
        lyricsUnavailable = []
    }

    /// 清空已下载的音频缓存。
    public func clearAudioCache() async {
        await downloadStore.removeAll()
    }

}

/// 组合播放模式：单个按钮循环切换的四种真实播放状态。
public enum PlayMode: Int, CaseIterable, Identifiable, Sendable {
    case list    // 列表顺序（不随机、不循环）
    case shuffle // 随机播放
    case repeatAll // 列表循环
    case repeatOne // 单曲循环
    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .list: String(localized: "列表顺序", bundle: .module)
        case .shuffle: String(localized: "随机播放", bundle: .module)
        case .repeatAll: String(localized: "列表循环", bundle: .module)
        case .repeatOne: String(localized: "单曲循环", bundle: .module)
        }
    }
    public var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .shuffle: "shuffle"
        case .repeatAll: "repeat"
        case .repeatOne: "repeat.1"
        }
    }
    public func next() -> PlayMode {
        switch self {
        case .list: return .shuffle
        case .shuffle: return .repeatAll
        case .repeatAll: return .repeatOne
        case .repeatOne: return .list
        }
    }
}

public enum ServerConnectionViewState: Equatable, Sendable {
    case idle
    case connecting(ServerConnectionStage)
    case connected(account: ServerAccount, serverType: String?, serverVersion: String?, trackCount: Int)
    case failed(String)

    public var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    public var serverType: String? {
        if case .connected(_, let type, _, _) = self { return type }
        return nil
    }

    public var account: ServerAccount? {
        if case .connected(let account, _, _, _) = self { return account }
        return nil
    }
}

public enum AppSection: String, CaseIterable, Identifiable, Sendable {
    case home
    case library
    case assistant
    case search
    case settings

    /// 紧凑设备的主 Dock。搜索保留为助手内的兜底能力，不再占用一级入口。
    public static let compactDockSections: [AppSection] = [.home, .library, .assistant]

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .home: String(localized: "首页", bundle: .module)
        case .library: String(localized: "音乐库", bundle: .module)
        case .assistant: String(localized: "AI 助手", bundle: .module)
        case .search: String(localized: "搜索", bundle: .module)
        case .settings: String(localized: "设置", bundle: .module)
        }
    }
    public var symbol: String {
        switch self {
        case .home: "house.fill"
        case .library: "square.stack.fill"
        case .assistant: "sparkles"
        case .search: "magnifyingglass"
        case .settings: "gearshape.fill"
        }
    }
}

public enum InspectorSection: String, CaseIterable, Identifiable, Sendable {
    case queue
    case lyrics
    case quality
    case metadata
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .queue: String(localized: "队列", bundle: .module)
        case .lyrics: String(localized: "歌词", bundle: .module)
        case .quality: String(localized: "音质", bundle: .module)
        case .metadata: String(localized: "元数据", bundle: .module)
        }
    }
}

/// 目录实体的 GlobalID 去重（保持顺序）。
///
/// 服务端偶发会对同一实体返回重复条目；跨服务器时相同 remoteID 也绝不代表同一实体。
/// Track / Artist / Album 在进入 catalog 前统一按 `(serverID, remoteID)` 收敛，
/// 否则 SwiftUI 的 ForEach(id:) 会因 duplicate identity 在运行期崩溃。
/// 纯逻辑、可单测；Artist 页面/列表即使不经过 catalog 也能用同一 helper 防御。
enum CatalogEntityUniquing {
    static func uniquedTracks(_ tracks: [Track]) -> [Track] {
        var seen = Set<GlobalID>()
        return tracks.filter {
            seen.insert(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)).inserted
        }
    }

    static func uniquedArtists(_ artists: [Artist]) -> [Artist] {
        var seen = Set<GlobalID>()
        return artists.filter {
            seen.insert(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)).inserted
        }
    }

    static func uniquedAlbums(_ albums: [Album]) -> [Album] {
        var seen = Set<GlobalID>()
        return albums.filter {
            seen.insert(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)).inserted
        }
    }
}

/// 浏览目标：专辑、艺术家、单个歌单、歌单总览、收藏与最常听、流派和 AI 分类。
public enum BrowseDestination: Identifiable, Hashable, Sendable {
    case album(Album)
    case artist(Artist)
    case playlist(Playlist)
    case playlists
    case favorites
    case mostPlayed
    case genre(Genre)
    case recommendationCategory(RecommendationIndexCategory)
    case random
    case recentlyPlayed
    case recentlyAdded
    case longUnplayed
    case neverPlayed
    case favoriteRandom
    case topArtists
    case topAlbums
    case downloads
    public var id: String {
        switch self {
        case let .album(a): return "album.\(a.id.rawValue)"
        case let .artist(a): return "artist.\(a.id.rawValue)"
        case let .playlist(p): return "playlist.\(p.id.rawValue)"
        case .playlists: return "playlists"
        case .favorites: return "favorites"
        case .mostPlayed: return "mostPlayed"
        case let .genre(g): return "genre.\(g.id)"
        case let .recommendationCategory(category): return "recommendationCategory.\(category.id)"
        case .random: return "random"
        case .recentlyPlayed: return "recentlyPlayed"
        case .recentlyAdded: return "recentlyAdded"
        case .longUnplayed: return "longUnplayed"
        case .neverPlayed: return "neverPlayed"
        case .favoriteRandom: return "favoriteRandom"
        case .topArtists: return "topArtists"
        case .topAlbums: return "topAlbums"
        case .downloads: return "downloads"
        }
    }
}
