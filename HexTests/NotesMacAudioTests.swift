import ComposableArchitecture
import Foundation
import HexCore
import XCTest

@testable import Hex

/// Notes: Mac audio (DESIGN.md "Notes: Mac audio", T3): ⌃⌥A and the pill add or remove the Mac track, the pill
/// says what happened, and using either ends the suggestions for the session.
@MainActor
final class NotesMacAudioTests: XCTestCase {
  func testToggleWhileRecordingAddsTheMacTrackAndDismissesSuggestions() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphone, calls: calls)

    await store.send(.notesToggleMacAudio)
    XCTAssertEqual(store.state.notice?.notice, .macAudioStarting)
    XCTAssertEqual(store.state.notesRecording?.source, .microphoneAndMac)
    XCTAssertEqual(store.state.notesRecording?.suggestionsDismissed, true)
    await store.finish()
    XCTAssertEqual(calls.value, [true])

    // A suggestion that was already on its way is dropped.
    let lateStore = makeStore(source: .microphone, calls: calls, dismissed: true)
    await lateStore.send(.macAudio(.suggested))
    XCTAssertNil(lateStore.state.notice)
  }

  func testToggleAgainTakesItOff() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphoneAndMac, calls: calls)

    await store.send(.notesToggleMacAudio)
    XCTAssertEqual(store.state.notice?.notice, .macAudioOff)
    XCTAssertEqual(store.state.notesRecording?.source, .microphone)
    await store.finish()
    XCTAssertEqual(calls.value, [false])
  }

  func testToggleWithoutASessionDoesNothing() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphone, calls: calls, recording: false)

    await store.send(.notesToggleMacAudio)
    await store.finish()
    XCTAssertNil(store.state.notice)
    XCTAssertTrue(calls.value.isEmpty)
  }

  func testSuggestionThenAddingThenConfirmation() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphone, calls: calls)

    await store.send(.macAudio(.suggested))
    XCTAssertEqual(store.state.notice?.notice, .macAudioSuggested)
    // The pill's button sends the same action as ⌃⌥A.
    await store.send(.notesToggleMacAudio)
    XCTAssertEqual(store.state.notice?.notice, .macAudioStarting)
    await store.send(.macAudio(.state(.on(.headphones))))
    XCTAssertEqual(store.state.notice?.notice, .macAudioOn)
    XCTAssertEqual(store.state.notesRecording?.addingMac, false)
    await store.finish()
  }

  /// Both tracks are kept on any output (echo is dropped per turn in the engine), so speakers say nothing new.
  func testSpeakersKeepBothTracksWithoutANotice() async {
    let store = makeStore(source: .microphoneAndMac, calls: .init([]))

    await store.send(.macAudio(.state(.outputChanged(.speakers))))
    XCTAssertNil(store.state.notice)
    XCTAssertEqual(store.state.notesRecording?.source, .microphoneAndMac)
    XCTAssertEqual(store.state.notesRecording?.output, .speakers)
    await store.send(.macAudio(.state(.outputChanged(.headphones))))
    XCTAssertNil(store.state.notice)
  }

  func testAddingOnSpeakersShowsTheConfirmation() async {
    let store = makeStore(source: .microphone, calls: .init([]))
    await store.send(.notesToggleMacAudio)
    await store.send(.macAudio(.state(.on(.speakers))))
    XCTAssertEqual(store.state.notice?.notice, .macAudioOn)
    XCTAssertEqual(store.state.notesRecording?.source, .microphoneAndMac)
    await store.finish()
  }

  /// A minute of zeros after the permission was granted once: said, but the Mac track keeps recording.
  func testSilentAfterAGrantShowsTheProblemAndKeepsTheMacTrack() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphoneAndMac, calls: calls)

    await store.send(.macAudio(.state(.silent)))
    XCTAssertEqual(store.state.notice?.notice, .notesProblem(TranscriptionFeature.macAudioBlockedMessage))
    XCTAssertEqual(store.state.notesRecording?.source, .microphoneAndMac)
    await store.finish()
    XCTAssertTrue(calls.value.isEmpty)
  }

  /// Zeros from the start (permission missing, or a muted call): said, and the Mac track keeps recording, so a
  /// permission granted after the prompt or a call that starts quiet still gets recorded.
  func testBlockedShowsTheProblemAndKeepsTheMacTrack() async {
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(source: .microphoneAndMac, calls: calls)

    await store.send(.macAudio(.state(.blocked)))
    XCTAssertEqual(store.state.notice?.notice, .notesProblem(TranscriptionFeature.macAudioBlockedMessage))
    XCTAssertTrue(TranscriptionFeature.macAudioBlockedMessage.contains("Screen & System Audio Recording"))
    XCTAssertEqual(store.state.notesRecording?.source, .microphoneAndMac)
    await store.finish()
    XCTAssertTrue(calls.value.isEmpty)
  }

  func testNoticeStrings() {
    XCTAssertEqual(DictationNotice.macAudioSuggested.title, "Nothing on the mic")
    XCTAssertEqual(DictationNotice.macAudioSuggested.holdDuration, .seconds(8))
    XCTAssertTrue(DictationNotice.macAudioSuggested.hasButton)
    XCTAssertEqual(DictationNotice.macAudioStarting.title, "Adding Mac audio…")
    XCTAssertNil(DictationNotice.macAudioStarting.holdDuration)
    XCTAssertEqual(DictationNotice.macAudioOn.title, "Recording Mac audio too")
    XCTAssertEqual(DictationNotice.macAudioOff.title, "Mac audio off")
    XCTAssertEqual(DictationNotice.macAudioOn.holdDuration, .seconds(5))
    XCTAssertEqual(DictationNotice.macAudioOff.holdDuration, .milliseconds(2600))
    XCTAssertEqual(DictationNotice.notesRecording(since: .now, macAudio: true).title, "Notes")
    XCTAssertTrue(DictationNotice.notesRecording(since: .now, macAudio: true).recordsMacAudio)
    XCTAssertFalse(DictationNotice.notesRecording(since: .now, macAudio: false).recordsMacAudio)
    XCTAssertEqual(DictationNotice.notesRecording(since: .now, macAudio: false).title, "Notes")
  }

  // MARK: - Helpers

  private func makeStore(
    source: NotesRecordSource,
    calls: LockIsolated<[Bool]>,
    recording: Bool = true,
    dismissed: Bool = false
  ) -> TestStoreOf<TranscriptionFeature> {
    var settings = HexSettings()
    settings.contextTermsEnabled = false
    settings.superEnabled = false
    var state = TranscriptionFeature.State(
      hexSettings: Shared(value: settings),
      isRemappingScratchpadFocused: false,
      modelBootstrapState: Shared(value: .init(isModelReady: true)),
      transcriptionHistory: Shared(value: TranscriptionHistory())
    )
    if recording {
      state.notesRecording = NotesRecording(id: "2026-11-08-100000", startedAt: Date(timeIntervalSince1970: 1_000), source: source)
      state.notesRecording?.suggestionsDismissed = dismissed
    }
    let store = TestStore(initialState: state) {
      TranscriptionFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_100)
      $0.notes.setMacAudio = { on in calls.withValue { $0.append(on) } }
    }
    store.exhaustivity = .off
    return store
  }
}
