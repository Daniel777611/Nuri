import XCTest
import UIKit

// Launch the isolated synthetic account with all state-driven tests disabled.
// Drive the main dock, all five categories and local details.
@MainActor final class RouteGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.picks1185")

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
    }
}
