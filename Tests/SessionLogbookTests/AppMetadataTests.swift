import XCTest

@testable import SessionLogbook

final class AppMetadataTests: XCTestCase {
  func testFormatsReleaseAndBuildVersionsFromBundleMetadata() {
    let metadata = AppMetadata(infoDictionary: ["CFBundleShortVersionString": " 0.1.0 ", "CFBundleVersion": "1"])
    XCTAssertEqual(metadata.shortVersion, "0.1.0")
    XCTAssertEqual(metadata.buildVersion, "1")
    XCTAssertEqual(metadata.versionLabel, "Version 0.1.0")
  }

  func testDevelopmentFallbackHandlesMissingOrBlankMetadata() {
    XCTAssertEqual(AppMetadata(infoDictionary: nil).versionLabel, "Development Build")
    XCTAssertEqual(AppMetadata(infoDictionary: ["CFBundleShortVersionString": " "]).versionLabel, "Development Build")
    XCTAssertEqual(AppMetadata(infoDictionary: ["CFBundleShortVersionString": "0.1.0"]).versionLabel, "Version 0.1.0")
  }
}
