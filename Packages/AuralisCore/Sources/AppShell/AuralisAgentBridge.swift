// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentKit
import Application
import Domain
import Foundation
import LocalCatalog

/// 把 AgentKit 的工具调用落到真实播放器与服务器上。
///
/// 安全边界：
/// - 服务器凭据永不经过这里（addServer / updateServer 的 token 参数一律忽略，
///   凭据只能由原生表单写入 Keychain）。
/// - 删除服务器只清理本地目录与缓存，不会对 NAS / 远端做任何删除。
@MainActor
public final class AuralisAgentBridge: AgentBridge {
    private unowned let model: AuralisAppModel
    private let catalog: LocalCatalogStore
    private let coordinator: CatalogCoordinator

    public init(model: AuralisAppModel, coordinator: CatalogCoordinator) {
        self.model = model
        self.coordinator = coordinator
        self.catalog = coordinator.store
    }

    // MARK: - Context

    public var activeServerID: ServerID? {
        get async { model.catalog.activeServerID }
    }

    public var enabledServerIDs: Set<ServerID>? {
        get async { model.catalog.enabledServerIDs }
    }

    public func currentTrack() async -> Track? {
        model.currentTrack.id.rawValue == "placeholder" ? nil : model.currentTrack
    }

    public func currentQueue() async -> [Track] { model.queue }

    public func lyricsState(for globalID: GlobalID) async -> AgentLyricsState {
        model.lyricsAvailability(for: globalID)
    }

    // MARK: - Playback

    public func playTrack(globalID: GlobalID) async -> Bool {
        guard let track = await resolveTrackAnywhere(globalID) else { return false }
        return await startPlayback(track, summary: "已开始播放").succeeded
    }

    /// 服务器曲目在线流播回退：本地目录还没有这首歌时，按服务器 ID 拉取（getSong + 补流地址）
    /// 后直接流式播放，不要求先下载/同步。播放是服务器在线流媒体，本地目录只是离线缓存。
    public func playServerTrack(globalID: GlobalID) async -> Bool {
        await startServerTrack(globalID).succeeded
    }

    public func playTrackWithReceipt(globalID: GlobalID) async -> AgentMutationResult {
        if let track = await resolveTrackAnywhere(globalID) {
            return await startPlayback(track, summary: "已开始播放")
        }
        return await startServerTrack(globalID)
    }

    private func startServerTrack(_ id: GlobalID) async -> AgentMutationResult {
        guard model.catalog.isServerEnabled(id.serverID),
              let track = await coordinator.serverTrack(serverID: id.serverID, id: TrackID(rawValue: id.remoteID)),
              model.catalog.isServerEnabled(id.serverID) else {
            return .failed("本地和当前服务器都未找到可播放的歌曲")
        }
        return await startPlayback(track, summary: "已开始播放服务器曲目")
    }

    public func playAlbum(globalID: GlobalID) async -> Bool {
        await playAlbumWithReceipt(globalID: globalID).succeeded
    }

    public func playAlbumWithReceipt(globalID: GlobalID) async -> AgentMutationResult {
        let tracks = model.catalog.tracks.filter { $0.serverID == globalID.serverID && $0.albumID.rawValue == globalID.remoteID }
        guard let first = tracks.first else { return .failed("未找到该专辑中的可播放歌曲") }
        return await startPlayback(first, queue: tracks, summary: "已开始播放专辑")
    }

    public func playPlaylist(globalID: GlobalID) async -> Bool {
        await playPlaylistWithReceipt(globalID: globalID).succeeded
    }

    public func playPlaylistWithReceipt(globalID: GlobalID) async -> AgentMutationResult {
        guard let playlist = await playlistValue(globalID) else { return .failed("未找到歌单") }
        let trackGIDs = playlist.trackIDs.map {
            GlobalID(serverID: playlist.serverID, remoteID: $0.rawValue)
        }
        guard let tracks = await resolveTracksAnywhere(trackGIDs), let first = tracks.first else {
            return .failed("未找到该歌单中的可播放歌曲")
        }
        return await startPlayback(first, queue: tracks, summary: "已开始播放歌单")
    }

    public func playRandom(limit: Int) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        let previousGeneration = model.receiptPlaybackEngine?.receiptGeneration
        let count = model.playRandom(limit: limit)
        guard count > 0 else { return .failed("没有可随机播放的歌曲") }
        return await confirmPlayback(model.currentTrack, after: previousGeneration, summary: "已开始随机播放（\(count) 首）")
    }

    public func pause() async -> AgentMutationResult {
        let track = model.currentTrack
        if model.receiptPlaybackEngine?.confirmsPlayback(of: track, in: .paused) == true { return .confirmed("当前已暂停") }
        guard [.playing, .buffering, .stalled].contains(model.playbackState) else {
            return .failed("当前没有可暂停的播放")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        model.pausePlayback()
        return await confirmPlayback(track, state: .paused, summary: "已暂停")
    }

    public func resume() async -> AgentMutationResult {
        let track = model.currentTrack
        guard track.id.rawValue != "placeholder" else {
            return .failed("当前没有可继续播放的歌曲")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        if model.receiptPlaybackEngine?.confirmsPlayback(of: track, in: .playing) == true { return .confirmed("当前已在播放") }
        if case .failed = model.playbackState {
            return await startPlayback(track, summary: "已继续播放")
        }
        guard model.playbackState == .idle || model.playbackState == .paused else {
            // A pending play already owns the engine. Toggling it would pause instead.
            return await confirmPlayback(track, submission: nil, summary: "已继续播放")
        }
        model.resumePlayback()
        return await confirmPlayback(track, summary: "已继续播放")
    }

    public func setShuffle(_ enabled: Bool) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.setShuffle(enabled)
        return model.isShuffled == enabled
            ? .confirmed(enabled ? "已开启随机播放" : "已关闭随机播放")
            : .failed("随机播放设置未生效")
    }

    public func setRepeatMode(_ mode: RepeatMode) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.setRepeatMode(mode)
        return model.repeatMode == mode ? .confirmed("循环模式：\(mode.title)") : .failed("循环模式设置未生效")
    }

    public func setPlaybackRate(_ rate: Float) async -> AgentMutationResult {
        let expected = min(max(rate, 0.5), 2.0)
        guard permitsMutationCommit else { return revokedMutationResult }
        model.setPlaybackRate(rate)
        return model.playbackRate == expected
            ? .confirmed("播放速度已设为 \(expected)x")
            : .failed("播放速度设置未生效")
    }

    public func setSleepTimer(mode: String, minutes: TimeInterval) async -> AgentMutationResult {
        let normalized = mode.lowercased()
        let resolved: AuralisAppModel.SleepTimerMode
        switch normalized {
        case "off", "关闭": resolved = .off
        case "aftercurrenttrack", "当前歌曲", "单曲": resolved = .afterCurrentTrack
        case "aftercurrentalbum", "当前专辑", "专辑": resolved = .afterCurrentAlbum
        case "aftercurrentqueue", "当前队列", "队列": resolved = .afterCurrentQueue
        default: resolved = .afterMinutes
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        model.setSleepTimer(mode: resolved, minutes: minutes)
        return model.sleepTimerStatus().mode == resolved
            ? .confirmed(resolved == .off ? "已关闭睡眠定时" : "已设置睡眠定时：\(resolved.rawValue)")
            : .failed("睡眠定时设置未生效")
    }

    public func cancelSleepTimer() async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.cancelSleepTimer()
        return model.sleepTimerStatus().mode == .off ? .confirmed("已取消睡眠定时") : .failed("睡眠定时未能取消")
    }

    public func getSleepTimer() async -> (mode: String, remaining: TimeInterval) {
        let status = model.sleepTimerStatus()
        return (status.mode.rawValue, status.remaining)
    }

    public func seek(seconds: TimeInterval) async -> AgentMutationResult {
        guard model.currentTrack.id.rawValue != "placeholder", model.effectivePlaybackDuration > 0 else {
            return .failed("当前歌曲没有可定位的时长")
        }
        let target = min(max(seconds, 0), model.effectivePlaybackDuration)
        guard permitsMutationCommit else { return revokedMutationResult }
        let seek = model.seekToAbsolute(target)
        await ToolExecutionContext.reportSubmission("定位请求已提交，正在核验播放位置。")
        return await seek.value
            ? .confirmed("已定位到 \(Int(target)) 秒")
            : .indeterminate("播放器未确认目标位置。")
    }

    public func next() async -> AgentMutationResult {
        guard model.canGoNext else { return .failed("当前没有可切换的下一首") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let intent = model.playbackIntentGeneration
        let previousGeneration = model.receiptPlaybackEngine?.receiptGeneration
        model.next()
        guard model.playbackIntentGeneration != intent else { return .failed("当前没有可切换的下一首") }
        return await confirmPlayback(model.currentTrack, after: previousGeneration, summary: "已切到下一首")
    }

    public func previous() async -> AgentMutationResult {
        guard model.canGoPrevious else { return .failed("当前没有可播放的曲目") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let intent = model.playbackIntentGeneration
        let previousGeneration = model.receiptPlaybackEngine?.receiptGeneration
        model.previous()
        if model.playbackIntentGeneration != intent {
            return await confirmPlayback(model.currentTrack, after: previousGeneration, summary: "已切到上一首")
        }
        guard let seek = model.lastSeekExecution else { return .failed("未能切换到上一首") }
        await ToolExecutionContext.reportSubmission("回到曲目开头的请求已提交，正在核验播放位置。")
        return await seek.value ? .confirmed("已回到当前曲目的开头") : .indeterminate("播放器未确认已回到曲目开头。")
    }

    private func startPlayback(_ track: Track, queue: [Track]? = nil, summary: String) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        let previousGeneration = model.receiptPlaybackEngine?.receiptGeneration
        if let queue { model.queue = queue }
        model.selectAndPlay(track)
        return await confirmPlayback(track, after: previousGeneration, summary: summary)
    }

    private func confirmPlayback(
        _ target: Track,
        after previousGeneration: Int? = nil,
        state: PlaybackState = .playing,
        submission: String? = "播放操作已提交，正在核验播放器状态。",
        summary: String
    ) async -> AgentMutationResult {
        let intent = model.playbackIntentGeneration
        guard let engine = model.receiptPlaybackEngine else { return .indeterminate("无法获取播放引擎回执。") }
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let playbackSubscription = engine.receiptUpdates.sink { continuation.yield() }
        let intentSubscription = model.playbackIntentUpdates.sink { continuation.yield() }
        continuation.yield()
        let limit = Task {
            try await Task.sleep(for: .seconds(state == .paused ? 30 : 60))
            continuation.finish()
        }
        defer {
            playbackSubscription.cancel()
            intentSubscription.cancel()
            limit.cancel()
        }
        if let submission { await ToolExecutionContext.reportSubmission(submission) }
        for await _ in updates {
            guard model.playbackIntentGeneration == intent, model.currentTrack.isSame(as: target) else {
                return .indeterminate("播放请求已被后续操作取代。")
            }
            let targetWasLoaded = previousGeneration.map { engine.receiptGeneration != $0 } ?? true
            if targetWasLoaded, engine.confirmsPlayback(of: target, in: state) { return .confirmed(summary) }
            if case .failed = model.playbackState,
               model.settledSelectionGeneration == intent || previousGeneration == nil {
                return .failed("播放器报告了该曲目的播放错误。")
            }
        }
        return .indeterminate("尚未收到目标曲目和播放状态相符的回执。")
    }

    public func addToQueue(globalID: GlobalID) async -> AgentMutationResult {
        // R05：允许重复歌曲（每次独立队列项）；走 queueStore.append 直调，
        // 不触发 queue [Track] setter 重建 entry UUID——重复队列中当前项
        // （如 [A,B,A,C] 的第二个 A）不会因追加 D 而漂回第一个 A。
        guard let track = await resolveTrackAnywhere(globalID) else { return .failed("歌曲不存在，未加入队列") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let expected = queueTrackIDs() + [trackIdentity(track)]
        model.appendToQueue(track)
        return await confirmQueue(queueTrackIDs() == expected, summary: "已加入队列")
    }

    public func playNext(globalID: GlobalID) async -> AgentMutationResult {
        await playNext(globalIDs: [globalID])
    }

    public func playNext(globalIDs: [GlobalID]) async -> AgentMutationResult {
        guard !globalIDs.isEmpty else { return .failed("没有要插入的歌曲") }

        // 先完整解析，再触碰队列。这样即使最后一首 ID 无效，也不会留下
        // “前几首已经插入”的部分 mutation。
        guard let tracks = await resolveTracksAnywhere(globalIDs) else {
            return .failed("部分歌曲不存在，未插入队列")
        }

        guard permitsMutationCommit else { return revokedMutationResult }
        var expected = queueTrackIDs()
        let insertAt = min((model.logicalQueueCurrentIndex ?? -1) + 1, expected.count)
        expected.insert(contentsOf: globalIDs, at: insertAt)
        guard model.playNext(tracks: tracks) else {
            return .failed("当前队列没有可插入位置")
        }
        return await confirmQueue(queueTrackIDs() == expected, summary: "已按顺序插入 \(tracks.count) 首到待播队列")
    }

    public func replaceQueue(globalIDs: [GlobalID]) async -> AgentMutationResult {
        guard let tracks = await resolveTracksAnywhere(globalIDs), let first = tracks.first else {
            return .failed("部分歌曲不存在，未替换队列")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        let previousGeneration = model.receiptPlaybackEngine?.receiptGeneration
        model.queue = tracks
        model.selectAndPlay(first)
        guard queueTrackIDs() == globalIDs else {
            return await confirmQueue(false, summary: "")
        }
        let playback = await confirmPlayback(first, after: previousGeneration, summary: "已替换队列并开始播放（\(tracks.count) 首）")
        guard !playback.succeeded else { return playback }
        return AgentMutationResult(
            state: playback.state,
            summary: "已替换队列（\(tracks.count) 首）。\(playback.summary)",
            hasPartialSideEffect: true
        )
    }

    public func removeFromQueue(at index: Int) async -> AgentMutationResult {
        guard model.queueEntries.indices.contains(index) else { return .failed("队列下标无效，未移除") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let entryID = model.queueEntries[index].id
        var expected = queueTrackIDs()
        let logicalIndex = model.queueWindowStart + index
        guard expected.indices.contains(logicalIndex) else { return .failed("队列条目已变化，未移除") }
        expected.remove(at: logicalIndex)
        if model.isQueueWindowed {
            model.removeFromQueue(atOffsets: IndexSet(integer: index))
        } else {
            model.queueEntries.removeAll { $0.id == entryID }
        }
        let removed = !model.queueEntries.contains { $0.id == entryID }
        return await confirmQueue(removed && queueTrackIDs() == expected, summary: "已移除指定队列条目")
    }

    public func reorderQueue(from: Int, to: Int) async -> AgentMutationResult {
        guard model.queueEntries.indices.contains(from), model.queueEntries.indices.contains(to) else { return .failed("队列下标无效，未调整顺序") }
        guard permitsMutationCommit else { return revokedMutationResult }
        if from == to { return .confirmed("队列条目已在目标位置") }
        let windowStart = model.queueWindowStart
        let entryID = model.queueEntries[from].id
        let revision = model.queueStore.revision
        var expected = queueTrackIDs()
        guard expected.indices.contains(windowStart + from), expected.indices.contains(windowStart + to) else {
            return .failed("队列条目已变化，未调整顺序")
        }
        let entry = expected.remove(at: windowStart + from)
        expected.insert(entry, at: windowStart + to)
        model.moveQueue(from: IndexSet(integer: from), to: to > from ? to + 1 : to)
        let entries = model.queueEntries
        let occurrenceMatches = model.isQueueWindowed
            ? model.queueStore.revision != revision
            : entries.indices.contains(to) && entries[to].id == entryID
        return await confirmQueue(queueTrackIDs() == expected && occurrenceMatches, summary: "已调整队列顺序")
    }

    public func clearQueue() async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.queue = []
        return await confirmQueue(model.logicalQueueTracks.isEmpty, summary: "已清空队列")
    }

    public func shuffleRemaining() async -> AgentMutationResult {
        let before = queueTrackIDs()
        guard let current = model.logicalQueueCurrentIndex, before.count - current > 2 else {
            return .failed("待播歌曲不足，无需随机")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        let revision = model.queueStore.revision
        model.shuffleRemainingInQueue()
        let after = queueTrackIDs()
        let start = current + 1
        let matches = before.prefix(start) == after.prefix(start)
            && before.dropFirst(start).map(\.description).sorted() == after.dropFirst(start).map(\.description).sorted()
        return await confirmQueue(matches && model.queueStore.revision != revision, summary: "已随机剩余队列")
    }

    public func saveQueueAsPlaylist(name: String) async -> AgentMutationResult {
        let tracks = model.logicalQueueTracks
        guard !tracks.isEmpty else { return .failed("队列为空，未创建歌单") }
        guard let server = tracks.first?.serverID, model.catalog.isServerEnabled(server),
              tracks.allSatisfy({ $0.serverID == server }) else {
            return .failed("队列中的歌曲须属于当前服务器，未创建歌单")
        }
        return await createVerifiedPlaylist(name, tracks: tracks.map(\.id), serverID: server, summary: "已将队列保存为歌单")
    }

    private func trackIdentity(_ track: Track) -> GlobalID {
        GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
    }

    private func queueTrackIDs() -> [GlobalID] {
        model.logicalQueueTracks.map(trackIdentity)
    }

    private func confirmQueue(_ matches: Bool, summary: String) async -> AgentMutationResult {
        await ToolExecutionContext.reportSubmission("队列操作已提交。")
        return matches ? .confirmed(summary) : .indeterminate("实际队列与预期不一致，请先查看当前队列。")
    }

    // MARK: - Playlist

    public func createPlaylist(name: String) async -> GlobalID? {
        await createPlaylistWithReceipt(name: name).0
    }

    public func createPlaylistWithReceipt(name: String) async -> (GlobalID?, AgentMutationResult) {
        let result = await createVerifiedPlaylist(name, tracks: [], summary: "已创建歌单")
        return (result.verifiedPlaylist.map { GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue) }, result)
    }

    private func createVerifiedPlaylist(_ name: String, tracks: [TrackID], serverID target: ServerID? = nil, summary: String) async -> AgentMutationResult {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failed("歌单名称不能为空") }
        guard let serverID = target ?? model.catalog.activeServerID, model.catalog.isServerEnabled(serverID) else {
            return .failed("当前没有可写入歌单的服务器")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        guard let created = await model.createPlaylist(named: name, trackIDs: tracks, serverID: serverID) else {
            return .indeterminate("服务器未返回可核验的新歌单，请先查询服务器歌单。")
        }
        let id = GlobalID(serverID: serverID, remoteID: created.id.rawValue)
        return await confirmPlaylist(id, name: name, tracks: tracks, summary: summary)
    }

    public func renamePlaylist(globalID: GlobalID, name: String) async -> AgentMutationResult {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failed("歌单名称不能为空") }
        guard editablePlaylist(globalID) != nil else { return .failed("当前服务器上找不到可编辑的歌单") }
        guard permitsMutationCommit else { return revokedMutationResult }
        _ = await model.renamePlaylist(globalID: globalID, to: name)
        return await confirmPlaylist(globalID, name: name, summary: "已重命名歌单")
    }

    public func addTracksToPlaylist(playlistGID: GlobalID, trackGIDs: [GlobalID]) async -> AgentMutationResult {
        guard let playlist = editablePlaylist(playlistGID) else { return .failed("当前服务器上找不到可编辑的歌单") }
        guard !trackGIDs.isEmpty else { return .failed("没有要添加的歌曲") }
        guard trackGIDs.allSatisfy({ $0.serverID == playlistGID.serverID }),
              let tracks = await resolveTracksAnywhere(trackGIDs) else {
            return .failed("找不到要添加的歌曲，或歌曲与歌单属于不同服务器")
        }
        guard let before = try? await model.fetchPlaylistSnapshot(playlistGID) else {
            return .failed("无法读取服务器歌单，添加操作未提交")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        _ = await model.addTracksToPlaylist(playlist, tracks: tracks)
        return await confirmPlaylist(playlistGID, tracks: before.trackIDs + tracks.map(\.id), summary: "已向歌单添加 \(tracks.count) 首")
    }

    public func removeTracksFromPlaylist(playlistGID: GlobalID, atIndices: [Int]) async -> AgentMutationResult {
        let indices = Set(atIndices)
        guard let local = editablePlaylist(playlistGID),
              let before = try? await model.fetchPlaylistSnapshot(playlistGID),
              local.trackIDs == before.trackIDs,
              !indices.isEmpty, indices.allSatisfy(before.trackIDs.indices.contains) else {
            return .failed("歌单不可编辑、下标无效或本地曲目顺序已过期，请刷新歌单后重试")
        }
        let expected = before.trackIDs.enumerated().compactMap { indices.contains($0.offset) ? nil : $0.element }
        guard permitsMutationCommit else { return revokedMutationResult }
        _ = await model.removeFromPlaylist(globalID: playlistGID, atIndices: indices.sorted(), expectedTracks: before.trackIDs)
        return await confirmPlaylist(playlistGID, tracks: expected, summary: "已从歌单移除 \(indices.count) 首")
    }

    public func reorderPlaylist(playlistGID: GlobalID, from: Int, to: Int) async -> AgentMutationResult {
        guard let local = editablePlaylist(playlistGID),
              let before = try? await model.fetchPlaylistSnapshot(playlistGID),
              local.trackIDs == before.trackIDs,
              before.trackIDs.indices.contains(from), before.trackIDs.indices.contains(to) else {
            return .failed("歌单不可编辑、下标无效或本地曲目顺序已过期，请刷新歌单后重试")
        }
        if from == to { return .confirmed("曲目已在目标位置") }
        var expected = before.trackIDs
        let moved = expected.remove(at: from)
        expected.insert(moved, at: to)
        guard permitsMutationCommit else { return revokedMutationResult }
        _ = await model.reorderPlaylist(globalID: playlistGID, from: from, to: to, expectedTracks: before.trackIDs)
        return await confirmPlaylist(playlistGID, tracks: expected, summary: "已调整歌单曲目顺序")
    }

    public func duplicatePlaylist(playlistGID: GlobalID) async -> AgentMutationResult {
        guard let source = try? await model.fetchPlaylistSnapshot(playlistGID),
              model.catalog.isServerEnabled(source.serverID) else {
            return .failed("无法在当前服务器读取源歌单，未创建副本")
        }
        return await createVerifiedPlaylist(
            String(localized: "\(source.name) 副本", bundle: .module), tracks: source.trackIDs, serverID: source.serverID, summary: "已复制歌单"
        )
    }

    public func mergePlaylists(sourceGIDs: [GlobalID], into name: String) async -> AgentMutationResult {
        guard let server = sourceGIDs.first?.serverID, model.catalog.isServerEnabled(server),
              sourceGIDs.allSatisfy({ $0.serverID == server }) else {
            return .failed("合并需要当前服务器上的源歌单")
        }
        var seen: Set<TrackID> = []
        var tracks: [TrackID] = []
        for gid in sourceGIDs {
            guard let source = try? await model.fetchPlaylistSnapshot(gid) else {
                return .failed("无法读取服务器上的源歌单，未创建合并歌单")
            }
            for track in source.trackIDs where seen.insert(track).inserted { tracks.append(track) }
        }
        guard model.catalog.isServerEnabled(server) else {
            return .failed("读取源歌单期间已切换服务器，未创建合并歌单")
        }
        return await createVerifiedPlaylist(name, tracks: tracks, serverID: server, summary: "已合并歌单")
    }

    public func deletePlaylist(globalID: GlobalID) async -> AgentMutationResult {
        guard editablePlaylist(globalID) != nil else { return .failed("当前服务器上找不到可删除的歌单") }
        guard permitsMutationCommit else { return revokedMutationResult }
        _ = await model.deletePlaylist(globalID: globalID)
        do {
            if try await model.fetchPlaylistSnapshot(globalID) == nil { return .confirmed("已删除歌单") }
        } catch {
            return .indeterminate("无法回读服务器，尚未确认歌单已删除。")
        }
        return .indeterminate("服务器仍返回这份歌单，尚未确认删除。")
    }

    private func editablePlaylist(_ id: GlobalID) -> Playlist? {
        guard model.catalog.isServerEnabled(id.serverID) else { return nil }
        return model.catalog.playlists.first { $0.serverID == id.serverID && $0.id.rawValue == id.remoteID && !$0.isReadOnly }
    }

    private func confirmPlaylist(
        _ id: GlobalID, name: String? = nil, tracks: [TrackID]? = nil, summary: String
    ) async -> AgentMutationResult {
        guard let actual = try? await model.fetchPlaylistSnapshot(id),
              name.map({ $0 == actual.name }) ?? true,
              tracks.map({ $0 == actual.trackIDs }) ?? true else {
            return .indeterminate("服务器回读未确认歌单达到预期状态，请先核验歌单。")
        }
        return .confirmed(summary, playlist: actual)
    }

    // MARK: - Annotation

    public func likeTrack(globalID: GlobalID) async -> AgentMutationResult {
        guard let track = await resolveTrackAnywhere(globalID) else { return .failed("歌曲不存在，未收藏") }
        guard !track.isFavorite else { return .confirmed("歌曲已收藏") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let confirmed = await model.toggleFavoritePersisted(track)
        return confirmed ? .confirmed("已收藏") : .indeterminate("本地收藏状态已更新，但服务器未确认；请稍后核验")
    }

    public func unlikeTrack(globalID: GlobalID) async -> AgentMutationResult {
        guard let track = await resolveTrackAnywhere(globalID) else { return .failed("歌曲不存在，未取消收藏") }
        guard track.isFavorite else { return .confirmed("歌曲本来就未收藏") }
        guard permitsMutationCommit else { return revokedMutationResult }
        let confirmed = await model.toggleFavoritePersisted(track)
        return confirmed ? .confirmed("已取消收藏") : .indeterminate("本地收藏状态已更新，但服务器未确认；请稍后核验")
    }

    public func favoriteAlbum(globalID: GlobalID) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        return await model.setAlbumFavorite(globalID: globalID, isFavorite: true)
            ? .confirmed("已收藏专辑") : .failed("服务器未确认收藏专辑")
    }

    public func unfavoriteAlbum(globalID: GlobalID) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        return await model.setAlbumFavorite(globalID: globalID, isFavorite: false)
            ? .confirmed("已取消收藏专辑") : .failed("服务器未确认取消收藏专辑")
    }

    public func favoriteArtist(globalID: GlobalID) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        return await model.setArtistFavorite(globalID: globalID, isFavorite: true)
            ? .confirmed("已收藏艺术家") : .failed("服务器未确认收藏艺术家")
    }

    public func unfavoriteArtist(globalID: GlobalID) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        return await model.setArtistFavorite(globalID: globalID, isFavorite: false)
            ? .confirmed("已取消收藏艺术家") : .failed("服务器未确认取消收藏艺术家")
    }

    public func setRating(globalID: GlobalID, rating: Int) async -> AgentMutationResult {
        guard await resolveTrackAnywhere(globalID) != nil else { return .failed("歌曲不存在，未评分") }
        guard permitsMutationCommit else { return revokedMutationResult }
        do { try await catalog.setRating(globalID, rating: rating) }
        catch { return .failed("本地评分写入失败：\(error.localizedDescription)") }
        guard permitsMutationCommit else { return .indeterminate("本地评分已更新，但运行已取消；未继续提交服务器") }
        return await model.setRating(globalID: globalID, rating: rating)
            ? .confirmed("已评分 \(rating)")
            : .indeterminate("本地评分已更新，但服务器未确认；请稍后核验")
    }

    public func clearRating(globalID: GlobalID) async -> AgentMutationResult {
        guard await resolveTrackAnywhere(globalID) != nil else { return .failed("歌曲不存在，未清除评分") }
        guard permitsMutationCommit else { return revokedMutationResult }
        do { try await catalog.clearRating(globalID) }
        catch { return .failed("本地评分清除失败：\(error.localizedDescription)") }
        guard permitsMutationCommit else { return .indeterminate("本地评分已清除，但运行已取消；未继续提交服务器") }
        return await model.setRating(globalID: globalID, rating: 0)
            ? .confirmed("已清除评分")
            : .indeterminate("本地评分已清除，但服务器未确认；请稍后核验")
    }

    // MARK: - Server

    public func listServers() async -> [ServerAccount] {
        (try? await catalog.listServers()) ?? []
    }

    public func getActiveServer() async -> ServerAccount? { model.catalog.activeAccount }

    public func testServerConnection(serverID: ServerID) async -> Bool {
        await model.testServerConnection(serverID: serverID)
    }

    /// 出于安全考虑，Agent 不能凭模型输出添加服务器：凭据必须走原生表单。
    public func addServer(displayName: String, baseURL: String, username: String, token: String) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.shouldPresentServerSetup = true
        return .failed("为保护服务器凭据，已打开原生服务器设置；未添加服务器")
    }

    /// 同上：更新服务器凭据只能通过原生表单。
    public func updateServer(serverID: ServerID, displayName: String?, baseURL: String?, username: String?, token: String?) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        model.shouldPresentServerSetup = true
        return .failed("为保护服务器凭据，已打开原生服务器设置；未更新服务器")
    }

    public func switchServer(serverID: ServerID) async -> AgentMutationResult {
        guard permitsMutationCommit else { return revokedMutationResult }
        return await model.switchServer(serverID: serverID)
            ? .confirmed("已切换服务器")
            : .failed("服务器不存在或无法恢复，未切换")
    }

    public func refreshLibrary() async -> AgentMutationResult {
        guard model.catalog.isConnected else { return .failed("当前未连接服务器，未启动同步") }
        guard permitsMutationCommit else { return revokedMutationResult }
        model.requestManualLibrarySync()
        return .confirmed("已启动音乐库后台同步，可稍后查询进度")
    }

    public func getSyncStatus() async -> [CatalogSyncStatus] {
        await coordinator.refreshStatuses()
        return coordinator.statuses
    }

    /// 删除服务器：仅清理本地（目录 / 缓存 / 凭据），远端数据不受影响。
    public func removeServer(serverID: ServerID) async -> AgentMutationResult {
        guard (try? await catalog.listServers())?.contains(where: { $0.id == serverID }) == true else {
            return .failed("服务器不存在，未删除")
        }
        guard permitsMutationCommit else { return revokedMutationResult }
        await model.removeServerLocally(serverID: serverID)
        let exists = (try? await catalog.listServers())?.contains(where: { $0.id == serverID }) == true
        return exists
            ? .indeterminate("本地删除已发起，但未能确认所有服务器数据都已清理；请核验设置列表")
            : .confirmed("已删除服务器（仅本地清理）")
    }

    /// 在服务器上在线搜索歌曲（HTTP）：本地没有时由 Agent 调用来获取服务器实时信息。
    public func serverSearch(query: String, limit: Int) async -> [Track] {
        await model.searchOnServerAwaiting(query: query, limit: limit)
    }

    // MARK: - Playlist / Track resolution

    /// 歌单解析：优先内存 catalog，未加载时从本地目录库（SQLite）按 GlobalID 还原。
    /// 修复「Agent 在歌单未进内存 catalog 时添加歌曲静默失败」的问题。
    private func playlistValue(_ gid: GlobalID) async -> Playlist? {
        guard model.catalog.isServerEnabled(gid.serverID) else { return nil }
        if let existing = model.catalog.playlists.first(where: { $0.globalID == gid }) {
            return existing
        }
        guard let summary = (try? await catalog.listPlaylists())?.first(where: { $0.globalID == gid }) else {
            return nil
        }
        return Playlist(
            id: PlaylistID(rawValue: gid.remoteID),
            serverID: gid.serverID,
            name: summary.name,
            trackIDs: summary.trackIDs.map { TrackID(rawValue: $0.remoteID) }
        )
    }

    /// 曲目解析：先内存 catalog，未命中再从本地目录库按 GlobalID 取（Agent 查询到的曲目）。
    /// 必须同时匹配 serverID 与 remoteID，禁止退化成 TrackID 查找。
    private func resolveTrackAnywhere(_ globalID: GlobalID) async -> Track? {
        guard model.canUseSource(globalID.serverID) else { return nil }
        if let track = model.catalog.tracks.first(where: {
            $0.serverID == globalID.serverID && $0.id.rawValue == globalID.remoteID
        }) {
            return track
        }
        return try? await catalog.getTrack(globalID)
    }

    /// Resolves local tracks in memory first and then performs one batched
    /// catalog lookup for misses. The input order and repeated occurrences
    /// are preserved; a nil result means at least one ID was not resolvable.
    private func resolveTracksAnywhere(_ globalIDs: [GlobalID]) async -> [Track]? {
        guard !globalIDs.isEmpty else { return [] }
        guard globalIDs.allSatisfy({ model.canUseSource($0.serverID) }) else { return nil }

        var byGlobalID: [String: Track] = [:]
        for track in model.catalog.tracks {
            byGlobalID[GlobalID(serverID: track.serverID, remoteID: track.id.rawValue).description] = track
        }

        let missing = globalIDs.filter { byGlobalID[$0.description] == nil }
        if !missing.isEmpty, let fetched = try? await catalog.getTracks(missing) {
            for track in fetched {
                byGlobalID[GlobalID(serverID: track.serverID, remoteID: track.id.rawValue).description] = track
            }
        }

        let resolved = globalIDs.compactMap { byGlobalID[$0.description] }
        return resolved.count == globalIDs.count ? resolved : nil
    }

    /// Final commit guard. ToolRuntime installs the lease task-locally for
    /// canonical model calls; ordinary native UI actions have no lease and are
    /// intentionally unaffected.
    private var permitsMutationCommit: Bool {
        ToolExecutionContext.permitsMutationCommit
    }

    private var revokedMutationResult: AgentMutationResult {
        .failed("所属 AI 运行已取消，未执行操作")
    }
}
