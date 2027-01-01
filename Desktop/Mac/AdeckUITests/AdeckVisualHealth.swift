import AppKit
import XCTest

/// Lightweight visual health assertions for macOS UI tests.
/// Detects blank / flat-color (e.g. black-screen) renders inside the window
/// interior and optionally exports PNG artifacts for visual inspection when
/// `ADECK_UI_ARTIFACTS_DIR` is set.
enum AdeckVisualHealth {
    struct Analysis {
        let width: Int
        let height: Int
        let luminanceStdDev: Double
        let distinctQuantizedColors: Int
        let nonDominantRatio: Double

        /// Returns `true` when the sampled window interior looks like a single
        /// flat background (for example an unmounted `NSWindow.contentView`).
        var looksBlank: Bool {
            luminanceStdDev < 0.008 && nonDominantRatio < 0.015 && distinctQuantizedColors <= 3
        }
    }

    /// Analyze the interior of an `NSImage`, trimming the top titlebar chrome
    /// and outer border so macOS traffic lights do not mask a blank content area.
    static func analyzeInterior(of image: NSImage) -> Analysis? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 40, height >= 80 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Exclude top ~10% (titlebar/traffic lights) and 3% outer window border.
        let topInset = min(max(Int(Double(height) * 0.12), 40), height / 3)
        let edgeInsetX = max(Int(Double(width) * 0.03), 8)
        let bottomInset = max(Int(Double(height) * 0.03), 8)
        let minX = edgeInsetX
        let maxX = max(minX + 1, width - edgeInsetX)
        let minY = topInset
        let maxY = max(minY + 1, height - bottomInset)

        let stepX = max((maxX - minX) / 96, 1)
        let stepY = max((maxY - minY) / 96, 1)

        var sampleCount = 0
        var lumSum = 0.0
        var lumSqSum = 0.0
        var bucketCounts: [UInt32: Int] = [:]

        var y = minY
        while y < maxY {
            var x = minX
            while x < maxX {
                let offset = y * bytesPerRow + x * bytesPerPixel
                let r = Double(pixels[offset]) / 255.0
                let g = Double(pixels[offset + 1]) / 255.0
                let b = Double(pixels[offset + 2]) / 255.0
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                lumSum += lum
                lumSqSum += lum * lum

                // 4-bit per channel quantization tolerates subtle compression/dither noise.
                let bucket = (UInt32(pixels[offset] >> 4) << 8)
                    | (UInt32(pixels[offset + 1] >> 4) << 4)
                    | UInt32(pixels[offset + 2] >> 4)
                bucketCounts[bucket, default: 0] += 1
                sampleCount += 1
                x += stepX
            }
            y += stepY
        }

        guard sampleCount > 0 else { return nil }
        let mean = lumSum / Double(sampleCount)
        let variance = max(lumSqSum / Double(sampleCount) - mean * mean, 0)
        let dominant = bucketCounts.values.max() ?? sampleCount
        let nonDominantRatio = Double(sampleCount - dominant) / Double(sampleCount)

        return Analysis(
            width: width,
            height: height,
            luminanceStdDev: sqrt(variance),
            distinctQuantizedColors: bucketCounts.count,
            nonDominantRatio: nonDominantRatio
        )
    }

    /// Capture an element screenshot, attach it to XCTest results, optionally write
    /// it to `ADECK_UI_ARTIFACTS_DIR`, and assert the interior is not blank.
    @MainActor
    static func assertNonBlank(
        _ element: XCUIElement,
        named name: String,
        in testCase: XCTestCase,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let screenshot = element.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        testCase.add(attachment)

        if let dir = ProcessInfo.processInfo.environment["ADECK_UI_ARTIFACTS_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
                .appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? screenshot.pngRepresentation.write(to: url, options: .atomic)
        }

        guard let analysis = analyzeInterior(of: screenshot.image) else {
            XCTFail("Failed to decode screenshot interior for \(name)", file: file, line: line)
            return
        }

        XCTAssertFalse(
            analysis.looksBlank,
            "Window '\(name)' appears blank/flat-color (stddev=\(String(format: "%.4f", analysis.luminanceStdDev)), nonDominant=\(String(format: "%.4f", analysis.nonDominantRatio)), colors=\(analysis.distinctQuantizedColors))",
            file: file,
            line: line
        )
    }
}
