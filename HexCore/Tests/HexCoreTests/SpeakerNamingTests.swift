import Foundation
@testable import HexCore
import Testing

struct SpeakerNamingTests {
	static func person(_ id: String, _ name: String, axis: Int, seconds: Double = 60) -> Voiceprint {
		var voiceprint = Vectors.voiceprint(id: id, isUser: false, embedding: Vectors.axis(axis))
		voiceprint.name = name
		voiceprint.sourceCount = 1
		voiceprint.sourceSeconds = seconds
		return voiceprint
	}

	/// A unit vector at cosine `score` with axis `near`, in the plane of `near` and `other`.
	static func atScore(_ score: Float, near: Int, other: Int) -> [Float] {
		Vectors.mix(score, Vectors.axis(near), (1 - score * score).squareRoot(), Vectors.axis(other))
	}

	@Test
	func namedVoiceprintsSeedTheRegistryAsFixedSpeakers() throws {
		let lee = Self.person("person-lee", "Dr. Lee", axis: 1)
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint(), lee])
		let seeded = try #require(registry.speaker(SpeakerRegistry.rememberedIDBase))
		#expect(seeded.fixed)
		#expect(seeded.name == "Dr. Lee")
		#expect(seeded.voiceprintID == "person-lee")
		#expect(registry.speakerCount == 0)

		// Matched at the voiceprint cutoff, like the user, and the centroid never moves.
		#expect(registry.assign(Self.atScore(0.45, near: 1, other: 7), seconds: 4) == SpeakerRegistry.rememberedIDBase)
		#expect(registry.speaker(SpeakerRegistry.rememberedIDBase)?.embedding == seeded.embedding)
		#expect(registry.label(SpeakerRegistry.rememberedIDBase) == "Dr. Lee")
		// Under the cutoff: a new voice, numbered as if no one were remembered.
		#expect(registry.assign(Self.atScore(0.35, near: 1, other: 8), seconds: 4) == 2)
		#expect(registry.label(2) == "Speaker 2")
		#expect(registry.assign(Vectors.axis(0), seconds: 4) == 1)
		#expect(registry.label(1) == "You")
	}

	@Test
	func aRenameIsStoredInTheRegistryAndUsedByTheLabels() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		let folder = NotesSessionFolder(FileManager.default.temporaryDirectory.appending(component: "notes-\(UUID().uuidString)"))
		try folder.createDirectories()
		defer { try? FileManager.default.removeItem(at: folder.url) }

		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		_ = registry.assign(Vectors.axis(0), seconds: 5)
		_ = registry.assign(Vectors.axis(2), seconds: 340)
		var transcript = NotesTranscript()
		transcript.add(NotesTranscriptLine(chunk: 1, turns: [
			NotesTranscriptTurn(speaker: 2, text: "Posters are A0 portrait."),
			NotesTranscriptTurn(speaker: 1, text: "Can we bring a laptop?"),
		]))

		try SpeakerNaming.apply(name: "  Dr.  Lee ", to: 2, remember: false, sessionID: "s1", registry: &registry, store: store)
		try folder.saveSpeakers(registry)
		let loaded = try #require(folder.loadSpeakers())
		#expect(loaded.label(2) == "Dr. Lee")
		#expect(loaded.speaker(2)?.voiceprintID == nil)
		#expect(store.all().isEmpty)
		// The transcript keeps numbers; labels, Copy and Edit read the name.
		#expect(transcript.lines[0].turns?.map(\.speaker) == [2, 1])
		let text = transcript.paragraphs(labels: loaded.transcriptLabels)
		#expect(text == "Dr. Lee: Posters are A0 portrait.\n\nYou: Can we bring a laptop?")
		#expect(transcript.edited(text, registry: loaded).lines.first?.turns?.first?.speaker == 2)

		// "You" (the voiceprint speaker) can't be renamed; naming someone else "you" makes them the user,
		// shown merged into "You", with no voice saved.
		#expect(throws: SpeakerNamingError.notRenamable) {
			try SpeakerNaming.apply(name: "Me", to: 1, remember: false, sessionID: "s1", registry: &registry, store: store)
		}
		try SpeakerNaming.apply(name: " you ", to: 2, remember: true, sessionID: "s1", registry: &registry, store: store)
		#expect(registry.consolidated().label(2) == "You")
		#expect(registry.consolidated().speakerCount == 1)
		#expect(store.all().isEmpty)
		#expect(SpeakerNaming.cleaned("Dr: Lee\nthe second") == "Dr Lee the second")
	}

	@Test
	func rememberingStoresTheSessionCentroidAndARenameUpdatesIt() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		_ = registry.assign(Vectors.axis(2), seconds: 340)

		try SpeakerNaming.apply(name: "Dr. Lee", to: 2, remember: true, sessionID: "s1", registry: &registry, store: store, newID: { "person-a" })
		let saved = try #require(store.load("person-a"))
		#expect(saved.name == "Dr. Lee")
		#expect(!saved.isUser)
		#expect(saved.embedding == Vectors.axis(2))
		#expect(saved.sourceSeconds == 340)
		#expect(saved.samples?.map(\.source) == ["s1/2"])
		#expect(registry.speaker(2)?.voiceprintID == "person-a")

		// A later session recognises the voice; renaming it there renames the voiceprint.
		var later = SpeakerRegistry(voiceprints: store.all())
		let id = later.assign(Vectors.axis(2), seconds: 10)
		#expect(later.label(id) == "Dr. Lee")
		try SpeakerNaming.apply(name: "Dr. Priya Lee", to: id, remember: false, sessionID: "s1", registry: &later, store: store)
		#expect(store.load("person-a")?.name == "Dr. Priya Lee")
		#expect(store.all().count == 1)
		#expect(later.label(id) == "Dr. Priya Lee")
	}

	/// "Same person, new name": a recognised speaker given a name that isn't near the stored one renames the
	/// stored person (default: a correction, which leaves the stored person alone).
	@Test
	func forcedRenameRenamesTheStoredPersonAndACorrectionDoesNot() throws {
		func recognised(_ store: VoiceprintStore) throws -> (SpeakerRegistry, Int) {
			try store.save(Self.person("person-lee", "Dr. Lee", axis: 1, seconds: 300))
			var registry = SpeakerRegistry(voiceprints: store.all())
			let id = registry.assign(Vectors.axis(1), seconds: 10)
			return (registry, id)
		}
		let forcedStore = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: forcedStore.directory) }
		var (forced, id) = try recognised(forcedStore)
		#expect(!SpeakerNaming.isSameName("Dr. Lee", "Jordan"))
		try SpeakerNaming.apply(name: "Jordan", to: id, remember: true, forceRename: true, sessionID: "s1", registry: &forced, store: forcedStore)
		#expect(forcedStore.all().map(\.id) == ["person-lee"])
		#expect(forcedStore.load("person-lee")?.name == "Jordan")
		#expect(forced.speaker(id)?.voiceprintID == "person-lee")
		#expect(forced.label(id) == "Jordan")

		let correctedStore = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: correctedStore.directory) }
		var (corrected, otherID) = try recognised(correctedStore)
		try SpeakerNaming.apply(name: "Jordan", to: otherID, remember: true, sessionID: "s1", registry: &corrected, store: correctedStore)
		#expect(correctedStore.load("person-lee")?.name == "Dr. Lee")
		#expect(corrected.speaker(otherID)?.voiceprintID != "person-lee")
	}

	@Test
	func namingSomeoneAlreadyStoredMergesWeightedBySeconds() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		try store.save(Self.person("person-lee", "Dr. Lee", axis: 1, seconds: 300))

		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		_ = registry.assign(Vectors.axis(2), seconds: 100)
		try SpeakerNaming.apply(name: "dr. lee", to: 2, remember: true, sessionID: "s1", registry: &registry, store: store, newID: { "person-new" })

		#expect(store.all().map(\.id) == ["person-lee"])
		let merged = try #require(store.load("person-lee"))
		#expect(merged.name == "Dr. Lee")
		#expect(merged.sourceSeconds == 400)
		#expect(merged.sourceCount == 2)
		// 3:1 by seconds: (0.75, 0.25) normalized.
		let norm = (Float(0.75 * 0.75 + 0.25 * 0.25)).squareRoot()
		#expect(abs(merged.embedding[1] - 0.75 / norm) < 1e-5)
		#expect(abs(merged.embedding[2] - 0.25 / norm) < 1e-5)
		#expect(abs(Vectors.norm(merged.embedding) - 1) < 1e-5)
		#expect(registry.speaker(2)?.voiceprintID == "person-lee")

		// A recognised person renamed to someone else's name is a correction: Sam stays (an old file with no
		// samples is never deleted) and the session's voice joins Dr. Lee.
		try store.save(Self.person("person-sam", "Sam", axis: 3, seconds: 0))
		var later = SpeakerRegistry(voiceprints: store.all())
		let sam = later.assign(Vectors.axis(3), seconds: 5)
		try SpeakerNaming.apply(name: "Dr. Lee", to: sam, remember: true, sessionID: "s1", registry: &later, store: store)
		#expect(store.all().map(\.id) == ["person-lee", "person-sam"])
		#expect(store.load("person-sam")?.name == "Sam")
		#expect(store.load("person-sam")?.embedding == Vectors.axis(3))
		#expect(later.speaker(sam)?.voiceprintID == "person-lee")
		#expect(store.load("person-lee")?.sourceSeconds == 405)
		#expect(store.load("person-lee")?.samples?.count == 3)
	}

	@Test
	func anOldSpeakersFileWithoutNamesStillLoads() throws {
		let folder = NotesSessionFolder(FileManager.default.temporaryDirectory.appending(component: "notes-\(UUID().uuidString)"))
		try folder.createDirectories()
		defer { try? FileManager.default.removeItem(at: folder.url) }
		let zeros = Array(repeating: "0", count: Voiceprint.dimensions - 1).joined(separator: ",")
		// As the first build wrote it: no `name` or `voiceprintID` for other speakers.
		let json = """
		{"speakers":[\
		{"embedding":[1,\(zeros)],"fixed":true,"id":1,"name":"You","seconds":12.5,"turns":3,"voiceprintID":"you"},\
		{"embedding":[0,1,\(zeros.dropFirst(2))],"fixed":false,"id":2,"seconds":40,"turns":5}]}
		"""
		try Data(json.utf8).write(to: folder.speakersURL)
		var registry = try #require(folder.loadSpeakers())
		#expect(registry.label(1) == "You")
		#expect(registry.label(2) == "Speaker 2")
		#expect(registry.speaker(2)?.name == nil)
		#expect(registry.assign(Vectors.axis(9), seconds: 5) == 3)
	}

	@Test
	func aChunkFinishedAfterARenameKeepsTheName() {
		var current = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		_ = current.assign(Vectors.axis(2), seconds: 5)
		var chunk = current
		_ = chunk.assign(Vectors.axis(3), seconds: 5)
		current.rename(2, to: "Dr. Lee", voiceprintID: "person-a")
		chunk.adoptNames(from: current)
		#expect(chunk.label(2) == "Dr. Lee")
		#expect(chunk.speaker(2)?.voiceprintID == "person-a")
		#expect(chunk.label(3) == "Speaker 3")
	}

	// MARK: Samples and corrections

	/// A session speaker recognised as the stored `person` and heard at `voice`.
	static func recognised(_ person: Voiceprint, voice: [Float], seconds: Double = 20) -> (SpeakerRegistry, Int) {
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint(), person])
		let id = registry.assign(voice, seconds: seconds)
		return (registry, id)
	}

	static func sampled(_ id: String, _ name: String, axis: Int, source: String, seconds: Double = 60) -> Voiceprint {
		var person = person(id, name, axis: axis, seconds: seconds)
		person.samples = [.init(source: source, embedding: Vectors.axis(axis), seconds: seconds, addedAt: Date(timeIntervalSince1970: 1_700_000_000))]
		return person
	}

	@Test
	func correctingAMatchLeavesThePersonAloneAndStoresTheSessionVoiceUnderTheNewName() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		var eli = Self.sampled("person-eli", "Eli", axis: 1, source: "old/2")
		eli.samples?.append(.init(source: "s9/\(SpeakerRegistry.rememberedIDBase)", embedding: Vectors.axis(1), seconds: 30, addedAt: Date()))
		eli.recomputeFromSamples()
		try store.save(eli)

		// The voice is 0.6 from Eli's: recognised, but it is Hrushi.
		let voice = Self.atScore(0.6, near: 1, other: 5)
		var (registry, id) = Self.recognised(eli, voice: voice)
		#expect(registry.label(id) == "Eli")
		#expect(registry.speaker(id)?.embedding == Vectors.axis(1))
		try SpeakerNaming.apply(name: "Hrushi", to: id, remember: true, sessionID: "s9", registry: &registry, store: store, newID: { "person-hrushi" })

		let keptEli = try #require(store.load("person-eli"))
		#expect(keptEli.name == "Eli")
		#expect(keptEli.samples?.map(\.source) == ["old/2"])
		#expect(keptEli.embedding == Vectors.axis(1))
		#expect(keptEli.sourceCount == 1)
		let hrushi = try #require(store.load("person-hrushi"))
		#expect(hrushi.name == "Hrushi")
		#expect(hrushi.samples?.map(\.source) == ["s9/\(id)"])
		// The session's own voice, not Eli's stored one.
		#expect(Voiceprint.cosine(hrushi.embedding, voice) > 0.999)
		#expect(Voiceprint.cosine(hrushi.embedding, Vectors.axis(1)) < 0.7)
		#expect(registry.speaker(id)?.voiceprintID == "person-hrushi")
		#expect(registry.label(id) == "Hrushi")
		// For the rest of the session the speaker is matched by Hrushi's voice, not Eli's stored one: a voice
		// 0.6 from Eli's that was matched to her before (0.36 from Hrushi's) is no longer labelled Hrushi.
		#expect(Voiceprint.cosine(registry.speaker(id)?.embedding ?? [], voice) > 0.999)
		#expect(registry.assign(Self.atScore(0.6, near: 1, other: 6), seconds: 5) != id)
		#expect(registry.assign(voice, seconds: 5) == id)
	}

	@Test
	func aCorrectionMadeWhileAChunkIsTranscribedSurvivesTheChunk() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		let eli = Self.sampled("person-eli", "Eli", axis: 1, source: "old/2")
		try store.save(eli)
		let voice = Self.atScore(0.6, near: 1, other: 5)
		var (current, id) = Self.recognised(eli, voice: voice)
		var chunk = current
		try SpeakerNaming.apply(name: "Hrushi", to: id, remember: true, sessionID: "s9", registry: &current, store: store)
		chunk.adoptNames(from: current)
		#expect(chunk.label(id) == "Hrushi")
		#expect(chunk.speaker(id)?.embedding == current.speaker(id)?.embedding)
		#expect(chunk.speaker(id)?.embedding != Vectors.axis(1))
	}

	@Test
	func namingAMatchedPersonMeTakesTheSessionOutOfTheirVoice() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		var alice = Self.sampled("person-alice", "Alice", axis: 1, source: "old/2")
		alice.samples?.append(.init(source: "s4/\(SpeakerRegistry.rememberedIDBase)", embedding: Vectors.axis(5), seconds: 30, addedAt: Date()))
		alice.recomputeFromSamples()
		try store.save(alice)
		let voice = Self.atScore(0.6, near: 1, other: 5)
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint(), alice])
		let id = registry.assign(voice, seconds: 20)
		#expect(registry.label(id) == "Alice")
		try SpeakerNaming.apply(name: "Me", to: id, remember: true, sessionID: "s4", registry: &registry, store: store)
		let kept = try #require(store.load("person-alice"))
		#expect(kept.name == "Alice")
		#expect(kept.samples?.map(\.source) == ["old/2"])
		#expect(registry.consolidated().label(id) == "You")
		#expect(Voiceprint.cosine(registry.speaker(id)?.embedding ?? [], voice) > 0.999)
	}

	@Test
	func aCorrectionDeletesAPersonWhoseOnlySampleItWas() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		let eli = Self.sampled("person-eli", "Eli", axis: 1, source: "s2/\(SpeakerRegistry.rememberedIDBase)")
		try store.save(eli)
		// Make the speaker's source match: it is numbered `rememberedIDBase` in a session seeded with Eli.
		var (registry, id) = Self.recognised(eli, voice: Vectors.axis(1))
		#expect(id == SpeakerRegistry.rememberedIDBase)
		try SpeakerNaming.apply(name: "Hrushi", to: id, remember: false, sessionID: "s2", registry: &registry, store: store, newID: { "person-h" })
		#expect(store.load("person-eli") == nil)
		#expect(store.all().map(\.id) == ["person-h"])
		// Corrected to a name nobody has, with Eli's samples gone and no session voice leaking Eli's own.
		#expect(registry.speaker(id)?.voiceprintID == "person-h")
	}

	@Test
	func aCorrectionWithNoSessionVoiceJustNamesAndUnlinks() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		let eli = Self.sampled("person-eli", "Eli", axis: 1, source: "other/2")
		try store.save(eli)
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint(), eli])
		// Fixed speaker nobody has been assigned: no `heard`.
		try SpeakerNaming.apply(name: "Hrushi", to: SpeakerRegistry.rememberedIDBase, remember: true, sessionID: "s3", registry: &registry, store: store)
		#expect(store.all().map(\.id) == ["person-eli"])
		#expect(store.load("person-eli") == eli)
		#expect(registry.label(SpeakerRegistry.rememberedIDBase) == "Hrushi")
		#expect(registry.speaker(SpeakerRegistry.rememberedIDBase)?.voiceprintID == nil)
	}

	@Test
	func aNearIdenticalNameRenamesAndTheSameSourceDoesNotStack() throws {
		#expect(SpeakerNaming.isSameName("Dr. Lee", "Dr. Priya Lee"))
		#expect(SpeakerNaming.isSameName("Hrushi", "hrushi"))
		#expect(SpeakerNaming.isSameName("Priya", "Priyaa"))
		#expect(!SpeakerNaming.isSameName("Eli", "Hrushi"))
		#expect(!SpeakerNaming.isSameName("Dr. Lee", "Dr. Smith"))
		#expect(SpeakerNaming.isSameName("Hrushi", "Hrushi K."))
		#expect(SpeakerNaming.isSameName("Jon", "John"))
		#expect(SpeakerNaming.isSameName("Jonathan Smith", "Jonathon Smith"))
		// Corrections: short names a letter apart, and a shared surname alone.
		#expect(!SpeakerNaming.isSameName("Eli", "Ali"))
		#expect(!SpeakerNaming.isSameName("Sam", "Dan"))
		#expect(!SpeakerNaming.isSameName("John Smith", "Jane Smith"))
		#expect(!SpeakerNaming.isSameName("Priya Lee", "Ming Lee"))

		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		_ = registry.assign(Vectors.axis(2), seconds: 50)
		var ids = ["person-a", "person-b"]
		try SpeakerNaming.apply(name: "Sam", to: 2, remember: true, sessionID: "s5", registry: &registry, store: store, newID: { ids.removeFirst() })
		// Named again (another spelling, then the unlinked speaker once more): still one sample.
		try SpeakerNaming.apply(name: "sam", to: 2, remember: true, sessionID: "s5", registry: &registry, store: store, newID: { ids.removeFirst() })
		registry.rename(2, to: nil, voiceprintID: nil)
		try SpeakerNaming.apply(name: "Sam", to: 2, remember: true, sessionID: "s5", registry: &registry, store: store, newID: { ids.removeFirst() })
		let sam = try #require(store.all().first)
		#expect(store.all().count == 1)
		#expect(sam.samples?.count == 1)
		#expect(sam.sourceCount == 1)
		#expect(sam.sourceSeconds == 50)
		// Merging replaces a later sample of the same source.
		var newer = sam
		newer.samples = [.init(source: "s5/2", embedding: Vectors.axis(4), seconds: 10, addedAt: Date())]
		newer.recomputeFromSamples()
		let merged = sam.merged(with: newer)
		#expect(merged.samples?.count == 1)
		#expect(merged.embedding == Vectors.axis(4))
		#expect(merged.sourceSeconds == 10)
	}

	@Test
	func anOldVoiceprintFileAndAnOldSpeakersFileStillDecode() throws {
		let store = VoiceprintStoreTests.temporaryStore()
		defer { try? FileManager.default.removeItem(at: store.directory) }
		try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
		let values = (0 ..< Voiceprint.dimensions).map { $0 == 3 ? "1" : "0" }.joined(separator: ",")
		let json = """
		{"embedder":"wespeaker-v2","embedding":[\(values)],"enrolledAt":"2026-10-17T10:00:00Z","id":"person-old","isUser":false,\
		"name":"Eli","selfScoreMedian":1,"sourceCount":2,"sourceSeconds":80}
		"""
		try Data(json.utf8).write(to: store.directory.appending(component: "person-old.json"))
		let old = try #require(store.load("person-old"))
		#expect(old.samples == nil)
		#expect(old.sourceCount == 2)
		// A sample joins it as a third source count; the legacy voice counts as one sample worth 80 s.
		let more = old.adding(.init(source: "s1/2", embedding: Vectors.axis(4), seconds: 80, addedAt: Date()))
		#expect(more.samples?.count == 2)
		#expect(more.sourceSeconds == 160)

		let speakers = """
		{"speakers":[{"embedding":[\(values)],"fixed":true,"id":1001,"name":"Eli","seconds":4,"turns":1,"voiceprintID":"person-old"}]}
		"""
		let registry = try JSONDecoder().decode(SpeakerRegistry.self, from: Data(speakers.utf8))
		#expect(registry.speaker(1001)?.heard == nil)
		#expect(registry.speaker(1001)?.sessionVoice.isEmpty == true)
	}

	@Test
	func aFixedSpeakerKeepsItsStoredVoiceAndHearsItsOwn() {
		let lee = Self.person("person-lee", "Dr. Lee", axis: 1)
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint(), lee])
		let voice = Self.atScore(0.6, near: 1, other: 7)
		let id = registry.assign(voice, seconds: 10)
		#expect(id == SpeakerRegistry.rememberedIDBase)
		#expect(registry.speaker(id)?.embedding == Vectors.axis(1))
		#expect(Voiceprint.cosine(registry.speaker(id)?.heard ?? [], voice) > 0.999)
		registry.addSpeech(to: id, seconds: 5, embedding: Vectors.axis(7))
		#expect(registry.speaker(id)?.embedding == Vectors.axis(1))
		#expect(registry.speaker(id)?.heard != voice)
	}

	@Test
	func theMacTrackCanNotBecomeYou() {
		var registry = SpeakerRegistry(voiceprints: [Vectors.voiceprint()])
		// A voice just like the user's, on the Mac track: not You.
		let alike = Self.atScore(0.9, near: 0, other: 6)
		let id = registry.assign(alike, seconds: 8, allowUser: false)
		#expect(id != 1)
		#expect(registry.userSpeakerID == 1)
		#expect(registry.speaker(1)?.turns == 0)
		// The same voice on the mic track still is.
		#expect(registry.assign(alike, seconds: 8) == 1)
	}
}
