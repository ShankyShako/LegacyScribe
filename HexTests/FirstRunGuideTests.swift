import ComposableArchitecture
import HexCore
import XCTest

@testable import Hex

/// A cloud AI picked in the guide stands in until the on-device model has downloaded.
@MainActor
final class FirstRunGuideTests: XCTestCase {
	private let notices = LockIsolated<[String]>([])
	private let downloaded = LockIsolated(false)

	private func makeStore() -> StoreOf<SettingsFeature> {
		var state = SettingsFeature.State()
		state.$hexSettings.withLock {
			$0.rewritePrimary = .preset(.onDevice)
			$0.rewriteFallback = .preset(.groq)
			$0.rewriteFallbackEnabled = false
		}
		state.firstRun.localQueued = true
		let downloaded = downloaded
		let notices = notices
		return Store(initialState: state) {
			SettingsFeature()
		} withDependencies: {
			$0.keychain.read = { _ in nil }
			$0.keychain.write = { _, _ in }
			$0.localLLM.isDownloaded = { _ in downloaded.value }
			$0.userNotice.post = { title, body in notices.withValue { $0.append("\(title). \(body)") } }
		}
	}

	func testCloudPickedInTheGuideBecomesTheBackupWhenTheModelLands() async {
		let store = makeStore()
		await store.send(.firstRun(.choose(.cloud(.openAI)))).finish()
		await store.send(.setRewriteAPIKey(.primary, "sk-test")).finish()
		XCTAssertEqual(store.state.hexSettings.rewritePrimary.provider, .openAI)

		downloaded.setValue(true)
		await store.send(.localModelDownloadFinished(.balanced, error: nil)).finish()

		XCTAssertEqual(store.state.hexSettings.rewritePrimary.provider, .onDevice)
		XCTAssertEqual(store.state.hexSettings.rewritePrimary.model, LocalLLMModel.balanced.repository)
		XCTAssertEqual(store.state.hexSettings.rewriteFallback.provider, .openAI)
		XCTAssertTrue(store.state.hexSettings.rewriteFallbackEnabled)
		XCTAssertEqual(notices.value.count, 1)
	}

	func testNoSwapWhenCloudWasNotPickedInTheGuide() async {
		let store = makeStore()
		await store.send(.setRewriteProvider(.primary, .openAI)).finish()
		await store.send(.setRewriteAPIKey(.primary, "sk-test")).finish()

		downloaded.setValue(true)
		await store.send(.localModelDownloadFinished(.balanced, error: nil)).finish()

		XCTAssertEqual(store.state.hexSettings.rewritePrimary.provider, .openAI)
		XCTAssertFalse(store.state.hexSettings.rewriteFallbackEnabled)
		XCTAssertEqual(notices.value, [])
	}
}
