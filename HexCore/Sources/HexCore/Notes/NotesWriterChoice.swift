import Foundation

/// Which writer actually writes a session's notes. Private mode allows no sockets, Ollama's on `localhost`
/// included, so a session set to Ollama is written by the downloaded on-device model instead of failing.
public enum NotesWriterChoice: Equatable, Sendable {
	case use(NotesWriter)
	/// Private mode is on, notes are set to Ollama and no on-device model is downloaded.
	case blocked

	public static func resolve(setting: NotesWriter, privateMode: Bool, onDeviceDownloaded: Bool) -> NotesWriterChoice {
		guard privateMode, setting == .ollama else { return .use(setting) }
		return onDeviceDownloaded ? .use(.onDevice) : .blocked
	}

	public static let blockedMessage =
		"Private mode is on, so notes can't go to Ollama. Download the on-device model in Notes settings, or turn private mode off, then press Retry."
}
