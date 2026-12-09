import Foundation

/// Why a mic-only Notes session offers to add the Mac's audio.
public enum MacAudioSuggestion: Equatable, Sendable {
	/// A stretch without speech on the mic while another app plays.
	case quietMic
	/// On headphones while another app records the mic and something plays: most likely a call whose other
	/// side the mic can't hear. The user talks, so the mic is never quiet and `quietMic` would never fire.
	case callOnHeadphones
}

/// Decides when a mic-only Notes session should offer to add the Mac's audio: a stretch of chunks without
/// speech on the microphone, or a call heard on headphones. Pure; the engine feeds it one call per chunk.
public struct MacAudioSuggestionWatch: Sendable {
	/// The first chunk is cut at 20-30 s, so this fires on the first silent chunk.
	public static let firstWait: Double = 20
	public static let laterWait: Double = 120

	private var quietSeconds: Double = 0
	private var wait: Double = firstWait
	private var firedInStretch = false
	private var dismissed = false
	private var callOffered = false

	public init() {}

	/// Whether to check for a call now: on headphones, once per session, until dismissed. Lets the engine skip
	/// listing the audio processes when the answer can't matter.
	public func wantsCallCheck(output: OutputKind) -> Bool {
		output == .headphones && !callOffered && !dismissed
	}

	/// After each chunk on headphones: another process records the mic (`othersRecording`) and one plays
	/// (`othersPlaying`, it may be the same process). True once per session, whatever the mic heard.
	public mutating func recordCall(output: OutputKind, othersRecording: Bool, othersPlaying: Bool) -> Bool {
		guard wantsCallCheck(output: output), othersRecording, othersPlaying else { return false }
		callOffered = true
		return true
	}

	/// Adds a chunk of `seconds`; true once per quiet stretch when it has lasted long enough. Speech resets
	/// the stretch and arms `laterWait`.
	public mutating func record(seconds: Double, speech: Bool) -> Bool {
		guard !dismissed else { return false }
		if speech {
			quietSeconds = 0
			wait = Self.laterWait
			firedInStretch = false
			return false
		}
		quietSeconds += seconds
		if !firedInStretch, quietSeconds >= wait {
			firedInStretch = true
			return true
		}
		return false
	}

	/// The quiet stretch fired but the Mac wasn't playing: nothing was offered, so the next quiet chunk checks
	/// again (the stretch has already lasted long enough).
	public mutating func macWasNotPlaying() {
		firedInStretch = false
	}

	/// The output moved to headphones: the suggestion may fire again for the current stretch after `firstWait`.
	public mutating func outputBecameHeadphones() {
		wait = Self.firstWait
		firedInStretch = false
	}

	/// No more suggestions this session (the pill was used or the shortcut pressed).
	public mutating func dismiss() {
		dismissed = true
	}
}

/// When a Mac-audio tap that hears only exact zeros while another app has the output running should say so.
/// The OS gives zeros, not an error, when the Screen & System Audio Recording permission is missing. A Mac
/// whose tap has never delivered sound is told after `firstSeconds`; once a tap has (the permission was
/// granted), zeros are more often a call with nobody talking, so only after `confirmedSeconds`; that still
/// catches a permission revoked since.
public enum MacAudioZeros {
	public static let firstSeconds: Double = 10
	public static let confirmedSeconds: Double = 60

	public static func shouldReport(zeroSeconds: Double, everDeliveredSound: Bool) -> Bool {
		zeroSeconds >= (everDeliveredSound ? confirmedSeconds : firstSeconds)
	}
}

/// Where the Mac's sound goes, as far as the system says.
public enum OutputKind: String, Sendable {
	case headphones, speakers, unknown

	private static func code(_ string: String) -> UInt32 {
		string.utf8.reduce(0) { $0 << 8 | UInt32($1) }
	}

	/// `transport` is `kAudioDevicePropertyTransportType`, `dataSource` the output's
	/// `kAudioDevicePropertyDataSource` (nil when absent); both four-character codes.
	/// Bluetooth/BLE and the built-in headphone jack are headphones; the built-in speaker, HDMI, DisplayPort
	/// and AirPlay are speakers; USB, virtual, aggregate and the rest are unknown (a USB DAC with headphones
	/// can't be told from one with speakers).
	public static func classify(transport: UInt32, dataSource: UInt32?) -> OutputKind {
		switch transport {
		case code("blue"), code("blea"):
			return .headphones
		case code("bltn"):
			if dataSource == code("hdpn") { return .headphones }
			if dataSource == code("ispk") { return .speakers }
			return .unknown
		case code("hdmi"), code("dprt"), code("airp"):
			return .speakers
		default:
			return .unknown
		}
	}
}
