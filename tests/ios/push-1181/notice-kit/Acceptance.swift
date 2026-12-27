import XCTest
import UIKit

@MainActor final class Acceptance: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "com.ordashtech.nuri.qa.notice1181")
    let spring = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let localeArgs = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    var done: XCUIElement { app.buttons["alpha-chat-keyboard-done"].firstMatch }
    var back: XCUIElement { app.buttons["main-chat-back"].firstMatch }
    var close: XCUIElement { app.buttons["notification-exit"].firstMatch }
    var keyboard: XCUIElement { app.keyboards.firstMatch }
    var home: XCUIElement { app.buttons["nuri-tab-home"].firstMatch }
    var editor: XCUIElement {
        let exact = app.textViews["alpha0-chat-input"].firstMatch
        if exact.exists { return exact }
        // Some SwiftUI versions propagate the containing row ID to its child.
        XCTAssertEqual(app.textViews.count, 1)
        return app.textViews.firstMatch
    }

    func text(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
    }

    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func expectHome() {
        XCTAssertTrue(home.waitForExistence(timeout: 55))
        XCTAssertTrue(home.isSelected)
        XCTAssertTrue(home.isHittable)
        XCTAssertFalse(back.exists)
        XCTAssertFalse(close.exists)
    }

    func testCold() { receive(cold: true) }
    func testWarm() { receive(cold: false) }

    func receive(cold: Bool) {
        continueAfterFailure = false
        // Cold establishes notification permission. A background resume must
        // not depend on the permission prompt or the registration callback.
        app.launchArguments = localeArgs + (cold ? ["-fixture-permission"] : [])
        app.launch()
        if spring.alerts.firstMatch.waitForExistence(timeout: 4) {
            let allow = spring.alerts.firstMatch.buttons.matching(
                NSPredicate(format: "label IN %@", ["Allow", "允许", "允許"])).firstMatch
            XCTAssertTrue(allow.waitForExistence(timeout: 3))
            allow.tap()
        }
        expectHome()
        if cold {
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        } else {
            XCUIDevice.shared.press(.home)
            let bg = app.wait(for: .runningBackground, timeout: 4)
                || app.wait(for: .runningBackgroundSuspended, timeout: 4)
            XCTAssertTrue(bg || spring.icons["Nuri Alpha"].waitForExistence(timeout: 6))
        }
        sleep(1)
        print("READY_TO_PUSH")
        let mode = cold ? "Cold" : "Warm"
        let banner = spring.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "NuriQA" + mode)).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 135))
        banner.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 35))
        XCTAssertTrue(text("QA correct notice session").waitForExistence(timeout: 28))
        XCTAssertTrue(back.waitForExistence(timeout: 4))
        XCTAssertTrue(back.isHittable)
        XCTAssertFalse(close.exists)
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertFalse(done.exists)
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.isEnabled)
        shot(mode + "-main")
        print("MAIN_CHAT_CONFIRMED", mode)
        tryComposer(mode)
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 6))
        expectHome()
        shot(mode + "-returned")
        print("RETURNED_HOME", mode)
    }

    func geometry(_ name: String) {
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6), "Simulator software keyboard required")
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "alpha-chat-keyboard-done").count, 1)
        XCTAssertTrue(done.isHittable)
        let field = editor.frame
        let row = done.frame
        let keys = keyboard.frame
        XCTAssertGreaterThanOrEqual(row.height, 43)
        XCTAssertLessThanOrEqual(field.maxY, row.minY + 2)
        XCTAssertLessThanOrEqual(row.maxY, keys.minY + 3)
        print("EDITOR_GEOMETRY", name, field, row, keys)
        shot(name)
        print("QA_KEYBOARD_BOUNDS", app.frame, app.windows.allElementsBoundByIndex.map { $0.frame })
        if keys.minY < app.frame.maxY {
            XCTAssertLessThanOrEqual(keys.minY - row.maxY, 12)
        } else {
            // A hardware keyboard can expose a preview outside the app window.
            XCTAssertLessThanOrEqual(row.maxY, app.frame.maxY)
            print("EXTERNAL_KEYBOARD", name)
        }
    }

    func tryComposer(_ mode: String) {
        editor.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
        editor.typeText("123")
        geometry(mode + "-single")
        let height = editor.frame.height
        XCTAssertEqual(editor.value as? String, "123")
        editor.typeText("\n456\n789")
        geometry(mode + "-multi")
        XCTAssertGreaterThan(editor.frame.height, height)
        let expected = "123\n456\n789"
        XCTAssertEqual(editor.value as? String, expected)
        done.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))
        XCTAssertEqual(editor.value as? String, expected)
        XCTAssertTrue(back.isHittable)
        shot(mode + "-saved-draft")
        print("DRAFT_RETAINED", mode)
    }

    func testNoAI() {
        continueAfterFailure = false
        app.launchArguments = localeArgs + ["-fixture-no-ai"]
        app.launch()
        XCTAssertTrue(text("QA read only detail").waitForExistence(timeout: 16))
        XCTAssertTrue(close.waitForExistence(timeout: 4))
        XCTAssertFalse(back.exists)
        XCTAssertFalse(done.exists)
        XCTAssertFalse(app.textViews.firstMatch.exists)
        XCTAssertFalse(text("QA correct notice session").exists)
        shot("noAI-detail")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 6))
        expectHome()
        print("NO_AI_CONFIRMED")
    }
}
