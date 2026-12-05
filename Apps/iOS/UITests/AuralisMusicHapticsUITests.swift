// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import CoreGraphics
import UIKit
import XCTest

@MainActor
final class AuralisMusicHapticsUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDownWithError() throws {
        // XCTest 的失败中止不能保证执行测试方法中的 Swift defer。
        // 每个用例都必须恢复方向，避免一项横屏失败污染后续播放 / Dock 检查。
        XCUIDevice.shared.orientation = .portrait
    }

    private func launchSmokeApp(with arguments: String...) {
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN",
        ] + arguments
        app.launch()
    }

    func testPlaybackSettingsAlwaysExposeMusicHaptics() throws {
        launchSmokeApp(with: "-auralis-ui-smoke")

        let library = app.buttons["音乐库"].firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 15), "iOS AppShell did not expose the library entry point")
        library.tap()

        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "LibraryView did not expose its settings entry point")
        settings.tap()

        let playback = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "播放与音质")).firstMatch
        XCTAssertTrue(playback.waitForExistence(timeout: 10), "SettingsView is not the AppShell settings view used by the app")
        playback.tap()

        let section = app.staticTexts["音乐震动反馈"].firstMatch
        XCTAssertTrue(section.waitForExistence(timeout: 10), "Music Haptics section is missing from the playback settings page")

        // The stable identifier must resolve when the test device exposes a
        // Core Haptics switch.  On unsupported hardware the section remains
        // discoverable and the support row is the fallback proof instead.
        let toggle = app.switches["auralis.settings.musicHaptics"].firstMatch
        if toggle.waitForExistence(timeout: 3) {
            XCTAssertTrue(toggle.exists)
        } else {
            XCTAssertTrue(
                app.staticTexts["设备支持 Core Haptics"].waitForExistence(timeout: 5),
                "Unsupported hardware must show the support fallback instead of hiding the feature"
            )
        }

#if DEBUG
        let diagnostics = app.buttons["Music Haptics 调试诊断"].firstMatch
        for _ in 0..<8 {
            if diagnostics.exists && diagnostics.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5), "DEBUG diagnostics must be reachable even without haptic hardware")
        diagnostics.tap()
        XCTAssertTrue(app.staticTexts["Build provenance"].waitForExistence(timeout: 5))
        let commit = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".*[0-9a-fA-F]{8,}.*")).firstMatch
        XCTAssertTrue(commit.waitForExistence(timeout: 5), "Build provenance must expose a generated commit SHA value")
#endif
    }

    func testNowPlayingExposesMusicHapticsToggle() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing")

        // iOS Now Playing no longer has the old top segmented "正在播放" label;
        // the stable more-actions identifier proves the full player is on screen.
        let more = app.buttons["auralis.nowPlaying.moreActions"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15), "Now Playing sheet did not open from the deterministic smoke-test route")
        more.tap()

        // SwiftUI renders a Menu Toggle as a menu control rather than an
        // XCUIElementTypeSwitch on some iOS versions.  The stable identifier
        // is the contract; keep the query type-agnostic across those renderers.
        let hapticsToggle = app.descendants(matching: .any)["auralis.nowPlaying.musicHaptics"].firstMatch
        XCTAssertTrue(
            hapticsToggle.waitForExistence(timeout: 10),
            "Now Playing must expose Music Haptics as a direct single-level toggle"
        )

        // The playback page intentionally no longer exposes the old
        // inherit/enabled/disabled submenu.  Keep this assertion aligned with
        // the product contract so a future UI change cannot silently restore
        // the two-step interaction.
        XCTAssertFalse(
            app.buttons["跟随全局设置"].waitForExistence(timeout: 1),
            "The old Music Haptics submenu must not be restored"
        )
    }

    func testNowPlayingMoreMenuActionFiresOnFirstTap() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing")

        let more = app.buttons["auralis.nowPlaying.moreActions"].firstMatch
        XCTAssertTrue(
            more.waitForExistence(timeout: 15),
            "Now Playing sheet did not open from the deterministic smoke-test route"
        )
        more.tap()

        // This regression used to require reopening/tapping the system Menu
        // several times.  One menu-item tap must be sufficient to fire the
        // action and present the nested information sheet.
        let trackInfo = app.buttons["歌曲信息"].firstMatch
        XCTAssertTrue(trackInfo.waitForExistence(timeout: 10), "Track information menu action is missing")
        trackInfo.tap()

        let title = app.navigationBars["歌曲信息"].firstMatch
        let basicInfo = app.staticTexts["基本信息"].firstMatch
        XCTAssertTrue(
            title.waitForExistence(timeout: 4) || basicInfo.waitForExistence(timeout: 4),
            "A single tap on a Now Playing system Menu item must execute its action"
        )
    }

    func testNowPlayingTransportAndBottomTogglesAreInteractive() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing")

        let trackIdentity = app.descendants(matching: .any)["auralis.nowPlaying.trackIdentity"].firstMatch
        XCTAssertTrue(trackIdentity.waitForExistence(timeout: 15), "Now Playing track identity is missing")
        XCTAssertTrue(trackIdentity.label.contains("Now Playing Smoke A"))

        let playMode = app.buttons["auralis.nowPlaying.playMode"].firstMatch
        XCTAssertTrue(playMode.waitForExistence(timeout: 10), "Playback mode button is missing")
        XCTAssertTrue(
            playMode.label.contains("列表"),
            "Smoke fixture must always start in deterministic list order"
        )

        let next = app.buttons["auralis.nowPlaying.next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10), "Next button is missing")
        XCTAssertTrue(next.isEnabled, "Next button must be enabled for a three-track queue")
        next.tap()
        waitForLabelContaining(
            "Now Playing Smoke B",
            element: trackIdentity,
            message: "A single tap on Next must advance to the next queue item"
        )

        // Previous restarts the current song after three seconds. Stop playback and
        // seek to the beginning so this assertion specifically checks queue navigation.
        let playPause = app.buttons["auralis.nowPlaying.playPause"].firstMatch
        waitForLabelContaining("暂停", element: playPause, message: "Next must finish starting the local audio before Pause is tapped")
        playPause.tap()
        waitForLabelContaining("播放", element: playPause, message: "Playback must finish pausing before seeking")
        let progress = app.descendants(matching: .any)["播放进度"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        progress.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: progress.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5)))
        let seekFinished = waitUntil(timeout: 5) {
            ((progress.value as? String) ?? "").hasPrefix("0:01 /")
        }
        XCTAssertTrue(seekFinished, "Seek must finish within the first three seconds before Previous is tapped")

        let previous = app.buttons["auralis.nowPlaying.previous"].firstMatch
        XCTAssertTrue(previous.waitForExistence(timeout: 5), "Previous button is missing")
        previous.tap()
        waitForLabelContaining(
            "Now Playing Smoke A",
            element: trackIdentity,
            message: "Previous must return to the prior queue item when playback position is at the start"
        )

        let lyrics = app.buttons["auralis.nowPlaying.lyrics"].firstMatch
        XCTAssertTrue(lyrics.waitForExistence(timeout: 5), "Lyrics button is missing")
        lyrics.tap()
        waitForValue("已打开", element: lyrics, message: "Lyrics must enter lyrics mode on first tap")
        lyrics.tap()
        waitForValue("未打开", element: lyrics, message: "Lyrics must return to artwork mode on second tap")

        let queue = app.buttons["auralis.nowPlaying.queue"].firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 5), "Queue button is missing")
        queue.tap()
        waitForValue("已打开", element: queue, message: "Queue must enter queue mode on first tap")
        queue.tap()
        waitForValue("未打开", element: queue, message: "Queue must return to artwork mode on second tap")

        let pager = app.scrollViews["auralis.nowPlaying.pages"].firstMatch
        pager.swipeLeft(velocity: .slow)
        waitForValue("已打开", element: queue, message: "A native left swipe must select the queue")
        pager.swipeRight(velocity: .slow)
        waitForValue("未打开", element: queue, message: "A native right swipe must return to the player")
    }

    func testAssistantSessionSheetSurvivesColdBootstrap() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-assistant")

        let assistant = app.buttons["AI 助手"].firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 15), "Assistant entry point is missing")
        assistant.tap()

        let sessions = app.buttons["会话列表"].firstMatch
        XCTAssertTrue(sessions.waitForExistence(timeout: 10), "Assistant did not expose the session button")
        sessions.tap()

        let title = app.staticTexts["会话"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "Session sheet did not present")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(title.exists, "Session sheet must survive delayed launch bootstrap")
    }

    func testLyricsManualScrollDoesNotSnapBackDuringPlayback() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics", "-auralis-ui-smoke-lyrics-scroll")
        let playPause = app.buttons["auralis.nowPlaying.playPause"].firstMatch
        XCTAssertTrue(playPause.waitForExistence(timeout: 15))
        waitForLabelContaining("播放", element: playPause, timeout: 15, message: "The smoke player must be ready before its first Play tap")
        playPause.tap()
        waitForLabelContaining("暂停", element: playPause, timeout: 15, message: "The local smoke audio must be playing")
        app.buttons["auralis.nowPlaying.lyrics"].firstMatch.tap()

        let scroll = app.scrollViews["auralis.nowPlaying.lyricsScroll"].firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        scroll.swipeUp(velocity: .slow)
        // 应用在真实浏览窗口内记录原生滚动偏移及歌词推进；AX 查询再慢也不会
        // 将合法的五秒后恢复跟随误判为回跳，或查找已被播放进度越过的固定行。
        let result = waitUntil(timeout: 30) {
            ((scroll.value as? String) ?? "").hasPrefix("passed:")
        }
        XCTAssertTrue(result, "Playback must advance while the manual viewport stays within 3pt; actual sample: \(String(describing: scroll.value))")
        let evidence = XCTAttachment(string: String(describing: scroll.value))
        evidence.name = "Native lyrics viewport and playback sample"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testLyricsChromeCollapsesAndExpandsBeforeFingerLifts() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics", "-auralis-ui-smoke-lyrics-chrome-immediate")
        let button = app.buttons["auralis.nowPlaying.lyrics"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        button.tap()
        let scroll = app.scrollViews["auralis.nowPlaying.lyricsScroll"].firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        let frame = scroll.frame
        // 用顶部的一小段区域，确保控件展开后坐标仍然位于歌词内。
        let gestureHeight = min(frame.height, 200)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let upper = origin.withOffset(CGVector(dx: frame.midX, dy: frame.minY + gestureHeight * 0.15))
        let lower = origin.withOffset(CGVector(dx: frame.midX, dy: frame.minY + gestureHeight * 0.9))
        // 首先下滑恢复可能已经被原有 5 秒无操作计时器收起的控件。
        // 保持手指按住，要求真实视口在拖动阶段已经扩大和缩小。
        upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.8)
        lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.8)
        upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.8)

        guard scroll.exists else {
            XCTFail("Pulling lyrics down must keep the player open; hierarchy: \(app.debugDescription)")
            return
        }
        let chromeResized = waitUntil(timeout: 15) {
            (scroll.value as? String) == "passed:hide-and-show-during-drag"
        }
        XCTAssertTrue(chromeResized,
                      "Chrome must resize the lyrics viewport before finger lift; actual: \(String(describing: scroll.value))")
        print("Native lyrics Chrome timing: \(String(describing: scroll.value))")
        let evidence = XCTAttachment(string: String(describing: scroll.value))
        evidence.name = "Lyrics controls change layout during the native drag"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testLyricsFasterFlickHasMoreNativeCoastingDistance() throws {
        func coast(velocity: XCUIGestureVelocity) throws -> (distance: Double, speed: Double) {
            app.terminate()
            launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics", "-auralis-ui-smoke-lyrics-momentum")
            let button = app.buttons["auralis.nowPlaying.lyrics"].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 15))
            button.tap()
            let scroll = app.scrollViews["auralis.nowPlaying.lyricsScroll"].firstMatch
            XCTAssertTrue(scroll.waitForExistence(timeout: 10))
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
            let coasted = waitUntil(timeout: 20) {
                ((scroll.value as? String) ?? "").hasPrefix("coast:")
            }
            XCTAssertTrue(coasted, "A flick must coast natively; actual: \(String(describing: scroll.value))")
            let value = try XCTUnwrap(scroll.value as? String)
            let sample = value.split(separator: ":").dropFirst()
            let distance = try XCTUnwrap(sample.first.flatMap { Double($0) })
            let speed = try XCTUnwrap(sample.dropFirst().first.flatMap { Double($0) })
            return (distance, speed)
        }
        let slowVelocity = XCUIGestureVelocity(rawValue: 250)
        let fastVelocity = XCUIGestureVelocity(rawValue: 2_400)
        var slow = try coast(velocity: slowVelocity)
        var fast = try coast(velocity: fastVelocity)
        // The simulator can coalesce touch events under load. Repeat only when the
        // requested gestures did not produce meaningfully different release speeds.
        if fast.speed <= slow.speed * 1.5 {
            slow = try coast(velocity: slowVelocity)
            fast = try coast(velocity: fastVelocity)
        }
        let sample = "slow=\(slow.distance)pt at \(slow.speed), fast=\(fast.distance)pt at \(fast.speed)"
        XCTAssertGreaterThan(fast.speed, slow.speed * 1.5, "Simulator did not produce distinct release speeds: \(sample)")
        XCTAssertGreaterThan(fast.distance, slow.distance + 30, "Native coasting must depend on flick velocity: \(sample)")
        print("Native lyrics coasting: \(sample)")
        let evidence = XCTAttachment(string: "Native lyrics coasting: \(sample)")
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testLyricsButtonProducesIntermediateHorizontalPageOffsets() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics", "-auralis-ui-smoke-page-motion")
        let button = app.buttons["auralis.nowPlaying.lyrics"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        let pager = app.scrollViews["auralis.nowPlaying.pages"].firstMatch
        print("Portrait pager before the lyrics command: \(String(describing: pager.value))")
        button.tap()
        XCTAssertTrue(pager.waitForExistence(timeout: 10))
        let animated = waitUntil(timeout: 15) {
            (pager.value as? String) == "animated-horizontal-offset"
        }
        XCTAssertTrue(animated, "The button must animate real horizontal geometry, not only update its selected state; actual: \(String(describing: pager.value))")
    }

    func testLandscapeArtworkIsLargerAndRetainsEdgeClearance() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics", "-auralis-ui-smoke-page-motion")
        let playPause = app.buttons["auralis.nowPlaying.playPause"].firstMatch
        XCTAssertTrue(playPause.waitForExistence(timeout: 15))
        waitForLabelContaining("播放", element: playPause, timeout: 15, message: "The smoke player must be ready before its first Play tap")
        playPause.tap()
        waitForLabelContaining("暂停", element: playPause, timeout: 15, message: "Artwork must use the active playback size")
        XCUIDevice.shared.orientation = .landscapeLeft

        let artwork = app.descendants(matching: .any)["auralis.nowPlaying.landscapeArtwork"].firstMatch
        XCTAssertTrue(artwork.waitForExistence(timeout: 10))
        let screen = app.frame
        XCTAssertGreaterThan(artwork.frame.height, screen.height * 0.78, "The landscape cover must grow beyond the previous height allocation")
        XCTAssertGreaterThanOrEqual(artwork.frame.minX - screen.minX, 16)
        XCTAssertGreaterThanOrEqual(artwork.frame.minY - screen.minY, 16)
        XCTAssertGreaterThanOrEqual(screen.maxY - artwork.frame.maxY, 16)

        let pager = app.scrollViews["auralis.nowPlaying.pages"].firstMatch
        print("Landscape pager before the lyrics command: \(String(describing: pager.value))")
        app.buttons["auralis.nowPlaying.lyrics"].firstMatch.tap()
        XCTAssertTrue(app.scrollViews["auralis.nowPlaying.lyricsScroll"].firstMatch.waitForExistence(timeout: 5))
        let motion = waitUntil(timeout: 15) {
            (pager.value as? String) == "animated-horizontal-offset"
        }
        XCTAssertTrue(motion,
                      "Landscape must animate within the right column; actual: \(String(describing: pager.value))")
        XCTAssertTrue(artwork.exists, "The enlarged cover must remain beside landscape lyrics")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Landscape artwork and lyrics"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testHomeCollapsedDockDoesNotHitExpandedPlayerRegion() throws {
        assertCollapsedDockHitTesting(with: "-auralis-ui-smoke-dock-home")
    }

    func testPlayerBackdropHasNoInsetSeamsOrNeighbourShadow() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-now-playing", "-auralis-ui-smoke-lyrics",
                       "-auralis-ui-smoke-player-edges")
        let playPause = app.buttons["auralis.nowPlaying.playPause"].firstMatch
        XCTAssertTrue(playPause.waitForExistence(timeout: 15))
        playPause.tap()
        waitForLabelContaining("暂停", element: playPause, message: "Render the full playing artwork and shadow")

        let pager = app.scrollViews["auralis.nowPlaying.pages"].firstMatch
        XCTAssertTrue(pager.exists)
        XCTAssertEqual(pager.frame.minX, app.frame.minX, accuracy: 1)
        XCTAssertEqual(pager.frame.maxX, app.frame.maxX, accuracy: 1,
                       "Only the drawing viewport expands to the window edges")
        let artwork = app.descendants(matching: .any)["auralis.nowPlaying.artwork"].firstMatch
        XCTAssertTrue(artwork.exists)
        XCTAssertEqual(artwork.frame.midX, app.frame.midX, accuracy: 1)
        XCTAssertEqual(artwork.frame.width, min(350, (app.frame.width - 40) * 0.84), accuracy: 1.5,
                       "The cover must keep its original size, despite the wider drawing surface")
        let artworkShot = app.screenshot()
        let coverAttachment = XCTAttachment(screenshot: artworkShot)
        coverAttachment.name = "Player backdrop — artwork"
        coverAttachment.lifetime = .keepAlways
        add(coverAttachment)
        try assertNoInsetSeams(in: artworkShot.image, windowWidth: app.frame.width, name: "artwork")

        app.buttons["auralis.nowPlaying.lyrics"].firstMatch.tap()
        let immersive = waitUntil(timeout: 10) { !playPause.exists }
        XCTAssertTrue(immersive, "Lyrics mode must hide the player controls")
        let lyricsShot = app.screenshot()
        let lyricsAttachment = XCTAttachment(screenshot: lyricsShot)
        lyricsAttachment.name = "Player backdrop — lyrics"
        lyricsAttachment.lifetime = .keepAlways
        add(lyricsAttachment)
        try assertNoInsetSeams(in: lyricsShot.image, windowWidth: app.frame.width, name: "lyrics")
    }

    /// Scan the former 20pt + 12pt clipping boundaries in actual rendered pixels.
    /// Smooth gradients/shadows have small neighbouring-pixel deltas; an inset
    /// rectangular clip or an offscreen artwork page produces a sharp step.
    private func assertNoInsetSeams(in image: UIImage, windowWidth: CGFloat, name: String) throws {
        let source = try XCTUnwrap(image.cgImage)
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scale = CGFloat(width) / windowWidth
        for boundary in [CGFloat(32), windowWidth - 32] {
            let center = Int((boundary * scale).rounded())
            let radius = max(2, Int(scale.rounded()))
            var rowJumps: [Int] = []
            for y in stride(from: height / 5, to: height * 7 / 10, by: max(1, height / 160)) {
                var jump = 0
                for x in max(1, center - radius)...min(width - 1, center + radius) {
                    for channel in 0..<3 {
                        jump = max(jump, abs(Int(pixels[(y * width + x) * 4 + channel])
                            - Int(pixels[(y * width + x - 1) * 4 + channel])))
                    }
                }
                rowJumps.append(jump)
            }
            rowJumps.sort()
            let percentile90 = rowJumps[rowJumps.count * 9 / 10]
            print("Player backdrop \(name), edge \(boundary)pt: pixel jump p90=\(percentile90)")
            XCTAssertLessThanOrEqual(percentile90, 6, "\(name) has a visible inset edge at \(boundary)pt")
        }
    }

    func testHomeShelvesUseFullViewportWidthAfterRotation() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-dock-clearance-home")

        let feed = app.scrollViews["auralis.home.feed"].firstMatch
        let shelf = app.scrollViews["auralis.home.shelf.random"].firstMatch
        let title = app.staticTexts["auralis.home.title"].firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 15))
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        XCTAssertTrue(title.exists)

        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let landscape = orientation == .landscapeLeft
            let settled = NSPredicate { _, _ in
                landscape == (self.app.frame.width > self.app.frame.height)
                    && abs(shelf.frame.width - feed.frame.width) < 1
            }
            expectation(for: settled, evaluatedWith: app)
            waitForExpectations(timeout: 10)

            XCTAssertEqual(shelf.frame.minX, feed.frame.minX, accuracy: 1,
                           "The shelf must not clip at the inner content margin")
            XCTAssertEqual(shelf.frame.maxX, feed.frame.maxX, accuracy: 1)
            let firstCard = shelf.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@", "auralis.home.card.random."
            )).firstMatch
            XCTAssertTrue(firstCard.exists)
            // Landscape includes the device's horizontal safe area. Keep the
            // viewport full-width while aligning its content with the title.
            XCTAssertEqual(firstCard.frame.minX, title.frame.minX, accuracy: 1,
                           "Cards and title must share the same safe-area-aware inset")
            XCTAssertGreaterThanOrEqual(firstCard.frame.minX - shelf.frame.minX, 19)
            if !landscape {
                XCTAssertEqual(firstCard.frame.minX - shelf.frame.minX, 20, accuracy: 1)
            }
            XCTAssertEqual(firstCard.frame.width, 140, accuracy: 1,
                           "Wider windows must reveal more cards without stretching them")

            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = landscape ? "Home full-width landscape" : "Home full-width portrait"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    func testLibraryCollapsedDockDoesNotHitExpandedPlayerRegion() throws {
        assertCollapsedDockHitTesting(with: "-auralis-ui-smoke-dock-library")
    }

    func testHomeCompactDockLeavesLibrarySummaryAboveDock() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-dock-clearance-home")

        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 15), "Home must expose its real ScrollView")
        scrollToBottom(scrollView)

        assertBottomContentIsAboveDock(
            contentIdentifier: "auralis.home.librarySummary",
            dockIdentifier: "auralis.dock.compactPlayer",
            description: "Home library summary must remain above the compact Dock player"
        )
    }

    func testLibraryCompactDockLeavesLastTrackAboveDock() throws {
        launchSmokeApp(with: "-auralis-ui-smoke-dock-clearance-library")

        let tracksScope = app.buttons["歌曲"].firstMatch
        XCTAssertTrue(tracksScope.waitForExistence(timeout: 15), "Library must expose the songs scope")
        tracksScope.tap()

        // Identify the actual List rather than relying on its UIKit element
        // classification, which differs across supported simulator runtimes.
        let collectionView = app.descendants(matching: .any)["auralis.library.tracks"].firstMatch
        XCTAssertTrue(collectionView.waitForExistence(timeout: 15), "Library songs must expose a scrollable collection")
        scrollToBottom(collectionView)

        // Query the row button rather than its inner text so the frame covers
        // the full tappable cell, not only the title glyphs.
        let lastTrack = app.buttons["auralis.library.track.dock-clearance-track-36"].firstMatch
        XCTAssertTrue(lastTrack.waitForExistence(timeout: 10), "The deterministic last library track cell must be visible")

        assertBottomContentIsAboveDock(
            content: lastTrack,
            dockIdentifier: "auralis.dock.compactPlayer",
            description: "The last library track must remain above the compact Dock player"
        )
    }

    /// 主动轮询元素的即时状态。
    ///
    /// 这里刻意不用 `XCTNSPredicateExpectation`：它只在被观察对象发出 KVO 变更时
    /// 重新求值，而 `XCUIElement` 的 `label` / `value` 并不是 KVO 属性。查询本身
    /// 又要几百毫秒，runner 一忙就会一路等到超时——失败信息里打印出来的目标值
    /// 往往早就已经对了（例如 "actual label: 暂停"）。
    ///
    /// 这些断言真正关心的是「应用最终有没有进入该状态」，所以直接按间隔重读。
    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return condition()
    }

    private func waitForLabelContaining(_ expected: String, element: XCUIElement, timeout: TimeInterval = 5, message: String) {
        let matched = waitUntil(timeout: timeout) { element.label.contains(expected) }
        XCTAssertTrue(
            matched,
            matched ? message : "\(message); actual label: \(element.label)"
        )
    }

    private func waitForValue(_ expected: String, element: XCUIElement, message: String) {
        let matched = waitUntil(timeout: 5) { (element.value as? String) == expected }
        XCTAssertTrue(
            matched,
            matched ? message : "\(message); actual value: \(String(describing: element.value))"
        )
    }


    private func assertCollapsedDockHitTesting(with smokeArgument: String) {
        launchSmokeApp(with: smokeArgument)

        let compactPlayer = app.descendants(matching: .any)["auralis.dock.compactPlayer"].firstMatch
        XCTAssertTrue(
            compactPlayer.waitForExistence(timeout: 15),
            "Collapsed Dock must expose the real compact player interaction element"
        )

        // On the iPhone target the expanded player center is about 98pt above
        // the bottom edge (126pt container, 28pt player center). This coordinate
        // is intentionally outside the 62pt terminal Dock.
        let nowPlayingIdentity = app.descendants(matching: .any)["auralis.nowPlaying.trackIdentity"].firstMatch

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88)).tap()
        XCTAssertFalse(
            nowPlayingIdentity.waitForExistence(timeout: 1),
            "The old expanded player region must not open Now Playing after collapse"
        )

        compactPlayer.tap()
        XCTAssertTrue(
            nowPlayingIdentity.waitForExistence(timeout: 10),
            "The real compact player capsule must still open Now Playing"
        )
    }

    private func scrollToBottom(_ container: XCUIElement) {
        for _ in 0..<10 {
            container.swipeUp()
        }
    }

    private func assertBottomContentIsAboveDock(
        contentIdentifier: String,
        dockIdentifier: String,
        description: String
    ) {
        let content = app.descendants(matching: .any)[contentIdentifier].firstMatch
        XCTAssertTrue(content.waitForExistence(timeout: 10), "Missing \(contentIdentifier)")
        assertBottomContentIsAboveDock(content: content, dockIdentifier: dockIdentifier, description: description)
    }

    private func assertBottomContentIsAboveDock(
        content: XCUIElement,
        dockIdentifier: String,
        description: String
    ) {
        let dock = app.descendants(matching: .any)[dockIdentifier].firstMatch
        XCTAssertTrue(dock.waitForExistence(timeout: 10), "Missing \(dockIdentifier)")
        XCTAssertFalse(content.frame.isEmpty, "\(description): content frame must be measurable")
        XCTAssertFalse(dock.frame.isEmpty, "\(description): Dock frame must be measurable")
        XCTAssertLessThanOrEqual(
            content.frame.maxY,
            dock.frame.minY + 1,
            description
        )
    }
}
