import XCTest
@testable import AdeckHUD

final class FilePreviewSettingsTests: XCTestCase {
    func testMissingValuesDefaultToEnabledAndKindsStayIndependent() throws {
        let suite = "FilePreviewSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for category in FilePreviewCategory.allCases {
            XCTAssertTrue(FilePreviewSettings.isEnabled(category, defaults: defaults))
        }

        FilePreviewSettings.setEnabled(false, for: .markdown, defaults: defaults)
        XCTAssertFalse(FilePreviewSettings.isEnabled(.markdown, defaults: defaults))
        XCTAssertTrue(FilePreviewSettings.isEnabled(.image, defaults: defaults))
    }

    func testCategoryKeysAreDistinct() {
        let keys = Set(FilePreviewCategory.allCases.map(FilePreviewSettings.key(for:)))
        XCTAssertEqual(keys.count, FilePreviewCategory.allCases.count)
    }

    func testFormatsOverrideTheirLegacyCategoryIndependently() throws {
        let suite = "FilePreviewSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        FilePreviewSettings.setEnabled(false, for: .markdown, defaults: defaults)
        XCTAssertFalse(FilePreviewSettings.isEnabled(format: "md", category: .markdown, defaults: defaults))

        FilePreviewSettings.setEnabled(true, forFormat: "md", defaults: defaults)
        XCTAssertTrue(FilePreviewSettings.isEnabled(format: "md", category: .markdown, defaults: defaults))
        XCTAssertFalse(FilePreviewSettings.isEnabled(format: "markdown", category: .markdown, defaults: defaults))
    }

    func testFormatKeysAreDistinct() {
        let keys = Set(FilePreviewSettings.allFormats.map(FilePreviewSettings.key(forFormat:)))
        XCTAssertEqual(keys.count, FilePreviewSettings.allFormats.count)
    }

    func testAudioCategoryIncludesCommonAudioFormatsAndTogglesIndependently() throws {
        let suite = "FilePreviewSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(FilePreviewSettings.audioExtensions.contains("mp3"))
        XCTAssertTrue(FilePreviewSettings.audioExtensions.contains("wav"))
        XCTAssertTrue(FilePreviewSettings.audioExtensions.contains("m4a"))
        XCTAssertTrue(FilePreviewSettings.audioExtensions.contains("flac"))

        FilePreviewSettings.setEnabled(false, for: .audio, defaults: defaults)
        XCTAssertFalse(FilePreviewSettings.isEnabled(format: "mp3", category: .audio, defaults: defaults))
        FilePreviewSettings.setEnabled(true, forFormat: "mp3", defaults: defaults)
        XCTAssertTrue(FilePreviewSettings.isEnabled(format: "mp3", category: .audio, defaults: defaults))
        XCTAssertFalse(FilePreviewSettings.isEnabled(format: "wav", category: .audio, defaults: defaults))
    }
}
