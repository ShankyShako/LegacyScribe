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
		"Private mode lets LegacyScribe open no connections, not even to Ollama on this Mac. To write these notes on this Mac, download the on-device model in Notes settings and press Retry. To use Ollama instead, turn Private mode off and press Retry."
}
