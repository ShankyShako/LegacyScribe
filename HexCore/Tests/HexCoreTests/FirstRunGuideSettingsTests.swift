import Foundation
import Testing
@testable import HexCore

/// Public-release #9: only fresh installs see the guide, and the model it picks follows the Mac's memory.
struct FirstRunGuideSettingsTests {
	@Test func freshInstallsSeeTheGuideAndSavedSettingsDoNot() throws {
		#expect(HexSettings().firstRunGuideDone == false)
		let saved = try JSONDecoder().decode(HexSettings.self, from: Data("{}".utf8))
		#expect(saved.firstRunGuideDone)
	}

	@Test func unfinishedGuideRoundTrips() throws {
		let back = try JSONDecoder().decode(HexSettings.self, from: JSONEncoder().encode(HexSettings()))
		#expect(back.firstRunGuideDone == false)
	}

	@Test func modelFollowsMemory() {
		let gigabyte: UInt64 = 1_073_741_824
		#expect(LocalLLMModel.recommended(physicalMemoryBytes: 8 * gigabyte) == .small)
		#expect(LocalLLMModel.recommended(physicalMemoryBytes: 15 * gigabyte) == .small)
		#expect(LocalLLMModel.recommended(physicalMemoryBytes: 16 * gigabyte) == .balanced)
		#expect(LocalLLMModel.recommended(physicalMemoryBytes: 64 * gigabyte) == .balanced)
	}
}
