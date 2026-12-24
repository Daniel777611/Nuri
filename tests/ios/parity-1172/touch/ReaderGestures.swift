import XCTest
import UIKit

// Standalone XCUITest runner. Its only target is the installed offline QA app.
@MainActor final class ReaderGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.reader1172")

    private var back: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                        "push-reader-back", "返回")).firstMatch
    }

    private func shot(_ name: String, tree: Bool = false) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
        if tree {
            let text = XCTAttachment(string: app.debugDescription)
            text.name = name + "-accessibility"
            text.lifetime = .keepAlways
            add(text)
        }
    }

    private func verify(_ condition: Bool, _ problem: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !condition else { return }
        shot("failure-\(line)", tree: true)
        XCTFail(problem, file: file, line: line)
    }

    private func check(_ scenario: String) {
        continueAfterFailure = false
        app.launchArguments = [
            "-ReaderRun", UUID().uuidString, "-ReaderScenario", scenario, "-VerifyReaderExit",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launch()
        defer { app.terminate() }

        let date = app.staticTexts.matching(NSPredicate(format:
            "identifier == %@ OR label CONTAINS %@", "push-article-date", "2026年12月")).firstMatch
        let listen = app.buttons.matching(NSPredicate(format:
            "identifier == %@ OR label == %@", "push-article-listen", "听全文")).firstMatch
        let title = app.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH %@", scenario == "U1" ? "关掉动画片" : "A practical method")).firstMatch

        verify(title.waitForExistence(timeout: 25), "Fixture article did not open")
        verify(date.exists && date.label.contains("2026年12月") && date.label.contains(":"),
               "Article timestamp missing or wrong")
        verify(listen.exists, "Listen control missing")
        let dateFrame = date.frame, listenFrame = listen.frame, titleFrame = title.frame
        verify(dateFrame.minY > 0 && dateFrame.maxX <= listenFrame.minX &&
               abs(dateFrame.midY - listenFrame.midY) <= 6 && titleFrame.minY >= dateFrame.maxY,
               "Date and Listen must share a row above the article")
        verify(!back.exists, "Back is visible without a reader touch")
        shot(scenario + "-01-idle", tree: true)

        let bounds = app.frame
        let heading = app.coordinate(withNormalizedOffset: CGVector(
            dx: (titleFrame.midX - bounds.minX) / bounds.width,
            dy: (titleFrame.midY - bounds.minY) / bounds.height))
        heading.tap()
        verify(back.exists || back.waitForExistence(timeout: 1), "Tap did not reveal Back")
        shot(scenario + "-02-tap")
        Thread.sleep(forTimeInterval: 3.1)
        verify(!back.exists, "Back did not disappear after the tap")
        shot(scenario + "-03-idle-again")

        // This is a single synthesized long press, not a call to the SwiftUI observer.
        // Its end is synchronous. The screenshot records the state immediately after release.
        heading.press(forDuration: 2.55)
        verify(back.exists, "Back missing immediately after a long press")
        let exitFrame = back.frame
        verify(exitFrame.width >= 40 && exitFrame.height >= 40 && bounds.contains(exitFrame),
               "Back target too small or clipped")
        let exitPoint = app.coordinate(withNormalizedOffset: .init(
            dx: (exitFrame.midX - bounds.minX) / bounds.width,
            dy: (exitFrame.midY - bounds.minY) / bounds.height))
        shot(scenario + "-04-long-press-released")
        Thread.sleep(forTimeInterval: 3.1)
        verify(!back.exists, "Back did not disappear after the long press")

        if scenario == "U2" {
            // A short U1 article may fit entirely on screen. Verify displacement on U2.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.71))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.31))
            start.press(forDuration: 0.12, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.10)
            verify(back.exists, "Drag did not reveal Back")
            shot(scenario + "-05-drag")
            verify(!title.exists || title.frame.midY < titleFrame.midY - 16 || !title.isHittable,
                   "The long article did not scroll")
            Thread.sleep(forTimeInterval: 3.1)
            verify(!back.exists, "Back did not disappear after scrolling")
            shot(scenario + "-06-scroll-idle")
        }

        // The same app may need a second touch after the two-second overlay
        // expires while the test host resolves an element. Retry only when the
        // runner actually spent more than two seconds in a single gesture pair.
        let gutter = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.43))
        let exited = app.staticTexts["qa-reader-exited"].firstMatch
        for attempt in 1...3 {
            let start = ProcessInfo.processInfo.systemUptime
            gutter.tap()
            Thread.sleep(forTimeInterval: 0.26)
            exitPoint.tap()
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if exited.waitForExistence(timeout: 5) { break }
            if elapsed <= 2 || attempt == 3 { break }
            print("Host delayed input by \(elapsed) s. Reveal the controls again.")
        }
        verify(exited.exists && exited.label == "ReaderExit-1",
               "Back did not exit the displayed reader exactly once")
        verify(!back.exists && !title.exists, "Reader remained visible after exit")
        shot(scenario + "-07-exit")
    }

    func testU1() { check("U1") }
    func testU2() { check("U2") }
}

// Run against the same isolated target with fresh P01 and P01Empty fixtures.
@MainActor final class HomeGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.reader1172")

    private func launch(_ scenario: String) {
        continueAfterFailure = false
        precondition(scenario == "P01" || scenario == "P01Empty")
        app.launchArguments = [
            "-ReaderRun", UUID().uuidString, "-ReaderScenario", scenario,
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launch()
        check(button("push-filter-all").waitForExistence(timeout: 50), "P01 did not open")
        check(button("push-saved-toggle").exists, "Missing My Favorites entry")
    }

    private func button(_ id: String) -> XCUIElement {
        app.buttons.matching(identifier: id).firstMatch
    }

    private func cards() -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "push-today-item-"))
    }

    private func topics() -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "push-topic-"))
    }

    private func shot(_ name: String, includeTree: Bool = false) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
        if includeTree {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + "-tree"
            tree.lifetime = .keepAlways
            add(tree)
        }
    }

    private func check(_ ok: Bool, _ failure: String, file: StaticString = #filePath, line: UInt = #line) {
        if !ok {
            shot("P01-failure-\(line)", includeTree: true)
            XCTFail(failure, file: file, line: line)
        }
    }

    private func noRecent() {
        let legacy = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS[c] %@",
            "最近推荐", "最近推薦", "Recently recommended"))
        check(!legacy.firstMatch.exists, "The old recent recommendations block is still exposed")
    }

    private func select(_ key: String) {
        let filter = button("push-filter-" + key)
        // The narrowest phones may clip one end of the horizontal filter bar.
        if !filter.exists || !filter.isHittable {
            for anchor in ["podcasts", "videos", "articles"] {
                let control = button("push-filter-" + anchor)
                if control.exists && control.isHittable {
                    if key == "all" || key == "articles" { control.swipeRight() }
                    else { control.swipeLeft() }
                    break
                }
            }
        }
        check(filter.exists && filter.isHittable, "Cannot select \(key)")
        filter.tap()
        // One layout transition only. The check performs no refresh and no navigation.
        Thread.sleep(forTimeInterval: 0.35)
    }

    private func center(_ card: XCUIElement) -> CGFloat {
        let frame = card.frame
        return frame.midY / app.frame.height
    }

    private func slide(_ index: Int) -> String {
        let before = button("push-today-item-\(index - 1)")
        let next = button("push-today-item-\(index)")
        let y = center(before)
        check(y > 0.1 && y < 0.89, "Carousel not within the viewport")
        let oldX = before.frame.midX
        let from = app.coordinate(withNormalizedOffset: .init(dx: 0.83, dy: y))
        let to = app.coordinate(withNormalizedOffset: .init(dx: 0.10, dy: y))
        from.press(forDuration: 0.12, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.12)
        check(next.exists && next.isHittable, "Swipe did not reveal card \(index)")
        let frame = next.frame
        check(frame.intersection(app.frame).width >= frame.width * 0.60 &&
              (!before.exists || before.frame.midX < oldX - 30 || !before.isHittable),
              "Page \(index) was not brought into view by a horizontal swipe")
        let title = next.label
        check(!title.isEmpty, "Missing article title for card \(index)")
        shot("P01-carousel-\(index)")
        return title
    }

    func testCarouselAndFilters() {
        launch("P01")
        defer { app.terminate() }
        let first = button("push-today-item-0")
        check(first.waitForExistence(timeout: 10) && first.isHittable, "No initial article")
        let article = first.label
        check(!article.isEmpty, "Missing article label")
        check(button("push-today-listen-0").isHittable && button("push-today-bookmark-0").isHittable,
              "Expected visible listen and bookmark buttons")
        check(button("push-topic-0").exists, "No trending articles")
        noRecent()
        shot("P01-home", includeTree: true)
        let podcast = slide(1)
        let video = slide(2)
        check(Set([article, podcast, video]).count == 3, "Three distinct fixture titles required")
        for (key, title) in [("articles", article), ("podcasts", podcast), ("videos", video)] {
            select(key)
            let filtered = cards()
            check(filtered.count == 1 && filtered.firstMatch.label == title && filtered.firstMatch.isHittable,
                  "\(key) did not immediately show its one matching card")
            check(key == "articles" ? topics().count == 3 : topics().count == 0,
                  "Trending articles do not match \(key)")
            noRecent()
            shot("P01-" + key)
        }
        select("events")
        check(cards().count == 0 && topics().count == 0, "Events leaked other formats")
        shot("P01-events")
        select("all")
        check(first.exists && first.isHittable && first.label == article && topics().count == 3,
              "All did not restore the first article and three topics")
        noRecent()
        shot("P01-all-again")
    }

    func testBookmarkSheetsAndTopicNavigation() {
        launch("P01")
        defer { app.terminate() }
        let bookmark = button("push-today-bookmark-0")
        check(bookmark.waitForExistence(timeout: 10) && bookmark.isHittable, "Missing bookmark")
        bookmark.tap()
        let title = app.staticTexts["收藏到"].firstMatch
        check(title.waitForExistence(timeout: 5) && button("confirmSave").exists, "No collection picker")
        shot("P01-bookmark-sheet", includeTree: true)
        // Only dismiss, never tap Done, Create, Listen, or an album.
        let top = title.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
        let bottom = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.96))
        top.press(forDuration: 0.10, thenDragTo: bottom)
        check(bookmark.waitForExistence(timeout: 4) && bookmark.isHittable && !title.exists,
              "Swiping down did not dismiss the collection picker")
        shot("P01-bookmark-dismissed")

        let saved = button("push-saved-toggle")
        saved.tap()
        let shelf = app.staticTexts["我的收藏"].firstMatch
        check(shelf.waitForExistence(timeout: 5), "My Favorites did not open")
        let back = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "返回", "关闭")).firstMatch
        check(back.exists && back.isHittable, "No way back from My Favorites")
        shot("P01-favorites")
        back.tap()
        // The toolbar button and the shelf title both contain "我的收藏".
        // Require the underlying controls to respond and the shelf navigation to be gone.
        check(saved.waitForExistence(timeout: 5) && saved.isHittable && !back.exists &&
              button("push-filter-all").isHittable && !app.buttons["新建合集"].exists, "Did not return to P01")
        let topic = button("push-topic-0")
        if !topic.exists || !topic.isHittable { app.swipeUp(velocity: .slow) }
        check(topic.exists && topic.isHittable, "Trending topic not reachable")
        noRecent()
        let expected = topic.label
        check(!expected.isEmpty, "Empty topic title")
        shot("P01-topic-list")
        topic.tap()
        // The sheet and the covered home card contain the same title.
        let reader = app.otherElements["alpha-push-reader"].firstMatch
        check(reader.waitForExistence(timeout: 10), "Topic did not present a reader")
        let article = reader.descendants(matching: .staticText).matching(NSPredicate(format: "label == %@", expected)).firstMatch
        check(article.waitForExistence(timeout: 8) && !article.frame.isEmpty && app.frame.intersects(article.frame),
              "Topic did not open its own article")
        check(reader.buttons["push-article-listen"].exists, "Article did not load")
        shot("P01-topic-detail", includeTree: true)
    }

    func testEmptyFeed() {
        launch("P01Empty")
        defer { app.terminate() }
        let empty = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@",
            "暂时没有", "暂无", "没有新的", "还没有")).firstMatch
        check(empty.waitForExistence(timeout: 10), "No explicit empty state after loading")
        Thread.sleep(forTimeInterval: 0.6)
        noRecent()
        check(cards().count == 0 && topics().count == 0, "Stale or invented picks/topics on an empty feed")
        let staleActions = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ OR identifier BEGINSWITH %@",
            "push-today-listen-", "push-today-bookmark-"))
        check(staleActions.count == 0, "Card actions leaked into an empty feed")
        shot("P01-empty", includeTree: true)
    }
}
