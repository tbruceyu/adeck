import Foundation

/// Identifies one of the three panes in the IntelliJ-style 3-way merge editor.
enum ThreeWayMergePane: Equatable, Sendable {
    case left
    case center
    case right
}

/// Visual classification of how one side differs from the common Base version.
enum ThreeWaySideChangeKind: Equatable, Sendable {
    case none
    case added
    case deleted
    case modified
}

/// Semantic kind of a synchronized 3-way region across Base, Ours (Left), and Theirs (Right).
enum ThreeWayMergeRegionKind: Equatable, Sendable {
    case unchanged
    case oursOnly
    case theirsOnly
    case bothIdentical
    case conflict
}

/// Resolution state for one side (Left or Right) of a non-trivial region.
enum ThreeWaySideResolution: Equatable, Sendable {
    case notApplicable
    case pending
    case accepted
    case ignored
}

/// One aligned block spanning Base, Left (Ours), Center (Result), and Right (Theirs).
struct ThreeWayMergeRegion: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: ThreeWayMergeRegionKind
    let leftChangeKind: ThreeWaySideChangeKind
    let rightChangeKind: ThreeWaySideChangeKind
    let baseRange: Range<Int>
    let oursRange: Range<Int>
    let theirsRange: Range<Int>
    var resultRange: Range<Int>
    var leftState: ThreeWaySideResolution
    var rightState: ThreeWaySideResolution
    var isManuallyEdited: Bool

    var isConflict: Bool {
        kind == .conflict
    }

    var isNonConflictingChange: Bool {
        kind == .oursOnly || kind == .theirsOnly
    }

    var isChangeOrConflict: Bool {
        kind != .unchanged
    }

    var isResolved: Bool {
        if isManuallyEdited { return true }
        switch kind {
        case .unchanged, .bothIdentical:
            return true
        case .oursOnly:
            return leftState != .pending
        case .theirsOnly:
            return rightState != .pending
        case .conflict:
            return leftState != .pending && rightState != .pending
        }
    }

    var isLeftActionable: Bool {
        !isManuallyEdited && leftState == .pending
    }

    var isRightActionable: Bool {
        !isManuallyEdited && rightState == .pending
    }
}

/// Snapshot used for atomic Undo/Redo across gutter actions and center edits.
struct ThreeWayMergeSnapshot: Equatable, Sendable {
    let centerLines: [String]
    let regions: [ThreeWayMergeRegion]
}

/// Pure-Swift 3-way diff and merge state engine modeled after IntelliJ IDEA's Merge Tool.
struct ThreeWayMergeDocument: Equatable, Sendable {
    let baseLines: [String]
    let oursLines: [String]
    let theirsLines: [String]
    let lineEnding: String
    let hasTrailingNewline: Bool

    private(set) var centerLines: [String]
    private(set) var regions: [ThreeWayMergeRegion]

    private var undoStack: [ThreeWayMergeSnapshot] = []
    private var redoStack: [ThreeWayMergeSnapshot] = []
    private static let maxUndoDepth = 120

    init(
        baseText: String,
        oursText: String,
        theirsText: String,
        autoApplyNonConflicting: Bool = true
    ) {
        let sample = !oursText.isEmpty ? oursText : (!theirsText.isEmpty ? theirsText : baseText)
        let detected = Self.detectLineFormat(sample)
        self.lineEnding = detected.lineEnding
        self.hasTrailingNewline = detected.hasTrailingNewline

        let base = Self.splitLines(baseText)
        let ours = Self.splitLines(oursText)
        let theirs = Self.splitLines(theirsText)
        self.baseLines = base
        self.oursLines = ours
        self.theirsLines = theirs

        var builtRegions = Self.buildRegions(base: base, ours: ours, theirs: theirs)
        var initialCenter: [String] = []
        initialCenter.reserveCapacity(max(ours.count, theirs.count))

        for idx in builtRegions.indices {
            let start = initialCenter.count
            let region = builtRegions[idx]
            switch region.kind {
            case .unchanged:
                initialCenter.append(contentsOf: base[region.baseRange])
            case .bothIdentical:
                initialCenter.append(contentsOf: ours[region.oursRange])
            case .oursOnly:
                if autoApplyNonConflicting {
                    initialCenter.append(contentsOf: ours[region.oursRange])
                    builtRegions[idx].leftState = .accepted
                } else {
                    initialCenter.append(contentsOf: base[region.baseRange])
                }
            case .theirsOnly:
                if autoApplyNonConflicting {
                    initialCenter.append(contentsOf: theirs[region.theirsRange])
                    builtRegions[idx].rightState = .accepted
                } else {
                    initialCenter.append(contentsOf: base[region.baseRange])
                }
            case .conflict:
                // Conflicts start with Base lines in Center (empty for both-added),
                // letting the user accept Left, Right, Both (in chosen order), or edit freely.
                initialCenter.append(contentsOf: base[region.baseRange])
            }
            builtRegions[idx].resultRange = start..<initialCenter.count
        }

        self.centerLines = initialCenter
        self.regions = builtRegions
    }

    /// Fallback initializer when Git stage blobs are unavailable and we parse standard
    /// `<<<<<<<` / `|||||||` / `=======` / `>>>>>>>` markers from the working tree file.
    init(parsingConflictMarkers text: String) {
        let extracted = Self.extractSidesFromConflictMarkers(text)
        self.init(
            baseText: extracted.base,
            oursText: extracted.ours,
            theirsText: extracted.theirs,
            autoApplyNonConflicting: true
        )
    }

    // MARK: - Queries

    var oursText: String {
        Self.joinLines(oursLines, lineEnding: lineEnding, trailingNewline: hasTrailingNewline)
    }

    var theirsText: String {
        Self.joinLines(theirsLines, lineEnding: lineEnding, trailingNewline: hasTrailingNewline)
    }

    var centerText: String {
        Self.joinLines(centerLines, lineEnding: lineEnding, trailingNewline: hasTrailingNewline)
    }

    var conflictRegions: [ThreeWayMergeRegion] {
        regions.filter(\.isConflict)
    }

    var unresolvedConflictRegions: [ThreeWayMergeRegion] {
        regions.filter { $0.isConflict && !$0.isResolved }
    }

    var unresolvedConflictCount: Int {
        unresolvedConflictRegions.count
    }

    var totalConflictCount: Int {
        regions.count(where: \.isConflict)
    }

    var unappliedNonConflictingCount: Int {
        regions.count(where: { $0.isNonConflictingChange && !$0.isResolved })
    }

    var unappliedNonConflictingLeftCount: Int {
        regions.count(where: { $0.kind == .oursOnly && !$0.isResolved })
    }

    var unappliedNonConflictingRightCount: Int {
        regions.count(where: { $0.kind == .theirsOnly && !$0.isResolved })
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    var hasChangesFromInitial: Bool { !undoStack.isEmpty }

    func region(withID id: Int) -> ThreeWayMergeRegion? {
        regions.first(where: { $0.id == id })
    }

    // MARK: - Undo / Redo

    private mutating func pushUndoSnapshot() {
        undoStack.append(ThreeWayMergeSnapshot(centerLines: centerLines, regions: regions))
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        redoStack.append(ThreeWayMergeSnapshot(centerLines: centerLines, regions: regions))
        centerLines = previous.centerLines
        regions = previous.regions
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(ThreeWayMergeSnapshot(centerLines: centerLines, regions: regions))
        centerLines = next.centerLines
        regions = next.regions
        return true
    }

    // MARK: - IntelliJ-style Gutter Actions

    /// Accepts the Left (Ours) side for a region.
    /// - For `.oursOnly`: replaces Base with Ours and marks Left accepted.
    /// - For `.conflict`: if Right was not accepted yet, replaces Base with Ours;
    ///   if Right was already accepted, appends Ours after Right (preserving click order).
    mutating func acceptLeft(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        let region = regions[idx]
        guard region.isLeftActionable else { return }

        pushUndoSnapshot()
        let oursSlice = Array(oursLines[region.oursRange])
        if region.isConflict && region.rightState == .accepted {
            let insertionPoint = region.resultRange.upperBound
            replaceCenterRange(insertionPoint..<insertionPoint, with: oursSlice, inRegionAt: idx)
        } else {
            replaceCenterRange(region.resultRange, with: oursSlice, inRegionAt: idx)
        }
        regions[idx].leftState = .accepted
    }

    /// Ignores the Left (Ours) side for a region without altering Center text.
    mutating func ignoreLeft(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        guard regions[idx].isLeftActionable else { return }

        pushUndoSnapshot()
        regions[idx].leftState = .ignored
    }

    /// Accepts the Right (Theirs) side for a region.
    /// - For `.theirsOnly`: replaces Base with Theirs and marks Right accepted.
    /// - For `.conflict`: if Left was not accepted yet, replaces Base with Theirs;
    ///   if Left was already accepted, appends Theirs after Left (preserving click order).
    mutating func acceptRight(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        let region = regions[idx]
        guard region.isRightActionable else { return }

        pushUndoSnapshot()
        let theirsSlice = Array(theirsLines[region.theirsRange])
        if region.isConflict && region.leftState == .accepted {
            let insertionPoint = region.resultRange.upperBound
            replaceCenterRange(insertionPoint..<insertionPoint, with: theirsSlice, inRegionAt: idx)
        } else {
            replaceCenterRange(region.resultRange, with: theirsSlice, inRegionAt: idx)
        }
        regions[idx].rightState = .accepted
    }

    /// Ignores the Right (Theirs) side for a region without altering Center text.
    mutating func ignoreRight(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        guard regions[idx].isRightActionable else { return }

        pushUndoSnapshot()
        regions[idx].rightState = .ignored
    }

    /// One-click toolbar action: resolve a conflict by taking Left (Ours) only.
    mutating func acceptLeftOnly(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        let region = regions[idx]
        guard region.kind == .conflict || region.kind == .oursOnly else { return }

        pushUndoSnapshot()
        let oursSlice = Array(oursLines[region.oursRange])
        replaceCenterRange(region.resultRange, with: oursSlice, inRegionAt: idx)
        regions[idx].leftState = .accepted
        if region.kind == .conflict {
            regions[idx].rightState = .ignored
        }
        regions[idx].isManuallyEdited = false
    }

    /// One-click toolbar action: resolve a conflict by taking Right (Theirs) only.
    mutating func acceptRightOnly(regionID: Int) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        let region = regions[idx]
        guard region.kind == .conflict || region.kind == .theirsOnly else { return }

        pushUndoSnapshot()
        let theirsSlice = Array(theirsLines[region.theirsRange])
        replaceCenterRange(region.resultRange, with: theirsSlice, inRegionAt: idx)
        if region.kind == .conflict {
            regions[idx].leftState = .ignored
        }
        regions[idx].rightState = .accepted
        regions[idx].isManuallyEdited = false
    }

    /// One-click toolbar action: resolve a conflict by keeping both sides in chosen order.
    mutating func acceptBoth(regionID: Int, leftFirst: Bool = true) {
        guard let idx = regions.firstIndex(where: { $0.id == regionID }) else { return }
        let region = regions[idx]
        guard region.kind == .conflict else { return }

        pushUndoSnapshot()
        let oursSlice = Array(oursLines[region.oursRange])
        let theirsSlice = Array(theirsLines[region.theirsRange])
        let combined = leftFirst ? (oursSlice + theirsSlice) : (theirsSlice + oursSlice)
        replaceCenterRange(region.resultRange, with: combined, inRegionAt: idx)
        regions[idx].leftState = .accepted
        regions[idx].rightState = .accepted
        regions[idx].isManuallyEdited = false
    }

    /// Applies all pending non-conflicting changes (IntelliJ's `»«` magic wand button).
    @discardableResult
    mutating func applyAllNonConflictingChanges(
        includeLeft: Bool = true,
        includeRight: Bool = true
    ) -> Int {
        let targets = regions.indices.filter { idx in
            let r = regions[idx]
            guard !r.isManuallyEdited else { return false }
            if includeLeft && r.kind == .oursOnly && r.leftState == .pending { return true }
            if includeRight && r.kind == .theirsOnly && r.rightState == .pending { return true }
            return false
        }
        guard !targets.isEmpty else { return 0 }

        pushUndoSnapshot()
        for idx in targets {
            let r = regions[idx]
            if r.kind == .oursOnly {
                replaceCenterRange(r.resultRange, with: Array(oursLines[r.oursRange]), inRegionAt: idx)
                regions[idx].leftState = .accepted
            } else if r.kind == .theirsOnly {
                replaceCenterRange(r.resultRange, with: Array(theirsLines[r.theirsRange]), inRegionAt: idx)
                regions[idx].rightState = .accepted
            }
        }
        return targets.count
    }

    /// Resolves all remaining conflicts using Left (Ours) or Right (Theirs).
    @discardableResult
    mutating func resolveAllConflicts(preferLeft: Bool) -> Int {
        let targets = regions.indices.filter { regions[$0].isConflict && !regions[$0].isResolved }
        guard !targets.isEmpty else { return 0 }

        pushUndoSnapshot()
        for idx in targets {
            let r = regions[idx]
            if preferLeft {
                replaceCenterRange(r.resultRange, with: Array(oursLines[r.oursRange]), inRegionAt: idx)
                regions[idx].leftState = .accepted
                regions[idx].rightState = .ignored
            } else {
                replaceCenterRange(r.resultRange, with: Array(theirsLines[r.theirsRange]), inRegionAt: idx)
                regions[idx].leftState = .ignored
                regions[idx].rightState = .accepted
            }
            regions[idx].isManuallyEdited = false
        }
        return targets.count
    }

    /// Resets Center to the Base (or auto-applied non-conflicting) state as an undoable action.
    mutating func reset(autoApplyNonConflicting: Bool) {
        pushUndoSnapshot()
        var rebuilt: [String] = []
        rebuilt.reserveCapacity(max(oursLines.count, theirsLines.count))
        for idx in regions.indices {
            let start = rebuilt.count
            let r = regions[idx]
            regions[idx].isManuallyEdited = false
            switch r.kind {
            case .unchanged:
                rebuilt.append(contentsOf: baseLines[r.baseRange])
                regions[idx].leftState = .notApplicable
                regions[idx].rightState = .notApplicable
            case .bothIdentical:
                rebuilt.append(contentsOf: oursLines[r.oursRange])
                regions[idx].leftState = .accepted
                regions[idx].rightState = .accepted
            case .oursOnly:
                if autoApplyNonConflicting {
                    rebuilt.append(contentsOf: oursLines[r.oursRange])
                    regions[idx].leftState = .accepted
                } else {
                    rebuilt.append(contentsOf: baseLines[r.baseRange])
                    regions[idx].leftState = .pending
                }
                regions[idx].rightState = .notApplicable
            case .theirsOnly:
                regions[idx].leftState = .notApplicable
                if autoApplyNonConflicting {
                    rebuilt.append(contentsOf: theirsLines[r.theirsRange])
                    regions[idx].rightState = .accepted
                } else {
                    rebuilt.append(contentsOf: baseLines[r.baseRange])
                    regions[idx].rightState = .pending
                }
            case .conflict:
                rebuilt.append(contentsOf: baseLines[r.baseRange])
                regions[idx].leftState = .pending
                regions[idx].rightState = .pending
            }
            regions[idx].resultRange = start..<rebuilt.count
        }
        centerLines = rebuilt
    }

    /// Reconciles manual user edits in the Center text view against tracked region ranges.
    mutating func applyManualCenterEdit(newText: String) {
        let newLines = Self.splitLines(newText)
        guard newLines != centerLines else { return }

        pushUndoSnapshot()

        let oldLines = centerLines
        var prefix = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefix < minCount && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minCount - prefix)
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        let oldEditStart = prefix
        let oldEditEnd = oldLines.count - suffix
        let newEditEnd = newLines.count - suffix
        let delta = newEditEnd - oldEditEnd

        for idx in regions.indices {
            let r = regions[idx].resultRange
            if r.upperBound < oldEditStart || (r.upperBound == oldEditStart && oldEditStart < oldEditEnd) {
                // Strictly before the edit.
                continue
            } else if r.lowerBound > oldEditEnd || (r.lowerBound == oldEditEnd && oldEditStart < oldEditEnd) {
                // Strictly after the edit: shift by delta.
                let newLower = max(0, r.lowerBound + delta)
                let newUpper = max(newLower, r.upperBound + delta)
                regions[idx].resultRange = newLower..<newUpper
            } else {
                // Overlaps the edit span.
                let newLower = r.lowerBound < oldEditStart ? r.lowerBound : min(r.lowerBound, oldEditStart)
                let newUpper = max(newLower, r.upperBound + delta)
                regions[idx].resultRange = newLower..<newUpper
                if regions[idx].isChangeOrConflict {
                    regions[idx].isManuallyEdited = true
                }
            }
        }

        // Guarantee monotonic, non-overlapping clamped bounds across all regions.
        var cursor = 0
        for idx in regions.indices {
            let lower = max(cursor, min(regions[idx].resultRange.lowerBound, newLines.count))
            let upper = max(lower, min(regions[idx].resultRange.upperBound, newLines.count))
            regions[idx].resultRange = lower..<upper
            cursor = upper
        }

        centerLines = newLines
    }

    // MARK: - Line Alignment Mapping (Synchronized Scrolling)

    /// Maps a fractional line index from one pane to the aligned fractional line index in another pane.
    func mapLine(_ line: Double, from source: ThreeWayMergePane, to target: ThreeWayMergePane) -> Double {
        guard source != target, !regions.isEmpty else { return max(0, line) }

        for region in regions {
            let src = range(of: region, in: source)
            let dst = range(of: region, in: target)

            if line < Double(src.lowerBound) {
                return Double(dst.lowerBound)
            }
            if line <= Double(src.upperBound) {
                let srcLen = Double(src.count)
                let dstLen = Double(dst.count)
                if srcLen <= 0 {
                    return Double(dst.lowerBound)
                }
                let t = (line - Double(src.lowerBound)) / srcLen
                return Double(dst.lowerBound) + t * dstLen
            }
        }

        if let last = regions.last {
            return Double(range(of: last, in: target).upperBound)
        }
        return max(0, line)
    }

    func range(of region: ThreeWayMergeRegion, in pane: ThreeWayMergePane) -> Range<Int> {
        switch pane {
        case .left: region.oursRange
        case .center: region.resultRange
        case .right: region.theirsRange
        }
    }

    // MARK: - Private Region Mutation

    private mutating func replaceCenterRange(
        _ rangeToReplace: Range<Int>,
        with replacement: [String],
        inRegionAt targetIndex: Int
    ) {
        let clampedLower = max(0, min(rangeToReplace.lowerBound, centerLines.count))
        let clampedUpper = max(clampedLower, min(rangeToReplace.upperBound, centerLines.count))
        centerLines.replaceSubrange(clampedLower..<clampedUpper, with: replacement)

        let delta = replacement.count - (clampedUpper - clampedLower)
        let targetOld = regions[targetIndex].resultRange
        let newTargetUpper = max(targetOld.lowerBound, targetOld.upperBound + delta)
        regions[targetIndex].resultRange = targetOld.lowerBound..<newTargetUpper

        if delta != 0, targetIndex + 1 < regions.count {
            for idx in (targetIndex + 1)..<regions.count {
                let r = regions[idx].resultRange
                regions[idx].resultRange = (r.lowerBound + delta)..<(r.upperBound + delta)
            }
        }
    }

    // MARK: - 3-Way Diff Engine

    private struct TwoWayEdit {
        let oldRange: Range<Int>
        let newRange: Range<Int>
    }

    private static func buildRegions(
        base: [String],
        ours: [String],
        theirs: [String]
    ) -> [ThreeWayMergeRegion] {
        let oursEdits = diffHunks(old: base, new: ours)
        let theirsEdits = diffHunks(old: base, new: theirs)

        var regions: [ThreeWayMergeRegion] = []
        var nextID = 0

        var basePos = 0
        var oursPos = 0
        var theirsPos = 0
        var oi = 0
        var ti = 0

        func emitUnchanged(upTo nextBase: Int) {
            let count = nextBase - basePos
            guard count > 0 else { return }
            regions.append(ThreeWayMergeRegion(
                id: nextID,
                kind: .unchanged,
                leftChangeKind: .none,
                rightChangeKind: .none,
                baseRange: basePos..<(basePos + count),
                oursRange: oursPos..<(oursPos + count),
                theirsRange: theirsPos..<(theirsPos + count),
                resultRange: 0..<0,
                leftState: .notApplicable,
                rightState: .notApplicable,
                isManuallyEdited: false
            ))
            nextID += 1
            basePos += count
            oursPos += count
            theirsPos += count
        }

        while oi < oursEdits.count || ti < theirsEdits.count {
            let nextOursStart = oi < oursEdits.count ? oursEdits[oi].oldRange.lowerBound : Int.max
            let nextTheirsStart = ti < theirsEdits.count ? theirsEdits[ti].oldRange.lowerBound : Int.max
            let clusterBaseStart = min(nextOursStart, nextTheirsStart)

            emitUnchanged(upTo: clusterBaseStart)

            var clusterBaseEnd = clusterBaseStart
            var hasOurs = false
            var hasTheirs = false

            // Seed cluster end from whichever edit(s) begin at clusterBaseStart.
            if oi < oursEdits.count && oursEdits[oi].oldRange.lowerBound == clusterBaseStart {
                clusterBaseEnd = max(clusterBaseEnd, oursEdits[oi].oldRange.upperBound)
                hasOurs = true
                oi += 1
            }
            if ti < theirsEdits.count && theirsEdits[ti].oldRange.lowerBound == clusterBaseStart {
                clusterBaseEnd = max(clusterBaseEnd, theirsEdits[ti].oldRange.upperBound)
                hasTheirs = true
                ti += 1
            }

            // Expand cluster across overlapping or touching edits on either side.
            var expanded = true
            while expanded {
                expanded = false
                while oi < oursEdits.count && oursEdits[oi].oldRange.lowerBound <= clusterBaseEnd {
                    clusterBaseEnd = max(clusterBaseEnd, oursEdits[oi].oldRange.upperBound)
                    hasOurs = true
                    oi += 1
                    expanded = true
                }
                while ti < theirsEdits.count && theirsEdits[ti].oldRange.lowerBound <= clusterBaseEnd {
                    clusterBaseEnd = max(clusterBaseEnd, theirsEdits[ti].oldRange.upperBound)
                    hasTheirs = true
                    ti += 1
                    expanded = true
                }
            }

            let oursEnd: Int
            if hasOurs {
                let lastOurs = oursEdits[oi - 1]
                oursEnd = lastOurs.newRange.upperBound + (clusterBaseEnd - lastOurs.oldRange.upperBound)
            } else {
                oursEnd = oursPos + (clusterBaseEnd - clusterBaseStart)
            }

            let theirsEnd: Int
            if hasTheirs {
                let lastTheirs = theirsEdits[ti - 1]
                theirsEnd = lastTheirs.newRange.upperBound + (clusterBaseEnd - lastTheirs.oldRange.upperBound)
            } else {
                theirsEnd = theirsPos + (clusterBaseEnd - clusterBaseStart)
            }

            let baseRange = clusterBaseStart..<clusterBaseEnd
            let oursRange = oursPos..<oursEnd
            let theirsRange = theirsPos..<theirsEnd

            let leftChange = sideChangeKind(baseCount: baseRange.count, sideCount: oursRange.count, changed: hasOurs)
            let rightChange = sideChangeKind(baseCount: baseRange.count, sideCount: theirsRange.count, changed: hasTheirs)

            let kind: ThreeWayMergeRegionKind
            let leftState: ThreeWaySideResolution
            let rightState: ThreeWaySideResolution

            if hasOurs && !hasTheirs {
                kind = .oursOnly
                leftState = .pending
                rightState = .notApplicable
            } else if !hasOurs && hasTheirs {
                kind = .theirsOnly
                leftState = .notApplicable
                rightState = .pending
            } else if Array(ours[oursRange]) == Array(theirs[theirsRange]) {
                kind = .bothIdentical
                leftState = .accepted
                rightState = .accepted
            } else {
                kind = .conflict
                leftState = .pending
                rightState = .pending
            }

            regions.append(ThreeWayMergeRegion(
                id: nextID,
                kind: kind,
                leftChangeKind: leftChange,
                rightChangeKind: rightChange,
                baseRange: baseRange,
                oursRange: oursRange,
                theirsRange: theirsRange,
                resultRange: 0..<0,
                leftState: leftState,
                rightState: rightState,
                isManuallyEdited: false
            ))
            nextID += 1

            basePos = clusterBaseEnd
            oursPos = oursEnd
            theirsPos = theirsEnd
        }

        emitUnchanged(upTo: base.count)
        return regions
    }

    private static func sideChangeKind(
        baseCount: Int,
        sideCount: Int,
        changed: Bool
    ) -> ThreeWaySideChangeKind {
        guard changed else { return .none }
        if baseCount == 0 && sideCount > 0 { return .added }
        if baseCount > 0 && sideCount == 0 { return .deleted }
        return .modified
    }

    /// Computes minimal line-level edit hunks between `old` and `new` using common prefix/suffix
    /// trimming plus Swift stdlib Myers `CollectionDifference`.
    private static func diffHunks(old: [String], new: [String]) -> [TwoWayEdit] {
        var prefix = 0
        let minLen = min(old.count, new.count)
        while prefix < minLen && old[prefix] == new[prefix] {
            prefix += 1
        }

        var suffix = 0
        while suffix < (minLen - prefix)
            && old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }

        let oldMidEnd = old.count - suffix
        let newMidEnd = new.count - suffix
        if prefix == oldMidEnd && prefix == newMidEnd {
            return []
        }

        if prefix == oldMidEnd {
            return [TwoWayEdit(oldRange: prefix..<prefix, newRange: prefix..<newMidEnd)]
        }
        if prefix == newMidEnd {
            return [TwoWayEdit(oldRange: prefix..<oldMidEnd, newRange: prefix..<prefix)]
        }

        let oldSlice = Array(old[prefix..<oldMidEnd])
        let newSlice = Array(new[prefix..<newMidEnd])
        let diff = newSlice.difference(from: oldSlice)

        var removedOffsets = Set<Int>()
        var insertedOffsets = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removedOffsets.insert(offset)
            case .insert(let offset, _, _):
                insertedOffsets.insert(offset)
            }
        }

        var edits: [TwoWayEdit] = []
        var oi = 0
        var ni = 0
        while oi < oldSlice.count || ni < newSlice.count {
            if oi < oldSlice.count && ni < newSlice.count
                && !removedOffsets.contains(oi) && !insertedOffsets.contains(ni) {
                oi += 1
                ni += 1
                continue
            }

            let oldStart = oi
            let newStart = ni
            while oi < oldSlice.count && removedOffsets.contains(oi) {
                oi += 1
            }
            while ni < newSlice.count && insertedOffsets.contains(ni) {
                ni += 1
            }

            if oi > oldStart || ni > newStart {
                edits.append(TwoWayEdit(
                    oldRange: (prefix + oldStart)..<(prefix + oi),
                    newRange: (prefix + newStart)..<(prefix + ni)
                ))
            }
        }

        return edits
    }

    // MARK: - Text Helpers & Fallback Conflict Marker Parser

    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    static func joinLines(_ lines: [String], lineEnding: String, trailingNewline: Bool) -> String {
        guard !lines.isEmpty else { return "" }
        let body = lines.joined(separator: lineEnding)
        return trailingNewline ? body + lineEnding : body
    }

    private static func detectLineFormat(_ text: String) -> (lineEnding: String, hasTrailingNewline: Bool) {
        let hasCRLF = text.contains("\r\n")
        let lineEnding = hasCRLF ? "\r\n" : "\n"
        let hasTrailing = text.isEmpty ? true : (text.hasSuffix("\n") || text.hasSuffix("\r"))
        return (lineEnding, hasTrailing)
    }

    /// Parses standard git / diff3 conflict markers into reconstructed `(base, ours, theirs)` strings.
    static func extractSidesFromConflictMarkers(_ text: String) -> (base: String, ours: String, theirs: String) {
        let format = detectLineFormat(text)
        let lines = splitLines(text)

        enum ParseState {
            case normal
            case ours
            case base
            case theirs
        }

        var state: ParseState = .normal
        var baseLines: [String] = []
        var oursLines: [String] = []
        var theirsLines: [String] = []

        var pendingOurs: [String] = []
        var pendingBase: [String] = []
        var pendingTheirs: [String] = []
        var hadBaseSection = false

        for line in lines {
            switch state {
            case .normal:
                if line.hasPrefix("<<<<<<<") {
                    state = .ours
                    pendingOurs.removeAll()
                    pendingBase.removeAll()
                    pendingTheirs.removeAll()
                    hadBaseSection = false
                } else {
                    baseLines.append(line)
                    oursLines.append(line)
                    theirsLines.append(line)
                }
            case .ours:
                if line.hasPrefix("|||||||") {
                    hadBaseSection = true
                    state = .base
                } else if line.hasPrefix("=======") {
                    state = .theirs
                } else {
                    pendingOurs.append(line)
                }
            case .base:
                if line.hasPrefix("=======") {
                    state = .theirs
                } else {
                    pendingBase.append(line)
                }
            case .theirs:
                if line.hasPrefix(">>>>>>>") {
                    if hadBaseSection {
                        baseLines.append(contentsOf: pendingBase)
                    }
                    oursLines.append(contentsOf: pendingOurs)
                    theirsLines.append(contentsOf: pendingTheirs)
                    state = .normal
                } else {
                    pendingTheirs.append(line)
                }
            }
        }

        // Flush unclosed marker block safely.
        if state != .normal {
            if hadBaseSection {
                baseLines.append(contentsOf: pendingBase)
            }
            oursLines.append(contentsOf: pendingOurs)
            theirsLines.append(contentsOf: pendingTheirs)
        }

        return (
            base: joinLines(baseLines, lineEnding: format.lineEnding, trailingNewline: format.hasTrailingNewline),
            ours: joinLines(oursLines, lineEnding: format.lineEnding, trailingNewline: format.hasTrailingNewline),
            theirs: joinLines(theirsLines, lineEnding: format.lineEnding, trailingNewline: format.hasTrailingNewline)
        )
    }
}
