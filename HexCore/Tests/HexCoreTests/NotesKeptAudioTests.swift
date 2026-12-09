import Foundation
import Testing
@testable import HexCore

struct NotesKeptAudioTests {
	@Test func keptAudioExpiresAfterThirtyDaysRegardlessOfSettings() {
		let now = Date(timeIntervalSince1970: 1_800_000_000)
		let day: TimeInterval = 86_400
		let sessions = [
			(id: "old", startedAt: now - 31 * day),
			(id: "edge", startedAt: now - 29 * day),
			(id: "new", startedAt: now - 1 * day),
		]
		#expect(AudioRetention.keptNotesAudioExpired(sessions, now: now) == ["old"])
	}

	@Test func settingDefaultsOffAndOldFilesDecode() throws {
		#expect(HexSettings().notesKeepNextSessionAudio == false)
		let old = try JSONDecoder().decode(HexSettings.self, from: Data("{}".utf8))
		#expect(old.notesKeepNextSessionAudio == false)
		var on = HexSettings()
		on.notesKeepNextSessionAudio = true
		let back = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(on))
		#expect(back.notesKeepNextSessionAudio)
	}

	@Test func oldManifestsLoadWithoutKeepAudio() throws {
		let json = #"{"id":"2026-01-01-000000","startedAt":0,"stage":"done"}"#
		let session = try JSONDecoder().decode(NotesSession.self, from: Data(json.utf8))
		#expect(session.keepAudio == nil)
	}
}
