import Testing
@testable import HexCore

struct NotesWriterChoiceTests {
	@Test func outsidePrivateModeTheSettingStands() {
		#expect(NotesWriterChoice.resolve(setting: .ollama, privateMode: false, onDeviceDownloaded: true) == .use(.ollama))
		#expect(NotesWriterChoice.resolve(setting: .onDevice, privateMode: false, onDeviceDownloaded: false) == .use(.onDevice))
	}

	@Test func privateModeSendsOllamaSessionsToTheOnDeviceModel() {
		#expect(NotesWriterChoice.resolve(setting: .ollama, privateMode: true, onDeviceDownloaded: true) == .use(.onDevice))
	}

	@Test func privateModeWithoutADownloadedModelIsBlocked() {
		#expect(NotesWriterChoice.resolve(setting: .ollama, privateMode: true, onDeviceDownloaded: false) == .blocked)
	}

	@Test func onDeviceIsUntouchedByPrivateMode() {
		#expect(NotesWriterChoice.resolve(setting: .onDevice, privateMode: true, onDeviceDownloaded: true) == .use(.onDevice))
	}
}
