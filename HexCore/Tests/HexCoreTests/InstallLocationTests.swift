import XCTest
@testable import HexCore

final class InstallLocationTests: XCTestCase {
	func testOffersMoveFromDiskImage() {
		XCTAssertTrue(shouldOfferMove(bundlePath: "/Volumes/LegacyScribe/LegacyScribe.app", volumeIsReadOnly: true))
	}

	func testOffersMoveFromTranslocation() {
		XCTAssertTrue(shouldOfferMove(
			bundlePath: "/private/var/folders/ab/T/AppTranslocation/1234-ABCD/d/LegacyScribe.app",
			volumeIsReadOnly: true
		))
	}

	func testNoOfferFromWritableExternalDrive() {
		XCTAssertFalse(shouldOfferMove(bundlePath: "/Volumes/Work/Apps/LegacyScribe.app", volumeIsReadOnly: false))
	}

	func testNoOfferInApplicationsOrElsewhere() {
		XCTAssertFalse(shouldOfferMove(bundlePath: "/Applications/LegacyScribe.app", volumeIsReadOnly: false))
		XCTAssertFalse(shouldOfferMove(bundlePath: "/Users/me/Applications/LegacyScribe.app", volumeIsReadOnly: false))
		XCTAssertFalse(shouldOfferMove(bundlePath: "/Users/me/Volumes/LegacyScribe.app", volumeIsReadOnly: false))
	}
}
