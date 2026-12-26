import XCTest
import UIKit

// Launch the isolated synthetic account with all state-driven tests disabled.
// Drive the actual article card, source sheet, art gallery and chapter controls.
@MainActor final class RouteGestures: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.dual20261225")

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

    private func text(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func waitFor(_ expectation: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(6)
        repeat {
            if expectation() { return true }
            Thread.sleep(forTimeInterval: 0.12)
        } while Date() < until
        return false
    }

    private func open(_ mode: String, title: String) {
        continueAfterFailure = false
        app.launchArguments = ["-RouteRun", UUID().uuidString, "-RouteScenario", mode,
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let post = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        verify(post.waitForExistence(timeout: 65), "Missing synthetic Home card")
        post.tap()
        verify(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.waitForExistence(timeout: 40), "Wrong reader")
        let aggregate = element("push.read.allSources")
        verify(aggregate.waitForExistence(timeout: 8), "Missing reader source summary")
        verify(aggregate.label.contains("3"), "Expected three referenced originals")
    }

    // The keyboard/composer can overlap an element that exists in the tree.
    // Keep the actual press inside the exposed reader, not under its controls.
    private func pressVisible(_ id: String) {
        let target = element(id)
        let frame = app.frame
        for _ in 0..<5 {
            if target.exists {
                let rect = target.frame
                let point = CGPoint(x: rect.midX, y: rect.midY)
                if !rect.isEmpty && frame.contains(point) && point.y > frame.minY + 85 && point.y < frame.maxY - 130 {
                    // A covered SwiftUI parent can confuse accessibility hit testing.
                    // Tap the actual screen point and assert the resulting UI.
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: point.x - frame.minX, dy: point.y - frame.minY)).tap()
                    return
                }
            }
            let towardBottom = !target.exists || target.frame.midY > frame.midY
            let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.36))
            let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.61))
            let start = towardBottom ? bottom : top
            start.press(forDuration: 0.08, thenDragTo: towardBottom ? top : bottom,
                        withVelocity: .slow, thenHoldForDuration: 0.35)
        }
        verify(false, "Unreachable reader control: " + id)
    }

    private func sources(_ id: String, count: Int, screenshot: String) {
        pressVisible(id)
        let done = button("push-sheet-done", "完成")
        verify(done.waitForExistence(timeout: 8), "Source sheet did not appear")
        let labels = ["色块故事图册","纸上游戏笔记","轮流创作手记"]
        for n in 0..<count {
            let source = element("push.read.source." + String(n))
            verify(source.waitForExistence(timeout: 3) && source.label.contains(labels[n]), "Missing or wrong source " + String(n))
        }
        verify(!element("push.read.source." + String(count)).exists, "Unrelated or duplicate source")
        shot(screenshot)
        done.tap()
        verify(waitFor { !done.exists }, "Could not dismiss sources")
    }

    func testU1() {
        defer { app.terminate() }
        open("touchU1", title:"用色块拼一列小火车")
        verify(text("红纸放左边，蓝纸放右边。").waitForExistence(timeout: 5), "First action missing")
        shot("u1-reader")
        sources("push.read.allSources", count: 3, screenshot: "u1-all")
        sources("push.read.cite.step1", count: 2, screenshot: "u1-sources")
        pressVisible("push.read.art.red")
        let counter = element("imageCounter")
        func shows(_ number: Int, _ label: String) -> Bool {
            let caption = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
            return counter.exists && counter.label == "\(number) / 3" && caption.exists
        }
        verify(waitFor { shows(1, "左边放一张红色卡片") }, "Wrong first illustration or caption")
        let previous = app.buttons["上一张"]
        let next = app.buttons["下一张"]
        verify(previous.exists && previous.isHittable && next.isHittable, "Paging inaccessible")
        previous.tap()
        verify(waitFor { shows(3, "两张卡片下方各放两个圆形车轮") }, "Previous did not wrap to last step")
        next.tap()
        verify(waitFor { shows(1, "左边放一张红色卡片") }, "Next did not wrap to first step")
        next.tap()
        verify(waitFor { shows(2, "蓝色卡片放在红色卡片右边") }, "Second picture is missing or out of order")
        shot("u1-step")
        button("push-sheet-done","完成").tap()
        verify(waitFor { !counter.exists }, "Illustrations did not close")
    }

    func testU2() {
        defer { app.terminate() }
        open("touchU2", title:"两个人怎么一起讲故事")
        let first = text("我先等他讲完，再问小火车要去哪里。")
        let second = text("他想了想，给车站起了一个名字。")
        let chapter = "push.read.chapter.listen"
        verify(first.waitForExistence(timeout: 6) && second.exists, "Chapter did not open expanded")
        shot("u2-reader")
        sources("push.read.cite.idea1", count: 2, screenshot: "u2-sources")
        pressVisible(chapter)
        verify(waitFor { !first.exists && !second.exists }, "Both paragraphs must disappear together")
        verify(element("push.read.chapter.decide").exists, "Collapsing one chapter removed its neighbor")
        shot("u2-collapsed")
        pressVisible(chapter)
        verify(waitFor { first.exists && second.exists && self.element("push.read.cite.idea1").exists },
               "Reopening the chapter lost text or evidence")
        shot("u2-reopened")
    }
}
