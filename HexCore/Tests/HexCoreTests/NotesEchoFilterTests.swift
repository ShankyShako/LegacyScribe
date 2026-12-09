import Foundation
import Testing
@testable import HexCore

struct NotesEchoFilterTests {
	private static let rate = NotesChunker.sampleRate

	private func s(_ from: Double, _ to: Double) -> Range<Int> {
		Int(from * Double(Self.rate)) ..< Int(to * Double(Self.rate))
	}

	private func piece(_ from: Double, _ to: Double, _ text: String) -> NotesEchoFilter.Piece {
		.init(range: s(from, to), text: text)
	}

	@Test
	func echoOfTheFarSideIsDropped() {
		let mac = [piece(0, 8, "So the plan is to ship the beta on Friday and gather feedback next week.")]
		// The mic heard it through the room a little late and a little wrong.
		let mic = [piece(0.1, 8.2, "So the plan is to ship the better on Friday and gather feedback next week")]
		#expect(NotesEchoFilter.echoes(mic: mic, mac: mac) == [0])
	}

	@Test
	func talkingOverTheCallIsKept() {
		let mac = [piece(0, 8, "So the plan is to ship the beta on Friday and gather feedback next week.")]
		let mic = [piece(3, 6, "Wait, I thought legal still had to sign off on it.")]
		#expect(NotesEchoFilter.echoes(mic: mic, mac: mac).isEmpty)
	}

	@Test
	func onlyTurnsOverlappingMacSpeechAreChecked() {
		let mac = [piece(0, 5, "Does anyone have questions about the budget?")]
		let mic = [
			piece(0.1, 5.1, "Does anyone have questions about the budget"), // echo
			piece(6, 9, "Yes, does the budget cover the questions about travel?"), // same words, but after the Mac stopped
		]
		#expect(NotesEchoFilter.echoes(mic: mic, mac: mac) == [0])
	}

	@Test
	func partialOverlapCountsAndTheToleranceCoversTheEchoDelay() {
		let mac = [piece(0, 4, "We should move the meeting to Thursday afternoon")]
		// The echo of the second half, ending 0.3 s after the Mac: within the tolerance.
		let late = [piece(2, 4.3, "move the meeting to Thursday afternoon")]
		#expect(NotesEchoFilter.echoes(mic: late, mac: mac) == [0])
		// Starting 0.3 s after the Mac stops: a reply, not an echo, though it repeats the words.
		let reply = [piece(4.3, 7, "move the meeting to Thursday afternoon")]
		#expect(NotesEchoFilter.echoes(mic: reply, mac: mac).isEmpty)
		// Past the tolerance: not overlapping, kept whatever it says.
		let after = [piece(5, 7, "move the meeting to Thursday afternoon")]
		#expect(NotesEchoFilter.echoes(mic: after, mac: mac).isEmpty)
		// A mic turn that half-repeats the far side and half adds the user's words stays.
		let mixed = [piece(2, 8, "Thursday afternoon works but I'm out Friday so please send the notes early")]
		#expect(NotesEchoFilter.echoes(mic: mixed, mac: mac).isEmpty)
	}

	@Test
	func aReplyThatRepeatsTheQuestionIsKept() {
		let mac = [piece(0, 4, "Can we ship Friday?")]
		#expect(NotesEchoFilter.echoes(mic: [piece(4.2, 6.2, "No, we cannot ship Friday.")], mac: mac).isEmpty)
		// A one-word answer as the far side stops (Silero pads it to about 0.9 s).
		#expect(NotesEchoFilter.echoes(mic: [piece(4.2, 5.1, "Yes.")], mac: [piece(0, 4, "Yes or no, can we ship?")]).isEmpty)
	}

	@Test
	func aReplySaidOverTheFarSideThatReusesTheirWordsIsKept() {
		let mac = [piece(0, 5, "We can ship the release on Friday.")]
		let reply = [piece(0.5, 5, "No, we cannot ship the release on Friday.")]
		#expect(NotesEchoFilter.echoes(mic: reply, mac: mac).isEmpty)
		// The same words, shuffled, are not a replay either.
		#expect(!NotesEchoFilter.isEcho(mic: "Friday on release the ship can we", mac: ["We can ship the release on Friday."]))
	}

	@Test
	func overlappingMacTurnsArePooled() {
		let mac = [piece(0, 3, "Can you hear me?"), piece(3, 6, "Yes, loud and clear.")]
		let mic = [piece(0, 6, "can you hear me yes loud and clear")]
		#expect(NotesEchoFilter.echoes(mic: mic, mac: mac) == [0])
		// Pooled in time order, whatever order the turns come in.
		#expect(NotesEchoFilter.echoes(mic: mic, mac: mac.reversed()) == [0])
	}

	@Test
	func shortTurnsNeedEveryWord() {
		let mac = [piece(0, 2, "Yeah, totally.")]
		#expect(NotesEchoFilter.echoes(mic: [piece(0, 1, "Yeah.")], mac: mac) == [0])
		#expect(NotesEchoFilter.echoes(mic: [piece(0, 1, "No.")], mac: mac).isEmpty)
		#expect(NotesEchoFilter.echoes(mic: [piece(0, 1, "Yeah, no.")], mac: mac).isEmpty)
		#expect(NotesEchoFilter.echoes(mic: [piece(0, 1, "")], mac: mac).isEmpty)
	}

	@Test
	func eachMacWordMatchesOnce() {
		#expect(!NotesEchoFilter.isEcho(mic: "the the the the", mac: ["the"]))
		#expect(NotesEchoFilter.isEcho(mic: "Don't go", mac: ["dont GO!"]))
	}

	@Test
	func withoutMacTurnsNothingIsDropped() {
		let mic = [piece(0, 5, "I'm just talking to myself here")]
		#expect(NotesEchoFilter.echoes(mic: mic, mac: []).isEmpty)
	}

	@Test
	func micGroupsSplitTheEchoFromTheReply() {
		// Mac speaks 0-5 s; the mic hears the echo 0.1-5.1 s and the user answers 5.6-8 s (gap under 1 s).
		let groups = NotesEchoFilter.micGroups(speech: [s(0.1, 5.1), s(5.6, 8)], macSpeech: [[s(0, 5)]])
		#expect(groups == [[s(0.1, 5.1)], [s(5.6, 8)]])
	}

	@Test
	func micGroupsJoinLikeTurnsAndKeepEveryRange() {
		// No Mac speech near: ranges under 1 s apart join; a longer gap splits.
		let ranges = [s(0, 2), s(2.5, 4), s(6, 7)]
		#expect(NotesEchoFilter.micGroups(speech: ranges, macSpeech: []) == [[s(0, 2), s(2.5, 4)], [s(6, 7)]])
		// Two Mac turns: each mic range goes to the one it overlaps most.
		let mac = [[s(0, 3)], [s(3, 6)]]
		let groups = NotesEchoFilter.micGroups(speech: [s(0, 2.8), s(3.2, 6)], macSpeech: mac)
		#expect(groups == [[s(0, 2.8)], [s(3.2, 6)]])
		#expect(groups.flatMap { $0 }.count == 2)
		// A group stops at the longest turn.
		let long = (0 ..< 40).map { s(Double($0), Double($0) + 0.9) }
		let split = NotesEchoFilter.micGroups(speech: long, macSpeech: [])
		#expect(split.count == 2)
		#expect(split.flatMap { $0 } == long)
	}

	@Test
	func aMicPartialCutOffBetweenThePairsRenamesIsKept() {
		let names = ["00003.mac.wav", "00003.wav.partial", "00004.mac.wav.partial", "00004.wav.partial", "00002.wav", "00005.wav.partial"]
		let kept = NotesRecovery.completedPartials(in: names)
		#expect(kept.map(\.partial) == ["00003.wav.partial"])
		#expect(kept.map(\.destination) == ["00003.wav"])
		// Already renamed (the crash came after both renames): nothing to do.
		#expect(NotesRecovery.completedPartials(in: ["00003.mac.wav", "00003.wav", "00003.wav.partial"]).isEmpty)
	}
}
