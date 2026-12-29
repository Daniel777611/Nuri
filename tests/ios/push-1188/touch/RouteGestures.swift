import XCTest
import UIKit

// Launch the isolated synthetic account with all state-driven tests disabled.
// Drive the main dock, all five categories and local details.
@MainActor final class RouteGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.picks1188")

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

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func control(_ id: String) -> XCUIElement {
        let candidate = element(id)
        verify(candidate.waitForExistence(timeout: 55), "Missing control " + id)
        return candidate
    }

    private func reveal(_ id: String) -> XCUIElement {
        let target = element(id)
        for _ in 0..<5 {
            if target.waitForExistence(timeout: 1), target.isHittable { return target }
            let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.74))
            let b = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.41))
            a.press(forDuration: 0.08, thenDragTo: b, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        verify(target.exists && target.isHittable, "Could not reveal " + id)
        return target
    }

    private func closeReaderSheet() {
        let done = control("push-sheet-done")
        done.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: done)
        verify(XCTWaiter.wait(for: [gone], timeout: 8) == .completed, "Reader sheet did not close")
    }

    private func inspectConversation() {
        let card = control("push-today-item-0")
        verify(card.label.contains("咿呀"), "Expected the illustrated conversation")
        card.tap()
        _ = control("push-local-back")
        reveal("push.read.allSources").tap()
        let original = control("push.read.source.0")
        verify(original.isEnabled && original.isHittable, "First original is not reachable")
        shot("conversation-sources")
        closeReaderSheet()
        reveal("push.read.art.ExplainRabbit").tap()
        let position = control("imageCounter")
        verify(position.label.contains("1 / 4"), "Wrong illustration on gallery open")
        shot("conversation-illustration")
        closeReaderSheet()
        control("push-local-back").tap()
        _ = control("push-filter-all")
        verify(control("push-today-item-0").label.contains("咿呀"), "Returning changed the lead")
    }

    func testP01() {
        continueAfterFailure = false
        app.launchArguments = ["-RouteRun", UUID().uuidString, "-RouteScenario", "touchP01",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        control("nuri-tab-push").tap()
        _ = control("push-filter-all")
        _ = control("push-today-item-0")
        shot("all-with-dock")
        for category in ["articles","podcasts","events","videos"] {
            control("push-filter-" + category).tap()
            let card = control("push-today-item-0")
            XCTAssertTrue(card.isHittable)
            if category == "articles" {
                let covers = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "push-public-card-"))
                verify(covers.firstMatch.waitForExistence(timeout: 12), "approved cover missing")
                verify(covers.count == 1, "duplicate or ineligible external card")
                let topic = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "认识颜色")).firstMatch
                verify(topic.waitForExistence(timeout: 6), "approved topic missing")
                Thread.sleep(forTimeInterval: 0.35)
            }
            shot(category + "-with-dock")
            if category == "events" || category == "videos" {
                card.tap()
                _ = control("push-local-back")
                if category == "videos" {
                    control("push-local-play").tap()
                    _ = control("push-local-play")
                }
                shot(category + "-detail")
                control("push-local-back").tap()
                _ = control("push-filter-" + category)
            }
        }
        control("nuri-tab-home").tap()
        XCTAssertTrue(control("nuri-tab-push").exists)
        // Reopen with real asynchronous activity delivery in the synthetic account.
        app.terminate()
        app.launchArguments = ["-RouteRun", UUID().uuidString, "-RouteScenario", "touchMixed",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        control("nuri-tab-push").tap()
        _ = control("push-filter-all")
        let firstEvent = control("push-today-item-3")
        let titles = ["咿呀", "睡前故事", "小风车", "纸偶小剧场", "花园观鸟", "陶土工坊", "星空观察夜", "拍手声"]
        for (index, title) in titles.enumerated() {
            let card = control("push-today-item-\(index)")
            verify(card.label.contains(title), "Unexpected title at \(index): \(card.label)")
        }
        shot("mixed-start")
        let y = control("push-today-item-0").frame.midY / app.frame.height
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: y))
        let finish = app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: y))
        // An offscreen element has no activation point. Scroll it into
        // view before asking XCTest to hit-test the button.
        for _ in 0..<3 {
            start.press(forDuration: 0.10, thenDragTo: finish, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        verify(firstEvent.isHittable, "Activity unreachable in the mixed carousel")
        shot("mixed-scroll")
        control("push-filter-events").tap()
        verify(control("push-today-item-0").label.contains("纸偶小剧场"), "Expected only events")
        shot("mixed-events")
        control("push-filter-all").tap()
        verify(control("push-today-item-0").label.contains("咿呀"), "Lost the first article after switching back")
        shot("mixed-return")
        inspectConversation()

    }
}
