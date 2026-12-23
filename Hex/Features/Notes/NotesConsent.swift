import AppKit
import Dependencies
import DependenciesMacros
import HexCore
import SwiftUI

/// The user's answer to the one-time "Before you record a conversation" sheet (public-release #7, mock-up B).
struct NotesConsentAnswer: Equatable, Sendable {
	/// "Remind me when each session starts" (`HexSettings.notesConsentReminder`).
	var remind: Bool
}

/// Asks once, before the first Notes session, that the user tells people they're recorded.
@DependencyClient
struct NotesConsentClient {
	/// Shows the sheet with the reminder box set to `remind`; nil when the user cancelled or closed it.
	var ask: @Sendable (_ remind: Bool) async -> NotesConsentAnswer? = { _ in nil }
}

extension NotesConsentClient: DependencyKey {
	static var liveValue: Self {
		Self(ask: { remind in await NotesConsentPanel.ask(remind: remind) })
	}

	static var testValue: Self { Self(ask: { remind in NotesConsentAnswer(remind: remind) }) }
}

extension DependencyValues {
	var notesConsent: NotesConsentClient {
		get { self[NotesConsentClient.self] }
		set { self[NotesConsentClient.self] = newValue }
	}
}

/// A small floating window: a session usually starts from a key tap in another app, so the sheet has no
/// window of ours to hang from. The app that was in front gets the focus back when it closes.
@MainActor
final class NotesConsentPanel: NSObject, NSWindowDelegate {
	private static var current: NotesConsentPanel?

	private var panel: NSPanel?
	private var continuation: CheckedContinuation<NotesConsentAnswer?, Never>?
	private var previousApp: NSRunningApplication?

	static func ask(remind: Bool) async -> NotesConsentAnswer? {
		// A second tap while the sheet is up brings it forward; the first ask still gets the answer.
		if let current {
			current.panel?.makeKeyAndOrderFront(nil)
			NSApp.activate()
			return nil
		}
		let controller = NotesConsentPanel()
		current = controller
		return await withCheckedContinuation { continuation in
			controller.show(remind: remind, continuation: continuation)
		}
	}

	private func show(remind: Bool, continuation: CheckedContinuation<NotesConsentAnswer?, Never>) {
		self.continuation = continuation
		previousApp = NSWorkspace.shared.frontmostApplication
		let view = NotesConsentView(
			remind: remind,
			onStart: { [weak self] remind in self?.finish(NotesConsentAnswer(remind: remind)) },
			onCancel: { [weak self] in self?.finish(nil) }
		)
		let hosting = NSHostingController(rootView: view)
		let panel = NSPanel(contentViewController: hosting)
		panel.styleMask = [.titled, .closable]
		panel.title = "Notes"
		panel.level = .floating
		panel.isReleasedWhenClosed = false
		panel.delegate = self
		panel.center()
		self.panel = panel
		NSApp.activate()
		panel.makeKeyAndOrderFront(nil)
	}

	private func finish(_ answer: NotesConsentAnswer?) {
		guard let continuation else { return }
		self.continuation = nil
		panel?.delegate = nil
		panel?.close()
		panel = nil
		Self.current = nil
		if let previousApp, previousApp != NSRunningApplication.current {
			previousApp.activate()
		}
		continuation.resume(returning: answer)
	}

	func windowWillClose(_: Notification) {
		finish(nil)
	}
}

/// Mock-up B (2026-12-23): what Notes records, that people usually have to agree, and where voices stay.
struct NotesConsentView: View {
	@State var remind: Bool
	var onStart: (Bool) -> Void
	var onCancel: () -> Void

	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			Image(systemName: RewriteMode.notes.systemImage)
				.font(.system(size: 28))
				.foregroundStyle(.secondary)
				.accessibilityHidden(true)
			Text("Before you record a conversation")
				.font(.headline)
			Text("Notes records everyone the microphone hears, and Mac audio records the other side of a call. In many places everyone has to agree before they\u{2019}re recorded. Tell people when you start, and stop if anyone objects.")
				.fixedSize(horizontal: false, vertical: true)
			Text("Recordings and voices stay on this Mac. A voice is saved for later sessions only when you choose that for a named speaker.")
				.font(.callout)
				.foregroundStyle(.secondary)
				.fixedSize(horizontal: false, vertical: true)
			Toggle("Remind me when each session starts", isOn: $remind)
				.toggleStyle(.checkbox)
			HStack {
				Spacer()
				Button("Cancel", action: onCancel)
					.keyboardShortcut(.cancelAction)
				Button("Start Notes") { onStart(remind) }
					.keyboardShortcut(.defaultAction)
			}
		}
		.padding(20)
		.frame(width: 400)
	}
}
