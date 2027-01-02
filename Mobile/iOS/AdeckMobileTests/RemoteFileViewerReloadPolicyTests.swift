import Foundation
import Testing
@testable import Adeck

@Suite("Remote File Viewer Reload Policy")
struct RemoteFileViewerReloadPolicyTests {
    @Test("Returning from background never triggers an automatic reload in any phase")
    func foregroundResumeNeverAutoReloads() {
        let allPhases: [RemoteFileViewerPhaseKind] = [
            .loading,
            .mediaStreaming,
            .textLoaded,
            .imageLoaded,
            .readyToDownload,
            .failed,
        ]
        for phase in allPhases {
            #expect(!RemoteFileViewerReloadPolicy.shouldAutoReloadOnForegroundResume(phase: phase))
        }
    }

    @Test("Prepare runs on initial load and explicit manual refresh only, skipping view re-appear")
    func prepareOnlyRunsWhenTokenChanges() {
        // Initial load (nothing loaded yet)
        #expect(RemoteFileViewerReloadPolicy.shouldExecutePrepare(loadedToken: nil, currentToken: 0))
        // View re-appears after backgrounding or modal dismissal with same token -> skip
        #expect(!RemoteFileViewerReloadPolicy.shouldExecutePrepare(loadedToken: 0, currentToken: 0))
        // Explicit manual refresh bumps token -> execute
        #expect(RemoteFileViewerReloadPolicy.shouldExecutePrepare(loadedToken: 0, currentToken: 1))
        // Subsequent re-appear after manual refresh completed -> skip
        #expect(!RemoteFileViewerReloadPolicy.shouldExecutePrepare(loadedToken: 1, currentToken: 1))
    }

    @Test("Manual refresh preserves already-loaded content in place without flashing a blank spinner")
    func manualRefreshPreservesLoadedContent() {
        #expect(RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .textLoaded,
            isManualRefresh: true
        ))
        #expect(RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .imageLoaded,
            isManualRefresh: true
        ))
        #expect(RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .mediaStreaming,
            isManualRefresh: true
        ))
        #expect(RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .readyToDownload,
            isManualRefresh: true
        ))
        #expect(!RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .loading,
            isManualRefresh: true
        ))
        #expect(!RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .failed,
            isManualRefresh: true
        ))
        #expect(!RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: .textLoaded,
            isManualRefresh: false
        ))
    }

    @Test("Preview sheet target identity is stable per (deviceID, filePath)")
    func previewSheetTargetIdentity() {
        let a = RemoteFilePreviewSheetTarget(deviceID: "dev-1", filePath: "/repo/README.md")
        let b = RemoteFilePreviewSheetTarget(deviceID: "dev-1", filePath: "/repo/README.md")
        let c = RemoteFilePreviewSheetTarget(deviceID: "dev-2", filePath: "/repo/README.md")
        #expect(a == b)
        #expect(a.id == b.id)
        #expect(a.id != c.id)
    }
}
