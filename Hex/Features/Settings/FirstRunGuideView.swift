import ComposableArchitecture
import HexCore
import SwiftUI

/// The guide window's content: reads the permission state AppFeature owns and scopes Settings for the rest.
struct FirstRunGuideWindowContent: View {
	let store: StoreOf<AppFeature>
	var onDone: () -> Void

	var body: some View {
		FirstRunGuideView(
			store: store.scope(state: \.settings, action: \.settings),
			microphone: store.microphonePermission,
			accessibility: store.accessibilityPermission,
			inputMonitoring: store.inputMonitoringPermission,
			onDone: onDone
		)
	}
}

/// "Set up LegacyScribe…" in the menu bar menu until the guide is done.
struct MenuBarSetUpButton: View {
	@Shared(.hexSettings) var hexSettings: HexSettings
	var action: () -> Void

	var body: some View {
		if !hexSettings.firstRunGuideDone {
			Button("Set up LegacyScribe…", action: action)
		}
	}
}

/// The one-page first run: permissions, the speech model, the rewrite AI, and a field to try it in.
struct FirstRunGuideView: View {
	static let width: CGFloat = 520
	/// A tile and its gap: rows under a tiled row line up with its title.
	private static let indent: CGFloat = 34
	private static let speech = ParakeetModel.multilingualV3.identifier
	private static let cloudProviders: [RewriteProvider] = [.openAI, .anthropic, .gemini, .groq, .openRouter]

	@Bindable var store: StoreOf<SettingsFeature>
	let microphone: PermissionStatus
	let accessibility: PermissionStatus
	let inputMonitoring: PermissionStatus
	var onDone: () -> Void
	@State private var sample = ""

	private var missingPermissions: Int {
		[microphone, accessibility, inputMonitoring].filter { $0 != .granted }.count
	}

	private var speechReady: Bool { store.modelDownload.selectedModelIsDownloaded }
	private var hotkey: String { SettingsStatusHeader.hotkeyText(store.hexSettings.hotkey) }

	var body: some View {
		Form {
			Section {
				permissionRows
				speechRow
				rewriteRows
			} header: {
				VStack(alignment: .leading, spacing: 4) {
					Text("Hold \(hotkey), speak, release")
						.font(.title2.weight(.semibold))
						.foregroundStyle(.primary)
					Text("Your words are typed where the cursor is. Nothing leaves this Mac unless you add a cloud AI.")
						.font(.body)
						.foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
				}
				.textCase(nil)
				.padding(.bottom, 8)
			}

			Section("Try it") {
				TextField("Try it", text: $sample, prompt: Text("Hold \(hotkey) and say something"), axis: .vertical)
					.labelsHidden()
					.textFieldStyle(.plain)
					.lineLimit(1...5)
				if !speechReady {
					Text("Ready once the speech model is in.").settingsCaption()
				}
			}
		}
		.formStyle(.grouped)
		.safeAreaInset(edge: .bottom, spacing: 0) {
			VStack(spacing: 0) {
				Divider()
				HStack {
					Spacer()
					Button("Done") {
						store.send(.firstRun(.done))
						onDone()
					}
					.buttonStyle(.borderedProminent)
					.controlSize(.large)
					.keyboardShortcut(.defaultAction)
					.disabled(missingPermissions > 0 || !speechReady)
				}
				.padding(.horizontal, 20)
				.padding(.vertical, 12)
			}
			.background(.bar)
		}
		.frame(width: Self.width)
		.task {
			store.send(.firstRun(.appeared(MachineProbe.current())))
			// macOS doesn't announce a granted permission, so look once a second while the guide is open.
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(1))
				store.send(.firstRun(.refreshPermissions))
			}
		}
	}

	// MARK: - Permissions

	@ViewBuilder
	private var permissionRows: some View {
		row(
			icon: "lock.shield.fill", color: .blue, title: "Permissions",
			caption: missingPermissions == 0 ? "All three allowed" : "\(missingPermissions) left"
		) {
			if missingPermissions == 0 { tick("Granted") }
		}
		if missingPermissions > 0 {
			permissionRow("Microphone", "To hear you", microphone, .requestMicrophone)
			permissionRow("Accessibility", "To type into other apps", accessibility, .requestAccessibility)
			permissionRow(
				"Input Monitoring",
				"To notice the hotkey in any app. Some Macs need LegacyScribe relaunched after Input Monitoring is turned on.",
				inputMonitoring, .requestInputMonitoring
			)
		}
	}

	private func permissionRow(_ title: String, _ caption: String, _ status: PermissionStatus, _ request: SettingsFeature.Action) -> some View {
		subRow(title: title, caption: caption) {
			if status == .granted {
				tick("Granted")
			} else {
				Button("Grant") { store.send(request) }
					.buttonStyle(.borderedProminent)
					.accessibilityLabel("Grant \(title)")
			}
		}
	}

	// MARK: - Speech model

	@ViewBuilder
	private var speechRow: some View {
		let download = store.modelDownload
		let info = download.curatedModels[id: Self.speech]
		let name = info?.displayName ?? "Parakeet TDT v3"
		let isDownloading = download.isDownloading && download.downloadingModelName == Self.speech
		let reason = store.firstRun.machine.flatMap { info?.fit(on: $0).reason }

		if speechReady {
			let selected = download.curatedModels.first { ModelPatternMatcher.matches($0.internalName, download.hexSettings.selectedModel) }
			row(icon: "waveform", color: .purple, title: "Speech model", caption: "\(selected?.displayName ?? download.hexSettings.selectedModel), ready") {
				tick("Ready")
			}
		} else if isDownloading {
			let total = Int((info.flatMap { ModelFit.parseSize($0.storageSize) } ?? 0) / 1_000_000)
			row(
				icon: "waveform", color: .purple, title: "Speech model",
				caption: "\(name), \(Int(download.downloadProgress * Double(total))) of \(total) MB",
				progress: download.downloadProgress
			) {
				Button("Cancel") { store.send(.modelDownload(.cancelDownload)) }
			}
		} else {
			row(
				icon: "waveform", color: .purple, title: "Speech model",
				caption: "\(name), \(info?.storageSize ?? "")",
				problem: reason ?? download.downloadError
			) {
				if let reason {
					WontFitInfoButton(reason: reason)
				} else {
					Button("Download") { store.send(.modelDownload(.downloadModel(Self.speech))) }
						.buttonStyle(.borderedProminent)
						.disabled(download.isDownloading)
				}
			}
		}
	}

	// MARK: - Rewrite AI

	private var localModel: LocalLLMModel { store.state.firstRunLocalModel }
	private var localDownloaded: Bool { store.localModelsDownloaded.contains(localModel) }
	private var localProgress: Double? { store.localModelProgress[localModel] }
	private var localReason: String? { localDownloaded ? nil : localModel.fit(on: store.firstRun.machine).reason }
	private var provider: RewriteProvider { store.hexSettings.rewritePrimary.provider }
	private var skipped: Bool { store.firstRun.rewriteSkipped }

	private var pickedText: String {
		guard localModel == store.firstRun.pickedModel, let machine = store.firstRun.machine else { return "" }
		return "picked for this Mac's \(ModelFit.memoryGB(machine.physicalMemoryBytes)) GB"
	}

	private var downloadedText: String {
		let total = Double(localModel.downloadBytes ?? 0) / 1_000_000_000
		return String(format: "%.1f of %.1f GB", total * (localProgress ?? 0), total)
	}

	/// The closed row: what rewrites, and how far along it is.
	private var rewriteSummary: String {
		if skipped { return "Skipped: words are pasted as heard." }
		if provider != .onDevice {
			let ready = store.state.isRewriteReady(.primary)
			return ready ? "\(provider.displayName) with your key." : "\(provider.displayName), waiting for your key."
		}
		let name = "\(localModel.displayName), "
		if localDownloaded { return name + "ready" }
		if localProgress != nil { return name + downloadedText }
		let picked = pickedText.isEmpty ? "" : ", \(pickedText)"
		let after = store.firstRun.localQueued && !speechReady ? " Starts after the speech model." : ""
		return name + localModel.downloadSize + picked + "." + after
	}

	@ViewBuilder
	private var rewriteRows: some View {
		let open = store.firstRun.showsChoices
		let isReady = !skipped && (provider == .onDevice ? localDownloaded : store.state.isRewriteReady(.primary))

		row(
			icon: "wand.and.stars", color: .indigo, title: "Rewrite AI",
			caption: open ? "Tidies punctuation and filler words." : rewriteSummary,
			progress: open || skipped || provider != .onDevice ? nil : localProgress,
			problem: open || skipped || provider != .onDevice ? nil : localReason ?? store.localModelError
		) {
			if !open {
				if isReady { tick("Ready") }
				if provider == .onDevice, !skipped, localProgress != nil {
					Button("Cancel") { store.send(.cancelLocalModelDownload(localModel)) }
				} else if provider == .onDevice, !skipped, !localDownloaded, localReason == nil, !store.firstRun.localQueued {
					Button("Download") { store.send(.firstRun(.choose(.onDevice))) }
				}
			}
			Button(open ? "Close" : "Change…") { store.send(.firstRun(.toggleChoices)) }
		}

		if open {
			onDeviceChoice
			cloudChoice
			subRow(title: "Paste words as heard") {
				if skipped {
					tick("Selected")
				} else {
					Button("Skip") { store.send(.firstRun(.choose(.skip))) }
						.accessibilityLabel("Skip rewriting")
				}
			}
		}
	}

	private var onDeviceChoice: some View {
		let selected = provider == .onDevice && !skipped
		let caption: String = if localDownloaded {
			"On this Mac, downloaded"
		} else if localProgress != nil {
			store.firstRun.cloudUntilDownloaded
				? "\(downloadedText). Takes over when it's in; the cloud AI becomes the backup."
				: downloadedText
		} else if store.firstRun.cloudUntilDownloaded {
			"Downloads after the speech model, then takes over; the cloud AI becomes the backup."
		} else {
			pickedText.isEmpty ? "On this Mac" : pickedText.prefix(1).uppercased() + pickedText.dropFirst()
		}
		return subRow(
			title: "\(localModel.displayName), \(localModel.downloadSize)",
			caption: caption,
			progress: localProgress,
			problem: localReason ?? store.localModelError
		) {
			if let localReason {
				WontFitBadge()
				WontFitInfoButton(reason: localReason)
			} else if localProgress != nil {
				Button("Cancel") { store.send(.cancelLocalModelDownload(localModel)) }
				if !selected { Button("Use") { store.send(.firstRun(.choose(.onDevice))) } }
			} else if !localDownloaded {
				if !(selected && store.firstRun.localQueued) {
					Button("Download") { store.send(.firstRun(.choose(.onDevice))) }
						.buttonStyle(.borderedProminent)
				}
			} else if selected {
				tick("Selected")
			} else {
				Button("Use") { store.send(.firstRun(.choose(.onDevice))) }
			}
		}
	}

	@ViewBuilder
	private var cloudChoice: some View {
		let selected = provider.needsAPIKey && !skipped
		subRow(title: "Use a cloud AI with your own key") {
			if selected {
				tick("Selected")
			} else {
				Button("Add Key…") { store.send(.firstRun(.choose(.cloud(provider.needsAPIKey ? provider : .groq)))) }
			}
		}
		if selected {
			VStack(alignment: .leading, spacing: 10) {
				Picker("Provider", selection: Binding(
					get: { provider },
					set: { store.send(.firstRun(.choose(.cloud($0)))) }
				)) {
					ForEach(Self.cloudProviders, id: \.self) { Text($0.displayName).tag($0) }
				}
				VStack(alignment: .leading, spacing: 4) {
					SecureField("API key", text: Binding(
						get: { store.state.apiKey(for: .primary) },
						set: { store.send(.setRewriteAPIKey(.primary, $0)) }
					), prompt: Text("Paste your key"))
					HStack {
						Text("Kept in your Mac's Keychain. Dictations are sent to \(provider.displayName).")
							.settingsCaption()
						Spacer()
						if let url = provider.keyPageURL {
							Link("Get a key", destination: url).font(.caption)
						}
					}
				}
				HStack(alignment: .firstTextBaseline) {
					Button("Check connection") { store.send(.connectRewriteEndpoint(.primary)) }
					RewriteStatusView(status: store.rewriteStatus[.primary])
					Spacer(minLength: 0)
				}
			}
			.padding(.leading, Self.indent)
		}
	}

	// MARK: - Rows

	private func tick(_ label: String) -> some View {
		Image(systemName: "checkmark.circle.fill")
			.foregroundStyle(.green)
			.font(.title3)
			.accessibilityLabel(label)
	}

	private func row(
		icon: String, color: Color, title: String, caption: String,
		progress: Double? = nil, problem: String? = nil,
		@ViewBuilder trailing: () -> some View
	) -> some View {
		HStack(spacing: 10) {
			SettingsTile(symbol: icon, color: color)
			texts(title: title, caption: caption, progress: progress, problem: problem)
			Spacer(minLength: 8)
			trailing()
		}
	}

	private func subRow(
		title: String, caption: String? = nil, progress: Double? = nil, problem: String? = nil,
		@ViewBuilder trailing: () -> some View
	) -> some View {
		HStack(spacing: 10) {
			texts(title: title, caption: caption, progress: progress, problem: problem)
			Spacer(minLength: 8)
			trailing()
		}
		.padding(.leading, Self.indent)
	}

	private func texts(title: String, caption: String?, progress: Double?, problem: String?) -> some View {
		VStack(alignment: .leading, spacing: 2) {
			Text(title)
			if let caption {
				Text(caption).settingsCaption().fixedSize(horizontal: false, vertical: true)
			}
			if let problem {
				Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
			}
			if let progress {
				ProgressView(value: progress).progressViewStyle(.linear)
			}
		}
	}
}
