import ComposableArchitecture
import HexCore
import SwiftUI

/// Where notes record from, and a pointer to the Notes tab, where the other notes settings live beside the sessions they apply to.
struct NotesSectionView: View {
	@Bindable var store: StoreOf<SettingsFeature>
	@Dependency(\.notes) private var notes

	var body: some View {
		Section {
			Label {
				HStack {
					Text("Record is set here. The model that writes your notes, the export folder and the voices Notes recognises are in the Notes tab.")
						.settingsCaption()
					Spacer()
					Button("Notes Settings…") { store.send(.openNotesSettings) }
				}
			} icon: {
				Image(systemName: RewriteMode.notes.systemImage)
			}
			.labelStyle(.tile(.yellow))

			Label {
				VStack(alignment: .leading, spacing: 4) {
					HStack {
						Text("Record")
						Spacer()
						Picker("", selection: Binding(
							get: { store.hexSettings.notesRecordSource },
							set: { choose($0) }
						)) {
							ForEach(NotesRecordSource.allCases, id: \.self) { source in
								Text(source.displayName).tag(source)
							}
						}
						.pickerStyle(.menu)
						.fixedSize()
					}
					Text("Mac audio records every app, not just the call, and labels everyone your microphone hears “You”. For a meeting in the room, choose Microphone. Tell people you're taking notes.")
						.settingsCaption()
				}
			} icon: {
				Image(systemName: "speaker.wave.2.fill")
			}
			.labelStyle(.tile(.purple))

			#if DEBUG
			Label {
				VStack(alignment: .leading, spacing: 4) {
					Toggle("Keep the next session's audio", isOn: $store.hexSettings.notesKeepNextSessionAudio)
					Text("For testing speaker labels. Stays on this Mac in that session's folder and is deleted after 30 days or with the session. Everyone being recorded should agree.")
						.settingsCaption()
				}
			} icon: {
				Image(systemName: "waveform.badge.magnifyingglass")
			}
			.labelStyle(.tile(.orange))
			#endif
		} header: {
			Text("Notes")
		}
	}

	/// New sessions start with this choice. A Mac option runs a 1 s tap at once, so the system's permission
	/// prompt appears here and not in the middle of a meeting. The tap plays nothing and keeps nothing.
	private func choose(_ source: NotesRecordSource) {
		store.$hexSettings.withLock { $0.notesRecordSource = source }
		guard source.hasMac else { return }
		Task { [notes] in _ = await notes.probeMacAudio() }
	}
}
