import XCTest
import UIKit

final class CanvasUITests: XCTestCase {
    override func tearDownWithError() throws {
        // Finish app/process transitions while XCTest automation is still alive.
        // iOS 26.5 can crash SpringBoard when session invalidation races these
        // transitions; the host monitor independently detects any recurrence.
        let app = XCUIApplication()
        if app.state != .notRunning { app.terminate() }
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 5))
        try super.tearDownWithError()
    }

    private func tapSwitch(_ row: XCUIElement) {
        // SwiftUI exposes both the labelled row and its native switch.
        // The row's center is not the switch's tappable control on iPad.
        // A reloaded List may vend a zero-sized descendant while the
        // actual control is being attached. Avoid querying its hit point.
        func renderedSwitch() -> XCUIElement? {
            let nested = row.descendants(matching: .switch).firstMatch
            for control in [nested, row] where control.exists {
                let frame = control.frame
                if !frame.isEmpty, frame.minX.isFinite, frame.minY.isFinite,
                   control.isEnabled, control.isHittable { return control }
            }
            return nil
        }
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in renderedSwitch() != nil }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        guard let control = renderedSwitch() else { return XCTFail("Missing visible switch") }
        control.tap()
    }

    func testStartSlideshowKeepsPhotoIdentityThroughBackForwardAndForeground() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home", "--canvas-ui-navigation"]
        app.launch()
        XCTAssertTrue(app.buttons["choose-albums-empty-state"].waitForExistence(timeout: 5))
        app.buttons["choose-albums-empty-state"].tap()
        for title in ["Landscapes", "Cityscapes"] {
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            app.staticTexts[title].tap()
        }
        app.buttons["Done"].tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let state = app.staticTexts["fixture-player-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        func asset() -> String {
            state.label.split(separator: ";").first(where: { $0.hasPrefix("asset=") }).map { String($0.dropFirst(6)) } ?? "none"
        }
        func waitFor(_ expected: String) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in asset() == expected }, object: nil)], timeout: 8), .completed)
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in asset() != "none" }, object: nil)], timeout: 10), .completed)
        let first = asset()
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        right.press(forDuration: 0.05, thenDragTo: left)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in asset() != first && asset() != "none" }, object: nil)], timeout: 8), .completed)
        let second = asset()
        for _ in 0..<3 {
            left.press(forDuration: 0.05, thenDragTo: right); waitFor(first)
            right.press(forDuration: 0.05, thenDragTo: left); waitFor(second)
        }
        left.press(forDuration: 0.05, thenDragTo: right); waitFor(first)
        XCUIDevice.shared.press(.home); app.activate(); waitFor(first)
        right.press(forDuration: 0.05, thenDragTo: left); waitFor(second)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Same second photo after reverse and foreground"; shot.lifetime = .keepAlways; add(shot)
    }

    func testOptInPlaybackLogRecordsSettledFramesAndSwipeHistory() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home", "--canvas-ui-navigation", "--canvas-ui-playback-audit"]
        app.launch()
        let choose = app.buttons["choose-albums-empty-state"]
        XCTAssertTrue(choose.waitForExistence(timeout: 8)); choose.tap()
        for album in ["Landscapes", "Cityscapes"] {
            let title = app.staticTexts[album]
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            title.tap()
        }
        app.buttons["Done"].tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 8)); start.tap()

        let details = app.buttons["Photo details and playback log"]
        let center = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func showControlsIfNeeded() {
            if !details.isHittable { center.tap() }
        }
        func openLog() {
            showControlsIfNeeded()
            XCTAssertTrue(details.waitForExistence(timeout: 5)); details.tap()
            let open = app.buttons["open-playback-log"]
            XCTAssertTrue(open.waitForExistence(timeout: 5)); open.tap()
            XCTAssertTrue(app.navigationBars["Playback log"].waitForExistence(timeout: 5))
        }
        openLog()
        let toggle = app.switches["record-playback-log"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        tapSwitch(toggle)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed, "Recording must actually turn on")
        app.navigationBars["Playback log"].buttons["Done"].tap()
        let fixture = app.staticTexts["fixture-player-state"]
        func media() -> String { String(fixture.label.split(separator: ";").first ?? "") }
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        func move(from: XCUICoordinate, to: XCUICoordinate) {
            let before = media()
            from.press(forDuration: 0.05, thenDragTo: to)
            let changed = NSPredicate { _, _ in media() != before && media() != "asset=none" }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: nil)], timeout: 5), .completed)
            // Allow the test frame to finish its configured transition.
            let settle = expectation(description: "Frame transition settles")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { settle.fulfill() }
            wait(for: [settle], timeout: 3)
        }
        move(from: right, to: left)
        move(from: right, to: left)
        move(from: left, to: right)
        openLog()
        let history = app.staticTexts["History replay"]
        for _ in 0..<3 where !history.exists { app.swipeUp() }
        XCTAssertTrue(history.waitForExistence(timeout: 5))
    }

    private func startCrossfade(_ extraArguments: [String] = [], orientation: UIDeviceOrientation = .portrait) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home", "--canvas-ui-crossfade"] + extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["choose-albums-empty-state"].waitForExistence(timeout: 5))
        app.buttons["choose-albums-empty-state"].tap()
        app.staticTexts["Landscapes"].tap(); app.buttons["Done"].tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 5)); start.tap()
        XCTAssertTrue(app.staticTexts["fixture-player-state"].waitForExistence(timeout: 10))
        if extraArguments.contains("--canvas-ui-action-test") { return app }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["close-slideshow"])], timeout: 5), .completed)
        return app
    }

    private func renderedPixel(_ shot: XCUIScreenshot, x: Double = 0.5, y: Double, sampleSize: CGFloat = 10) throws -> [Double] {
        // Landscape XCTest captures can have portrait backing pixels with
        // rotation metadata. Sample the displayed coordinates in both cases.
        let image = shot.image
        let sample = UIGraphicsImageRenderer(size: CGSize(width: sampleSize, height: sampleSize)).image { _ in
            image.draw(at: CGPoint(x: sampleSize / 2 - image.size.width * x, y: sampleSize / 2 - image.size.height * y))
        }
        let crop = try XCTUnwrap(sample.cgImage)
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return rgba.prefix(3).map { Double($0) / 255 }
    }

    private func assertRenderedCrossfade(_ app: XCUIApplication) throws {
        var values: [Double] = []
        var markers: [[Double]] = []
        var darkest: XCUIScreenshot?
        let end = Date().addingTimeInterval(9)
        while Date() < end {
            let shot = XCUIScreen.main.screenshot()
            let light = try renderedPixel(shot, y: 0.5).reduce(0, +) / 3
            if light < (values.min() ?? 2) { darkest = shot }
            values.append(light)
            markers.append(try renderedPixel(shot, y: 0.3))
            Thread.sleep(forTimeInterval: 0.08)
        }
        if let darkest { let a = XCTAttachment(screenshot: darkest); a.name = "Darkest actual crossfade frame"; a.lifetime = .keepAlways; add(a) }
        let a = XCTAttachment(string: "brightness=\(values); markers=\(markers); state=\(app.staticTexts["fixture-player-state"].label)")
        a.name = "Rendered crossfade samples"; a.lifetime = .keepAlways; add(a)
        XCTAssertGreaterThan(values.count, 10)
        XCTAssertGreaterThan(values.min() ?? 0, 0.94, "White photos must stay white throughout crossfade")
        XCTAssertTrue(markers.contains { $0[0] > 0.12 && $0[0] < 0.88 && $0[1] > 0.12 && $0[1] < 0.88 && $0[2] > 0.94 }, "Actual cyan/magenta pixels must blend, not cut abruptly between photos")
    }

    // Normalize the screenshot to the source height. A full-height portrait
    // must retain both 80-pixel diameters, even while the entire pair moves.
    private func checkVisibleCircles(_ shot: XCUIScreenshot) throws -> Int {
        let image = shot.image
        let width = Int((480 * image.size.width / image.size.height).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let strip = UIGraphicsImageRenderer(size: CGSize(width: width, height: 100), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: -190, width: width, height: 480))
        }
        let cg = try XCTUnwrap(strip.cgImage)
        var pixels = [UInt8](repeating: 0, count: width * 100 * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: 100,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: 100))
        }
        func orange(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            return pixels[i] > 220 && (85...165).contains(pixels[i + 1]) && pixels[i + 2] < 40
        }
        var count = 0, x = 0
        while x < width {
            guard orange(x, 50) else { x += 1; continue }
            let start = x
            while x < width && orange(x, 50) { x += 1 }
            guard start > 1, x < width - 1 else { continue } // Clipped by the screen during a swipe.
            let height = (0..<100).filter { orange((start + x) / 2, $0) }.count
            XCTAssertEqual(x - start, 80, accuracy: 2)
            XCTAssertEqual(height, 80, accuracy: 2)
            count += 1
        }
        return count
    }

    private func checkPortraitEdges(_ shot: XCUIScreenshot, rightHalf: Bool, aspect: CGFloat,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        let canvas = shot.image.size
        let half = (canvas.width - 8) / 2
        let center = (rightHalf ? canvas.width - half / 2 : half / 2) / canvas.width
        let dx = (min(half, canvas.height * aspect) / 2 - 10) / canvas.width
        let edge = 0.5 / canvas.height
        let top = try renderedPixel(shot, x: center, y: edge, sampleSize: 1)
        let bottom = try renderedPixel(shot, x: center, y: 1 - edge, sampleSize: 1)
        let left = try renderedPixel(shot, x: center - dx, y: 0.62)
        let right = try renderedPixel(shot, x: center + dx, y: 0.62)
        XCTAssertTrue(top[0] > 0.9 && top[1] > 0.9 && top[2] < 0.15, "Missing yellow top", file: file, line: line)
        XCTAssertTrue(bottom[0] < 0.15 && bottom[1] > 0.9 && bottom[2] < 0.15, "Missing green bottom", file: file, line: line)
        XCTAssertTrue(left[0] > 0.9 && left[1] < 0.15 && left[2] < 0.15, "Missing red side", file: file, line: line)
        XCTAssertGreaterThan(right.min() ?? 0, 0.9, "Missing white side", file: file, line: line)
        if canvas.height * aspect < half - 40 {
            // A narrow portrait retains side margins and its full height.
            for x in [center - dx - 25 / canvas.width, center + dx + 25 / canvas.width] {
                XCTAssertLessThan(try renderedPixel(shot, x: x, y: 0.62).max() ?? 1, 0.1, file: file, line: line)
            }
        }
    }

    func testSwipePairsAcrossShuffleBoundaryAndReplaysBothSides() throws {
        try exerciseShuffleBoundary(manual: true)
    }

    func testAutoplayPairsAcrossShuffleBoundary() throws {
        try exerciseShuffleBoundary(manual: false)
    }

    func testUnavailableBorrowedPortraitUsesAnotherAndRetriesInOrder() throws {
        try exerciseShuffleBoundary(manual: true, missing: true)
    }

    private func assertPair(_ shot: XCUIScreenshot, _ left: String, _ right: String,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let colors: [String: [Double]] = ["rotated": [0, 1, 1], "upright": [0, 0, 1], "odd": [0, 1, 0]]
        for (id, x) in [(left, 0.25), (right, 0.75)] {
            let pixel = try renderedPixel(shot, x: x, y: 0.62)
            for (actual, expected) in zip(pixel, try XCTUnwrap(colors[id])) {
                XCTAssertEqual(actual, expected, accuracy: 0.1, "Expected \(id) at \(x), got \(pixel)", file: file, line: line)
            }
        }
        XCTAssertEqual(try checkVisibleCircles(shot), 2, file: file, line: line)
    }

    private func exerciseShuffleBoundary(manual: Bool, missing: Bool = false) throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let args = ["--canvas-ui-mixed-aspects", "--canvas-ui-shuffle-boundary"]
            + (manual ? ["--canvas-ui-crossfade-manual"] : [])
            + (missing ? ["--canvas-ui-missing-partner"] : [])
        let app = startCrossfade(args, orientation: .landscapeLeft)
        let state = app.staticTexts["fixture-player-state"]
        func settled(_ id: String) -> XCUIScreenshot {
            let predicate = NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS ';settled=1;'", "asset=\(id);")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: state)],
                                        timeout: 15), .completed)
            let shot = XCUIScreen.main.screenshot()
            let proof = XCTAttachment(screenshot: shot)
            proof.name = "Paired \(missing ? "unavailable" : manual ? "swipe" : "timer") \(id)"
            proof.lifetime = .keepAlways
            add(proof)
            return shot
        }
        // Use the same measured, whole-slide drag as the paging tests.
        // XCTest's generic swipe distance varies with the hit point.
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.62))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.62))
        func swipe(_ forward: Bool) {
            (forward ? right : left).press(forDuration: 0.05, thenDragTo: forward ? left : right)
        }
        let borrowed = missing ? "rotated" : "upright"
        let remaining = missing ? "upright" : "rotated"
        try assertPair(settled("rotated"), "rotated", "upright")
        if manual { swipe(true) }
        try assertPair(settled("odd"), "odd", borrowed)
        if missing { XCTAssertEqual(app.staticTexts["fixture-load-state"].label, "missing=upright") }
        if manual { swipe(true) }
        try assertPair(settled(remaining), remaining, "odd")
        if manual {
            swipe(false)
            try assertPair(settled("odd"), "odd", borrowed)
            swipe(false)
            try assertPair(settled("rotated"), "rotated", "upright")
            swipe(true)
            try assertPair(settled("odd"), "odd", borrowed)
            swipe(true)
            try assertPair(settled(remaining), remaining, "odd")
        }
    }

    func testAutoplayHoldsOutgoingPhotoThenFadesInBothDelayedPortraits() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        _ = startCrossfade(["--canvas-ui-mixed-aspects", "--canvas-ui-slow-partner"], orientation: .landscapeLeft)
        var held = false, blended = false, paired = false
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            let shot = XCUIScreen.main.screenshot()
            let left = try renderedPixel(shot, x: 0.25, y: 0.62)
            let right = try renderedPixel(shot, x: 0.75, y: 0.62)
            // Magenta spans both sample points until cyan and blue can
            // replace it together. All three sources have full blue here.
            XCTAssertGreaterThan(min(left[2], right[2]), 0.9)
            if left[0] > 0.95 && right[0] > 0.95 { held = true }
            if (0.12...0.88).contains(left[0]), left[1] > 0.12, abs(left[0] - right[0]) < 0.08 {
                blended = true
            }
            if left[1] > 0.95 && left[0] < 0.05 && right[0] < 0.05 && right[1] < 0.05 {
                paired = true
                let proof = XCTAttachment(screenshot: shot)
                proof.name = "Autoplay with delayed partner"
                proof.lifetime = .keepAlways
                add(proof)
                break
            }
        }
        XCTAssertTrue(held)
        XCTAssertTrue(blended, "Expected the configured crossfade across both panes")
        XCTAssertTrue(paired)
    }

    func testUnavailablePairExplainsAndRecoversWithoutPublishingSolo() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = startCrossfade(["--canvas-ui-crossfade-manual", "--canvas-ui-mixed-aspects",
                                  "--canvas-ui-missing-partner", "--canvas-ui-no-pair"], orientation: .landscapeLeft)
        let state = app.staticTexts["fixture-player-state"]
        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'No complete slide'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        XCTAssertTrue(state.label.contains(";firstGroup=0;"))
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(message.frame.midX, window.midX, accuracy: 25)
        XCTAssertEqual(message.frame.midY, window.midY, accuracy: 80)
        let shot = XCUIScreen.main.screenshot()
        XCTAssertGreaterThan(try renderedPixel(shot, y: 0.5).min() ?? 0, 0.10)
        let proof = XCTAttachment(screenshot: shot)
        proof.name = "Unavailable explanation"
        proof.lifetime = .keepAlways
        add(proof)
        app.buttons["Release media"].tap()
        let paired = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS ';firstGroup=2;settled=1;group=2;'"), object: state)
        XCTAssertEqual(XCTWaiter.wait(for: [paired], timeout: 40), .completed)
        try assertPair(XCUIScreen.main.screenshot(), "rotated", "upright")
    }

    func testMissingPartnerContinuesWithLandscape() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = startCrossfade(["--canvas-ui-crossfade-manual", "--canvas-ui-mixed-aspects",
                                  "--canvas-ui-missing-partner"], orientation: .landscapeLeft)
        XCTAssertTrue(app.staticTexts["fixture-player-state"].label.hasPrefix("asset=wide;"))
        let shot = XCUIScreen.main.screenshot()
        for x in [0.25, 0.75] {
            let pixel = try renderedPixel(shot, x: x, y: 0.62)
            XCTAssertTrue(pixel[0] > 0.9 && pixel[1] < 0.1 && pixel[2] > 0.9)
        }
    }

    func testLandscapeMatchingPortraitsReachBothEdges() throws {
        let app = startCrossfade(["--canvas-ui-crossfade-manual", "--canvas-ui-mixed-aspects", "--canvas-ui-matching-portraits"])
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let paired = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", ";group=2;"),
                                               object: app.staticTexts["fixture-player-state"])
        XCTAssertEqual(XCTWaiter.wait(for: [paired], timeout: 6), .completed)
        let shot = XCUIScreen.main.screenshot()
        let proof = XCTAttachment(screenshot: shot)
        proof.name = "Matching portraits"
        proof.lifetime = .keepAlways
        add(proof)
        try checkPortraitEdges(shot, rightHalf: false, aspect: 0.7)
        try checkPortraitEdges(shot, rightHalf: true, aspect: 0.7)
        // The 10-point sample straddles the 8-point divider.
        XCTAssertLessThan(try renderedPixel(shot, y: 0.62).max() ?? 1, 0.3)
    }

    func testLandscapeSwipePushesWholePairAndKeepsPortraitHeight() throws {
        let app = startCrossfade(["--canvas-ui-crossfade-manual", "--canvas-ui-mixed-aspects", "--canvas-ui-slow-fade"])
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let state = app.staticTexts["fixture-player-state"]
        func expect(_ id: String) {
            let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS ';settled=1;'", "asset=\(id);"), object: state)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 6), .completed)
        }
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.62))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.62))
        func swipe(_ forward: Bool) {
            (forward ? right : left).press(forDuration: 0.05, thenDragTo: forward ? left : right)
        }
        func checkPair(_ name: String) throws {
            expect("rotated")
            XCTAssertTrue(state.label.contains(";group=2;"))
            let shot = XCUIScreen.main.screenshot()
            let proof = XCTAttachment(screenshot: shot)
            proof.name = name
            proof.lifetime = .keepAlways
            add(proof)
            XCTAssertEqual(try checkVisibleCircles(shot), 2)
            try checkPortraitEdges(shot, rightHalf: false, aspect: 9.0 / 16)
            try checkPortraitEdges(shot, rightHalf: true, aspect: 3.0 / 4)
            XCTAssertGreaterThan(try renderedPixel(shot, x: 0.25, y: 0.62)[1], 0.9)
            XCTAssertLessThan(try renderedPixel(shot, x: 0.75, y: 0.62)[1], 0.1)
        }
        func delayedSwipe(_ forward: Bool, from: String, to: String) throws {
            app.buttons["Delay media"].tap()
            swipe(forward)
            expect(from)
            let held = try renderedPixel(XCUIScreen.main.screenshot(), x: 0.25, y: 0.62)
            XCTAssertGreaterThan(held[forward ? 1 : 0], 0.9)
            app.buttons["Release shortly"].tap()
            // The blue right-hand portrait and magenta single must share
            // the viewport at a moving, sharp boundary, with no opacity blend.
            var measuredMovingCircle = false
            var positions: [Int] = []
            var captured = false
            let end = Date().addingTimeInterval(3.6)
            while Date() < end {
                let shot = XCUIScreen.main.screenshot()
                var blue = -1, magenta = 10
                for i in 1...9 {
                    let p = try renderedPixel(shot, x: Double(i) / 10, y: 0.62, sampleSize: 2)
                    if p[2] > 0.95 && p[0] < 0.05 && p[1] < 0.05 { blue = i }
                    if p[2] > 0.95 && p[0] > 0.95 && p[1] < 0.05 { magenta = min(magenta, i) }
                }
                XCTAssertTrue(blue > 0 || magenta < 10, "Neither slide was visible")
                if blue > 0 && magenta < 10 {
                    XCTAssertLessThan(blue, magenta)
                    positions.append(magenta)
                    if try checkVisibleCircles(shot) > 0 { measuredMovingCircle = true }
                    if !captured {
                        let proof = XCTAttachment(screenshot: shot)
                        proof.name = "Moving boundary \(from) to \(to)"
                        proof.lifetime = .keepAlways
                        add(proof)
                        captured = true
                    }
                }
            }
            XCTAssertTrue(measuredMovingCircle, "Expected an intact circle during the push")
            XCTAssertGreaterThan(Set(positions).count, 1, "Expected a moving edge: \(positions)")
            XCTAssertEqual(positions, forward ? positions.sorted(by: >) : positions.sorted())
            expect(to)
        }
        try checkPair("rotated")
        try delayedSwipe(true, from: "rotated", to: "wide")
        try delayedSwipe(false, from: "wide", to: "rotated")
        try checkPair("same pair after Back")
        let before = state.label
        let short = window.coordinate(withNormalizedOffset: CGVector(dx: 0.66, dy: 0.62))
        right.press(forDuration: 0.05, thenDragTo: short, withVelocity: .slow, thenHoldForDuration: 0.6)
        expect("rotated")
        XCTAssertEqual(state.label, before, "A short drag must snap back without publishing a visit")
        try checkPair("after canceled drag")
        right.press(forDuration: 0.05, thenDragTo: left, withVelocity: .slow, thenHoldForDuration: 0.5)
        expect("wide")
        left.press(forDuration: 0.05, thenDragTo: right, withVelocity: .slow, thenHoldForDuration: 0.5)
        try checkPair("after interactive return")
        swipe(true); expect("wide")
        swipe(true); expect("wide2")
        swipe(true); expect("odd")
        Thread.sleep(forTimeInterval: 2.2)
        XCTAssertTrue(state.label.contains(";group=2;"))
        let odd = XCUIScreen.main.screenshot()
        try assertPair(odd, "odd", "rotated")
        let proof = XCTAttachment(screenshot: odd)
        proof.name = "odd"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testInteractivePagingBothSidesOfPairAtNormalSpeed() throws {
        let app = startCrossfade(["--canvas-ui-crossfade-manual", "--canvas-ui-mixed-aspects"])
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let state = app.staticTexts["fixture-player-state"]
        func expect(_ id: String, count: Int) {
            let predicate = NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@ AND label CONTAINS ';settled=1;'",
                "asset=\(id);", ";group=\(count);")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: state)],
                timeout: 6), .completed)
        }
        expect("rotated", count: 2)
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.62))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.62))
        func drag(_ forward: Bool) {
            (forward ? right : left).press(forDuration: 0.05, thenDragTo: forward ? left : right,
                withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        drag(false); expect("odd", count: 2)
        drag(true); expect("rotated", count: 2)
        drag(true); expect("wide", count: 1)
        drag(false); expect("rotated", count: 2)
        let shot = XCUIScreen.main.screenshot()
        try checkPortraitEdges(shot, rightHalf: false, aspect: 9.0 / 16)
        try checkPortraitEdges(shot, rightHalf: true, aspect: 3.0 / 4)
    }

    func testCrossfadeKeepsActualPixelsVisibleThroughStartAndAutomaticAdvances() throws {
        try assertRenderedCrossfade(startCrossfade())
    }

    func testCrossfadeOverlappingTimerTransitionsKeepActualPixelsVisible() throws {
        try assertRenderedCrossfade(startCrossfade(["--canvas-ui-crossfade-overlap"]))
    }

    func testCrossfadePreviewUpgradeKeepsActualPixelsVisible() throws {
        try assertRenderedCrossfade(startCrossfade(["--canvas-ui-crossfade-preview"]))
    }

    func testCrossfadeDelayedMissingAndSupersededMediaPreserveRenderedBackForwardRoute() throws {
        try exerciseBackForwardFaults(mixedAspects: false)
    }

    func testLandscapeCachedReversalAndFailedPortraitLoadKeepRenderedRoute() throws {
        try exerciseBackForwardFaults(mixedAspects: true)
    }

    private func exerciseBackForwardFaults(mixedAspects: Bool) throws {
        let app = startCrossfade(["--canvas-ui-crossfade-manual"] + (mixedAspects ? ["--canvas-ui-mixed-aspects"] : []))
        if mixedAspects { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { XCUIDevice.shared.orientation = .portrait }
        let markerX = mixedAspects ? 0.25 : 0.5
        let markerY = mixedAspects ? 0.62 : 0.3
        func assertLit(_ shot: XCUIScreenshot) throws {
            let pixel = try renderedPixel(shot, x: markerX, y: mixedAspects ? markerY : 0.5)
            XCTAssertGreaterThan(mixedAspects ? pixel[2] : (pixel.min() ?? 0), 0.94)
        }
        let state = app.staticTexts["fixture-player-state"]
        func asset() -> String { state.label.split(separator: ";").first(where: { $0.hasPrefix("asset=") }).map { String($0.dropFirst(6)) } ?? "none" }
        func wait(_ condition: @escaping () -> Bool, timeout: Double = 8) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)], timeout: timeout), .completed)
        }
        let window = app.windows.firstMatch
        let left = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        func forward() { right.press(forDuration: 0.05, thenDragTo: left) }
        func back() { left.press(forDuration: 0.05, thenDragTo: right) }
        func marker() throws -> [Double] { try renderedPixel(XCUIScreen.main.screenshot(), x: markerX, y: markerY) }
        func assertVisible(_ expected: String, _ color: [Double], seconds: Double = 2) throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                let shot = XCUIScreen.main.screenshot()
                try assertLit(shot)
                let shown = try renderedPixel(shot, x: markerX, y: markerY)
                for i in 0..<3 { XCTAssertEqual(shown[i], color[i], accuracy: 0.04, "The actual visible photo must match its route identity") }
                Thread.sleep(forTimeInterval: 0.1)
            }
            XCTAssertEqual(asset(), expected)
            XCTAssertTrue(state.label.contains("warning=0"))
        }
        let first = asset(), firstColor = try marker()
        forward(); wait { asset() != first && asset() != "none" }
        let second = asset(), secondColor = try marker()
        XCTAssertNotEqual(firstColor, secondColor)
        back(); wait { asset() == first }
        app.buttons["Delay media"].tap()
        forward(); wait { app.staticTexts["fixture-load-state"].label.hasPrefix("delayed=") }
        try assertVisible(first, firstColor)
        back() // Cancel the still-unpublished destination, retaining A.
        app.buttons["Release media"].tap() // Late preview AND final image for B.
        try assertVisible(first, firstColor)
        forward(); wait { asset() == second }
        try assertVisible(second, secondColor)
        for _ in 0..<2 {
            back(); wait { asset() == first }
            forward(); wait { asset() == second }
        }
        app.buttons["Fail media"].tap()
        back(); wait { app.staticTexts["fixture-load-state"].label.hasPrefix("missing=") }
        try assertVisible(second, secondColor)
        app.buttons["Release media"].tap()
        wait({ asset() == first }, timeout: 35) // Production retry interval; no reconnect or navigation.
        // Recovery publishes the destination before its crossfade finishes.
        // Sample that animation too, allowing mixed marker colors but never a
        // dark canvas, then require the exact historical image at completion.
        let settled = Date().addingTimeInterval(1.2)
        while Date() < settled {
            try assertLit(XCUIScreen.main.screenshot())
            Thread.sleep(forTimeInterval: 0.08)
        }
        try assertVisible(first, firstColor)
        forward(); wait { asset() == second }
        XCUIDevice.shared.press(.home); app.activate(); wait { asset() == second }
        try assertVisible(second, secondColor)
        let proof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        proof.name = "Same rendered second photo after load faults and foreground"; proof.lifetime = .keepAlways; add(proof)
    }

    private func assertHomeReady(_ app: XCUIApplication) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: app.buttons["settings"])
        let result = XCTWaiter.wait(for: [ready], timeout: 5)
        if result != .completed {
            print(app.debugDescription)
            let frame = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            frame.name = "Home dismissal failure"
            frame.lifetime = .keepAlways
            add(frame)
        }
        XCTAssertEqual(result, .completed)
    }

    func testOverlayLayoutDragCancelSaveRotationAndRestart() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        let fixture = ["--canvas-ui-weather-frame", "--canvas-ui-store-weather-station", "--canvas-ui-clock-group"]
        app.launchArguments = ["--canvas-ui-reset"] + fixture
        app.launch()
        let clock = app.otherElements["layout-block-clock"]
        XCTAssertTrue(clock.waitForExistence(timeout: 10))
        let initial = clock.frame
        func assertClockX(_ x: CGFloat) {
            let settled = NSPredicate { _, _ in clock.exists && abs(clock.frame.minX - x) < 3 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: clock)], timeout: 5), .completed)
        }
        func edit() {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
            let button = app.buttons["edit-overlay-layout"]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
            XCTAssertTrue(app.buttons["layout-done"].waitForExistence(timeout: 5))
        }
        @discardableResult func move() -> CGFloat {
            let handle = app.descendants(matching: .any).matching(identifier: "layout-move-clock").firstMatch
            XCTAssertTrue(handle.waitForExistence(timeout: 5))
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            // Keep this translation inside both phone and tablet viewports.
            // A fixed iPad-sized drag hits the iPhone edge and correctly clamps.
            let window = app.windows.firstMatch.frame
            let dx = min(300, window.width * 0.2)
            let dy = -min(280, window.height * 0.25)
            start.press(forDuration: 0.15, thenDragTo: start.withOffset(CGVector(dx: dx, dy: dy)))
            return dx
        }
        edit()
        let translation = move()
        XCTAssertEqual(clock.frame.minX, initial.minX + translation, accuracy: 4, "Block must follow the finger without a moving local coordinate origin")
        app.buttons["layout-cancel"].tap()
        assertClockX(initial.minX)
        // Controls stay visible on exit from the editor.
        app.buttons["edit-overlay-layout"].tap(); move()
        app.buttons["layout-alignment"].tap()
        app.buttons["layout-align-right"].tap()
        let moved = clock.frame
        app.buttons["layout-done"].tap()
        assertClockX(moved.minX)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.otherElements["canvas.clock.overlay"].waitForExistence(timeout: 5))
        XCTAssertFalse(clock.exists, "Untouched landscape keeps its existing composition")
        app.buttons["edit-overlay-layout"].tap()
        XCTAssertTrue(app.buttons["layout-done"].waitForExistence(timeout: 5))
        move()
        let landscapeMoved = clock.frame
        app.buttons["layout-done"].tap()
        assertClockX(landscapeMoved.minX)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        assertClockX(moved.minX)
        XCUIDevice.shared.press(.home); app.activate()
        assertClockX(moved.minX)
        app.terminate(); app.launchArguments = fixture; app.launch()
        XCTAssertTrue(clock.waitForExistence(timeout: 10))
        assertClockX(moved.minX)
        edit()
        app.buttons["layout-reset"].tap()
        assertClockX(initial.minX)
        app.buttons["layout-cancel"].tap()
        assertClockX(moved.minX)
        app.buttons["edit-overlay-layout"].tap()
        app.buttons["layout-reset"].tap(); app.buttons["layout-done"].tap()
        assertClockX(initial.minX)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Portrait default after layout reset"; shot.lifetime = .keepAlways; add(shot)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        assertClockX(landscapeMoved.minX)
        let landscapeShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        landscapeShot.name = "Independent saved landscape layout"; landscapeShot.lifetime = .keepAlways; add(landscapeShot)
        XCUIDevice.shared.orientation = .portrait
    }

    func testLayoutHandlesMissingAndLongWeatherWithoutOverlap() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        for fixture in ["--canvas-ui-layout-missing-weather", "--canvas-ui-layout-long-weather"] {
            app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-frame", "--canvas-ui-weather-expanded", "--canvas-ui-layout-narrow", fixture]
            app.launch()
            let weather = app.otherElements["canvas.weather.overlay"]
            let clock = app.otherElements["canvas.clock.overlay"]
            XCTAssertTrue(weather.waitForExistence(timeout: 10))
            XCTAssertTrue(clock.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(weather.frame.minX, clock.frame.maxX)
            XCTAssertLessThanOrEqual(weather.frame.maxX, 320 - 12)
            XCTAssertLessThanOrEqual(weather.frame.maxY, app.windows.firstMatch.frame.maxY - 12)
            XCTAssertGreaterThan(weather.frame.height, 10)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = fixture; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }

    func testPhysicalSlideshowCloseWithoutReset() throws {
#if targetEnvironment(simulator)
        throw XCTSkip("Physical-device exit check uses existing app data without reset.")
#else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-play"]
        app.launch()
        let slideshow = app.otherElements["Canvas slideshow"]
        XCTAssertTrue(slideshow.waitForExistence(timeout: 15))
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let close = app.buttons["close-slideshow"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        // iOS 27.2 can retain a dismissed accessibility node. A hittable
        // Home control and the following Settings navigation prove dismissal.
        assertHomeReady(app)
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 5))
        app.staticTexts["Playback & Timing"].tap()
        let slider = app.sliders["Photo duration-slider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        XCTAssertTrue(slider.isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        assertHomeReady(app)
#endif
    }

    func testSlideshowCloseReturnsHomeAndAllowsSettingsEdits() {
        verifySlideshowExit(directLaunch: false)
    }

    func testDirectPlaybackLaunchCanExitWithoutRestarting() {
        verifySlideshowExit(directLaunch: true)
    }

    private func verifySlideshowExit(directLaunch: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        XCTAssertTrue(app.buttons["choose-albums-empty-state"].waitForExistence(timeout: 5))
        app.buttons["choose-albums-empty-state"].tap()
        XCTAssertTrue(app.staticTexts["Landscapes"].waitForExistence(timeout: 5))
        app.staticTexts["Landscapes"].tap()
        app.buttons["Done"].tap()
        if directLaunch {
            app.terminate()
            app.launchArguments = ["--canvas-ui-play"]
            app.launch()
        } else {
            let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
            XCTAssertTrue(start.waitForExistence(timeout: 5))
            start.tap()
        }
        let slideshow = app.otherElements["Canvas slideshow"]
        XCTAssertTrue(slideshow.waitForExistence(timeout: 10))
        let close = app.buttons["close-slideshow"]
        // Exercise the reported path: reveal hidden controls, then press X.
        if close.exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        let playback = app.buttons["toggle-slideshow-playback"]
        XCTAssertTrue(playback.exists)
        let playbackLabel = playback.label
        playback.tap()
        XCTAssertNotEqual(playback.label, playbackLabel)
        XCTAssertTrue(close.exists, "Control buttons must not trigger the surface hide gesture")
        close.tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5), "X must return to the home screen")
        // iOS 27.2 can retain a dismissed accessibility node. A hittable
        // Home control and the following Settings navigation prove dismissal.
        assertHomeReady(app)
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 5))
        app.staticTexts["Playback & Timing"].tap()
        let slider = app.sliders["Photo duration-slider"]
        let value = app.buttons["Photo duration-value"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        let before = value.label
        slider.adjust(toNormalizedSliderPosition: 0.25)
        XCTAssertNotEqual(value.label, before)
        let edited = value.label
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        // Foregrounding and home reappearance must not replay the launch request.
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        assertHomeReady(app)
        app.buttons["settings"].tap()
        app.staticTexts["Playback & Timing"].tap()
        XCTAssertEqual(value.label, edited)
    }

    func testOnboardingFirstScreen() {
        let app = XCUIApplication(); app.launchArguments = ["--canvas-ui-reset"]; app.launch()
        XCTAssertTrue(app.staticTexts["Canvas"].waitForExistence(timeout: 5))
        let demo = app.buttons["Play Landscapes"]
        XCTAssertTrue(demo.waitForExistence(timeout: 5))
        XCTAssertTrue(demo.isHittable)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Apple Photos'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Google Photos'")).firstMatch.exists)
        demo.tap()
        XCTAssertTrue(app.buttons["close-slideshow"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["favorite-slideshow-item"].exists)
    }

    func testOnboardingLandscapeContentRemainsReachable() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset"]
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let page = app.scrollViews["onboarding-albums"]
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Choose your first album"].exists)
        let selectAlbums = app.buttons["All included albums"]
        for _ in 0..<4 where !selectAlbums.isHittable { page.swipeUp() }
        XCTAssertTrue(selectAlbums.isHittable)
        selectAlbums.tap()
        XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 5))
        app.buttons["album-choice-bundled:landscapes"].tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Start your frame"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["onboarding-include-screenshots"].exists)
        app.buttons["Start your frame"].tap()
        XCTAssertTrue(app.buttons["close-slideshow"].waitForExistence(timeout: 8))
    }

    func testPairedExclusionUsesRightTileAndCanUndo() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = startCrossfade(["--canvas-ui-mixed-aspects", "--canvas-ui-shuffle-boundary",
                                  "--canvas-ui-crossfade-manual", "--canvas-ui-action-test"], orientation: .landscapeLeft)
        let state = app.staticTexts["fixture-player-state"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS ';group=2;'"), object: state)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let pause = app.buttons["toggle-slideshow-playback"]
        XCTAssertTrue(pause.waitForExistence(timeout: 4))
        pause.tap()
        app.buttons["exclude-slideshow-item"].tap()
        let right = app.buttons["tile-action-1"]
        XCTAssertTrue(right.waitForExistence(timeout: 4))
        XCTAssertTrue(right.label.contains("Right"))
        right.tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 3))
        undo.tap()
        XCTAssertFalse(undo.exists)
        XCTAssertTrue(state.label.contains(";group=2;"))
        XCTAssertEqual(pause.label, "Resume slideshow")
    }

    func testHomeAndSettingsSurface() {
        let app = XCUIApplication(); app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]; app.launch()
        XCTAssertTrue(app.staticTexts["Canvas"].waitForExistence(timeout: 5))
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Albums & Filters"].exists)
    }

    func testLivePhotoMotionIsInPlaybackAndStaysOffAfterRelaunch() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        let settings = app.buttons["settings"]
        func openPlayback() {
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.tap()
            let playback = app.staticTexts["Playback & Timing"]
            XCTAssertTrue(playback.waitForExistence(timeout: 5))
            playback.tap()
        }
        openPlayback()
        let motion = app.switches["animate-live-photos"]
        XCTAssertTrue(motion.waitForExistence(timeout: 5))
        XCTAssertEqual(motion.value as? String, "1")
        motion.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(motion.value as? String, "0")
        app.navigationBars["Playback & Timing"].buttons["Canvas settings"].tap()
        app.navigationBars["Canvas settings"].buttons["Done"].tap()
        app.terminate()
        app.launchArguments = ["--canvas-ui-home"]
        app.launch()
        openPlayback()
        XCTAssertTrue(motion.waitForExistence(timeout: 5))
        XCTAssertEqual(motion.value as? String, "0")
    }

    func testAutomaticNightDimmingControlsSurface() {
        let app = XCUIApplication(); app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]; app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Schedule & Power"].tap()

        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 3))
        let nightDimmingToggle = app.switches["automatic-night-dimming-toggle"]
        for _ in 0..<5 where !nightDimmingToggle.exists { form.swipeUp() }
        XCTAssertTrue(nightDimmingToggle.waitForExistence(timeout: 3))
        XCTAssertEqual(nightDimmingToggle.value as? String, "1")
        XCTAssertTrue(app.staticTexts["Dim from"].exists)
        XCTAssertTrue(app.staticTexts["Return to normal"].exists)
    }

    func testNightDimmingCoversDisplayEdgesAcrossRotationAndResume() throws {
        try verifyDimmingEdges(atNight: true)
    }

    func testDaytimePlaybackKeepsDisplayEdgesUndimmed() throws {
        try verifyDimmingEdges(atNight: false)
    }

    private func verifyDimmingEdges(atNight: Bool) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-play", "--canvas-ui-dimming-edges"]
        if atNight { app.launchArguments.append("--canvas-ui-night") }
        app.launch()
        XCTAssertTrue(app.otherElements["Canvas slideshow"].waitForExistence(timeout: 10))

        func assertEdges(_ label: String) throws {
            let shot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "\(atNight ? "Night" : "Day") dimming edges — \(label)"
            attachment.lifetime = .keepAlways
            add(attachment)
            // Normalize UIImage orientation before reading display coordinates.
            let rendered = UIGraphicsImageRenderer(size: shot.image.size).image { _ in
                shot.image.draw(in: CGRect(origin: .zero, size: shot.image.size))
            }
            let image = try XCTUnwrap(rendered.cgImage)
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            func brightness(x: Double, y: Double) -> Double {
                let px = min(width - 2, max(1, Int(Double(width) * x)))
                let py = min(height - 2, max(1, Int(Double(height) * y)))
                let offset = (py * width + px) * 4
                return (Double(pixels[offset]) + Double(pixels[offset + 1]) + Double(pixels[offset + 2])) / (3 * 255)
            }
            let interior = brightness(x: 0.28, y: 0.45)
            if atNight {
                XCTAssertGreaterThan(interior, 0.2, "The media must remain visible")
                XCTAssertLessThan(interior, 0.8, "Night dimming must actually be active")
            } else {
                XCTAssertGreaterThan(interior, 0.95, "Daytime playback must retain full brightness")
            }
            // Sample away from rounded corners, status text and the home
            // indicator, but inside each display's system safe-area insets.
            for (edge, x, y) in [("bottom", 0.28, 0.995), ("top", 0.28, 0.005),
                                 ("left", 0.005, 0.45), ("right", 0.995, 0.45)] {
                XCTAssertEqual(brightness(x: x, y: y), interior, accuracy: 0.025,
                               "\(label): \(edge) must receive the same treatment as the photo interior")
            }
        }

        try assertEdges("portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in
            let frame = app.windows.firstMatch.frame
            return frame.width > frame.height
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: landscape, object: app)], timeout: 5), .completed)
        try assertEdges("landscape")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.otherElements["Canvas slideshow"].waitForExistence(timeout: 5))
        // Foregrounding reveals playback controls; return to the idle display.
        if app.buttons["close-slideshow"].exists {
            app.otherElements["Canvas slideshow"].tap()
        }
        XCTAssertTrue(app.buttons["close-slideshow"].waitForNonExistence(timeout: 5))
        try assertEdges("foreground resume")
    }

    func testClockOverlayStrokeControlsSurface() {
        let app = XCUIApplication(); app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]; app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Clock & Overlays"].tap()

        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 3))
        let strokeGroup = app.staticTexts["Stroke"]
        for _ in 0..<5 where !strokeGroup.exists { form.swipeUp() }
        XCTAssertTrue(strokeGroup.waitForExistence(timeout: 3))
        strokeGroup.tap()

        let clockStrokeToggle = app.switches["clock-stroke-toggle"]
        let strokeToggle = app.switches["text-stroke-toggle"]
        for _ in 0..<5 where !clockStrokeToggle.exists || !strokeToggle.exists { form.swipeUp() }
        XCTAssertTrue(clockStrokeToggle.waitForExistence(timeout: 3))
        XCTAssertTrue(strokeToggle.waitForExistence(timeout: 3))
        let strokeControl = strokeToggle.descendants(matching: .switch).firstMatch
        XCTAssertTrue(strokeControl.exists)
        strokeControl.tap()
        let strokeSlider = app.sliders["Stroke thickness-slider"]
        for _ in 0..<5 where !strokeSlider.exists { form.swipeUp() }
        XCTAssertTrue(strokeSlider.waitForExistence(timeout: 3))
    }

    func testWeatherSettingsExposeRealCompactDataChoices() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-preview"]
        app.launch()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let settingsReady = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: settings)
        wait(for: [settingsReady], timeout: 5)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Clock & Overlays"].tap()

        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 3))
        for _ in 0..<6 where !app.staticTexts["Weather & Visibility"].exists { form.swipeUp() }
        let weatherGroup = app.staticTexts["Weather & Visibility"]
        XCTAssertTrue(weatherGroup.waitForExistence(timeout: 3))
        weatherGroup.tap()

        let conditions = app.switches["weather-condition-toggle"]
        let airQuality = app.switches["weather-air-quality-toggle"]
        // Expansion may retain either the header or the last weather row.
        // Start from a known anchor, then use short drags so inertia cannot
        // skip the adjacent condition/AQI controls in a compact sheet.
        let visibility = form.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Visibility")).firstMatch
        for _ in 0..<12 where !visibility.exists { form.swipeDown() }
        XCTAssertTrue(visibility.exists)
        func advanceForm() {
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.1, thenDragTo: form.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
                ))
        }
        for _ in 0..<40 where !conditions.exists || !airQuality.exists { advanceForm() }
        XCTAssertTrue(conditions.waitForExistence(timeout: 3))
        XCTAssertTrue(airQuality.waitForExistence(timeout: 3))
        XCTAssertEqual(conditions.value as? String, "1")
        XCTAssertEqual(airQuality.value as? String, "1")
        let feelsLike = app.switches["Feels like"]
        let humidity = app.switches["Humidity"]
        let wind = app.switches["Wind"]
        let dewPointScale = app.switches["weather-scale-toggle"]
        let weatherSize = app.sliders["Weather size-slider"]
        // A compact sheet cannot expose every weather row simultaneously.
        // Verify each control in display order as it becomes visible.
        for control in [feelsLike, humidity, wind, dewPointScale, weatherSize] {
            for _ in 0..<20 where !control.exists { advanceForm() }
            XCTAssertTrue(control.waitForExistence(timeout: 3))
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Weather settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testWeatherWidgetIsPositionedToTheRightOfClock() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-frame"]
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let landscape = NSPredicate { _, _ in window.frame.width > window.frame.height }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: landscape, object: window)], timeout: 5), .completed)

        let clock = app.otherElements["canvas.clock.overlay"]
        let weather = app.otherElements["canvas.weather.overlay"]
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        XCTAssertTrue(weather.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(weather.frame.minX, clock.frame.midX)
        XCTAssertLessThanOrEqual(weather.frame.maxX, window.frame.maxX)
        XCTAssertFalse(app.staticTexts["Last known"].exists)
        // SwiftUI exposes Link as a Link on iOS 27 and as a Button on iOS 26.
        let attribution = weather.descendants(matching: .any)["apple-weather-attribution-link"]
        XCTAssertTrue(attribution.waitForExistence(timeout: 3))
        XCTAssertEqual(attribution.label, "Apple Weather legal attribution and data sources")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Clock and weather overlay"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testBatteryDateAndClockStayTogetherWithTallWeather() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--canvas-ui-reset", "--canvas-ui-weather-frame",
            "--canvas-ui-store-weather-station", "--canvas-ui-clock-group"
        ]
        app.launch()
        // Wait for the asynchronous full-screen presentation before rotating.
        XCTAssertTrue(app.otherElements["canvas.clock.overlay"].waitForExistence(timeout: 5))
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let window = app.windows.firstMatch
            let rotated = NSPredicate { _, _ in
                orientation == .portrait
                    ? window.frame.height > window.frame.width
                    : window.frame.width > window.frame.height
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: rotated, object: window)], timeout: 5), .completed)
            let clock = app.otherElements["canvas.clock.overlay"]
            let date = app.staticTexts["canvas.date.overlay"]
            let battery = app.descendants(matching: .any).matching(identifier: "canvas.battery.overlay").firstMatch
            let weather = app.otherElements["canvas.weather.overlay"]
            for element in [clock, date, battery, weather] {
                XCTAssertTrue(element.waitForExistence(timeout: 5))
            }
            // Check actual rendered adjacency, not only the ordering policy.
            XCTAssertEqual(date.frame.minY - battery.frame.maxY, 3, accuracy: 2)
            XCTAssertEqual(clock.frame.minY - date.frame.maxY, 3, accuracy: 2)
            XCTAssertGreaterThanOrEqual(clock.frame.minY, 0)
            XCTAssertLessThanOrEqual(weather.frame.maxY, window.frame.maxY)
            if orientation == .portrait {
                XCTAssertGreaterThan(weather.frame.minX, clock.frame.maxX)
            } else {
                XCTAssertGreaterThan(weather.frame.minX, clock.frame.maxX)
                XCTAssertGreaterThan(weather.frame.height, clock.frame.height + date.frame.height + battery.frame.height)
            }
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Compact clock group - \(orientation == .portrait ? "portrait" : "landscape")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testConnectedStationShowsOnlyPWSConditionsEvenWithLegacyLocalForecast() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-frame", "--canvas-ui-store-weather-station"]
        app.launch()
        let weather = app.otherElements["canvas.weather.overlay"]
        XCTAssertTrue(weather.waitForExistence(timeout: 5))
        let conditions = weather.descendants(matching: .any).matching(identifier: "canvas.weather.conditions")
        XCTAssertEqual(conditions.count, 1)
        XCTAssertTrue(conditions.firstMatch.label.contains("59.4"))
        XCTAssertTrue(weather.staticTexts["Ambient station"].exists)
        XCTAssertFalse(weather.staticTexts["Near this iPad"].exists)
        XCTAssertFalse(weather.descendants(matching: .any)["apple-weather-attribution-link"].exists)
        XCTAssertTrue(weather.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Air quality index 32")).firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "PWS is the only weather source"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDewPointScaleIsPositionedOnTheRightEdge() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--canvas-ui-reset",
            "--canvas-ui-weather-frame",
            "--canvas-ui-dew-point-scale"
        ]
        app.launch()

        let window = app.windows.firstMatch
        let scale = app.otherElements["canvas.weather.scale"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertTrue(scale.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(scale.frame.midX, window.frame.midX)
        XCTAssertLessThanOrEqual(scale.frame.maxX, window.frame.maxX)
        XCTAssertGreaterThan(scale.frame.height, window.frame.height * 0.25)
        XCTAssertLessThan(scale.frame.height, window.frame.height * 0.65)
    }

    func testFeelsLikeScaleStaysOnRightAndPersistsAcrossLaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-frame", "--canvas-ui-feels-like-scale"]
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let window = app.windows.firstMatch
            let landscape = orientation == .landscapeLeft
            let rotated = NSPredicate { _, _ in landscape ? window.frame.width > window.frame.height : window.frame.height > window.frame.width }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: rotated, object: nil)], timeout: 5), .completed)
            let scale = app.otherElements["canvas.weather.scale"]
            XCTAssertTrue(scale.waitForExistence(timeout: 5))
            XCTAssertEqual(scale.label, "Feels like scale")
            XCTAssertTrue((scale.value as? String)?.contains("72") == true)
            XCTAssertGreaterThan(scale.frame.midX, window.frame.midX)
            XCTAssertLessThanOrEqual(scale.frame.maxX, window.frame.maxX)
            XCTAssertEqual(app.otherElements.matching(identifier: "canvas.weather.scale").count, 1)
            // Application screenshots can crop using stale portrait bounds
            // after rotation. Capture the full display for visual review.
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Feels like scale - \(landscape ? "landscape" : "portrait")"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.terminate()
        app.launchArguments = ["--canvas-ui-weather-frame"]
        app.launch()
        let scale = app.otherElements["canvas.weather.scale"]
        XCTAssertTrue(scale.waitForExistence(timeout: 5))
        XCTAssertEqual(scale.label, "Feels like scale")
    }

    func testWeatherScalePickerPersistsSelectedReading() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-preview", "--canvas-ui-dew-point-scale"]
        app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 5))
        app.staticTexts["Clock & Overlays"].tap()
        let form = app.collectionViews.firstMatch
        for _ in 0..<8 where !app.staticTexts["Weather & Visibility"].exists { form.swipeUp() }
        app.staticTexts["Weather & Visibility"].tap()
        let picker = app.buttons["weather-scale-metric"]
        for _ in 0..<35 where !picker.exists || !picker.isHittable {
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).press(forDuration: 0.1,
                thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        }
        XCTAssertTrue(picker.isHittable)
        for title in ["Temperature", "Dew point", "Feels like"] {
            picker.tap()
            app.buttons[title].tap()
            XCTAssertEqual(picker.value as? String, title)
        }
        app.terminate()
        app.launchArguments = ["--canvas-ui-weather-frame"]
        app.launch()
        let scale = app.otherElements["canvas.weather.scale"]
        XCTAssertTrue(scale.waitForExistence(timeout: 5))
        XCTAssertEqual(scale.label, "Feels like scale")
    }

    func testWeatherWidgetIsBesideClockInPortrait() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-weather-frame"]
        app.launch()

        let clock = app.otherElements["canvas.clock.overlay"]
        let weather = app.otherElements["canvas.weather.overlay"]
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        XCTAssertTrue(weather.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(weather.frame.minX, clock.frame.maxX)
        let group = app.otherElements["layout-block-clock"]
        XCTAssertEqual(group.frame.minX, 24, accuracy: 2)
        XCTAssertEqual(weather.frame.maxY, group.frame.maxY, accuracy: 2)
    }

    func testEmptyHomeStateIsCenteredAndActionable() {
        let app = XCUIApplication(); app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]; app.launch()
        let emptyState = app.otherElements["empty-albums-state"]
        XCTAssertTrue(emptyState.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["choose-albums-empty-state"].exists)

        let window = app.windows.firstMatch
        XCTAssertEqual(emptyState.frame.midX, window.frame.midX, accuracy: 8)
        XCTAssertGreaterThan(emptyState.frame.midY, window.frame.height * 0.35)
        XCTAssertLessThan(emptyState.frame.midY, window.frame.height * 0.72)
    }

    func testOnboardingSelectedAlbumContinuesAndCompletes() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-onboarding-album"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Family favorites"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["onboarding-include-screenshots"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.switches["onboarding-include-screenshots"].value as? String, "0")
        XCTAssertEqual(app.switches["onboarding-include-videos"].value as? String, "0")
        XCTAssertTrue(app.switches["onboarding-shelf-frame"].exists)

        XCTAssertFalse(app.navigationBars["Choose albums"].exists)
        app.buttons["Start your frame"].tap()
        XCTAssertTrue(app.alerts["Choose photos to start"].waitForExistence(timeout: 5))
        app.alerts.buttons["Manage albums"].tap()
        XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 5))
    }

    func testPhotoDurationLabelUpdatesWhileDragging() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Playback & Timing"].tap()

        let slider = app.sliders["Photo duration-slider"]
        let label = app.buttons["Photo duration-value"]
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        XCTAssertTrue(label.waitForExistence(timeout: 3))
        XCTAssertEqual(label.label, "10 sec")
        slider.adjust(toNormalizedSliderPosition: 0.25)
        XCTAssertNotEqual(label.label, "10 sec")
    }

    func testInlineTransitionSliderValueUpdatesWhileDragging() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Transitions & Layout"].tap()

        let slider = app.sliders["Transition duration-slider"]
        let value = app.staticTexts["Transition duration-value"]
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        XCTAssertTrue(value.waitForExistence(timeout: 3))
        let initial = value.label
        slider.adjust(toNormalizedSliderPosition: 0.75)
        XCTAssertNotEqual(value.label, initial)
    }

    func testUnavailableAlbumSurvivesDoneRestartAndExplicitRemoval() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-minute-duration"]
        app.launch()
        for _ in 0..<2 {
            XCTAssertTrue(app.buttons["Manage albums"].waitForExistence(timeout: 5))
            app.buttons["Manage albums"].tap()
            XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 5))
            let missing = app.buttons["album-choice-ui-test-album"]
            XCTAssertTrue(missing.waitForExistence(timeout: 5))
            XCTAssertEqual(missing.value as? String, "Selected")
            app.buttons["Retry Photos"].tap()
            XCTAssertEqual(missing.value as? String, "Selected")
            app.buttons["Done"].tap()
            XCTAssertTrue(app.buttons["Manage albums"].waitForExistence(timeout: 5))
            app.terminate()
            app.launchArguments = []
            app.launch()
        }
        app.buttons["Manage albums"].tap()
        let missing = app.buttons["album-choice-ui-test-album"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        missing.tap()
        XCTAssertEqual(missing.value as? String, "Not selected")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.otherElements["empty-albums-state"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.otherElements["empty-albums-state"].waitForExistence(timeout: 5))
    }

    func testHomeUsesPersistedMinuteDuration() {
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-minute-duration"]
        app.launch()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let details = [start.label, start.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(details.contains("1 min per photo"))
    }

    func testGooglePhotosConnectionAndAlbumVisibilityPersistence() {
        // A failed toggle must stop here, rather than making the next tap
        // enable it and producing misleading failures for the opposite state.
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        XCTAssertTrue(app.buttons["Manage albums"].waitForExistence(timeout: 5))
        app.buttons["Manage albums"].tap()
        XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 3))
        var emptyAlbumToggle: XCUIElement { app.switches["Show albums with 0 photos"] }
        XCTAssertTrue(emptyAlbumToggle.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Included with Canvas"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Landscapes"].exists)
        XCTAssertTrue(app.staticTexts["Cityscapes"].exists)
        XCTAssertTrue(app.staticTexts["Abstract"].exists)
        func expectEmptyAlbums(_ value: String) {
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: emptyAlbumToggle
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 5), .completed)
        }
        func toggleEmptyAlbums(to value: String) {
            tapSwitch(emptyAlbumToggle)
            expectEmptyAlbums(value)
        }
        XCTAssertEqual(emptyAlbumToggle.value as? String, "0")
        toggleEmptyAlbums(to: "1")
        app.navigationBars["Choose albums"].buttons["Done"].tap()
        app.terminate()
        // Relaunch without reset and verify the nondefault value: an off
        // value would also pass if persistence silently fell back to defaults.
        app.launchArguments = ["--canvas-ui-home"]
        app.launch()
        XCTAssertTrue(app.buttons["Manage albums"].waitForExistence(timeout: 5))
        app.buttons["Manage albums"].tap()
        XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 3))
        expectEmptyAlbums("1")
        toggleEmptyAlbums(to: "0")
        app.navigationBars["Choose albums"].buttons["Done"].tap()
        app.buttons["Manage albums"].tap()
        XCTAssertTrue(app.navigationBars["Choose albums"].waitForExistence(timeout: 3))
        expectEmptyAlbums("0")
        let albumList = app.collectionViews.firstMatch
        let googleImport = app.buttons["Add or refresh a Google album"]
        for _ in 0..<6 where !googleImport.exists { albumList.swipeUp() }
        XCTAssertTrue(googleImport.waitForExistence(timeout: 3))
        googleImport.tap()
        XCTAssertTrue(app.navigationBars["Google Photos"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Open Google Photos"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "no Google OAuth client")).firstMatch.exists)

        let contributorGuidance = app.staticTexts["google-shared-contributor-guidance"]
        let additiveGuidance = app.staticTexts["google-additive-picker-guidance"]
        let importForm = app.collectionViews.firstMatch
        let sharedHelp = app.buttons["Shared albums and contributions"]
        XCTAssertTrue(sharedHelp.waitForExistence(timeout: 5))
        sharedHelp.tap()
        for _ in 0..<6 where !contributorGuidance.exists || !additiveGuidance.exists { importForm.swipeUp() }
        XCTAssertTrue(contributorGuidance.waitForExistence(timeout: 3))
        XCTAssertTrue(additiveGuidance.waitForExistence(timeout: 3))
        XCTAssertTrue(contributorGuidance.label.contains("Save all"))
        XCTAssertTrue(additiveGuidance.label.contains("previously saved Canvas items stay"))
        XCTAssertTrue(additiveGuidance.label.contains("2,000 items"))

        let appleHelp = app.buttons["Apple Photos copy"]
        for _ in 0..<6 where !appleHelp.isHittable { importForm.swipeUp() }
        appleHelp.tap()
        let appleMirrorGuidance = app.staticTexts["google-apple-photos-mirror-guidance"]
        let fullAccessGuidance = app.staticTexts["google-apple-full-access-guidance"]
        for _ in 0..<8 where !appleMirrorGuidance.exists || !fullAccessGuidance.exists { importForm.swipeUp() }
        XCTAssertTrue(appleMirrorGuidance.waitForExistence(timeout: 3))
        XCTAssertTrue(fullAccessGuidance.waitForExistence(timeout: 3))
        XCTAssertTrue(appleMirrorGuidance.label.contains("All Photos"))
        XCTAssertTrue(appleMirrorGuidance.label.contains("never deletes or replaces Apple Photos assets"))
        XCTAssertTrue(fullAccessGuidance.label.contains("Full Access"))
        XCTAssertTrue(fullAccessGuidance.label.contains("no new Google selection is needed"))
    }

    func testPhysicalWeatherOverlayUsesLiveWeatherKit() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["CANVAS_PHYSICAL_WEATHER_TEST"] == "1",
            "Runs only on a connected physical iPad with location and network access."
        )

        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-home"]
        app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Canvas settings"].waitForExistence(timeout: 3))
        app.staticTexts["Clock & Overlays"].tap()

        // On a landscape iPad, the form occupies only the lower half of the
        // settings sheet. Scroll that form rather than the preview behind it.
        let settingsForm = app.collectionViews.firstMatch
        XCTAssertTrue(settingsForm.waitForExistence(timeout: 3))
        let weatherGroup = settingsForm.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Weather & Visibility")).firstMatch
        for _ in 0..<12 where !weatherGroup.exists { settingsForm.swipeUp() }
        XCTAssertTrue(weatherGroup.waitForExistence(timeout: 3))
        weatherGroup.tap()

        let weatherToggle = app.switches["Current weather (opt-in)"]
        for _ in 0..<4 where !weatherToggle.exists {
            settingsForm.swipeDown()
        }
        XCTAssertTrue(weatherToggle.waitForExistence(timeout: 5))
        guard weatherToggle.exists else { return }
        let wasEnabled = (weatherToggle.value as? String) == "1"
        defer {
            if !wasEnabled {
                for _ in 0..<8 where !weatherToggle.isHittable { settingsForm.swipeDown() }
                if weatherToggle.exists, (weatherToggle.value as? String) == "1" {
                    weatherToggle.tap()
                }
            }
        }
        if !wasEnabled {
            weatherToggle.tap()
            let allowWhileUsing = app.buttons["Allow While Using App"]
            if allowWhileUsing.waitForExistence(timeout: 5) { allowWhileUsing.tap() }
            let allowOnce = app.buttons["Allow Once"]
            if allowOnce.waitForExistence(timeout: 1) { allowOnce.tap() }
        }

        let status = settingsForm.descendants(matching: .any)
            .matching(identifier: "canvas.weather.status").firstMatch
        for _ in 0..<8 where !status.exists { settingsForm.swipeUp() }
        XCTAssertTrue(status.waitForExistence(timeout: 25))
        guard status.exists else { return }
        let isLive = NSPredicate(format: "label == %@", "Weather status: Weather live")
        expectation(for: isLive, evaluatedWith: status)
        waitForExpectations(timeout: 45)
    }

    func testGrantPhotosForStoreCapture() throws {
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: "/tmp/canvas-grant-photos.flag"),
            "Create /tmp/canvas-grant-photos.flag to tap the Photos permission sheet for store capture."
        )
        let app = XCUIApplication()
        app.launchArguments = [
            "--canvas-ui-reset",
            "--canvas-ui-home",
            "--canvas-ui-showcase",
            "--canvas-ui-request-photos"
        ]
        app.launch()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowTitles = ["Allow Full Access", "Allow Access to All Photos"]
        var tapped = false
        for title in allowTitles {
            if app.buttons[title].waitForExistence(timeout: 6) {
                app.buttons[title].tap()
                tapped = true
                break
            }
            if springboard.buttons[title].waitForExistence(timeout: 2) {
                springboard.buttons[title].tap()
                tapped = true
                break
            }
        }
        XCTAssertTrue(tapped || app.buttons["start-your-frame"].waitForExistence(timeout: 8) || app.descendants(matching: .any)["start-your-frame"].waitForExistence(timeout: 2))
        sleep(2)
    }

    func testSlideshowLifecycleStress() throws {
        continueAfterFailure = false
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: "/tmp/canvas-lifecycle-stress.flag"),
            "Create /tmp/canvas-lifecycle-stress.flag to run the longer playback test."
        )
        let app = XCUIApplication()
        app.launchArguments = ["--canvas-ui-reset", "--canvas-ui-home"]
        app.launch()
        XCTAssertTrue(app.buttons["choose-albums-empty-state"].waitForExistence(timeout: 5))
        app.buttons["choose-albums-empty-state"].tap()
        for title in ["Landscapes", "Cityscapes", "Abstract"] {
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            app.staticTexts[title].tap()
        }
        app.buttons["Done"].tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start your frame")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(app.otherElements["Canvas slideshow"].waitForExistence(timeout: 10))
        // Two minutes of timer-driven playback, with screenshots retained for
        // visual confirmation that real media and transitions were exercised.
        for sample in 0..<6 {
            sleep(20)
            XCTAssertEqual(app.state, .runningForeground)
            XCTAssertFalse(app.staticTexts["Choose an album with playable media to start Canvas."].exists)
            XCTAssertFalse(app.staticTexts["Unavailable"].exists)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Sustained slideshow \(sample)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.launchArguments = ["--canvas-ui-play"]
        for cycle in 0..<6 {
            XCUIDevice.shared.press(.home)
            let background = NSPredicate { _, _ in
                app.state == .runningBackground || app.state == .runningBackgroundSuspended
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: background, object: nil)], timeout: 5), .completed)
            sleep(2)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), "Relaunch \(cycle)")
        }
    }

}
