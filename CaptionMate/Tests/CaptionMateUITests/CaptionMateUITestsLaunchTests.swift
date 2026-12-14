//
//  Copyright 2025 Harrison Cho
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

//
//  CaptionMateUITestsLaunchTests.swift
//  CaptionMateUITests
//
//  Created by 조형구 on 2/22/25.
//

import XCTest

final class CaptionMateUITestsLaunchTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testImportPickerFromLaunch() throws {
        // XCTest's global appearance switch waits on unrelated desktop processes.
        // Drive both themes in our own app, using every localization shipped in this build.
        let product = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("CaptionMate.app")
        let bundle = try XCTUnwrap(Bundle(url: product))
        let locales = bundle.localizations.filter { $0 != "Base" }.sorted()
        XCTAssertTrue(Set(["en", "en-GB", "ar", "de", "es", "fr", "hi", "ja", "ko", "pt-BR", "zh-Hans"]).isSubset(of: locales))
        for language in locales {
            let path = try XCTUnwrap(bundle.path(forResource: language, ofType: "lproj"))
            let messages = try XCTUnwrap(Bundle(path: path))
            let title = messages.localizedString(forKey: "Import Files", value: nil, table: nil)
            for theme in ["Light", "Dark"] {
                XCTContext.runActivity(named: "\(language) · \(theme)") { _ in
                    checkPicker(language: language, theme: theme, title: title)
                }
            }
        }
    }

    @MainActor
    private func checkPicker(language: String, theme: String, title: String) {
        let app = XCUIApplication.captionMate(launchArguments: [
            "-AppleLanguages", "(\(language))", "-appLanguage", language, "-appTheme", theme,
        ])
        app.launchFreshForUITest()
        defer { app.terminate() }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 3))
        let importButton = window.buttons["Import File"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        XCTAssertEqual(importButton.label, title)
        let studio = window.buttons["studio.importButton"]
        XCTAssertTrue(studio.isHittable)
        XCTAssertTrue(window.frame.contains(studio.frame))
        XCTAssertFalse(studio.frame.intersects(importButton.frame))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.contains(importButton.frame) && importButton.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed,
                       "Window \(window.frame), import \(importButton.frame)")
        XCTAssertFalse(app.sheets.firstMatch.exists || app.dialogs.firstMatch.exists)
        importButton.click()

        // An open panel can appear in the AX tree before its controls accept keyboard events.
        let picker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType IN %@", [
                XCUIElement.ElementType.sheet.rawValue, XCUIElement.ElementType.dialog.rawValue,
            ]))
            .firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let cancel = picker.buttons["CancelButton"]
        XCTAssertTrue(cancel.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(cancel.isEnabled)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.dialogs.firstMatch.exists || app.sheets.firstMatch.exists)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 3))
        XCTAssertTrue(importButton.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let frame = window.frame
        let startFrame = window.buttons["Start Transcription"].frame
        let projectsFrame = window.buttons["projectLibrary.newButton"].frame
        XCTAssertTrue(frame.contains(startFrame), "Start \(startFrame) outside \(frame)")
        XCTAssertTrue(frame.contains(projectsFrame), "Projects \(projectsFrame) outside \(frame)")

        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "Import picker cancelled after launch · \(language) · \(theme)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
