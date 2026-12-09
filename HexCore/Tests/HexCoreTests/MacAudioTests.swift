import Foundation
import Testing
@testable import HexCore

struct MacAudioTests {
	private static let rate = NotesChunker.sampleRate

	private func tone(_ seconds: Double, _ level: Float = 0.3) -> [Float] {
		[Float](repeating: level, count: Int(seconds * Double(Self.rate)))
	}

	// MARK: NotesRecordSource

	@Test
	func recordSourceBasics() throws {
		#expect(NotesRecordSource.allCases.map(\.displayName) == ["Microphone", "Microphone + Mac audio", "Mac audio only"])
		#expect(NotesRecordSource.microphone.hasMic && !NotesRecordSource.microphone.hasMac)
		#expect(NotesRecordSource.microphoneAndMac.hasMic && NotesRecordSource.microphoneAndMac.hasMac)
		#expect(!NotesRecordSource.macOnly.hasMic && NotesRecordSource.macOnly.hasMac)

		#expect(HexSettings().notesRecordSource == .microphone)
		let old = try JSONDecoder().decode(HexSettings.self, from: Data("{}".utf8))
		#expect(old.notesRecordSource == .microphone)
		var settings = HexSettings()
		settings.notesRecordSource = .macOnly
		let round = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(settings))
		#expect(round.notesRecordSource == .macOnly)
	}

	@Test
	func manifestRecordSourceDecodesWhenMissing() throws {
		let session = NotesSession(id: "x", startedAt: Date(timeIntervalSince1970: 0))
		#expect(session.recordSource == nil)
		let data = try NotesSessionFolder.encoder.encode(session)
		#expect(try NotesSessionFolder.decoder.decode(NotesSession.self, from: data).recordSource == nil)
		var withSource = session
		withSource.recordSource = .microphoneAndMac
		let back = try NotesSessionFolder.decoder.decode(NotesSession.self, from: NotesSessionFolder.encoder.encode(withSource))
		#expect(back.recordSource == .microphoneAndMac)
	}

	// MARK: Chunker

	@Test
	func macJoiningMidWindowIsPadded() {
		var chunker = NotesTwoTrackChunker(primary: .mic)
		#expect(chunker.append(.mac, tone(20), position: 160_000).isEmpty)
		let pairs = chunker.append(.mic, tone(30), position: 0)
		#expect(pairs.count == 1)
		let pair = pairs[0]
		#expect(pair.index == 0)
		let mic = pair.mic!, mac = pair.mac!
		#expect(mic.count == mac.count)
		#expect(mic.count >= 20 * Self.rate && mic.count <= 30 * Self.rate)
		#expect(mac.prefix(160_000).allSatisfy { $0 == 0 })
		#expect(mac[160_000] == 0.3)
	}

	@Test
	func macOnlyPrimary() {
		var chunker = NotesTwoTrackChunker(primary: .mac)
		let pairs = chunker.append(.mac, tone(31), position: 0)
		#expect(pairs.count == 1)
		#expect(pairs[0].mic == nil)
		#expect(pairs[0].mac != nil)
		let tail = chunker.finish()
		#expect(tail?.index == 1)
		#expect(tail?.mic == nil)
		#expect(tail.map { $0.mac!.count } == 31 * Self.rate - pairs[0].mac!.count)
	}

	@Test
	func windowWithOnlyTheMicHasNoMacTrack() {
		var chunker = NotesTwoTrackChunker(primary: .mic)
		let pairs = chunker.append(.mic, tone(30), position: 0)
		#expect(pairs.count == 1)
		#expect(pairs[0].mic != nil)
		#expect(pairs[0].mac == nil)
	}

	@Test
	func finishReturnsBothTailsAtEqualLength() {
		var chunker = NotesTwoTrackChunker(primary: .mic)
		_ = chunker.append(.mic, tone(5), position: 0)
		_ = chunker.append(.mac, tone(3), position: 16_000)
		let tail = chunker.finish()
		#expect(tail?.mic?.count == 5 * Self.rate)
		#expect(tail?.mac?.count == 5 * Self.rate)
		#expect(tail?.mac?.prefix(16_000).allSatisfy { $0 == 0 } == true)
		#expect(chunker.finish() == nil)
	}

	@Test
	func cutFollowsTheQuietestPointOfBothTracks() {
		var chunker = NotesTwoTrackChunker(primary: .mic)
		var mic = tone(30, 0.1)
		var mac = tone(30, 0.1)
		// The mic is quiet at 25 s but the Mac talks there; both are quiet at 27 s.
		for i in 25 * Self.rate ..< 25 * Self.rate + 3200 { mic[i] = 0 }
		for i in 27 * Self.rate ..< 27 * Self.rate + 3200 { mic[i] = 0; mac[i] = 0 }
		_ = chunker.append(.mac, mac, position: 0)
		let cut = chunker.append(.mic, mic, position: 0)[0].mic!.count
		#expect(cut >= 27 * Self.rate && cut <= 27 * Self.rate + 3200)
	}

	@Test
	func surplusIsCarriedToTheNextWindow() {
		var chunker = NotesTwoTrackChunker(primary: .mic)
		let first = chunker.append(.mic, tone(30), position: 0)[0]
		let carried = 30 * Self.rate - first.mic!.count
		let tail = chunker.finish()
		#expect(tail?.mic?.count == carried)
	}

	// MARK: Suggestion watch

	@Test
	func suggestionWaits() {
		var watch = MacAudioSuggestionWatch()
		let fired1 = watch.record(seconds: 25, speech: false)
		#expect(fired1)
		let fired2 = watch.record(seconds: 30, speech: false)
		#expect(!fired2) // once per stretch
		let fired3 = watch.record(seconds: 30, speech: true)
		#expect(!fired3) // speech resets, arms the later wait
		let fired4 = watch.record(seconds: 30, speech: false)
		#expect(!fired4)
		let fired5 = watch.record(seconds: 30, speech: false)
		#expect(!fired5)
		let fired6 = watch.record(seconds: 30, speech: false)
		#expect(!fired6) // 90 s
		let fired7 = watch.record(seconds: 30, speech: false)
		#expect(fired7) // 120 s
	}

	@Test
	func headphonesRearmAndDismissSilences() {
		var watch = MacAudioSuggestionWatch()
		_ = watch.record(seconds: 5, speech: true)
		let fired8 = watch.record(seconds: 30, speech: false)
		#expect(!fired8)
		watch.outputBecameHeadphones()
		let fired9 = watch.record(seconds: 1, speech: false)
		#expect(fired9) // 31 s quiet >= first wait
		watch.dismiss()
		watch.outputBecameHeadphones()
		let fired10 = watch.record(seconds: 500, speech: false)
		#expect(!fired10)
	}

	@Test
	func aQuietStretchWithTheMacSilentChecksAgainNextChunk() {
		var watch = MacAudioSuggestionWatch()
		let first = watch.record(seconds: 25, speech: false)
		#expect(first)
		// The Mac wasn't playing: nothing was offered, so the stretch is re-armed.
		watch.macWasNotPlaying()
		let again = watch.record(seconds: 25, speech: false)
		#expect(again)
		// This time it was offered: once per stretch again.
		let third = watch.record(seconds: 25, speech: false)
		#expect(!third)
		// Speech still resets to the later wait.
		_ = watch.record(seconds: 5, speech: true)
		watch.macWasNotPlaying()
		let afterSpeech = watch.record(seconds: 30, speech: false)
		#expect(!afterSpeech)
	}

	@Test
	func aCallOnHeadphonesIsOfferedOnceWhileTheUserTalks() {
		var watch = MacAudioSuggestionWatch()
		// Speakers or an unknown output: the mic hears the far side, so no call suggestion.
		let r1 = watch.recordCall(output: .speakers, othersRecording: true, othersPlaying: true)
		#expect(!r1)
		let r2 = watch.recordCall(output: .unknown, othersRecording: true, othersPlaying: true)
		#expect(!r2)
		// Headphones, but only music (nobody records) or only a recorder (nothing plays).
		let r3 = watch.recordCall(output: .headphones, othersRecording: false, othersPlaying: true)
		#expect(!r3)
		let r4 = watch.recordCall(output: .headphones, othersRecording: true, othersPlaying: false)
		#expect(!r4)
		// The user is talking: the quiet-mic rule stays silent, the call rule fires once.
		let r5 = watch.record(seconds: 25, speech: true)
		#expect(!r5)
		#expect(watch.wantsCallCheck(output: .headphones))
		let r6 = watch.recordCall(output: .headphones, othersRecording: true, othersPlaying: true)
		#expect(r6)
		#expect(!watch.wantsCallCheck(output: .headphones))
		let r7 = watch.recordCall(output: .headphones, othersRecording: true, othersPlaying: true)
		#expect(!r7)
	}

	@Test
	func dismissingEndsTheCallSuggestionToo() {
		var watch = MacAudioSuggestionWatch()
		watch.dismiss()
		#expect(!watch.wantsCallCheck(output: .headphones))
		let r8 = watch.recordCall(output: .headphones, othersRecording: true, othersPlaying: true)
		#expect(!r8)
	}

	@Test
	func zerosAreReportedSoonerBeforeAnySoundWasHeard() {
		#expect(!MacAudioZeros.shouldReport(zeroSeconds: 9, everDeliveredSound: false))
		#expect(MacAudioZeros.shouldReport(zeroSeconds: 10, everDeliveredSound: false))
		// Once a tap has heard sound, a revoked permission is still caught, after a minute.
		#expect(!MacAudioZeros.shouldReport(zeroSeconds: 10, everDeliveredSound: true))
		#expect(!MacAudioZeros.shouldReport(zeroSeconds: 50, everDeliveredSound: true))
		#expect(MacAudioZeros.shouldReport(zeroSeconds: 60, everDeliveredSound: true))
	}

	@Test
	func liveCaptureTakesOnlyPublishedChunks() {
		// Capture runs: 3's Mac file is in place, its mic file not yet, so it isn't reported.
		#expect(NotesSessionFolder.nextChunk(pending: [3], published: [0, 1, 2]) == nil)
		#expect(NotesSessionFolder.nextChunk(pending: [3, 4], published: [4]) == 4)
		#expect(NotesSessionFolder.nextChunk(pending: [2, 3], published: [2, 3]) == 2)
		#expect(NotesSessionFolder.nextChunk(pending: [], published: [1]) == nil)
		// No capture (stopped, or crash recovery): everything present.
		#expect(NotesSessionFolder.nextChunk(pending: [3, 5], published: nil) == 3)
		#expect(NotesSessionFolder.nextChunk(pending: [], published: nil) == nil)
	}

	@Test
	func outputClassification() {
		func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
		#expect(OutputKind.classify(transport: code("blue"), dataSource: nil) == .headphones)
		#expect(OutputKind.classify(transport: code("blea"), dataSource: nil) == .headphones)
		#expect(OutputKind.classify(transport: code("bltn"), dataSource: code("hdpn")) == .headphones)
		#expect(OutputKind.classify(transport: code("bltn"), dataSource: code("ispk")) == .speakers)
		#expect(OutputKind.classify(transport: code("bltn"), dataSource: nil) == .unknown)
		#expect(OutputKind.classify(transport: code("hdmi"), dataSource: nil) == .speakers)
		#expect(OutputKind.classify(transport: code("dprt"), dataSource: nil) == .speakers)
		#expect(OutputKind.classify(transport: code("airp"), dataSource: nil) == .speakers)
		#expect(OutputKind.classify(transport: code("usb "), dataSource: nil) == .unknown)
		#expect(OutputKind.classify(transport: code("virt"), dataSource: nil) == .unknown)
		#expect(OutputKind.classify(transport: code("grup"), dataSource: nil) == .unknown)
		#expect(OutputKind.classify(transport: 0, dataSource: nil) == .unknown)
	}

	// MARK: Registry and files

	@Test
	func micIsUserSpeakerHasNoEmbeddingAndIsNeverMatched() {
		var registry = SpeakerRegistry(voiceprints: [], micIsUser: true)
		#expect(registry.userSpeakerID == 1)
		#expect(registry.label(1) == "You")
		let voice: [Float] = [1, 0, 0, 0]
		#expect(registry.assign(voice, seconds: 5) == 2) // not the empty-embedding "You"
		#expect(registry.speakerCount == 1)
		registry.addSpeech(to: 1, seconds: 4)
		#expect(registry.speakerCount == 2)
		#expect(registry.consolidated().label(1) == "You")
		#expect(SpeakerRegistry(voiceprints: []).userSpeakerID == nil)
	}

	@Test
	func macChunkFileNames() throws {
		#expect(NotesSessionFolder.macChunkName(42) == "00042.mac.wav")
		#expect(NotesSessionFolder.chunkIndex(fromName: "00042.mac.wav") == 42)
		#expect(NotesSessionFolder.chunkIndex(fromName: "00042.wav") == 42)
		#expect(NotesSessionFolder.chunkIndex(fromName: "00042.mac.wav.partial") == nil)
		let url = FileManager.default.temporaryDirectory.appending(component: "Mac-\(UUID().uuidString)")
		defer { try? FileManager.default.removeItem(at: url) }
		let folder = NotesSessionFolder(url)
		try folder.createDirectories()
		#expect(folder.pendingMacChunkURL(3).lastPathComponent == "00003.mac.wav")
		#expect(folder.failedMacChunkURL(3).deletingLastPathComponent().lastPathComponent == "failed")
		for name in ["00002.wav", "00002.mac.wav", "00005.mac.wav"] {
			try Data().write(to: folder.pendingURL.appending(component: name))
		}
		#expect(folder.pendingChunks() == [2, 5])
	}
}
