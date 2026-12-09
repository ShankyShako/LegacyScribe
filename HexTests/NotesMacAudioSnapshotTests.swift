import AppKit
import ComposableArchitecture
import HexCore
import SwiftUI
import XCTest

@testable import Hex

/// Renders the Mac-audio pills and the Settings "Record" row to PNGs for a look next to the mock-ups (1B, 1C, 2A);
/// it checks only that they draw. Settings live in memory, so nothing touches the real settings file.
@MainActor
final class NotesMacAudioSnapshotTests: XCTestCase {
  private static let outDir = "/private/tmp/claude-501/-Users-shankyshako-Documents-Homework-AI-LegacyScribe/30746548-4c58-4840-a31a-d08c20265d98/scratchpad/t3-shots"

  func testPillsRender() throws {
    let backdrop = Color(red: 0.62, green: 0.68, blue: 0.78)
    let view = VStack(spacing: 14) {
      DictationNoticeView(notice: .notesRecording(since: .now.addingTimeInterval(-134), macAudio: false))
      DictationNoticeView(notice: .macAudioSuggested(.quietMic), onAddMacAudio: {})
      DictationNoticeView(notice: .macAudioSuggested(.callOnHeadphones), onAddMacAudio: {})
      DictationNoticeView(notice: .macAudioStarting)
      DictationNoticeView(notice: .macAudioOn)
      DictationNoticeView(notice: .macAudioOff)
      DictationNoticeView(notice: .notesProblem(TranscriptionFeature.macAudioBlockedMessage))
      DictationNoticeView(notice: .notesRecording(since: .now.addingTimeInterval(-134), macAudio: true))
      DictationNoticeView(notice: .notesRecording(since: .now.addingTimeInterval(-134), macAudio: true, macBlocked: true))
    }
    .padding(24)
    .frame(width: 760)
    .background(backdrop)
    try render(view, width: 760, height: 420, name: "pills", dark: true)
  }

  func testSettingsRowRenders() throws {
    prepareDependencies { $0.defaultFileStorage = .inMemory }
    var state = SettingsFeature.State()
    state.$hexSettings.withLock { $0.notesRecordSource = .microphoneAndMac }
    let store = Store(initialState: state) {
      Reduce<SettingsFeature.State, SettingsFeature.Action> { _, _ in .none }
    }
    try render(Form { NotesSectionView(store: store) }.formStyle(.grouped), width: 720, height: 230, name: "settings-record")
  }

  private func render(_ view: some View, width: CGFloat, height: CGFloat, name: String, dark: Bool = false) throws {
    let hosting = NSHostingView(rootView: view.frame(width: width, height: height))
    hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: hosting.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = hosting.appearance
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    hosting.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    try FileManager.default.createDirectory(atPath: Self.outDir, withIntermediateDirectories: true)
    try data.write(to: URL(fileURLWithPath: "\(Self.outDir)/\(name).png"))
  }
}
