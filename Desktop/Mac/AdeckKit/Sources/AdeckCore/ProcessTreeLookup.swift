import Foundation
import Darwin

public enum ProcessParentLookupResult: Equatable, Sendable {
    case parent(pid_t)
    case noParent
    case unreadable
}

public enum ProcessHostOwnership: Equatable, Sendable {
    /// An ancestor is this app's own process — a real Adeck surface.
    case hostedByThisApp
    /// Ancestry reached launchd without passing through us — external terminal.
    case external
    /// A hop could not be read before concluding — callers filtering hooks should fail open.
    case unknown
}

public enum ProcessTreeLookup {
    /// Read a process's parent PID via `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID)`.
    ///
    /// Unlike `proc_pidinfo(..., PROC_PIDTBSDINFO)` — which fails with EPERM when a
    /// non-root app inspects a setuid-root `/usr/bin/login` intermediary spawned by
    /// Ghostty/Adeck — `KERN_PROC_PID` succeeds across UID boundaries on macOS.
    public static func parentPIDResult(of pid: pid_t) -> ProcessParentLookupResult {
        guard pid > 0 else { return .unreadable }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard result == 0, size == MemoryLayout<kinfo_proc>.size else {
            return .unreadable
        }
        let ppid = info.kp_eproc.e_ppid
        return ppid > 0 ? .parent(ppid) : .noParent
    }

    public static func parentPID(of pid: pid_t) -> pid_t? {
        if case .parent(let ppid) = parentPIDResult(of: pid) {
            return ppid
        }
        return nil
    }

    /// Walk the process tree upward from `pid` to decide whether it runs inside `selfPid`.
    public static func ownership(
        ofProcess pid: pid_t,
        selfPid: pid_t = getpid(),
        maxHops: Int = 32,
        parentLookup: (pid_t) -> ProcessParentLookupResult = parentPIDResult(of:)
    ) -> ProcessHostOwnership {
        guard pid > 0 else { return .unknown }
        var current = pid
        var visited = Set<pid_t>()

        for _ in 0..<maxHops {
            if current == selfPid { return .hostedByThisApp }
            if current <= 1 { return .external }
            if !visited.insert(current).inserted { return .unknown }

            switch parentLookup(current) {
            case .parent(let ppid):
                current = ppid
            case .noParent:
                return .external
            case .unreadable:
                return .unknown
            }
        }
        return .unknown
    }
}
