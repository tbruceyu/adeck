import Foundation
import Testing
@testable import Adeck

@Suite("Conversation Image Lightbox")
struct ConversationImageLightboxTests {
    @Test("state initializes safely, clamps out-of-range index, and navigates within bounds")
    func galleryStateNavigationAndClamping() {
        #expect(ConversationImageLightboxState(items: [], currentIndex: 0) == nil)

        let items = [
            ConversationImageLightboxItem.fromFileURL(URL(fileURLWithPath: "/tmp/one.png"), id: "1", ordinal: 1),
            ConversationImageLightboxItem.fromFileURL(URL(fileURLWithPath: "/tmp/two.jpg"), id: "2", ordinal: 2),
            ConversationImageLightboxItem.fromFileURL(URL(fileURLWithPath: "/tmp/three.webp"), id: "3", ordinal: 3),
        ]

        var state = ConversationImageLightboxState(items: items, currentIndex: 99)!
        #expect(state.currentIndex == 2)
        #expect(state.currentItem?.id == "3")
        #expect(state.canNavigatePrevious)
        #expect(!state.canNavigateNext)

        state.step(by: 1)
        #expect(state.currentIndex == 2)

        state.step(by: -1)
        #expect(state.currentIndex == 1)
        #expect(state.canNavigatePrevious)
        #expect(state.canNavigateNext)

        state.select(index: 0)
        #expect(state.currentIndex == 0)
        #expect(!state.canNavigatePrevious)
        #expect(state.canNavigateNext)

        state.step(by: -1)
        #expect(state.currentIndex == 0)
    }

    @Test("raster image URL filter accepts raster photos and excludes videos, SVGs, and code")
    func supportedRasterImageURLFilter() {
        #expect(ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/shot.png")))
        #expect(ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/photo.JPG")))
        #expect(ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/card.webp")))
        #expect(ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/ios.heic")))

        #expect(!ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/icon.svg")))
        #expect(!ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/clip.mp4")))
        #expect(!ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/rec.mov")))
        #expect(!ConversationImageLightboxItem.isSupportedRasterImageURL(URL(fileURLWithPath: "/tmp/main.swift")))
    }

    @Test("zoom math clamps bounds, toggles double-click zoom, fits without upscaling tiny images, and clamps pan offset")
    func zoomAndPanCalculations() {
        #expect(ConversationImageLightboxZoom.clampScale(0.1) == ConversationImageLightboxZoom.minScale)
        #expect(ConversationImageLightboxZoom.clampScale(25.0) == ConversationImageLightboxZoom.maxScale)
        #expect(ConversationImageLightboxZoom.clampScale(.nan) == ConversationImageLightboxZoom.fitScale)

        #expect(ConversationImageLightboxZoom.zoomIn(from: 1.0) == 1.25)
        #expect(ConversationImageLightboxZoom.zoomOut(from: 1.0) == 0.8)

        #expect(ConversationImageLightboxZoom.toggledDoubleClickScale(from: 1.0) == 2.0)
        #expect(ConversationImageLightboxZoom.toggledDoubleClickScale(from: 2.0) == 1.0)
        #expect(ConversationImageLightboxZoom.toggledDoubleClickScale(from: 1.5) == 1.0)

        // Wide screenshot shrinks proportionally to fit the stage.
        let wideFit = ConversationImageLightboxZoom.fittedSize(
            imagePixelSize: CGSize(width: 2000, height: 1000),
            in: CGSize(width: 1000, height: 800)
        )
        #expect(wideFit == CGSize(width: 1000, height: 500))

        // Tiny icon stays at its natural pixel dimensions rather than stretching blurry.
        let tinyFit = ConversationImageLightboxZoom.fittedSize(
            imagePixelSize: CGSize(width: 64, height: 64),
            in: CGSize(width: 1000, height: 800)
        )
        #expect(tinyFit == CGSize(width: 64, height: 64))

        // At 1x fit, pan offset always resets to zero.
        let zeroPan = ConversationImageLightboxZoom.clampedOffset(
            CGSize(width: 120, height: -90),
            fittedSize: CGSize(width: 800, height: 500),
            zoomScale: 1.0,
            viewportSize: CGSize(width: 1000, height: 700)
        )
        #expect(zeroPan == .zero)

        // When zoomed 2x, pan offset clamps smoothly to visible overflow bounds.
        let clampedPan = ConversationImageLightboxZoom.clampedOffset(
            CGSize(width: 9999, height: -9999),
            fittedSize: CGSize(width: 800, height: 500),
            zoomScale: 2.0,
            viewportSize: CGSize(width: 1000, height: 700)
        )
        #expect(clampedPan.width == 332)
        #expect(clampedPan.height == -182)
    }
}
