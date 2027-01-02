//
//  StatusBarUIManager.swift
//  Claude Usage
//
//  Created by Claude Code on 2025-12-27.
//

import Cocoa
import Combine

/// Horizontal hit-test and popover-anchor slice inside the combined multi-profile status item.
struct MultiProfileSegment: Equatable {
    let profileId: UUID
    let minX: CGFloat
    let width: CGFloat
    var midX: CGFloat { minX + width / 2 }
}

/// Manages multiple menu bar status items for different metrics
final class StatusBarUIManager {
    // Dictionary to hold multiple status items keyed by metric type (single profile mode)
    private var statusItems: [MenuBarMetricType: NSStatusItem] = [:]
    private var defaultLogoStatusItem: NSStatusItem?

    // Dictionary to hold fallback/placeholder status items keyed by profile ID (multi-profile mode)
    private var multiProfileStatusItems: [UUID: NSStatusItem] = [:]

    // Single combined status item holding all selected profiles tightly spaced side-by-side
    private var combinedMultiProfileStatusItem: NSStatusItem?
    private var multiProfileSegments: [MultiProfileSegment] = []
    private var combinedMultiProfileImageWidth: CGFloat = 0
    private var lastLoggedCombinedButtonScreenRect: NSRect?


    // Current display mode
    private var isMultiProfileMode: Bool = false

    private var appearanceObservers: [NSKeyValueObservation] = []
    private var buttonAppearanceObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var appearanceTracker = MenuBarAppearanceTracker()
    private var appearanceDebounceTimer: Timer?

    // Image cache to avoid redundant button.image assignments (which trigger KVO)
    private var lastImageData: [ObjectIdentifier: Data] = [:]

    // Icon renderer for creating menu bar images
    private let renderer = MenuBarIconRenderer.shared
    private weak var statusItemTarget: AnyObject?
    private var statusItemAction: Selector?

    weak var delegate: StatusBarUIManagerDelegate?

    // MARK: - Stable autosaveName helpers

    /// Base prefix for all status item autosave names.
    /// Ice (icemenubar.app) and macOS use autosaveName to persist item positions.
    private static let autosavePrefix = "claudeUsageTracker"

    /// Returns a stable autosaveName for a single-profile metric item
    private static func autosaveName(for metricType: MenuBarMetricType) -> NSStatusItem.AutosaveName {
        return "\(autosavePrefix).metric.\(metricType.rawValue)"
    }

    /// Returns a stable autosaveName for a multi-profile item by profile ID
    private static func autosaveName(forProfileId id: UUID) -> NSStatusItem.AutosaveName {
        return "\(autosavePrefix).multiProfile.\(id.uuidString)"
    }
    /// Returns a stable autosaveName for the combined multi-profile block
    private static let combinedMultiProfileAutosaveName: NSStatusItem.AutosaveName = "\(autosavePrefix).multiProfile.combined"
    /// Returns a stable autosaveName for the default logo (no credentials)
    private static let defaultLogoAutosaveName: NSStatusItem.AutosaveName = "\(autosavePrefix).defaultLogo"

    /// Horizontal gap between adjacent profiles inside the combined multi-profile status item.
    static let multiProfileSegmentGap: CGFloat = 8

    /// Fixed placeholder length for freshly-created multi-profile status items. Creating
    /// them at a concrete length (rather than .variableLength) avoids the macOS 26 (Tahoe)
    /// recursive variable-width NSISEngine solve during a multi-item rebuild (profile
    /// switch). updateMultiProfileButtons replaces it with the real coarse-rounded width.
    private static let multiProfilePlaceholderLength: CGFloat = 16

    // MARK: - Multi-profile identity helpers

    /// Well-known placeholder UUID used for the default logo in multi-profile mode
    private static let defaultLogoPlaceholderUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    // MARK: - Initialization

    init() {}

    // MARK: - Setup

    /// Sets up status bar items based on configuration
    func setup(target: AnyObject, action: Selector, config: MenuBarIconConfiguration) {
        statusItemTarget = target
        statusItemAction = action

        // Remove all existing items first
        cleanup()

        // Check if there are any enabled metrics
        if config.enabledMetrics.isEmpty {
            createDefaultLogoStatusItem()
            LoggingService.shared.logUIEvent("Status bar initialized with default app logo (no credentials)")
        } else {
            // Create status items for enabled metrics
            for metricConfig in config.enabledMetrics where metricConfig.metricType != .limiting {
                let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                statusItem.autosaveName = Self.autosaveName(for: metricConfig.metricType)
                // Override any persisted false from a prior cmd-drag.
                statusItem.isVisible = true

                if let button = statusItem.button {
                    button.action = action
                    button.target = target
                    button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                } else {
                    LoggingService.shared.logWarning("Status bar button is nil for \(metricConfig.metricType.displayName) - screens: \(NSScreen.screens.count)")
                }

                statusItems[metricConfig.metricType] = statusItem
            }

            LoggingService.shared.logUIEvent("Status bar initialized with \(config.enabledMetrics.count) metrics")
        }

        reconcileDefaultLogoStatusItem()
        observeAppearanceChanges()
    }

    /// Updates status bar items based on new configuration (incremental approach)
    func updateConfiguration(target: AnyObject, action: Selector, config: MenuBarIconConfiguration) {
        statusItemTarget = target
        statusItemAction = action

        // Determine what the new set of items should be
        let newMetricTypes: Set<MenuBarMetricType>
        if config.enabledMetrics.isEmpty {
            // No credentials/metrics - show default app logo using .session as placeholder
            newMetricTypes = [.session]
        } else {
            newMetricTypes = Set(config.enabledMetrics.map { $0.metricType })
        }

        if config.enabledMetrics.isEmpty, let statusItem = statusItems[.session] {
            defaultLogoStatusItem = statusItem
            statusItem.autosaveName = Self.defaultLogoAutosaveName
        } else if newMetricTypes.contains(.session), let statusItem = defaultLogoStatusItem {
            statusItem.autosaveName = Self.autosaveName(for: .session)
            defaultLogoStatusItem = nil
        }

        let currentMetricTypes = Set(statusItems.keys)

        // Step 1: Remove items that are no longer needed
        let itemsToRemove = currentMetricTypes.subtracting(newMetricTypes)
        for metricType in itemsToRemove {
            removeStatusItem(for: metricType)
        }

        // Step 2: Add items that are new
        let itemsToAdd = newMetricTypes.subtracting(currentMetricTypes).subtracting([.limiting])
        for metricType in itemsToAdd {
            if config.enabledMetrics.isEmpty {
                createDefaultLogoStatusItem()
                continue
            }

            let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.autosaveName = Self.autosaveName(for: metricType)
            // Override any persisted false from a prior cmd-drag.
            statusItem.isVisible = true

            if let button = statusItem.button {
                button.action = action
                button.target = target
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }

            statusItems[metricType] = statusItem
            LoggingService.shared.logUIEvent("Created status item for \(metricType.displayName)")
        }

        // Step 3: Items that already exist don't need recreation, just keep them
        // Their images will be updated by updateAllButtons() or updateButton()

        reconcileDefaultLogoStatusItem()
        LoggingService.shared.logUIEvent("Status bar configuration updated: removed=\(itemsToRemove.count), added=\(itemsToAdd.count), kept=\(currentMetricTypes.intersection(newMetricTypes).count)")
    }

    func cleanup() {
        appearanceObservers.forEach { $0.invalidate() }
        appearanceObservers.removeAll()

        // Clean up single profile status items
        for (_, statusItem) in statusItems {
            // Clear button references first
            if let button = statusItem.button {
                button.image = nil
                button.action = nil
                button.target = nil
            }
            // Then remove from status bar
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItems.removeAll()
        defaultLogoStatusItem = nil

        // Clean up multi-profile status items
        for (_, statusItem) in multiProfileStatusItems {
            if let button = statusItem.button {
                button.image = nil
                button.action = nil
                button.target = nil
            }
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        multiProfileStatusItems.removeAll()

        if let combinedItem = combinedMultiProfileStatusItem {
            if let button = combinedItem.button {
                button.image = nil
                button.action = nil
                button.target = nil
            }
            NSStatusBar.system.removeStatusItem(combinedItem)
            combinedMultiProfileStatusItem = nil
        }
        multiProfileSegments.removeAll()
        combinedMultiProfileImageWidth = 0

        isMultiProfileMode = false

        LoggingService.shared.logUIEvent("Status bar cleaned up")
    }

    // MARK: - Multi-Profile Mode

    /// Sets up status bar for multi-profile display mode
    func setupMultiProfile(profiles: [Profile], target: AnyObject, action: Selector) {
        // Clean up existing items
        cleanup()

        isMultiProfileMode = true

        // Filter to only profiles selected for display
        let selectedProfiles = profiles.filter { $0.isSelectedForDisplay }

        if selectedProfiles.isEmpty {
            // No profiles selected - show default logo
            let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.autosaveName = Self.defaultLogoAutosaveName
            // Override any persisted false from a prior cmd-drag.
            statusItem.isVisible = true
            if let button = statusItem.button {
                button.action = action
                button.target = target
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                button.title = ""
            } else {
                LoggingService.shared.logWarning("Multi-profile status bar button is nil - screens: \(NSScreen.screens.count)")
            }
            // Use a well-known placeholder UUID for default logo (stable across calls)
            multiProfileStatusItems[Self.defaultLogoPlaceholderUUID] = statusItem
            LoggingService.shared.logUIEvent("Multi-profile: No profiles selected, showing default logo")
        } else {
            ensureCombinedMultiProfileStatusItem(target: target, action: action)
            LoggingService.shared.logUIEvent("Multi-profile: Created combined status item for \(selectedProfiles.count) profiles")
        }

        observeAppearanceChanges()
    }

    private func ensureCombinedMultiProfileStatusItem(target: AnyObject, action: Selector) {
        if let placeholder = multiProfileStatusItems.removeValue(forKey: Self.defaultLogoPlaceholderUUID) {
            if let button = placeholder.button {
                button.image = nil
                button.action = nil
                button.target = nil
            }
            NSStatusBar.system.removeStatusItem(placeholder)
        }

        if let existing = combinedMultiProfileStatusItem {
            existing.isVisible = true
            if let button = existing.button {
                button.action = action
                button.target = target
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
            return
        }

        // Fixed placeholder length avoids the macOS 26 recursive variable-width solve;
        // updateMultiProfileButtons pins the real composite width.
        let statusItem = NSStatusBar.system.statusItem(withLength: Self.multiProfilePlaceholderLength)
        statusItem.autosaveName = Self.combinedMultiProfileAutosaveName
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.action = action
            button.target = target
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
        } else {
            LoggingService.shared.logWarning("Multi-profile combined status bar button is nil - screens: \(NSScreen.screens.count)")
        }
        combinedMultiProfileStatusItem = statusItem
    }

    /// Incrementally updates multi-profile status items without destroying existing ones.
    func updateMultiProfileConfiguration(profiles: [Profile], target: AnyObject, action: Selector) {
        guard isMultiProfileMode else {
            setupMultiProfile(profiles: profiles, target: target, action: action)
            return
        }

        let selectedProfiles = profiles.filter { $0.isSelectedForDisplay }
        if selectedProfiles.isEmpty {
            if let combined = combinedMultiProfileStatusItem {
                if let button = combined.button {
                    button.image = nil
                    button.action = nil
                    button.target = nil
                }
                NSStatusBar.system.removeStatusItem(combined)
                combinedMultiProfileStatusItem = nil
                multiProfileSegments.removeAll()
                combinedMultiProfileImageWidth = 0
            }
            if multiProfileStatusItems[Self.defaultLogoPlaceholderUUID] == nil {
                let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                statusItem.autosaveName = Self.defaultLogoAutosaveName
                statusItem.isVisible = true
                if let button = statusItem.button {
                    button.action = action
                    button.target = target
                    button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                    button.title = ""
                }
                multiProfileStatusItems[Self.defaultLogoPlaceholderUUID] = statusItem
                LoggingService.shared.logUIEvent("Multi-profile: Added default logo")
            }
        } else {
            ensureCombinedMultiProfileStatusItem(target: target, action: action)
        }

        LoggingService.shared.logUIEvent("Multi-profile config updated: selected=\(selectedProfiles.count)")
    }

    /// Combines per-profile images into one Retina menu bar image with fixed slot spacing.
    static func compositeMultiProfileImages(
        _ items: [(profileId: UUID, image: NSImage, slotWidth: CGFloat)],
        gap: CGFloat = multiProfileSegmentGap
    ) -> (image: NSImage, segments: [MultiProfileSegment]) {
        guard !items.isEmpty else {
            return (NSImage(size: NSSize(width: 1, height: 1)), [])
        }

        let totalWidth = ceil(items.reduce(CGFloat(0)) { $0 + $1.slotWidth } + CGFloat(max(0, items.count - 1)) * gap)
        let totalHeight = max(1, items.map { $0.image.size.height }.max() ?? 1)
        let composite = NSImage(size: NSSize(width: totalWidth, height: totalHeight))
        let canvasScale = NSImage.menuBarCanvasScale

        composite.lockFocusAtMenuBarScale()
        defer { composite.unlockFocusAtMenuBarScale() }

        var segments: [MultiProfileSegment] = []
        var cursorX: CGFloat = 0
        for item in items {
            let drawSize = item.image.size
            let originX = ((cursorX + (item.slotWidth - drawSize.width) / 2) * canvasScale).rounded() / canvasScale
            let originY = (((totalHeight - drawSize.height) / 2) * canvasScale).rounded() / canvasScale
            item.image.draw(
                in: NSRect(x: originX, y: originY, width: drawSize.width, height: drawSize.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
            segments.append(MultiProfileSegment(profileId: item.profileId, minX: cursorX, width: item.slotWidth))
            cursorX += item.slotWidth + gap
        }

        return (composite, segments)
    }

    /// Picks the segment whose center is closest to `clickX` inside the combined status button.
    static func hitTestSegment(
        in segments: [MultiProfileSegment],
        clickX: CGFloat,
        buttonWidth: CGFloat,
        imageWidth: CGFloat
    ) -> MultiProfileSegment? {
        guard !segments.isEmpty else { return nil }
        let horizontalInset = max(0, (buttonWidth - imageWidth) / 2)
        let localX = clickX - horizontalInset
        return segments.min(by: { abs($0.midX - localX) < abs($1.midX - localX) })
    }

    /// Resolves the click's X coordinate inside the combined status button.
    /// On macOS 27 FrontBoard-backed menu bar items, synthetic events can report the
    /// button center instead of the real pointer position, so prefer live screen coords
    /// when the button reports a plausible on-screen frame.
    static func resolvedClickX(
        mouseScreenPoint: NSPoint?,
        buttonScreenRect: NSRect?,
        eventLocationInButton: NSPoint?
    ) -> CGFloat? {
        if let mouse = mouseScreenPoint,
           let rect = buttonScreenRect,
           rect.width > 0,
           rect.height > 0,
           abs(mouse.x - rect.midX) <= max(rect.width, 120),
           abs(mouse.y - rect.midY) <= max(rect.height * 3, 80) {
            return mouse.x - rect.minX
        }
        return eventLocationInButton?.x
    }

    /// Computes the button-local rect spanning `segment` for anchoring a popover directly beneath its icon.
    static func anchorRect(
        for segment: MultiProfileSegment,
        buttonBounds: NSRect,
        imageWidth: CGFloat
    ) -> NSRect {
        let horizontalInset = max(0, (buttonBounds.width - imageWidth) / 2)
        return NSRect(x: horizontalInset + segment.minX, y: 0, width: segment.width, height: buttonBounds.height)
    }

    /// Adds a thin green underline to an image to indicate the active profile
    private func addGreenUnderline(to image: NSImage) -> NSImage {
        let newImage = NSImage(size: image.size)
        newImage.lockFocusAtMenuBarScale()
        defer { newImage.unlockFocusAtMenuBarScale() }
        // Shift content up 2px to create a 1px gap above the underline
        image.draw(at: NSPoint(x: 0, y: 2), from: .zero, operation: .copy, fraction: 1.0)
        NSColor.systemGreen.setFill()
        NSBezierPath(rect: NSRect(x: 1, y: 0, width: image.size.width - 2, height: 1)).fill()
        return newImage
    }

    /// Updates the combined multi-profile status item with tightly spaced per-profile slices.
    func updateMultiProfileButtons(profiles: [Profile], config: MultiProfileDisplayConfig, activeProfileId: UUID? = nil) {
        guard isMultiProfileMode else { return }

        let selectedProfiles = profiles.filter { $0.isSelectedForDisplay }
        guard !selectedProfiles.isEmpty,
              let statusItem = combinedMultiProfileStatusItem,
              let button = statusItem.button else {
            return
        }

        // Get actual menu bar appearance from the button (based on wallpaper, not system mode)
        let menuBarIsDark = resolveMenuBarIsDark(for: button)
        let useMonochrome = config.useSystemColor
        var hasAnyActiveUnderline = false
        var compositeInputs: [(profileId: UUID, image: NSImage, slotWidth: CGFloat)] = []

        for profile in selectedProfiles {
            // Get usage data for this profile
            let usage = profile.claudeUsage ?? ClaudeUsage.empty
            let showRemaining = config.showRemainingPercentage
            let workingTimeSchedule = config.workingTimeSchedule.active

            let hasSessionLimit = usage.hasSessionLimit && config.showSession
            let showWeek = config.showWeek && hasSessionLimit
            let monthlySpendPercentage = usage.reportedMonthlySpendPercentage(targetCents: profile.monthlySpendLimitCents)
            let monthWindow = monthlySpendPercentage != nil ? ClaudeUsage.currentMonthWindow() : nil

            // Calculate percentages
            let sessionUsed = hasSessionLimit
                ? usage.effectiveSessionPercentage
                : monthlySpendPercentage ?? usage.weeklyPercentage
            let weekUsed = usage.weeklyPercentage

            let sessionDisplay = UsageStatusCalculator.getDisplayPercentage(
                usedPercentage: sessionUsed,
                showRemaining: showRemaining
            )
            let weekDisplay = UsageStatusCalculator.getDisplayPercentage(
                usedPercentage: weekUsed,
                showRemaining: showRemaining
            )

            let sessionElapsed: Double?
            if hasSessionLimit {
                sessionElapsed = UsageStatusCalculator.elapsedFraction(
                    resetTime: usage.knownSessionResetTime,
                    duration: Constants.sessionWindow,
                    showRemaining: false,
                    workingTimeSchedule: workingTimeSchedule
                )
            } else if let monthWindow {
                sessionElapsed = UsageStatusCalculator.elapsedFraction(
                    resetTime: monthWindow.resetTime,
                    duration: monthWindow.duration,
                    showRemaining: false
                )
            } else {
                sessionElapsed = UsageStatusCalculator.elapsedFraction(
                    resetTime: usage.knownWeeklyResetTime,
                    duration: Constants.weeklyWindow,
                    showRemaining: false,
                    excludingWeekends: config.excludeWeekendsFromWeeklyPace,
                    workingTimeSchedule: workingTimeSchedule
                )
            }
            let weekElapsed = UsageStatusCalculator.elapsedFraction(
                resetTime: usage.knownWeeklyResetTime,
                duration: Constants.weeklyWindow,
                showRemaining: false,
                excludingWeekends: config.excludeWeekendsFromWeeklyPace,
                workingTimeSchedule: workingTimeSchedule
            )
            let sessionStatus = UsageStatusCalculator.calculateStatus(
                usedPercentage: sessionUsed,
                showRemaining: showRemaining,
                elapsedFraction: config.usePaceColoring ? sessionElapsed : nil
            )
            let weekStatus = UsageStatusCalculator.calculateStatus(
                usedPercentage: weekUsed,
                showRemaining: showRemaining,
                elapsedFraction: config.usePaceColoring ? weekElapsed : nil
            )

            let sessionMarker: CGFloat? = config.showTimeMarker
                ? sessionElapsed.map { CGFloat(showRemaining ? 1.0 - $0 : $0) }
                : nil
            let weekMarker: CGFloat? = config.showTimeMarker
                ? weekElapsed.map { CGFloat(showRemaining ? 1.0 - $0 : $0) }
                : nil

            let sessionPaceStatus: PaceStatus? = {
                guard config.showPaceMarker, let elapsed = sessionElapsed else { return nil }
                return PaceStatus.calculate(usedPercentage: sessionUsed, elapsedFraction: elapsed)
            }()
            let weekPaceStatus: PaceStatus? = {
                guard config.showPaceMarker, let elapsed = weekElapsed else { return nil }
                return PaceStatus.calculate(usedPercentage: weekUsed, elapsedFraction: elapsed)
            }()

            let profileLabel: MultiProfileLabel?
            switch config.profileLabelStyle {
            case .none:
                profileLabel = nil
            case .text:
                profileLabel = .text(profile.name)
            case .providerIcon:
                profileLabel = .providerIcon(profile.provider)
            }

            let image: NSImage
            switch config.iconStyle {
            case .concentric:
                if let profileLabel {
                    image = renderer.createConcentricIconWithLabel(
                        sessionPercentage: sessionDisplay,
                        weekPercentage: showWeek ? weekDisplay : 0,
                        sessionStatus: sessionStatus,
                        weekStatus: weekStatus,
                        label: profileLabel,
                        monochromeMode: useMonochrome,
                        isDarkMode: menuBarIsDark,
                        useSystemColor: false,
                        sessionTimeMarker: sessionMarker,
                        weekTimeMarker: showWeek ? weekMarker : nil,
                        sessionPaceStatus: sessionPaceStatus,
                        weekPaceStatus: showWeek ? weekPaceStatus : nil,
                        showPaceMarker: config.showPaceMarker,
                        showWeek: showWeek
                    )
                } else {
                    image = renderer.createConcentricIcon(
                        sessionPercentage: sessionDisplay,
                        weekPercentage: showWeek ? weekDisplay : 0,
                        sessionStatus: sessionStatus,
                        weekStatus: weekStatus,
                        profileGlyph: ProfileGlyph(profile: profile),
                        monochromeMode: useMonochrome,
                        isDarkMode: menuBarIsDark,
                        useSystemColor: false,
                        sessionTimeMarker: sessionMarker,
                        weekTimeMarker: showWeek ? weekMarker : nil,
                        sessionPaceStatus: sessionPaceStatus,
                        weekPaceStatus: showWeek ? weekPaceStatus : nil,
                        showPaceMarker: config.showPaceMarker,
                        showWeek: showWeek
                    )
                }
            case .progressBar:
                image = renderer.createMultiProfileProgressBar(
                    sessionPercentage: sessionDisplay,
                    weekPercentage: showWeek ? weekDisplay : nil,
                    sessionStatus: sessionStatus,
                    weekStatus: weekStatus,
                    label: profileLabel,
                    monochromeMode: useMonochrome,
                    isDarkMode: menuBarIsDark,
                    useSystemColor: false,
                    sessionTimeMarker: sessionMarker,
                    weekTimeMarker: showWeek ? weekMarker : nil,
                    sessionPaceStatus: sessionPaceStatus,
                    weekPaceStatus: showWeek ? weekPaceStatus : nil,
                    showPaceMarker: config.showPaceMarker
                )
            case .compact:
                image = renderer.createCompactDot(
                    percentage: sessionDisplay,
                    status: sessionStatus,
                    label: profileLabel,
                    monochromeMode: useMonochrome,
                    isDarkMode: menuBarIsDark,
                    useSystemColor: false,
                    paceStatus: sessionPaceStatus,
                    showPaceMarker: config.showPaceMarker
                )
            case .percentage:
                image = renderer.createMultiProfilePercentage(
                    sessionPercentage: sessionDisplay,
                    weekPercentage: showWeek ? weekDisplay : nil,
                    sessionStatus: sessionStatus,
                    weekStatus: weekStatus,
                    label: profileLabel,
                    monochromeMode: useMonochrome,
                    isDarkMode: menuBarIsDark,
                    useSystemColor: false,
                    sessionPaceStatus: sessionPaceStatus,
                    weekPaceStatus: showWeek ? weekPaceStatus : nil,
                    showPaceMarker: config.showPaceMarker,
                    reserveWeekWidth: config.showWeek && config.showSession
                )
            }

            let itemImage: NSImage
            if profile.id == activeProfileId && config.showActiveProfileIndicator {
                itemImage = addGreenUnderline(to: image)
                hasAnyActiveUnderline = true
            } else {
                itemImage = image
            }

            let slotWidth: CGFloat
            if config.iconStyle == .percentage {
                let singleBaseWidth: CGFloat = config.profileLabelStyle == .providerIcon ? 13 : 16
                let baseWidth: CGFloat = showWeek ? 36 : singleBaseWidth
                let paceExtra: CGFloat = config.showPaceMarker ? 6 : 0
                slotWidth = max(baseWidth + paceExtra, MenuBarItemLength.stable(imageWidth: itemImage.size.width))
            } else {
                slotWidth = MenuBarItemLength.stable(imageWidth: itemImage.size.width)
            }

            compositeInputs.append((profileId: profile.id, image: itemImage, slotWidth: slotWidth))
        }

        let (compositeImage, segments) = Self.compositeMultiProfileImages(compositeInputs, gap: Self.multiProfileSegmentGap)
        compositeImage.isTemplate = useMonochrome && !config.showPaceMarker && !hasAnyActiveUnderline
        multiProfileSegments = segments
        combinedMultiProfileImageWidth = compositeImage.size.width

        // Pin an explicit length to avoid the macOS 26 recursive variable-width solve.
        let stableLength = MenuBarItemLength.stable(imageWidth: compositeImage.size.width)
        if abs(statusItem.length - stableLength) > 0.5 {
            statusItem.length = stableLength
        }
        button.image = compositeImage

        if let screenRect = button.window.map({ $0.convertToScreen(button.convert(button.bounds, to: nil)) }),
           screenRect != lastLoggedCombinedButtonScreenRect {
            lastLoggedCombinedButtonScreenRect = screenRect
            LoggingService.shared.logUIEvent("Multi-profile combined button screenRect=\(screenRect) bounds=\(button.bounds) imageWidth=\(compositeImage.size.width)")
        }
    }

    /// Checks if currently in multi-profile mode
    var isInMultiProfileMode: Bool {
        return isMultiProfileMode
    }

    /// Checks if status bar has at least one valid button (for headless mode detection)
    var hasValidStatusBar: Bool {
        for (_, statusItem) in statusItems {
            if statusItem.button != nil {
                return true
            }
        }
        if combinedMultiProfileStatusItem?.button != nil {
            return true
        }
        for (_, statusItem) in multiProfileStatusItems {
            if statusItem.button != nil {
                return true
            }
        }
        return false
    }

    func rekeyMultiProfileItem(from oldId: UUID, to newId: UUID) {
        guard oldId != newId else { return }
        if let index = multiProfileSegments.firstIndex(where: { $0.profileId == oldId }),
           !multiProfileSegments.contains(where: { $0.profileId == newId }) {
            let old = multiProfileSegments[index]
            multiProfileSegments[index] = MultiProfileSegment(profileId: newId, minX: old.minX, width: old.width)
        }
        if multiProfileStatusItems[newId] == nil,
           let item = multiProfileStatusItems.removeValue(forKey: oldId) {
            multiProfileStatusItems[newId] = item
        }
    }

    func button(for profileId: UUID) -> NSStatusBarButton? {
        if let combinedButton = combinedMultiProfileStatusItem?.button,
           multiProfileSegments.contains(where: { $0.profileId == profileId }) {
            return combinedButton
        }
        if let itemButton = multiProfileStatusItems[profileId]?.button {
            return itemButton
        }
        return combinedMultiProfileStatusItem?.button
    }

    /// Find which profile ID owns the clicked region of `sender` (multi-profile mode).
    func profileId(for sender: NSStatusBarButton?, event: NSEvent? = nil) -> UUID? {
        guard let sender = sender else { return nil }

        if sender === combinedMultiProfileStatusItem?.button {
            if let event {
                let buttonScreenRect = sender.window.map { $0.convertToScreen(sender.convert(sender.bounds, to: nil)) }
                let mouseScreen = NSEvent.mouseLocation
                let eventLocal = sender.convert(event.locationInWindow, from: nil)
                let clickX = Self.resolvedClickX(
                    mouseScreenPoint: mouseScreen,
                    buttonScreenRect: buttonScreenRect,
                    eventLocationInButton: eventLocal
                )
                LoggingService.shared.log("Multi-profile click hit-test: mouse=\(mouseScreen), buttonScreen=\(String(describing: buttonScreenRect)), eventLocal=\(eventLocal), resolvedX=\(String(describing: clickX)), bounds=\(sender.bounds)")
                if let clickX {
                    return Self.hitTestSegment(
                        in: multiProfileSegments,
                        clickX: clickX,
                        buttonWidth: sender.bounds.width,
                        imageWidth: combinedMultiProfileImageWidth
                    )?.profileId
                }
            }
            return multiProfileSegments.first?.profileId
        }

        for (profileId, statusItem) in multiProfileStatusItems {
            if statusItem.button === sender {
                return profileId
            }
        }
        return nil
    }

    /// Button-local rect where a popover for `profileId` should anchor inside `button`.
    func popoverAnchorRect(for profileId: UUID?, in button: NSStatusBarButton) -> NSRect {
        guard button === combinedMultiProfileStatusItem?.button,
              let profileId,
              let segment = multiProfileSegments.first(where: { $0.profileId == profileId }) else {
            return button.bounds
        }
        return Self.anchorRect(for: segment, buttonBounds: button.bounds, imageWidth: combinedMultiProfileImageWidth)
    }

    // MARK: - UI Updates

    private func removeStatusItem(for metricType: MenuBarMetricType) {
        guard let statusItem = statusItems.removeValue(forKey: metricType) else { return }
        if defaultLogoStatusItem === statusItem {
            defaultLogoStatusItem = nil
        }
        if let button = statusItem.button {
            button.image = nil
            button.action = nil
            button.target = nil
        }
        NSStatusBar.system.removeStatusItem(statusItem)
        LoggingService.shared.logUIEvent("Removed status item for \(metricType.displayName)")
    }

    private func createDefaultLogoStatusItem() {
        guard defaultLogoStatusItem == nil,
              let target = statusItemTarget,
              let action = statusItemAction else { return }

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.defaultLogoAutosaveName
        statusItem.isVisible = true
        defaultLogoStatusItem = statusItem
        statusItems[.session] = statusItem

        if let button = statusItem.button {
            button.action = action
            button.target = target
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
            let logoImage = renderer.createDefaultAppLogo(isDarkMode: resolveMenuBarIsDark(for: button))
            logoImage.isTemplate = true
            setButtonImage(button, image: logoImage)
        } else {
            LoggingService.shared.logWarning("Status bar button is nil - screens: \(NSScreen.screens.count)")
        }
        LoggingService.shared.logUIEvent("Created default app logo status item")
    }

    private func removeDefaultLogoStatusItem() {
        guard defaultLogoStatusItem != nil else { return }
        removeStatusItem(for: .session)
    }

    private func reconcileDefaultLogoStatusItem() {
        let hasMetricItems = statusItems.contains { $0.value !== defaultLogoStatusItem }
        if hasMetricItems {
            removeDefaultLogoStatusItem()
        } else if defaultLogoStatusItem == nil {
            createDefaultLogoStatusItem()
        }
    }

    private func reconcileLimitingStatusItem(
        config: MenuBarIconConfiguration,
        actualUsage: ClaudeUsage?
    ) {
        let isEnabled = config.config(for: .limiting)?.isEnabled == true
        let assessment = isEnabled
            ? LimitingQuotaEvaluator.select(
                usage: actualUsage,
                workingTimeSchedule: config.workingTimeSchedule,
                excludeWeekends: config.excludeWeekendsFromWeeklyPace
            )
            : nil
        guard assessment != nil else {
            removeStatusItem(for: .limiting)
            return
        }
        removeDefaultLogoStatusItem()
        guard statusItems[.limiting] == nil,
              let target = statusItemTarget,
              let action = statusItemAction else { return }

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.autosaveName(for: .limiting)
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.action = action
            button.target = target
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
        }
        statusItems[.limiting] = statusItem
        LoggingService.shared.logUIEvent("Created status item for \(MenuBarMetricType.limiting.displayName)")
    }

    func reconcileVisibleStatusItems(
        config: MenuBarIconConfiguration,
        actualUsage: ClaudeUsage?
    ) {
        reconcileLimitingStatusItem(config: config, actualUsage: actualUsage)
        reconcileDefaultLogoStatusItem()
    }

    /// Updates all status bar buttons based on current usage data
    func updateAllButtons(
        usage: ClaudeUsage,
        actualUsage: ClaudeUsage?,
        apiUsage: APIUsage?
    ) {
        // Get config from active profile, adjusted for the plan's limits
        let profile = ProfileManager.shared.activeProfile
        let config = (profile?.iconConfig ?? .default).effective(for: usage)

        // Keep the render path aligned with ClaudeAPIService/MenuBarManager auth
        // fallback logic so users authenticated only via `claude login` don't
        // periodically repaint to the default logo after successful refreshes.
        let hasAnyCredentials = hasAnyAvailableCredentials(for: profile)
        reconcileVisibleStatusItems(
            config: config,
            actualUsage: hasAnyCredentials ? actualUsage : nil
        )
        if !hasAnyCredentials || config.enabledMetrics.isEmpty {
            // Show default app logo
            if let statusItem = statusItems[.session],  // We use .session as placeholder key
               let button = statusItem.button {
                // Get actual menu bar appearance from the button
                let menuBarIsDark = resolveMenuBarIsDark(for: button)
                let logoImage = renderer.createDefaultAppLogo(isDarkMode: menuBarIsDark)
                logoImage.isTemplate = true  // Let macOS handle the color
                setButtonImage(button, image: logoImage)
            }
            return
        }

        // Normal metric display
        for metricConfig in config.enabledMetrics {
            guard let statusItem = statusItems[metricConfig.metricType],
                  let button = statusItem.button else {
                continue
            }

            // Get actual menu bar appearance from the button
            let menuBarIsDark = resolveMenuBarIsDark(for: button)

            // Create image directly using our renderer
            guard let image = renderer.createImage(
                for: metricConfig.metricType,
                config: metricConfig,
                globalConfig: config,
                usage: usage,
                actualUsage: actualUsage,
                apiUsage: apiUsage,
                isDarkMode: menuBarIsDark,
                colorMode: config.colorMode,
                singleColorHex: config.singleColorHex,
                showIconName: config.showIconNames,
                showNextSessionTime: metricConfig.showNextSessionTime,
                monthlySpendTargetCents: profile?.monthlySpendLimitCents
            ) else {
                if metricConfig.metricType == .limiting {
                    removeStatusItem(for: .limiting)
                }
                continue
            }

            image.isTemplate = config.colorMode == .monochrome && !config.showPaceMarker
            button.image = image
        }
        reconcileDefaultLogoStatusItem()
    }

    /// Updates a specific metric's button
    func updateButton(
        for metricType: MenuBarMetricType,
        usage: ClaudeUsage,
        actualUsage: ClaudeUsage?,
        apiUsage: APIUsage?
    ) {
        // Get config from active profile, adjusted for the plan's limits
        let profile = ProfileManager.shared.activeProfile
        let config = (profile?.iconConfig ?? .default).effective(for: usage)
        guard let metricConfig = config.config(for: metricType) else {
            return
        }
        if metricType == .limiting {
            reconcileVisibleStatusItems(
                config: config,
                actualUsage: hasAnyAvailableCredentials(for: profile) ? actualUsage : nil
            )
        }
        guard let statusItem = statusItems[metricType],
              let button = statusItem.button else {
            return
        }

        // Get the actual menu bar appearance from the button's effective appearance
        let menuBarIsDark = resolveMenuBarIsDark(for: button)

        // Create image directly using our renderer
        guard let image = renderer.createImage(
            for: metricType,
            config: metricConfig,
            globalConfig: config,
            usage: usage,
            actualUsage: actualUsage,
            apiUsage: apiUsage,
            isDarkMode: menuBarIsDark,
            colorMode: config.colorMode,
            singleColorHex: config.singleColorHex,
            showIconName: config.showIconNames,
            showNextSessionTime: metricConfig.showNextSessionTime,
            monthlySpendTargetCents: profile?.monthlySpendLimitCents
        ) else {
            if metricType == .limiting {
                removeStatusItem(for: .limiting)
                reconcileDefaultLogoStatusItem()
            }
            return
        }

        image.isTemplate = config.colorMode == .monochrome && !config.showPaceMarker
        button.image = image
    }

    /// Mirrors the auth fallback used for actual usage fetches so UI gating does
    /// not disagree with the network layer.
    private func hasAnyAvailableCredentials(for profile: Profile?) -> Bool {
        guard let profile else { return false }

        if profile.hasUsageCredentials { return true }

        do {
            if let systemCreds = try ClaudeCodeSyncService.shared.readSystemCredentials(),
               !ClaudeCodeSyncService.shared.isTokenExpired(systemCreds),
               ClaudeCodeSyncService.shared.extractAccessToken(from: systemCreds) != nil {
                return true
            }
        } catch {
            LoggingService.shared.log("StatusBarUIManager.hasAnyAvailableCredentials: system keychain check failed: \(error.localizedDescription)")
        }

        return false
    }

    /// Get button for a specific metric (used for popover positioning)
    func button(for metricType: MenuBarMetricType) -> NSStatusBarButton? {
        return statusItems[metricType]?.button
    }

    /// Get the first enabled metric's button (for backwards compatibility)
    var primaryButton: NSStatusBarButton? {
        let config = DataStore.shared.loadMenuBarIconConfiguration()
        // The session item is hidden on plans without a session limit, so take
        // the first enabled metric that has an item, then the week fallback.
        let metricTypes = config.enabledMetrics.map(\.metricType) + [.week]
        return metricTypes.lazy.compactMap { self.statusItems[$0]?.button }.first
    }

    /// Find which metric type owns the given button (sender)
    func metricType(for sender: NSStatusBarButton?) -> MenuBarMetricType? {
        guard let sender = sender else { return nil }

        // Find which status item has this button
        for (metricType, statusItem) in statusItems {
            if statusItem.button === sender {
                return metricType
            }
        }
        return nil
    }

    // MARK: - Appearance Observation

    private var lastObservedAppearanceName: NSAppearance.Name?

    private func observeAppearanceChanges() {
        appearanceObservers.forEach { $0.invalidate() }
        appearanceObservers.removeAll()

        // System-wide light/dark switch. Per-button observation (below) covers
        // the menu bar's own tint changing without the system theme changing.
        let appObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, change in
            guard let self = self else { return }
            let newName = change.newValue?.name
            guard newName != self.lastObservedAppearanceName else { return }
            self.lastObservedAppearanceName = newName
            // Clear image cache so next update re-renders with new appearance
            self.lastImageData.removeAll()
            self.delegate?.statusBarAppearanceDidChange()
        }
        appearanceObservers.append(appObserver)
    }

    /// Resolves the light/dark appearance the menu bar is actually showing
    /// behind `button` (which follows the wallpaper of the current Space, not
    /// just the system theme), records it as the value this render bakes in,
    /// and makes sure the button is being watched for future flips.
    private func resolveMenuBarIsDark(for button: NSStatusBarButton) -> Bool {
        let isDark = Self.isDark(button.effectiveAppearance)
        appearanceTracker.recordRender(for: ObjectIdentifier(button), isDark: isDark)
        observeButtonAppearance(button)
        return isDark
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Watches a single button's effectiveAppearance so a Space switch onto a
    /// differently-tinted menu bar recolors the digits immediately instead of
    /// waiting for the next usage refresh tick.
    ///
    /// The value visible *inside* the KVO callback is not trustworthy: while
    /// `button.image` is being assigned, AppKit transiently resolves the button
    /// to the app's own appearance (e.g. `darkAqua` on a dark-mode system) and
    /// fires this observer before settling back on the menu bar's real
    /// vibrant appearance. Acting on that transient value is what turned
    /// per-button observation into an infinite redraw loop before. So the
    /// callback never reads or decides anything; it just asks for a
    /// debounced re-check, which reads the settled appearance and redraws
    /// only if it differs from what each button was last rendered with.
    private func observeButtonAppearance(_ button: NSStatusBarButton) {
        let buttonId = ObjectIdentifier(button)
        guard buttonAppearanceObservers[buttonId] == nil else { return }

        buttonAppearanceObservers[buttonId] = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            self?.scheduleSettledAppearanceCheck()
        }
    }

    /// Coalesces bursts of per-button KVO into one check after the appearance
    /// has settled.
    private func scheduleSettledAppearanceCheck() {
        appearanceDebounceTimer?.invalidate()
        appearanceDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.redrawIfMenuBarTintChanged()
        }
    }

    /// Re-reads every tracked button's settled appearance and triggers one
    /// redraw if any of them no longer matches the appearance it was drawn with.
    private func redrawIfMenuBarTintChanged() {
        pruneButtonAppearanceObservers()
        let liveButtons = (Array(statusItems.values) + Array(multiProfileStatusItems.values) + [combinedMultiProfileStatusItem].compactMap { $0 }).compactMap { $0.button }
        let stale = liveButtons.filter {
            appearanceTracker.needsRedraw(for: ObjectIdentifier($0), currentIsDark: Self.isDark($0.effectiveAppearance))
        }
        guard !stale.isEmpty else { return }
        LoggingService.shared.logUIEvent("Menu bar tint changed under \(stale.count) status item(s); redrawing")
        lastImageData.removeAll()
        delegate?.statusBarAppearanceDidChange()
    }

    /// Drop observers and bookkeeping for buttons whose status items are gone.
    private func pruneButtonAppearanceObservers() {
        let liveButtons = (Array(statusItems.values) + Array(multiProfileStatusItems.values) + [combinedMultiProfileStatusItem].compactMap { $0 }).compactMap { $0.button }
        let liveIds = Set(liveButtons.map { ObjectIdentifier($0) })
        for (id, observer) in buttonAppearanceObservers where !liveIds.contains(id) {
            observer.invalidate()
            buttonAppearanceObservers[id] = nil
        }
        appearanceTracker.retain(only: liveIds)
    }

    /// Only sets button.image if the image data actually changed.
    /// This prevents triggering effectiveAppearance KVO when the image is identical.
    private func setButtonImage(_ button: NSStatusBarButton, image: NSImage) {
        let buttonId = ObjectIdentifier(button)
        // Avoid NSImage.tiffRepresentation: macOS 26 SDK crashes in
        // SetupTIFFErrorHandler dispatch_once. Hash via CGImage bytes instead.
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let newData = cg.dataProvider?.data as Data? else {
            button.image = image
            return
        }
        if lastImageData[buttonId] == newData { return }
        lastImageData[buttonId] = newData
        button.image = image
    }
}

// MARK: - Delegate Protocol

protocol StatusBarUIManagerDelegate: AnyObject {
    func statusBarAppearanceDidChange()
}
