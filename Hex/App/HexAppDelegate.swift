import Combine
import ComposableArchitecture
import HexCore
import SwiftUI

private let appLogger = HexLog.app
private let cacheLogger = HexLog.caches

class HexAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
	var invisibleWindow: InvisibleWindow?
	var settingsWindow: NSWindow?
	private var firstRunWindow: NSWindow?
	var statusItem: NSStatusItem!
	private var launchedAtLogin = false
	private var privateModeObservation: AnyCancellable?

	@Dependency(\.soundEffects) var soundEffect
	@Dependency(\.recording) var recording
	@Shared(.hexSettings) var hexSettings: HexSettings

	func applicationDidFinishLaunching(_: Notification) {
		DiagnosticsLogging.bootstrapIfNeeded()
		// Ensure Parakeet/FluidAudio caches live under Application Support, not ~/.cache
		configureLocalCaches()
		if isTesting {
			appLogger.debug("Running in testing mode")
			return
		}

		offerMoveToApplications()

		// Private mode follows the setting wherever it's changed (menu bar, Settings, the settings file).
		privateModeObservation = $hexSettings.publisher
			.map(\.privateMode)
			.removeDuplicates()
			.sink { NetworkPolicy.setPrivate($0) }

		Task {
			await soundEffect.preloadSounds()
			await soundEffect.setEnabled(hexSettings.soundEffectsEnabled)
		}
		launchedAtLogin = wasLaunchedAtLogin()
		appLogger.info("Application did finish launching")
		appLogger.notice("launchedAtLogin = \(self.launchedAtLogin)")

		// Set activation policy first
		updateAppMode()

		// Add notification observer
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleAppModeUpdate),
			name: .updateAppMode,
			object: nil
		)
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handlePresentSettingsWindow),
			name: .presentSettingsWindow,
			object: nil
		)

		// Start long-running app effects (global hotkeys, permissions, etc.)
		startLifecycleTasksIfNeeded()
		AppUpdater.shared.start()

		// Then present main views
		presentMainView()

		guard shouldOpenForegroundUIOnLaunch else {
			appLogger.notice("Suppressing foreground windows for login launch")
			return
		}

		if hexSettings.firstRunGuideDone {
			presentSettingsView()
		} else {
			presentFirstRunGuide()
		}
		NSApp.activate(ignoringOtherApps: true)
	}

	private var shouldOpenForegroundUIOnLaunch: Bool {
		// When Hex launches at login, stay quietly in the menu bar regardless of
		// the dock-icon preference. Users who enabled "Open on Login" expect a
		// background launch; the Settings window can be opened later from the
		// menu bar item or ⌘, when needed.
		!launchedAtLogin
	}

	private func wasLaunchedAtLogin() -> Bool {
		guard let event = NSAppleEventManager.shared().currentAppleEvent else {
			return false
		}

		return event.eventID == AEEventID(kAEOpenApplication)
			&& event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == AEEventClass(keyAELaunchedAsLogInItem)
	}

	private func startLifecycleTasksIfNeeded() {
		Task { @MainActor in
			await HexApp.appStore.send(.task).finish()
		}
	}

	/// Sets XDG_CACHE_HOME so FluidAudio stores models under our app's
	/// Application Support folder, keeping everything in one place.
    private func configureLocalCaches() {
        do {
            let cache = try URL.hexApplicationSupport.appendingPathComponent("cache", isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            setenv("XDG_CACHE_HOME", cache.path, 1)
            cacheLogger.info("XDG_CACHE_HOME set to \(cache.path)")
        } catch {
            cacheLogger.error("Failed to configure local caches: \(error.localizedDescription)")
        }
    }

	func presentMainView() {
		guard invisibleWindow == nil else {
			return
		}
		let transcriptionStore = HexApp.appStore.scope(state: \.transcription, action: \.transcription)
		let transcriptionView = TranscriptionView(store: transcriptionStore).padding().padding(.top).padding(.top)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
		invisibleWindow = InvisibleWindow.fromView(transcriptionView)
		invisibleWindow?.orderFrontRegardless()
	}

	func presentSettingsView() {
		if let settingsWindow = settingsWindow {
			settingsWindow.makeKeyAndOrderFront(nil)
			NSApp.activate(ignoringOtherApps: true)
			return
		}

		let settingsView = AppView(store: HexApp.appStore)
		let settingsWindow = NSWindow(
			contentRect: .init(x: 0, y: 0, width: 700, height: 700),
			styleMask: [.titled, .fullSizeContentView, .closable, .miniaturizable, .resizable],
			backing: .buffered,
			defer: false
		)
		settingsWindow.titleVisibility = .visible
		settingsWindow.contentView = NSHostingView(rootView: settingsView)
		settingsWindow.isReleasedWhenClosed = false
		settingsWindow.minSize = .init(width: 620, height: 560)
		settingsWindow.setFrameAutosaveName("Settings")
		settingsWindow.center()
		settingsWindow.toolbarStyle = NSWindow.ToolbarStyle.unified
		settingsWindow.makeKeyAndOrderFront(nil)
		NSApp.activate(ignoringOtherApps: true)
		self.settingsWindow = settingsWindow
	}

	func presentFirstRunGuide() {
		if let firstRunWindow {
			firstRunWindow.makeKeyAndOrderFront(nil)
			NSApp.activate(ignoringOtherApps: true)
			return
		}

		let window = NSWindow(
			contentRect: .init(x: 0, y: 0, width: FirstRunGuideView.width, height: 720),
			styleMask: [.titled, .closable, .miniaturizable, .resizable],
			backing: .buffered,
			defer: false
		)
		window.title = "Set up LegacyScribe"
		window.contentView = NSHostingView(rootView: FirstRunGuideWindowContent(store: HexApp.appStore) { [weak window] in
			window?.close()
		})
		window.isReleasedWhenClosed = false
		window.contentMinSize = .init(width: FirstRunGuideView.width, height: 480)
		window.contentMaxSize = .init(width: FirstRunGuideView.width, height: 1200)
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
		NSApp.activate(ignoringOtherApps: true)
		firstRunWindow = window
	}

	/// Only the guide sets a delegate. Dropping its view ends the permission polling.
	func windowWillClose(_ notification: Notification) {
		guard let window = notification.object as? NSWindow, window === firstRunWindow else { return }
		window.contentView = nil
		firstRunWindow = nil
	}

	@objc private func handleAppModeUpdate() {
		Task {
			await updateAppMode()
		}
	}

	@objc private func handlePresentSettingsWindow() {
		// A dictation before the speech model is in asks for Settings: during first run the guide is where it downloads.
		if firstRunWindow != nil {
			presentFirstRunGuide()
		} else {
			presentSettingsView()
		}
	}

	@MainActor
	private func updateAppMode() {
		appLogger.debug("showDockIcon = \(self.hexSettings.showDockIcon)")
		if self.hexSettings.showDockIcon {
			NSApp.setActivationPolicy(.regular)
		} else {
			NSApp.setActivationPolicy(.accessory)
		}
	}

	/// `legacyscribe://` (Release) and `legacyscribe-debug://` (Debug), registered through `URL_SCHEME`.
	func application(_: NSApplication, open urls: [URL]) {
		for url in urls {
			guard let action = URLAction(url: url) else {
				HexLog.app.notice("Ignored an unknown URL action: \(url.absoluteString, privacy: .private)")
				continue
			}
			HexApp.appStore.send(.transcription(.urlAction(action)))
		}
	}

	func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
		if firstRunWindow != nil {
			presentFirstRunGuide()
		} else {
			presentSettingsView()
		}
		return true
	}

	func applicationWillTerminate(_: Notification) {
		// Wait for audio teardown before the process exits: a fire-and-forget Task here
		// raced process exit, crashing inside AVAudioEngine teardown while tap callbacks
		// were still in flight (#245). Pump the main run loop while waiting instead of
		// blocking outright - cleanup() hops to the main actor/main queue (media-key
		// resume, Core Audio listener removal), which a blocked main thread would deadlock.
		let recording = recording
		let semaphore = DispatchSemaphore(value: 0)
		Task.detached {
			await recording.cleanup()
			semaphore.signal()
		}
		let deadline = Date().addingTimeInterval(3)
		while semaphore.wait(timeout: .now()) == .timedOut {
			guard Date() < deadline else {
				appLogger.error("Recording cleanup timed out during app termination")
				return
			}
			RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
		}
	}

	// MARK: - Move to Applications

	/// Offer to move a copy running from the disk image so it can update itself.
	private func offerMoveToApplications() {
		#if !DEBUG
		let source = Bundle.main.bundleURL
		let readOnly = (try? source.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
		guard shouldOfferMove(bundlePath: source.path, volumeIsReadOnly: readOnly) else { return }
		NSApp.activate(ignoringOtherApps: true)
		let alert = NSAlert()
		alert.messageText = "Move LegacyScribe to Applications?"
		alert.informativeText = "LegacyScribe is running from the disk image. Move it to your Applications folder so it can update itself. If LegacyScribe is already open from Applications, that copy is quit first, and a Notes session it is recording is saved."
		alert.addButton(withTitle: "Move to Applications")
		alert.addButton(withTitle: "Not Now")
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		let fm = FileManager.default
		let destination = URL(fileURLWithPath: "/Applications/LegacyScribe.app")
		if let installedBuild = Bundle(url: destination)?.infoDictionary?["CFBundleVersion"] as? String,
		   let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
		   installedBuild.compare(currentBuild, options: .numeric) == .orderedDescending {
			let newerAlert = NSAlert()
			newerAlert.messageText = "The installed copy of LegacyScribe is newer"
			newerAlert.informativeText = "Applications contains build \(installedBuild). This copy is build \(currentBuild). Do you want to replace the newer installed copy?"
			newerAlert.addButton(withTitle: "Keep installed copy")
			newerAlert.addButton(withTitle: "Replace anyway")
			guard newerAlert.runModal() == .alertSecondButtonReturn else { return }
		}
		// Stage on the destination volume before atomically replacing an installed copy.
		let staging = destination.deletingLastPathComponent()
			.appendingPathComponent(".LegacyScribe-moving-\(UUID().uuidString).app")
		do {
			try fm.copyItem(at: source, to: staging)
			// The user already chose to open this copy, so the one in Applications shouldn't be
			// stopped by Gatekeeper again (what LetsMove does too).
			Self.removeQuarantine(at: staging)
			Self.quitOtherInstances(at: destination)
			if fm.fileExists(atPath: destination.path) {
				_ = try fm.replaceItemAt(destination, withItemAt: staging)
			} else {
				try fm.moveItem(at: staging, to: destination)
			}
			let config = NSWorkspace.OpenConfiguration()
			config.createsNewApplicationInstance = true
			NSWorkspace.shared.openApplication(at: destination, configuration: config) { _, error in
				DispatchQueue.main.async {
					if let error {
						Self.showMoveError(error)
					} else {
						NSApp.terminate(nil)
					}
				}
			}
		} catch {
			try? fm.removeItem(at: staging)
			Self.showMoveError(error)
		}
		#endif
	}

	private static func removeQuarantine(at url: URL) {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
		process.arguments = ["-dr", "com.apple.quarantine", url.path]
		try? process.run()
		process.waitUntilExit()
	}

	/// Quits a copy already running from Applications (same bundle ID, another process), waiting
	/// up to 5 s, so it isn't replaced from under itself and doesn't run beside the new one.
	private static func quitOtherInstances(at destination: URL) {
		guard let bundleID = Bundle.main.bundleIdentifier else { return }
		let ownPID = ProcessInfo.processInfo.processIdentifier
		let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
			.filter { $0.processIdentifier != ownPID && $0.bundleURL?.standardizedFileURL == destination.standardizedFileURL }
		guard !others.isEmpty else { return }
		others.forEach { $0.terminate() }
		let deadline = Date().addingTimeInterval(5)
		while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
			RunLoop.current.run(until: Date().addingTimeInterval(0.1))
		}
	}

	private static func showMoveError(_ error: Error) {
		let alert = NSAlert(error: error)
		alert.messageText = "LegacyScribe couldn't move itself to Applications"
		alert.runModal()
	}
}
