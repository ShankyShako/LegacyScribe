import Foundation
import Testing
@testable import HexCore

/// Public-release #7: the reminder is on and the one-time sheet unseen, for fresh installs and saved settings alike.
struct NotesConsentSettingsTests {
	@Test func reminderOnAndSheetUnseenByDefault() throws {
		let fresh = HexSettings()
		#expect(fresh.notesConsentReminder)
		#expect(fresh.notesConsentShown == false)
		let saved = try JSONDecoder().decode(HexSettings.self, from: Data("{}".utf8))
		#expect(saved.notesConsentReminder)
		#expect(saved.notesConsentShown == false)
	}

	@Test func answersRoundTrip() throws {
		var answered = HexSettings()
		answered.notesConsentShown = true
		answered.notesConsentReminder = false
		let back = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(answered))
		#expect(back.notesConsentShown)
		#expect(back.notesConsentReminder == false)
	}
}
