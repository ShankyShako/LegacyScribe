import Foundation

/// Two-track Notes on speakers: the microphone also hears what the Mac plays, so the far side's words can
/// come back on the mic track and be labelled "You". The mic track is always kept; a mic turn is dropped as
/// echo only when it lies almost wholly inside Mac speech in time and most of its words are in that Mac
/// speech's text. An echo plays back as the Mac plays, so a reply that starts as the far side stops is kept
/// even when it repeats their words ("Can we ship Friday?" → "No, we can't ship Friday."), and the user
/// talking over the call (different words) is kept, so a wrong output guess never loses their voice.
/// Left ambiguous: a one-word answer said over the far side while they say the same word ("yes") is dropped,
/// and so is a reply said over the far side that repeats them word for word with one word added.
public enum NotesEchoFilter {
	/// A mic turn is echo when at least this share of its words appear, in the same order, in the overlapping
	/// Mac text. Cohere hears an echo slightly differently from the clean Mac track, so not 100%; an echo is a
	/// replay, so order counts, and a reply spoken over the far side that reuses their words but adds its own
	/// ("No, we cannot ship the release on Friday" over "We can ship the release on Friday": 6 of 8) is kept.
	public static let matchFraction = 0.8
	/// The echo reaches the mic a little after the Mac plays it, and Silero pads its ranges: Mac speech is
	/// widened by this much on both sides before the overlap test.
	public static let toleranceSeconds = 0.5
	/// At least this share of a mic turn's span must lie inside the widened Mac speech for it to be echo.
	public static let containedFraction = 0.8
	/// Mic stretches closer than this, and over the same Mac turn (or over none), make one mic turn.
	public static let joinGapSeconds = NotesTurns.joinGapSeconds

	/// A transcribed turn: its speech span on the chunk's sample axis and its text.
	public struct Piece: Equatable, Sendable {
		public var range: Range<Int>
		public var text: String

		public init(range: Range<Int>, text: String) {
			self.range = range
			self.text = text
		}
	}

	/// Indexes into `mic` of the turns that are echo of `mac`.
	public static func echoes(mic: [Piece], mac: [Piece], sampleRate: Int = NotesChunker.sampleRate) -> Set<Int> {
		guard !mac.isEmpty else { return [] }
		let tolerance = Int(toleranceSeconds * Double(sampleRate))
		var dropped: Set<Int> = []
		for (index, piece) in mic.enumerated() {
			let overlapping = mac.filter {
				piece.range.lowerBound < $0.range.upperBound + tolerance && $0.range.lowerBound - tolerance < piece.range.upperBound
			}
			guard !overlapping.isEmpty else { continue }
			let length = piece.range.count
			guard length > 0 else { continue }
			let inside = covered(piece.range, by: overlapping.map { ($0.range.lowerBound - tolerance) ..< ($0.range.upperBound + tolerance) })
			guard Double(inside) >= containedFraction * Double(length) else { continue }
			let inOrder = overlapping.sorted { $0.range.lowerBound < $1.range.lowerBound }
			if isEcho(mic: piece.text, mac: inOrder.map(\.text)) { dropped.insert(index) }
		}
		return dropped
	}

	/// Samples of `range` inside the union of `spans`.
	static func covered(_ range: Range<Int>, by spans: [Range<Int>]) -> Int {
		var total = 0
		var cursor = range.lowerBound
		for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
			let start = max(cursor, span.lowerBound, range.lowerBound)
			let end = min(span.upperBound, range.upperBound)
			if end > start {
				total += end - start
				cursor = end
			}
		}
		return total
	}

	/// True when at least `matchFraction` of the mic text's words appear in the Mac texts (joined in the given
	/// order) as a common subsequence: each Mac word matches at most one mic word, and in order, so a repeated
	/// "the" doesn't count many times and shuffled words don't add up to an echo. Empty mic text: false.
	public static func isEcho(mic: String, mac: [String]) -> Bool {
		let micWords = words(mic)
		guard !micWords.isEmpty else { return false }
		let macWords = mac.flatMap(words)
		return Double(commonSubsequence(micWords, macWords)) >= matchFraction * Double(micWords.count)
	}

	/// Length of the longest common subsequence of two word lists.
	static func commonSubsequence(_ a: [String], _ b: [String]) -> Int {
		guard !a.isEmpty, !b.isEmpty else { return 0 }
		var previous = [Int](repeating: 0, count: b.count + 1)
		var row = previous
		for word in a {
			for (j, other) in b.enumerated() {
				row[j + 1] = word == other ? previous[j] + 1 : max(previous[j + 1], row[j])
			}
			swap(&previous, &row)
		}
		return previous[b.count]
	}

	/// Lowercased words with punctuation and apostrophes removed ("Don't," → "dont").
	public static func words(_ text: String) -> [String] {
		text.lowercased()
			.replacingOccurrences(of: "'", with: "")
			.replacingOccurrences(of: "\u{2019}", with: "")
			.components(separatedBy: CharacterSet.alphanumerics.inverted)
			.filter { !$0.isEmpty }
	}

	/// The mic track's speech grouped into turns when the Mac track has speech: each mic stretch belongs to
	/// the Mac turn it overlaps most (or none), and consecutive stretches join only with the same owner, a gap
	/// under `joinGapSeconds` and the group within `NotesTurns.maxTurnSeconds`. So an echo of the far side and
	/// the user's reply right after it become separate turns, and dropping one never drops the other.
	/// `macSpeech` holds each Mac turn's speech ranges. Every mic range lands in exactly one group.
	public static func micGroups(
		speech: [Range<Int>],
		macSpeech: [[Range<Int>]],
		sampleRate: Int = NotesChunker.sampleRate
	) -> [[Range<Int>]] {
		let joinGap = Int(joinGapSeconds * Double(sampleRate))
		let maxLength = Int(NotesTurns.maxTurnSeconds * Double(sampleRate))
		func owner(_ range: Range<Int>) -> Int? {
			var best: (index: Int, overlap: Int)?
			for (index, ranges) in macSpeech.enumerated() {
				let overlap = ranges.reduce(0) { $0 + max(0, min($1.upperBound, range.upperBound) - max($1.lowerBound, range.lowerBound)) }
				if overlap > 0, overlap > (best?.overlap ?? 0) { best = (index, overlap) }
			}
			return best?.index
		}
		var groups: [(owner: Int?, ranges: [Range<Int>])] = []
		for range in speech.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
			let mine = owner(range)
			if let last = groups.last, last.owner == mine,
			   let first = last.ranges.first, let end = last.ranges.last?.upperBound,
			   range.lowerBound - end < joinGap, range.upperBound - first.lowerBound <= maxLength {
				groups[groups.count - 1].ranges.append(range)
			} else {
				groups.append((mine, [range]))
			}
		}
		return groups.map(\.ranges)
	}
}
