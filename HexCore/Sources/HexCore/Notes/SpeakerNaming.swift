import Foundation

public enum SpeakerNamingError: Error, LocalizedError, Equatable {
	case emptyName
	case notRenamable

	public var errorDescription: String? {
		switch self {
		case .emptyName: "Type a name first"
		case .notRenamable: "This speaker can't be renamed"
		}
	}
}

/// Naming a speaker in a notes transcript. The name goes into the session's `SpeakerRegistry` (so the
/// transcript, Edit, Copy and export all use it; the transcript lines keep speaker numbers). With
/// `remember`, the speaker's session voice is also stored as a sample of a named voiceprint that later sessions
/// recognise; a speaker already linked to one renames it only for a near-identical name, else it corrects the match. A voiceprint already stored under the same name
/// takes the voice in as another sample, so one person stays one voiceprint.
public enum SpeakerNaming {
	/// `NotesTranscript.edited` reads labels of up to 40 characters.
	public static let maxNameLength = 40
	/// IDs of other people's voiceprints start with this.
	public static let voiceprintIDPrefix = "person-"

	/// The name as stored: trimmed, colons and line breaks turned into spaces (a label ends at its colon),
	/// at most `maxNameLength` characters. Nil when nothing is left.
	public static func cleaned(_ name: String) -> String? {
		let flattened = name
			.replacingOccurrences(of: ":", with: " ")
			.components(separatedBy: .newlines)
			.joined(separator: " ")
			.split(whereSeparator: \.isWhitespace)
			.joined(separator: " ")
		let trimmed = String(flattened.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
		return trimmed.isEmpty ? nil : trimmed
	}

	private static let titles: Set<String> = ["dr", "mr", "mrs", "ms", "mx", "prof", "professor", "sir"]

	private static func words(_ name: String) -> Set<String> {
		Set(name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !titles.contains($0) })
	}

	private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
		var previous = Array(0 ... b.count)
		for (i, x) in a.enumerated() {
			var row = [i + 1]
			for (j, y) in b.enumerated() {
				row.append(min(previous[j + 1] + 1, row[j] + 1, previous[j] + (x == y ? 0 : 1)))
			}
			previous = row
		}
		return previous[b.count]
	}

	/// Whether `new` is the same name as `old` written differently ("Dr. Lee" -> "Dr. Priya Lee", "Hrushi" ->
	/// "Hrushi K.", "Priya" -> "Priyaa"): case-insensitively, one name's words all appear in the other (titles
	/// like "Dr." don't count), or the names are a typo apart: at most two edits, or for a name of five letters
	/// or fewer at most one edit with the same first letter. A shared surname alone ("John Smith" -> "Jane
	/// Smith") or a short name with another first letter ("Eli" -> "Ali") is a different person.
	public static func isSameName(_ old: String?, _ new: String) -> Bool {
		guard let old else { return true }
		let a = old.lowercased(), b = new.lowercased()
		if a == b { return true }
		let edits = editDistance(Array(a), Array(b))
		if min(a.count, b.count) <= 5 {
			if edits <= 1, a.first == b.first { return true }
		} else if edits <= 2 {
			return true
		}
		let oldWords = words(old), newWords = words(new)
		guard !oldWords.isEmpty, !newWords.isEmpty else { return false }
		return oldWords.isSubset(of: newWords) || newWords.isSubset(of: oldWords)
	}

	/// Names `speakerID` in `registry`. `sessionID` makes a saved voice sample unique to this session's speaker
	/// (`"<sessionID>/<speaker>"`): naming the same speaker again replaces it.
	///
	/// - A speaker with no stored voice, `remember` on: its session voice becomes a sample of the person
	///   already stored under that name (case-insensitive), else of a new one.
	/// - A speaker recognised as stored person P, renamed to a near-identical name: P is renamed.
	/// - Renamed to a clearly different name, the match was wrong (a correction): P keeps its name and loses
	///   this speaker's sample (P is deleted if that was its only one); the session voice becomes a sample of the
	///   person with the new name, and the speaker links to that person. P's stored voice is never copied, and
///   for the rest of the session the speaker is matched by its session voice, not P's.
/// - Named "Me" or "You": shown as the user; a stored person it was matched to loses this speaker's sample
///   and stops claiming its turns, as in a correction.
	///
	/// - `forceRename`: the user said it is the same person under a new name, so a recognised speaker's stored
	///   person is renamed even when the name isn't near the old one (the popover's "Same person, new name").
	///
	/// Voiceprints are written before the caller saves the registry.
	public static func apply(
		name rawName: String,
		to speakerID: Int,
		remember: Bool,
		forceRename: Bool = false,
		sessionID: String,
		registry: inout SpeakerRegistry,
		store: VoiceprintStore,
		now: Date = Date(),
		newID: () -> String = { voiceprintIDPrefix + UUID().uuidString.lowercased() }
	) throws {
		guard let name = cleaned(rawName) else { throw SpeakerNamingError.emptyName }
		guard let speaker = registry.speaker(speakerID), !(speaker.fixed && speaker.voiceprintID == Voiceprint.userID) else {
			throw SpeakerNamingError.notRenamable
		}
		// "Me" or "You": the user. Shown as "You" (merged into the user's voiceprint speaker when the session
		// has one, `SpeakerRegistry.consolidated`); no voice is saved, the user's own is learned from dictations.
		let linked = speaker.voiceprintID.flatMap(store.load).flatMap { $0.isUser ? nil : $0 }
		/// The match to `linked` was wrong: it loses this speaker's sample (deleted if that was its only one),
		/// and the speaker is matched by its session voice from now on.
		func releaseLinked() throws {
			guard let linked else { return }
			if let trimmed = linked.removingSample(source: "\(sessionID)/\(speaker.id)") {
				if trimmed.samples?.isEmpty == true {
					try store.delete(linked.id)
				} else {
					try store.save(trimmed)
				}
			}
			registry.useSessionVoice(speaker.id)
		}
		if SpeakerRegistry.isSelfName(name) {
			try releaseLinked()
			registry.rename(speaker.id, to: "You", voiceprintID: nil)
			return
		}
		// A remembered voice that was forgotten since: the speaker no longer has a saved voice (a speaker
		// recognised by voice in this session keeps its link, it was recognised).
		var voiceprintID = linked?.id ?? (speaker.fixed ? speaker.voiceprintID : nil)

		let voice = Voiceprint.normalized(speaker.sessionVoice)
		let sample = voice.isEmpty ? nil : Voiceprint.VoiceSample(
			source: "\(sessionID)/\(speaker.id)", embedding: voice, seconds: speaker.seconds, addedAt: now
		)
		/// Adds the session voice to the person already called `name` (never `excluding`), else to a new one.
		func save(_ sample: Voiceprint.VoiceSample, as name: String, excluding: String?) throws -> String {
			let existing = store.all().first {
				!$0.isUser && $0.id != excluding && $0.name?.caseInsensitiveCompare(name) == .orderedSame
			}
			var person = existing ?? Voiceprint(
				id: newID(), name: name, isUser: false, embedding: sample.embedding, enrolledAt: now,
				sourceCount: 0, sourceSeconds: 0, selfScoreMedian: 1, samples: []
			)
			person = person.adding(sample)
			try store.save(person)
			return person.id
		}

		if let linked {
			if forceRename || isSameName(linked.name, name) {
				// A true rename. Onto another stored person's name: the two become one.
				var renamed = linked
				renamed.name = name
				let other = store.all().first {
					!$0.isUser && $0.id != linked.id && $0.name?.caseInsensitiveCompare(name) == .orderedSame
				}
				if let other {
					var combined = other.merged(with: renamed)
					combined.name = name
					try store.save(combined)
					try store.delete(linked.id)
					voiceprintID = combined.id
				} else {
					try store.save(renamed)
				}
			} else {
				// A correction: P (`linked`) stays what it was, minus this speaker's sample.
				try releaseLinked()
				voiceprintID = try sample.map { try save($0, as: name, excluding: linked.id) }
			}
		} else if remember, let sample {
			voiceprintID = try save(sample, as: name, excluding: nil)
		}
		registry.rename(speakerID, to: name, voiceprintID: voiceprintID)
	}
}
