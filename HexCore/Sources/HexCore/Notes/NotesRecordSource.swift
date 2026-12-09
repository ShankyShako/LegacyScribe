import Foundation

/// What a Notes session records: the microphone, the microphone and what the Mac plays, or the Mac alone.
public enum NotesRecordSource: String, Codable, CaseIterable, Sendable {
	case microphone
	case microphoneAndMac
	case macOnly

	public var displayName: String {
		switch self {
		case .microphone: "Microphone"
		case .microphoneAndMac: "Microphone + Mac audio"
		case .macOnly: "Mac audio only"
		}
	}

	public var hasMic: Bool { self != .macOnly }
	public var hasMac: Bool { self != .microphone }

	/// What is actually transcribed given the output device. On speakers the microphone hears the Mac, so
	/// those words would be labelled "You": only the Mac track is used. `.unknown` and `.headphones` keep both
	/// (a misdetected USB output must never lose the user's voice).
	public func effective(output: OutputKind) -> NotesRecordSource {
		self == .microphoneAndMac && output == .speakers ? .macOnly : self
	}
}
