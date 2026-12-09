import Foundation

/// Decides when a mic-only Notes session should offer to add the Mac's audio: a stretch of chunks without
/// speech on the microphone. Pure; the engine feeds it one call per chunk.
public struct MacAudioSuggestionWatch: Sendable {
	/// The first chunk is cut at 20-30 s, so this fires on the first silent chunk.
	public static let firstWait: Double = 20
	public static let laterWait: Double = 120

	private var quietSeconds: Double = 0
	private var wait: Double = firstWait
	private var firedInStretch = false
	private var dismissed = false

	public init() {}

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
