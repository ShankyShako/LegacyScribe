import Foundation

/// A notes session's `session.json`. The stage says where to pick up after a crash or quit.
public struct NotesSession: Codable, Equatable, Sendable, Identifiable {
	public enum Stage: String, Codable, Sendable {
		/// Capture is running; the transcribe loop drains `pending/` as chunks arrive.
		case recording
		/// Capture stopped; the loop finishes the chunks still pending.
		case transcribing
		/// The local model is writing `notes/part-NN.md`, then `notes.md`.
		case noting
		case done
	}

	/// Also the folder name: `yyyy-MM-dd-HHmmss`, so names sort by start time.
	public var id: String
	public var startedAt: Date
	public var stage: Stage
	/// When capture stopped.
	public var endedAt: Date?
	/// The last notes attempt's error, shown with a Retry button; cleared when notes are written.
	public var notesError: String?
	/// Model that wrote `notes.md`.
	public var notesModel: String?
	/// The `NotesTrims.version` `notes.md` was written from; nil (written before trimming) reads as 0.
	public var notesTrimsVersion: Int?
	/// What the session records; nil (written before Mac audio) reads as `.microphone`. Written at the start and
	/// whenever the Mac track is added or removed.
	public var recordSource: NotesRecordSource?
	/// The user asked to keep this session's audio chunks in `kept-audio/`; nil reads as false.
	public var keepAudio: Bool?

	/// The notes are written and the trims have changed since: "Write notes again" is offered.
	public func notesStale(trimsVersion: Int) -> Bool {
		stage == .done && trimsVersion != (notesTrimsVersion ?? 0)
	}

	public init(id: String, startedAt: Date, stage: Stage = .recording) {
		self.id = id
		self.startedAt = startedAt
		self.stage = stage
	}

	public static func id(for date: Date, timeZone: TimeZone = .current) -> String {
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.timeZone = timeZone
		formatter.dateFormat = "yyyy-MM-dd-HHmmss"
		return formatter.string(from: date)
	}

	/// A session stops at 2 h, which keeps the transcript and the notes pass bounded.
	public static let maxDuration: TimeInterval = 2 * 60 * 60
	/// The indicator warns this long before the cap.
	public static let warningLead: TimeInterval = 5 * 60
	/// A session stopped sooner was started by mistake (a held key, a stray tap): deleted, not listed.
	public static let stopDiscardSeconds: TimeInterval = 5
	/// Esc this soon after the start discards the session rather than saving it.
	public static let escapeDiscardSeconds: TimeInterval = 10
}

/// Where a session's files live: `<data root>/Notes/<id>/`.
public struct NotesSessionFolder: Sendable {
	public let url: URL

	public init(_ url: URL) {
		self.url = url
	}

	public var manifestURL: URL { url.appending(component: "session.json") }
	public var pendingURL: URL { url.appending(component: "pending", directoryHint: .isDirectory) }
	/// Chunks of a `keepAudio` session are moved here, not deleted, once their transcript line is committed.
	public var keptAudioURL: URL { url.appending(component: "kept-audio", directoryHint: .isDirectory) }
	public var failedURL: URL { url.appending(component: "failed", directoryHint: .isDirectory) }
	public var partsURL: URL { url.appending(component: "notes", directoryHint: .isDirectory) }
	public var notesURL: URL { url.appending(component: "notes.md") }
	public var transcript: NotesTranscriptFile { NotesTranscriptFile(directory: url) }
	/// The session's `SpeakerRegistry`, written before each transcript commit that added a speaker turn.
	public var speakersURL: URL { url.appending(component: "speakers.json") }

	public func pendingChunkURL(_ index: Int) -> URL {
		pendingURL.appending(component: Self.chunkName(index))
	}

	public func failedChunkURL(_ index: Int) -> URL {
		failedURL.appending(component: Self.chunkName(index))
	}

	public func partURL(_ index: Int) -> URL {
		partsURL.appending(component: String(format: "part-%02d.md", index))
	}

	static func chunkName(_ index: Int) -> String {
		String(format: "%05d.wav", index)
	}

	/// The Mac-audio track of a chunk, beside the microphone's file.
	public static func macChunkName(_ index: Int) -> String {
		String(format: "%05d.mac.wav", index)
	}

	public func pendingMacChunkURL(_ index: Int) -> URL {
		pendingURL.appending(component: Self.macChunkName(index))
	}

	public func failedMacChunkURL(_ index: Int) -> URL {
		failedURL.appending(component: Self.macChunkName(index))
	}

	/// Index from a chunk file name (`00042.wav` → 42); nil for anything else, such as a `.partial` file.
	public static func chunkIndex(fromName name: String) -> Int? {
		guard name.hasSuffix(".wav") else { return nil }
		if name.hasSuffix(".mac.wav") { return Int(name.dropLast(8)) }
		return Int(name.dropLast(4))
	}

	public static func partIndex(fromName name: String) -> Int? {
		guard name.hasPrefix("part-"), name.hasSuffix(".md") else { return nil }
		return Int(name.dropFirst(5).dropLast(3))
	}

	public func createDirectories() throws {
		let fm = FileManager.default
		for directory in [url, pendingURL, failedURL, partsURL] {
			try fm.createDirectory(at: directory, withIntermediateDirectories: true)
		}
	}

	public func loadManifest() -> NotesSession? {
		guard let data = try? Data(contentsOf: manifestURL) else { return nil }
		return try? Self.decoder.decode(NotesSession.self, from: data)
	}

	public func saveManifest(_ session: NotesSession) throws {
		try Self.encoder.encode(session).write(to: manifestURL, options: .atomic)
	}

	/// Nil when the session has none (recorded before speaker labels, or no speaker heard yet) or it doesn't parse.
	public func loadSpeakers() -> SpeakerRegistry? {
		guard let data = try? Data(contentsOf: speakersURL) else { return nil }
		return try? JSONDecoder().decode(SpeakerRegistry.self, from: data)
	}

	public var trimsURL: URL { url.appending(component: "trims.json") }

	/// The stretches left out of the notes; none when the file is missing or doesn't parse.
	public func loadTrims() -> NotesTrims {
		guard let data = try? Data(contentsOf: trimsURL) else { return NotesTrims() }
		return (try? JSONDecoder().decode(NotesTrims.self, from: data)) ?? NotesTrims()
	}

	/// Atomic, in its own file: a trim never touches `transcript.jsonl`.
	public func saveTrims(_ trims: NotesTrims) throws {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		try encoder.encode(trims).write(to: trimsURL, options: .atomic)
	}

	/// Atomic. A registry ahead of the transcript is harmless; one behind it would renumber speakers.
	public func saveSpeakers(_ registry: SpeakerRegistry) throws {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		try encoder.encode(registry).write(to: speakersURL, options: .atomic)
	}

	/// Chunk indices waiting in `pending/`, oldest first.
	public func pendingChunks() -> [Int] {
		Self.indices(in: pendingURL, parse: Self.chunkIndex(fromName:))
	}

	/// The chunk to transcribe next. A chunk of two tracks is two files renamed into `pending/` one after the
	/// other, so while capture runs only chunks it has reported complete (`published`) are taken: one whose
	/// Mac file is in place but whose mic file isn't yet must wait. With no capture (`published` nil: the
	/// session stopped, or crash recovery) everything present is complete or never will be, so the oldest goes.
	public static func nextChunk(pending: [Int], published: Set<Int>?) -> Int? {
		guard let published else { return pending.min() }
		return pending.filter(published.contains).min()
	}

	public func failedChunks() -> [Int] {
		Self.indices(in: failedURL, parse: Self.chunkIndex(fromName:))
	}

	public func savedParts() -> Set<Int> {
		Set(Self.indices(in: partsURL, parse: Self.partIndex(fromName:)))
	}

	static func indices(in directory: URL, parse: (String) -> Int?) -> [Int] {
		let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
		return Set(names.compactMap(parse)).sorted()
	}

	static let encoder: JSONEncoder = {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
		encoder.dateEncodingStrategy = .iso8601
		return encoder
	}()

	static let decoder: JSONDecoder = {
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .iso8601
		return decoder
	}()
}

/// What to do with an unfinished session found at launch.
public enum NotesRecovery {
	public struct Plan: Equatable, Sendable {
		/// Pending chunks to transcribe, oldest first.
		public var queue: [Int]
		/// Pending chunks already in the transcript: a crash came between the commit and the delete.
		public var alreadyTranscribed: [Int]
		/// The stage to continue in. A session that was recording has lost its capture, so it moves on.
		public var stage: NotesSession.Stage
	}

	/// Microphone partials in the pending folder that are complete and should be renamed into place rather
	/// than deleted: capture writes and syncs both partials of a pair before renaming either, Mac file first,
	/// so a `<index>.wav.partial` beside a renamed `<index>.mac.wav` is a whole recording cut off between the
	/// two renames. Any other partial may be half written. Returns (partial, destination) file names.
	public static func completedPartials(in names: [String]) -> [(partial: String, destination: String)] {
		let present = Set(names)
		return names.sorted().compactMap { name in
			guard name.hasSuffix(".wav.partial"), !name.hasSuffix(".mac.wav.partial") else { return nil }
			let destination = String(name.dropLast(".partial".count))
			let mac = String(destination.dropLast(".wav".count)) + ".mac.wav"
			guard present.contains(mac), !present.contains(destination) else { return nil }
			return (name, destination)
		}
	}

	public static func plan(stage: NotesSession.Stage, pending: [Int], transcript: NotesTranscript) -> Plan {
		let done = pending.filter { transcript.contains(chunk: $0) }
		let queue = pending.filter { !transcript.contains(chunk: $0) }
		let next: NotesSession.Stage = switch stage {
		case .recording, .transcribing: queue.isEmpty ? .noting : .transcribing
		case .noting, .done: stage
		}
		return Plan(queue: queue, alreadyTranscribed: done, stage: next)
	}
}
