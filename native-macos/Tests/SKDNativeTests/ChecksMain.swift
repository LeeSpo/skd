import AppKit
import Foundation
import SKDNative

private struct Check {
    let name: String
    let run: @MainActor () async throws -> Void

    init(_ name: String, _ run: @escaping @MainActor () async throws -> Void) {
        self.name = name
        self.run = run
    }
}

@main
struct Checks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        // Checks build real windows to exercise layout and focus, but must
        // never put anything on screen (see WindowPresentation).
        NSApp.setActivationPolicy(.prohibited)
        WindowPresentation.suppressesOrdering = true
        let checks: [Check] = [
            Check("OSC 52 clipboard writes, target filtering and read protection") {
                try await terminalOutputCopiesToThePasteboard()
            },
            Check("terminal context menu copying plain and OSC 8 web links, including scrollback") {
                try terminalContextMenuCopiesWebLinks()
            },
            Check("terminal text selection in a window with background dragging") {
                try terminalDragSelectsText()
            },
            Check("terminal renderer defaults, persistence and reset") {
                try terminalRendererPreferences()
            },
            Check("terminal renderer switching, Metal fallback, splits and SSH session continuity") {
                try await terminalRendererSwitchesInPlace()
            },
            Check("bottom panel full-range resizing, drag-to-close and restored height") {
                try await workspaceBottomPanelResizesBelowTerminal()
            },
            Check("wide and narrow file panel layouts with an active local terminal") {
                try await workspaceFileToolbarAdaptsToWidth()
            },
            Check("compact shortcuts, Compose focus and split terminal focus") {
                try await composeOpensWithFocusAndReleasesItToTheTerminal()
            },
            Check("animated bottom panel toggle height, live-resize balancing and interruption recovery") {
                try await animatedBottomPanelToggleResizesCleanlyWithoutLeakingLiveResize()
            },
            Check("sidebar resizing within its limits, its persistence and window-drag safety") {
                try await workspaceSidebarResizesAndPersists()
            },
            Check("SSH authentication, host trust, PTY resize, Unicode, EOF and reconnect") {
                try await sshBridgeAgainstLocalPTY()
            },
            Check("all seven SSH connect stages in order") {
                try await connectStagesArriveInOrder()
            },
            Check("exec stdout, stderr and exit status") {
                try await execReportsBothStreamsAndTheExitStatus()
            },
            Check("SFTP list, stat, read, write, rename and delete") {
                try await sftpRoundTripsFiles()
            },
            Check("the SFTP adapter round trip") {
                try await sftpAdapterRoundTripsAgainstFixture()
            },
            Check("the local adapter round trip") {
                try await localAdapterRoundTripsInATemporaryDirectory()
            },
            Check("the coalesced transfer binding") {
                try await transferBindingCoalescesABurstOfDownloads()
            },
            Check("native queue upload/download progress, mid-transfer cancel, retry and clear") {
                try await transferQueueRunsFixtureJobs()
            },
            Check("the file browser's browsing, sorting, selection and mutations") {
                try await fileBrowserAgainstFixture()
            },
            Check("file browser folder drops into local and SFTP destinations") {
                try await fileBrowserCopiesDroppedFolders()
            },
            Check("standalone SFTP and FTP tabs, dual-pane operations, transfer round trips, Finder drags and directional sync") {
                try await standaloneFileTabsAgainstFixtures()
            },
            Check("port forward bookmarks, auto-start, HTTP forwarding, testing, stop, reconnect and independent SSH splits") {
                try await portForwardingAgainstFixture()
            },
            Check("all six monitor feeds over SSH, panel gating, and one GPU probe per session") {
                try await monitoringAgainstFixture()
            },
            Check("monitor polling cancellation, history limit, severity thresholds and panel preferences") {
                try await monitorPollRejectsStaleSamples()
            },
            Check("log discovery, SSH reads, filtering, live tail and the file-browser entry point") {
                try await logMonitoringAgainstFixture()
            },
            Check("log source and polling cancellation guards") {
                try await logMonitoringDiscardsLateReads()
            },
            Check("remote editor preview, atomic save, stale-edit protection and queued download") {
                try await remoteEditorAgainstFixture()
            },
            Check("the file browser's stale listing guard") {
                try await fileBrowserDiscardsASupersededListing()
            },
            Check("workspace panel visibility, Zen mode and size persistence") {
                try workspacePanelsKeepIndependentPreferences()
            },
            Check("page/group/tab order, split geometry and close semantics") {
                try workspacePagesAndSplitsKeepSessions()
            },
            Check("local split session, current directory inheritance and keyboard focus") {
                try await localSplitStartsInTheCurrentDirectoryAndTakesFocus()
            },
            Check("tab reordering, moves between panes, edge splits and bulk close") {
                try tabMovesAndBulkCloseKeepSessions()
            },
            Check("foreground tab edge splits, cancellation, terminal attachment and shell input") {
                try await draggingForegroundTerminalSplitsWithPreviousPage()
            },
            Check("OSC 633 command tracking and busy session close and quit confirmation") {
                try await busyTerminalSessionsRequireConfirmation()
            },
            Check("AppKit marked text and independent UTF-8 commits") {
                try await markedTextOnlySendsCommittedBytesToItsOwnTerminal()
            },
            Check("composition cleanup on focus change") {
                try focusChangeClearsOldComposition()
            },
            Check("the typography token baseline") {
                try typographyMatchesTheRecordedBaseline()
            },
            Check("AppKit material, light/dark and accessibility colors, SF Symbols and bundled icons") {
                try chromeMatchesOriginalMaterialAndAssets()
            },
            Check("live terminal background updates and saved transparency preferences") {
                try await terminalMaterialTracksPreferences()
            },
            Check("palette decoding for the five palettes") {
                try palettesDecodeEveryVariant()
            },
            Check("Graphite colors, glass, palette following and manual overrides") {
                try graphiteFollowsWorkspaceAndKeepsOverrides()
            },
            Check("menu titles, accelerators and enablement") {
                try menuBarCommandsAndShortcuts()
            },
            Check("split, focus and sidebar shortcuts") {
                try workspaceShortcutsRouteByFocus()
            },
            Check("rebinding the close and tab shortcuts") {
                try rebindingShortcutsChangesBehaviour()
            },
            Check("reconnecting a local tab") {
                try reconnectingALocalTabDoesNotRecurse()
            },
            Check("compose payload shaping, per-connection drafts and terminal delivery") {
                try await composePaneKeepsDraftsAndSendsInput()
            },
            Check("shell escaping, terminal drop registration and dropped-path insertion") {
                try await terminalDropsInsertShellEscapedPaths()
            },
            Check("folder queueing and local terminals that start in the opened folder") {
                try await foldersOpenedByMacOSStartLocalTerminals()
            },
            Check("saved connections, tab naming, menu wiring and settings persistence") {
                try connectionsAndSettingsPersist()
            },
            Check("read-only legacy connection import, ID preservation and empty-library protection") {
                try legacyConnectionsImportOnlyIntoANewLibrary()
            },
            Check("legacy host key import that keeps natively trusted keys") {
                try legacyHostKeysImportKeepsNativeTrust()
            },
            Check("imported host keys being accepted by the Rust core") {
                try await importedHostKeysAreTrustedByTheRustCore()
            },
            Check("toast dedupe, expiry, eviction, hover pause and the notifications gate") {
                try await toastCenterManagesNotifications()
            },
            Check("update semver comparison and GitHub release mapping") {
                try await updateCheckComparesVersionsAndMapsReleases()
            },
            Check("update toasts, the release-notes dialog state and the concurrent-check guard") {
                try await updateMonitorReportsThroughToastsAndDialog()
            },
            Check("terminal background image persistence, layout and painting") {
                try terminalBackgroundImagePersists()
            },
            Check("the shared terminal backdrop staying fixed across splits") {
                try await sharedBackdropStaysFixedAcrossSplits()
            },
            Check("settings window native material, instant apply and preference reset") {
                try settingsWindowUsesNativeMaterialAndAppliesLive()
            },
        ]

        let filter = ProcessInfo.processInfo.environment["SKD_CHECKS"]?.lowercased()
        let selected = checks.filter { check in
            guard let filter, !filter.isEmpty else { return true }
            return check.name.lowercased().contains(filter)
        }
        guard !selected.isEmpty else {
            throw TestFailure(message: "No check name contains SKD_CHECKS=\(filter ?? "")")
        }

        var failures: [String] = []
        let started = ContinuousClock.now
        for check in selected {
            let start = ContinuousClock.now
            do {
                try await check.run()
                print("Passed \(check.name). (\(seconds(ContinuousClock.now - start)))")
            } catch {
                failures.append(check.name)
                print("FAILED \(check.name). (\(seconds(ContinuousClock.now - start))): \(error)")
            }
            // Safety net: no check may leave a window on screen for the next one.
            for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
        }
        SharedFixture.stop()
        print("\(selected.count - failures.count)/\(selected.count) passed in \(seconds(ContinuousClock.now - started)).")
        if !failures.isEmpty {
            throw TestFailure(message: "Failed: \(failures.joined(separator: ", "))")
        }
    }

    private static func seconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.2fs", value)
    }
}
