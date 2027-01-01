import Foundation
import Testing
@testable import Adeck

@Suite("GitThreeWayMergeEngine")
struct GitThreeWayMergeEngineTests {
    @Test("Auto-applies non-conflicting edits on both sides while keeping conflicts pending")
    func autoAppliesNonConflictingChanges() {
        let base = "a\nb\nc\nd\ne\n"
        let ours = "a_ours\nb\nc_ours\nd\ne\n"
        let theirs = "a\nb\nc_theirs\nd\ne_theirs\n"

        let doc = ThreeWayMergeDocument(
            baseText: base,
            oursText: ours,
            theirsText: theirs,
            autoApplyNonConflicting: true
        )

        #expect(doc.totalConflictCount == 1)
        #expect(doc.unresolvedConflictCount == 1)
        #expect(doc.unappliedNonConflictingCount == 0)
        // Non-conflicting a_ours and e_theirs are already applied; conflict holds base 'c'.
        #expect(doc.centerText == "a_ours\nb\nc\nd\ne_theirs\n")
    }

    @Test("Supports IntelliJ sequential conflict resolution in both Left->Right and Right->Left order")
    func sequentialConflictAcceptOrder() throws {
        let base = "header\nold\nfooter\n"
        let ours = "header\nours_1\nours_2\nfooter\n"
        let theirs = "header\ntheirs_1\nfooter\n"

        var docLR = ThreeWayMergeDocument(baseText: base, oursText: ours, theirsText: theirs)
        let conflictID = try #require(docLR.unresolvedConflictRegions.first?.id)

        // Left then Right
        docLR.acceptLeft(regionID: conflictID)
        #expect(docLR.unresolvedConflictCount == 1)
        #expect(docLR.centerText == "header\nours_1\nours_2\nfooter\n")
        docLR.acceptRight(regionID: conflictID)
        #expect(docLR.unresolvedConflictCount == 0)
        #expect(docLR.centerText == "header\nours_1\nours_2\ntheirs_1\nfooter\n")

        // Right then Left
        var docRL = ThreeWayMergeDocument(baseText: base, oursText: ours, theirsText: theirs)
        let conflictID2 = try #require(docRL.unresolvedConflictRegions.first?.id)
        docRL.acceptRight(regionID: conflictID2)
        #expect(docRL.centerText == "header\ntheirs_1\nfooter\n")
        docRL.acceptLeft(regionID: conflictID2)
        #expect(docRL.unresolvedConflictCount == 0)
        #expect(docRL.centerText == "header\ntheirs_1\nours_1\nours_2\nfooter\n")
    }

    @Test("Supports accept-left + ignore-right and Undo/Redo restoring both text and state")
    func acceptIgnoreAndUndoRedo() throws {
        let base = "1\nbase\n2\n"
        let ours = "1\nleft\n2\n"
        let theirs = "1\nright\n2\n"

        var doc = ThreeWayMergeDocument(baseText: base, oursText: ours, theirsText: theirs)
        let conflictID = try #require(doc.unresolvedConflictRegions.first?.id)

        doc.acceptLeft(regionID: conflictID)
        doc.ignoreRight(regionID: conflictID)
        #expect(doc.unresolvedConflictCount == 0)
        #expect(doc.centerText == "1\nleft\n2\n")

        let undo1 = doc.undo()
        #expect(undo1)
        #expect(doc.unresolvedConflictCount == 1)
        #expect(doc.centerText == "1\nleft\n2\n")

        let undo2 = doc.undo()
        #expect(undo2)
        #expect(doc.unresolvedConflictCount == 1)
        #expect(doc.centerText == "1\nbase\n2\n")

        let redo1 = doc.redo()
        let redo2 = doc.redo()
        #expect(redo1)
        #expect(redo2)
        #expect(doc.unresolvedConflictCount == 0)
        #expect(doc.centerText == "1\nleft\n2\n")
    }

    @Test("Applies all pending non-conflicting changes when reset to base")
    func applyAllNonConflictingChanges() {
        let base = "top\nmid\nbottom\n"
        let ours = "top_left\nmid\nbottom\n"
        let theirs = "top\nmid\nbottom_right\n"

        var doc = ThreeWayMergeDocument(
            baseText: base,
            oursText: ours,
            theirsText: theirs,
            autoApplyNonConflicting: false
        )
        #expect(doc.totalConflictCount == 0)
        #expect(doc.unappliedNonConflictingCount == 2)
        #expect(doc.centerText == base)

        let applied = doc.applyAllNonConflictingChanges()
        #expect(applied == 2)
        #expect(doc.unappliedNonConflictingCount == 0)
        #expect(doc.centerText == "top_left\nmid\nbottom_right\n")
    }

    @Test("Reconciles manual center edits and shifts subsequent conflict ranges accurately")
    func manualCenterEditShiftsFollowingRegions() throws {
        let base = "a\nb\nc\nd\ne\n"
        let ours = "a\nb_left\nc\nd_left\ne\n"
        let theirs = "a\nb_right\nc\nd_right\ne\n"

        var doc = ThreeWayMergeDocument(baseText: base, oursText: ours, theirsText: theirs)
        #expect(doc.unresolvedConflictCount == 2)

        // Manually replace the first conflict ('b') with three custom lines.
        doc.applyManualCenterEdit(newText: "a\ncustom_1\ncustom_2\ncustom_3\nc\nd\ne\n")
        #expect(doc.unresolvedConflictCount == 1)

        // Second conflict should still resolve cleanly at its shifted range.
        let remainingID = try #require(doc.unresolvedConflictRegions.first?.id)
        doc.acceptRightOnly(regionID: remainingID)
        #expect(doc.unresolvedConflictCount == 0)
        #expect(doc.centerText == "a\ncustom_1\ncustom_2\ncustom_3\nc\nd_right\ne\n")
    }

    @Test("Parses diff3 and standard Git conflict markers as fallback")
    func parsesConflictMarkersFallback() throws {
        let conflicted = """
        start
        <<<<<<< HEAD
        ours line
        ||||||| base
        base line
        =======
        theirs line
        >>>>>>> feature
        end
        """

        var doc = ThreeWayMergeDocument(parsingConflictMarkers: conflicted)
        #expect(doc.totalConflictCount == 1)
        #expect(doc.oursLines == ["start", "ours line", "end"])
        #expect(doc.baseLines == ["start", "base line", "end"])
        #expect(doc.theirsLines == ["start", "theirs line", "end"])

        let id = try #require(doc.unresolvedConflictRegions.first?.id)
        doc.acceptBoth(regionID: id, leftFirst: true)
        #expect(doc.centerLines == ["start", "ours line", "theirs line", "end"])
    }

    @Test("Handles both-added (empty base) conflicts and maps aligned scroll lines")
    func handlesBothAddedAndLineMapping() throws {
        var doc = ThreeWayMergeDocument(
            baseText: "",
            oursText: "alpha\nbeta\n",
            theirsText: "gamma\n"
        )
        #expect(doc.totalConflictCount == 1)
        let id = try #require(doc.unresolvedConflictRegions.first?.id)
        doc.acceptLeft(regionID: id)
        doc.acceptRight(regionID: id)
        #expect(doc.centerText == "alpha\nbeta\ngamma\n")
        #expect(doc.mapLine(1.0, from: .left, to: .right) >= 0.0)
    }
}
