import Foundation

/// One chunk of a session in both tracks, on one time axis. A track with no samples in the window is nil.
public struct NotesChunkPair: Equatable, Sendable {
	public var index: Int
	public var mic: [Float]?
	public var mac: [Float]?

	public init(index: Int, mic: [Float]?, mac: [Float]?) {
		self.index = index
		self.mic = mic
		self.mac = mac
	}
}

/// Cuts the microphone and the Mac's audio into chunks that share one window `[start, cut)` on the session's
/// sample axis. A track that joins mid-window is zero-padded from the window start to its first sample;
/// samples before the window start are dropped; a track short at the cut is zero-padded and its surplus
/// carried. The cut is the quietest point over both tracks' summed energy, so a far-side word is never split.
public struct NotesTwoTrackChunker: Sendable {
	public enum Track: Sendable { case mic, mac }

	private struct Buffer: Sendable {
		var samples: [Float] = []
		/// Real samples have entered the current window.
		var started = false
	}

	private let primary: Track
	private var mic = Buffer()
	private var mac = Buffer()
	private var windowStart = 0
	private var nextIndex = 0

	public init(primary: Track) {
		self.primary = primary
	}

	private static var limit: Int { NotesChunker.maxSeconds * NotesChunker.sampleRate }

	/// Adds samples whose first sample sits at `position` on the session axis; returns the chunks completed.
	public mutating func append(_ track: Track, _ samples: [Float], position: Int) -> [NotesChunkPair] {
		var buffer = self[track]
		var samples = samples[...]
		var position = position
		if position < windowStart + (buffer.started ? buffer.samples.count : 0) {
			// Before the window, or overlapping what is already held: drop it.
			let covered = windowStart + (buffer.started ? buffer.samples.count : 0)
			let drop = min(samples.count, covered - position)
			samples = samples.dropFirst(drop)
			position += drop
		}
		if !samples.isEmpty {
			if !buffer.started {
				buffer.started = true
				buffer.samples = [Float](repeating: 0, count: max(0, position - windowStart))
			} else {
				let covered = windowStart + buffer.samples.count
				if position > covered {
					buffer.samples.append(contentsOf: [Float](repeating: 0, count: position - covered))
				}
			}
			buffer.samples.append(contentsOf: samples)
		}
		self[track] = buffer
		return drain()
	}

	/// The tails of both tracks, padded to one length; nil when nothing is buffered.
	public mutating func finish() -> NotesChunkPair? {
		let micTail = mic.started ? mic.samples : nil
		let macTail = mac.started ? mac.samples : nil
		let length = max(micTail?.count ?? 0, macTail?.count ?? 0)
		defer {
			mic = Buffer()
			mac = Buffer()
		}
		guard length > 0 else { return nil }
		func padded(_ samples: [Float]?) -> [Float]? {
			guard var samples else { return nil }
			samples.append(contentsOf: [Float](repeating: 0, count: length - samples.count))
			return samples
		}
		let pair = NotesChunkPair(index: nextIndex, mic: padded(micTail), mac: padded(macTail))
		nextIndex += 1
		return pair
	}

	private subscript(track: Track) -> Buffer {
		get { track == .mic ? mic : mac }
		set { if track == .mic { mic = newValue } else { mac = newValue } }
	}

	private mutating func drain() -> [NotesChunkPair] {
		var pairs: [NotesChunkPair] = []
		while shouldCut {
			pairs.append(cut())
		}
		return pairs
	}

	/// The window closes when the primary track fills it. A track that isn't the primary may lag behind and
	/// catch up, so it only forces a cut after `straySeconds` of surplus (a primary that never delivers).
	private static let straySeconds = 10

	private var shouldCut: Bool {
		let limit = Self.limit
		if self[primary].started, self[primary].samples.count >= limit { return true }
		let forced = limit + Self.straySeconds * NotesChunker.sampleRate
		return mic.samples.count >= forced || mac.samples.count >= forced
	}

	private mutating func cut() -> NotesChunkPair {
		let limit = Self.limit
		func window(_ buffer: Buffer) -> [Float]? {
			guard buffer.started else { return nil }
			return Array(buffer.samples.prefix(limit)) + [Float](repeating: 0, count: max(0, limit - buffer.samples.count))
		}
		let micWindow = window(mic)
		let macWindow = window(mac)
		let basis: [Float]
		if let micWindow, let macWindow {
			basis = zip(micWindow, macWindow).map { ($0 * $0 + $1 * $1).squareRoot() }
		} else {
			basis = micWindow ?? macWindow ?? []
		}
		let point = NotesChunker.quietestCut(in: basis)

		func rest(_ buffer: Buffer) -> Buffer {
			var next = Buffer()
			if buffer.samples.count > point {
				next.samples = Array(buffer.samples[point...])
				next.started = true
			}
			return next
		}
		let pair = NotesChunkPair(index: nextIndex, mic: micWindow.map { Array($0.prefix(point)) }, mac: macWindow.map { Array($0.prefix(point)) })
		mic = rest(mic)
		mac = rest(mac)
		windowStart += point
		nextIndex += 1
		return pair
	}
}
