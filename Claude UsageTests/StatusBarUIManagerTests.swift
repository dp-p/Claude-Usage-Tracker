import XCTest
@testable import Claude_Usage

private final class StatusBarUITestTarget: NSObject {
    @objc func performAction() {}
}

@MainActor
final class StatusBarUIManagerTests: XCTestCase {
    /// Deallocating a main-actor StatusBarUIManager in the test host aborts in the
    /// Swift runtime's isolated-deinit back-deploy shim; keep them for the run.
    private static var retained: [StatusBarUIManager] = []

    func testOnlyLimitingUsesStableDefaultLogoWithoutRenderableAssessment() throws {
        let target = StatusBarUITestTarget()
        let config = configuration(metrics: [MetricIconConfig(metricType: .limiting, isEnabled: true)])
        let manager = makeManager(config: config, target: target)
        defer {
            manager.cleanup()
            withExtendedLifetime(target) {}
        }

        let fallbackButton = try XCTUnwrap(manager.button(for: .session))
        XCTAssertNil(manager.button(for: .limiting))

        for actualUsage in [nil, noCandidatesUsage(), resetPendingUsage()] {
            manager.reconcileVisibleStatusItems(config: config, actualUsage: actualUsage)
            XCTAssertTrue(manager.button(for: .session) === fallbackButton)
            XCTAssertNil(manager.button(for: .limiting))
        }
    }

    func testOnlyLimitingTransitionsBetweenLogoAndStableMetricItem() throws {
        let target = StatusBarUITestTarget()
        let config = configuration(metrics: [MetricIconConfig(metricType: .limiting, isEnabled: true)])
        let manager = makeManager(config: config, target: target)
        defer {
            manager.cleanup()
            withExtendedLifetime(target) {}
        }

        XCTAssertNotNil(manager.button(for: .session))
        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedSessionUsage())

        let limitingButton = try XCTUnwrap(manager.button(for: .limiting))
        XCTAssertNil(manager.button(for: .session))

        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedWeeklyUsage())
        manager.updateConfiguration(
            target: target,
            action: #selector(StatusBarUITestTarget.performAction),
            config: config
        )
        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedSessionUsage())
        XCTAssertTrue(manager.button(for: .limiting) === limitingButton)
        XCTAssertNil(manager.button(for: .session))

        manager.reconcileVisibleStatusItems(config: config, actualUsage: resetPendingUsage())
        XCTAssertNil(manager.button(for: .limiting))
        XCTAssertNotNil(manager.button(for: .session))

        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedWeeklyUsage())
        let restoredLimitingButton = try XCTUnwrap(manager.button(for: .limiting))
        XCTAssertNil(manager.button(for: .session))

        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedSessionUsage())
        XCTAssertTrue(manager.button(for: .limiting) === restoredLimitingButton)
        XCTAssertNil(manager.button(for: .session))
    }

    func testLimitingPlusWeekNeverUsesPlaceholderOrRecreatesWeekItem() throws {
        let target = StatusBarUITestTarget()
        let config = configuration(metrics: [
            MetricIconConfig(metricType: .week, isEnabled: true),
            MetricIconConfig(metricType: .limiting, isEnabled: true)
        ])
        let manager = makeManager(config: config, target: target)
        defer {
            manager.cleanup()
            withExtendedLifetime(target) {}
        }

        let weekButton = try XCTUnwrap(manager.button(for: .week))
        manager.reconcileVisibleStatusItems(config: config, actualUsage: nil)
        XCTAssertTrue(manager.button(for: .week) === weekButton)
        XCTAssertNil(manager.button(for: .session))
        XCTAssertNil(manager.button(for: .limiting))

        manager.reconcileVisibleStatusItems(config: config, actualUsage: exhaustedWeeklyUsage())
        XCTAssertTrue(manager.button(for: .week) === weekButton)
        XCTAssertNotNil(manager.button(for: .limiting))
        XCTAssertNil(manager.button(for: .session))

        let weekOnlyConfig = configuration(metrics: [MetricIconConfig(metricType: .week, isEnabled: true)])
        manager.reconcileVisibleStatusItems(config: weekOnlyConfig, actualUsage: exhaustedWeeklyUsage())
        XCTAssertTrue(manager.button(for: .week) === weekButton)
        XCTAssertNil(manager.button(for: .limiting))
        XCTAssertNil(manager.button(for: .session))
    }

    func testCompositeMultiProfileImagesProducesExpectedSegmentsAndPixels() throws {
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()

        func solidImage(width: CGFloat, height: CGFloat, color: NSColor) -> NSImage {
            let img = NSImage(size: NSSize(width: width, height: height))
            img.lockFocusAtMenuBarScale()
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            img.unlockFocusAtMenuBarScale()
            return img
        }

        let (composite, segments) = StatusBarUIManager.compositeMultiProfileImages([
            (profileId: id1, image: solidImage(width: 10, height: 22, color: .white), slotWidth: 13),
            (profileId: id2, image: solidImage(width: 12, height: 22, color: .white), slotWidth: 13),
            (profileId: id3, image: solidImage(width: 10, height: 22, color: .white), slotWidth: 13)
        ], gap: 6)

        XCTAssertEqual(composite.size, NSSize(width: 51, height: 22))
        XCTAssertEqual(segments, [
            MultiProfileSegment(profileId: id1, minX: 0, width: 13),
            MultiProfileSegment(profileId: id2, minX: 19, width: 13),
            MultiProfileSegment(profileId: id3, minX: 38, width: 13)
        ])

        let rep = try XCTUnwrap(composite.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(CGFloat(rep.pixelsWide), (51 * NSImage.menuBarCanvasScale).rounded(.up))
        let midAlpha = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.alphaComponent)
        XCTAssertGreaterThan(midAlpha, 0.9)
    }

    func testHitTestSegmentAndAnchorRectAccountForButtonPadding() {
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let segments = [
            MultiProfileSegment(profileId: id1, minX: 0, width: 13),
            MultiProfileSegment(profileId: id2, minX: 19, width: 13),
            MultiProfileSegment(profileId: id3, minX: 38, width: 13)
        ]
        // 51pt image centred inside a 67pt button (8pt AppKit padding per side).
        XCTAssertEqual(StatusBarUIManager.hitTestSegment(in: segments, clickX: 2, buttonWidth: 67, imageWidth: 51)?.profileId, id1)
        XCTAssertEqual(StatusBarUIManager.hitTestSegment(in: segments, clickX: 14, buttonWidth: 67, imageWidth: 51)?.profileId, id1)
        XCTAssertEqual(StatusBarUIManager.hitTestSegment(in: segments, clickX: 33.5, buttonWidth: 67, imageWidth: 51)?.profileId, id2)
        XCTAssertEqual(StatusBarUIManager.hitTestSegment(in: segments, clickX: 54, buttonWidth: 67, imageWidth: 51)?.profileId, id3)
        XCTAssertEqual(StatusBarUIManager.hitTestSegment(in: segments, clickX: 66, buttonWidth: 67, imageWidth: 51)?.profileId, id3)

        let bounds = NSRect(x: 0, y: 0, width: 67, height: 24)
        XCTAssertEqual(StatusBarUIManager.anchorRect(for: segments[0], buttonBounds: bounds, imageWidth: 51), NSRect(x: 8, y: 0, width: 13, height: 24))
        XCTAssertEqual(StatusBarUIManager.anchorRect(for: segments[1], buttonBounds: bounds, imageWidth: 51), NSRect(x: 27, y: 0, width: 13, height: 24))
        XCTAssertEqual(StatusBarUIManager.anchorRect(for: segments[2], buttonBounds: bounds, imageWidth: 51), NSRect(x: 46, y: 0, width: 13, height: 24))
    }

    func testMultiProfileSegmentGapIsEightPoints() {
        XCTAssertEqual(StatusBarUIManager.multiProfileSegmentGap, 8)
    }

    func testResolvedClickXPrefersLiveMouseOverSyntheticCenterEvent() {
        let onScreenRect = NSRect(x: 1112, y: 954, width: 55, height: 22)
        let syntheticCenter = NSPoint(x: 27.5, y: 11)

        // Left icon click overrides synthetic center.
        XCTAssertEqual(
            StatusBarUIManager.resolvedClickX(
                mouseScreenPoint: NSPoint(x: 1118, y: 965),
                buttonScreenRect: onScreenRect,
                eventLocationInButton: syntheticCenter
            ),
            6
        )

        // Right icon click overrides synthetic center.
        XCTAssertEqual(
            StatusBarUIManager.resolvedClickX(
                mouseScreenPoint: NSPoint(x: 1160, y: 965),
                buttonScreenRect: onScreenRect,
                eventLocationInButton: syntheticCenter
            ),
            48
        )

        // Unplaced/bogus window rect falls back to eventLocal.x.
        XCTAssertEqual(
            StatusBarUIManager.resolvedClickX(
                mouseScreenPoint: NSPoint(x: 1118, y: 965),
                buttonScreenRect: NSRect(x: 8, y: -11, width: 55, height: 22),
                eventLocationInButton: NSPoint(x: 12, y: 11)
            ),
            12
        )
    }

    private func makeManager(config: MenuBarIconConfiguration, target: StatusBarUITestTarget) -> StatusBarUIManager {
        let manager = StatusBarUIManager()
        Self.retained.append(manager)
        manager.setup(
            target: target,
            action: #selector(StatusBarUITestTarget.performAction),
            config: config
        )
        return manager
    }

    private func configuration(metrics: [MetricIconConfig]) -> MenuBarIconConfiguration {
        MenuBarIconConfiguration(metrics: metrics)
    }

    private func noCandidatesUsage() -> ClaudeUsage {
        var usage = ClaudeUsage.empty
        usage.hasSessionLimit = false
        usage.hasWeeklyLimit = false
        return usage
    }

    private func resetPendingUsage() -> ClaudeUsage {
        var usage = exhaustedSessionUsage()
        usage.sessionResetTime = Date().addingTimeInterval(-60)
        return usage
    }

    private func exhaustedSessionUsage() -> ClaudeUsage {
        var usage = ClaudeUsage.empty
        usage.hasSessionLimit = true
        usage.hasWeeklyLimit = false
        usage.sessionPercentage = 100
        usage.sessionResetTime = Date().addingTimeInterval(3600)
        return usage
    }

    private func exhaustedWeeklyUsage() -> ClaudeUsage {
        var usage = ClaudeUsage.empty
        usage.hasSessionLimit = false
        usage.hasWeeklyLimit = true
        usage.weeklyPercentage = 100
        usage.weeklyResetTime = Date().addingTimeInterval(86400)
        return usage
    }
}
