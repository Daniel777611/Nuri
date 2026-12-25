import XCTest
import UIKit

// Launch the isolated synthetic account with all state-driven tests disabled.
// These tests use the actual Home carousel, touch-only Back control and Push dock.
@MainActor final class RouteGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.dock1176")

    private func button(_ key: String, _ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", key, label)).firstMatch
    }

    private func shot(_ name: String) {
        let artifact = XCTAttachment(screenshot: app.screenshot())
        artifact.name = name
        artifact.lifetime = .keepAlways
        add(artifact)
    }

    private func verify(_ result: Bool, _ reason: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !result else { return }
        shot("failure-\(line)")
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "failure-\(line)-tree"
        tree.lifetime = .keepAlways
        add(tree)
        XCTFail(reason, file: file, line: line)
    }

    private func runRoute(_ kind: String, mode: String, filter: String, label: String, title: String) {
        continueAfterFailure = false
        app.launchArguments = ["-RouteRun", UUID().uuidString, "-RouteScenario", mode,
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let article = "给小小探险家准备一场寻宝游戏"
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", article)).firstMatch
        verify(first.waitForExistence(timeout: 70), "The Home article did not load")
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@",
                        kind == "nearby" ? "附近亲子活动" : title)).firstMatch
        let bounds = app.frame
        let y = (first.frame.midY - bounds.minY) / bounds.height
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }
        if kind != "article" {
            // The carousel is a free-scrolling strip. Aim for the card's
            // center and correct either way if the previous drag overshot.
            for _ in 0..<4 {
                let offset = card.exists ? (card.frame.midX - bounds.midX) / bounds.width : 0.65
                if abs(offset) < 0.3 && card.isHittable { break }
                let delta = min(0.72, max(-0.72, offset))
                point(0.5 + delta / 2, y).press(forDuration: 0.1, thenDragTo: point(0.5 - delta / 2, y),
                                             withVelocity: .slow, thenHoldForDuration: 0.5)
            }
        }
        verify(card.exists && card.isHittable && bounds.contains(CGPoint(x: card.frame.midX, y: card.frame.midY)),
               "Requested Home card is not on screen")
        shot(kind + "-home")
        card.tap()
        let selected = button("push-filter-" + filter, label)
        if kind != "nearby" {
            let heading = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
            verify(heading.waitForExistence(timeout: 45), "The exact article did not open")
            let position = heading.frame
            shot(kind + "-reader")
            let back = button("push-reader-back", "返回")
            point(position.midX / bounds.width, position.midY / bounds.height).tap()
            verify(back.waitForExistence(timeout: 4), "Touch did not reveal the Back control")
            let rect = back.frame
            verify(bounds.contains(rect) && rect.width >= 40 && rect.height >= 40, "Back is not reachable")
            let exitPoint = point(rect.midX / bounds.width, rect.midY / bounds.height)
            for _ in 0..<3 {
                point(0.024, 0.43).tap()
                Thread.sleep(forTimeInterval: 0.26)
                exitPoint.tap()
                if selected.waitForExistence(timeout: 6) { break }
            }
        }
        verify(selected.waitForExistence(timeout: 35) && selected.isSelected, "Wrong Push category")
        let push = button("nuri-tab-push", "推送")
        verify(push.isSelected && !button("nuri-tab-home", "首页").isSelected, "Left Push instead of staying on it")
        let hit = app.buttons.matching(identifier: "push-today-item-0").firstMatch
        verify(hit.waitForExistence(timeout: 30) && hit.label.contains(title) && hit.isHittable,
               "Corresponding item not visible first in the destination category")
        shot(kind + (kind == "nearby" ? "-events" : "-return"))
    }

    func testDock() {
        continueAfterFailure = false
        app.launchArguments = ["-RouteRun", UUID().uuidString, "-RouteScenario", "touchDock",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let home = button("nuri-tab-home", "首页")
        let chat = button("nuri-tab-chat", "对话")
        let push = button("nuri-tab-push", "推送")
        let community = button("nuri-tab-community", "社区")
        let tabs = [home, chat, push, community]
        let bounds = app.frame
        var original = [CGRect]()
        func check(_ selected: Int, _ image: String) {
            verify(tabs[selected].waitForExistence(timeout: 45), "Dock missing: " + image)
            let frames = tabs.map { $0.frame }
            for (index, item) in tabs.enumerated() {
                let rect = frames[index]
                verify(item.isHittable && item.isSelected == (index == selected),
                       "Incorrect selection or unreachable tab " + image + " at " + String(index))
                verify(rect.minY > bounds.height * 0.75 && bounds.contains(rect) &&
                       rect.height >= 44 && rect.width >= 44 && abs(rect.midY - frames[0].midY) < 1,
                       "Tab outside the bottom bar or too small: " + image)
                if index > 0 {
                    verify(rect.minX >= frames[index - 1].maxX - 0.5, "Overlapping tab buttons")
                }
                if !original.isEmpty {
                    let base = original[index]
                    verify(abs(base.minX - rect.minX) < 0.5 && abs(base.minY - rect.minY) < 0.5 &&
                           abs(base.width - rect.width) < 0.5 && abs(base.height - rect.height) < 0.5,
                           "Tab frame moved: " + image + " at " + String(index))
                }
            }
            if original.isEmpty { original = frames }
            print("DOCK-FRAMES", image, frames)
            shot(image)
        }
        verify(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "给小小探险家"))
            .firstMatch.waitForExistence(timeout: 70), "Home not ready")
        check(0, "dock-home")
        push.tap()
        verify(button("push-filter-all", "全部").waitForExistence(timeout: 35), "Push not ready")
        check(2, "dock-push")
        community.tap()
        let questions = button("alpha0-community-dot-questions", "漂流瓶")
        let friends = button("alpha0-community-dot-friends", "育儿好友")
        verify(questions.waitForExistence(timeout: 35) && questions.isSelected, "Questions page missing")
        verify(friends.isHittable && friends.frame.maxY < community.frame.minY, "Pager overlaps the dock")
        check(3, "dock-questions")
        friends.tap()
        verify(friends.isSelected && !questions.isSelected, "Friends page not selected")
        check(3, "dock-friends")
        chat.tap()
        let back = button("main-chat-back", "返回")
        verify(back.waitForExistence(timeout: 35) && !home.exists && !push.exists && !community.exists,
               "The dock must stay out of the conversation")
        verify(app.textViews.firstMatch.waitForExistence(timeout: 25), "Chat input missing")
        shot("dock-chat")
        back.tap()
        verify(questions.waitForExistence(timeout: 35), "Did not return to Community")
        check(3, "dock-back")
        home.tap()
        check(0, "dock-end")
    }

    func testArticle() {
        runRoute("article", mode: "touch", filter: "articles", label: "图文", title: "给小小探险家准备一场寻宝游戏")
    }
    func testVideo() {
        runRoute("video", mode: "touchVideo", filter: "videos", label: "视频", title: "小兔子的一天")
    }
    func testNearby() {
        runRoute("nearby", mode: "touchNearby", filter: "events", label: "活动", title: "亲子故事会")
    }
}
