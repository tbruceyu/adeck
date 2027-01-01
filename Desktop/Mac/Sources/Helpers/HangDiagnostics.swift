#if os(macOS)
import AdeckCore
import AppKit
import Foundation
import OSLog

/// Captures actionable diagnostics when Adeck's main thread stops servicing
/// its run loop. The watchdog intentionally runs out of process: an in-process
/// watchdog cannot collect evidence while the whole app is being force-quit.
@MainActor
final class HangDiagnostics {
    static let shared = HangDiagnostics()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "hang-diagnostics")

    private static let heartbeatInterval: TimeInterval = 1

    private var watchdog: Process?
    private var heartbeatTimer: DispatchSourceTimer?
    private var heartbeatWriter: FileHandle?

    static func reportRootURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL {
        let appLogsDir = (bundleIdentifier?.lowercased().hasSuffix(".debug") == true)
            ? "Adeck Debug"
            : "Adeck"
        return homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(appLogsDir, isDirectory: true)
            .appendingPathComponent("Hangs", isDirectory: true)
    }

    func start() {
        stop()

        let process = Process()
        let heartbeat = Pipe()
        let bundle = Bundle.main
        let executableURL = bundle.executableURL
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let isDebugBundle = bundle.bundleIdentifier?.lowercased().hasSuffix(".debug") == true
        let crashSubdir = isDebugBundle ? "ghostty-debug/crash" : "ghostty/crash"
        let sentrySubdir = isDebugBundle ? "ghostty-debug/sentry" : "ghostty/sentry"
        let stateHome = environment["XDG_STATE_HOME"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
        } ?? home.appendingPathComponent(".local/state")
        let sentryCache = environment["XDG_CACHE_HOME"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0).appendingPathComponent(sentrySubdir) : nil
        } ?? home.appendingPathComponent("Library/Caches/\(bundle.bundleIdentifier ?? "dev.adeck.mac")/sentry")

        guard let executableURL else {
            Self.logger.error("hang watchdog unavailable: missing executable URL")
            return
        }

        let buildInfo = AppBuildInfo(bundle: bundle)
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            "-c", Self.watchdogScript,
            "adeck-hang-watchdog",
            String(ProcessInfo.processInfo.processIdentifier),
            Self.reportRootURL().path,
            executableURL.path,
            buildInfo.shortVersion ?? "unknown",
            buildInfo.build ?? "unknown",
            stateHome.appendingPathComponent(crashSubdir).path,
            sentryCache.path,
            buildInfo.commit ?? "unknown",
        ]
        process.standardInput = heartbeat
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            Self.logger.error(
                "failed to start hang watchdog: \(error.localizedDescription, privacy: .public)")
            return
        }

        watchdog = process
        heartbeatWriter = heartbeat.fileHandleForWriting
        sendHeartbeat()

        // A strict dispatch timer on the main queue: unlike a run-loop Timer
        // it is exempt from App Nap timer coalescing, which delayed background
        // heartbeats past the 4 s threshold and produced false hang reports
        // while the app was inactive. It still only fires when the main
        // thread is free, which is exactly what the watchdog measures.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(
            deadline: .now() + Self.heartbeatInterval,
            repeating: Self.heartbeatInterval,
            leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.sendHeartbeat()
            }
        }
        timer.resume()
        heartbeatTimer = timer

        Self.logger.info(
            "hang watchdog started pid=\(process.processIdentifier, privacy: .public) reports=\(Self.reportRootURL().path, privacy: .public)")
    }

    func stop() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil

        if let heartbeatWriter {
            try? heartbeatWriter.write(contentsOf: Data("shutdown\n".utf8))
            try? heartbeatWriter.close()
        }
        heartbeatWriter = nil

        // The shutdown heartbeat lets the child distinguish a clean quit from
        // the pipe disappearing because this process crashed or was killed.
        watchdog = nil
    }

    /// Tell the watchdog that an upcoming termination is expected, so that if
    /// the process disappears *without* the clean `shutdown` heartbeat (e.g. the
    /// OS force-kills us mid-shutdown before `applicationWillTerminate` finishes,
    /// or Sparkle swaps the bundle), the exit is classified as `expected-exit`
    /// with this reason instead of `unexpected-exit`.
    ///
    /// The marker is cleared automatically if a normal heartbeat follows (i.e.
    /// the termination was aborted), so a later true SIGKILL is still flagged.
    func noteExpectedTermination(_ reason: String) {
        guard let heartbeatWriter else { return }
        // Collapse to a single line/token so the watchdog's line-oriented reader
        // sees exactly one record.
        let clean = reason
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try? heartbeatWriter.write(contentsOf: Data("expected-exit reason=\(clean)\n".utf8))
    }

    private func sendHeartbeat() {
        guard let heartbeatWriter else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let visibleWindows = NSApp.windows.filter { $0.isVisible || $0.isMiniaturized }.count
        let state = "uptime=\(String(format: "%.3f", uptime)) "
            + "active=\(NSApp.isActive ? 1 : 0) "
            + "windows=\(NSApp.windows.count) "
            + "visible_windows=\(visibleWindows) "
            + "terminals=\(TerminalController.all.count) "
            + "footprint_mb=\(Self.physFootprintMB())\n"
        do {
            try heartbeatWriter.write(contentsOf: Data(state.utf8))
        } catch {
            Self.logger.error(
                "hang watchdog heartbeat failed: \(error.localizedDescription, privacy: .public)")
            stop()
        }
    }

    /// This process's physical memory footprint in MB — the same figure macOS
    /// reports as "Physical footprint" and the number jetsam weighs. Returns -1
    /// if the kernel query fails. Recording it in every heartbeat means the
    /// last-heartbeat line captures how much memory Adeck held right before it
    /// died, which is decisive when diagnosing a memory-pressure kill.
    static func physFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// The child waits for heartbeats on stdin. Four seconds without one is
    /// treated as a main-thread stall. It creates the report before running
    /// slower tools so even a force-quit during collection leaves evidence.
    /// Require a target-PID termination record. Ordinary jetsam bookkeeping and
    /// another process's resource report are not evidence that Adeck was killed.
    static let exitReasonScript = #"""
    classify_exit() {
        local log_file="$1"
        local pid="$2"
        local target_lines
        target_lines=$(/usr/bin/grep -Ei "(pid[ =:]+|process[ =:]+|\\[|:)$pid([^0-9]|$)" "$log_file" \
            | /usr/bin/grep -Evi 'Ignoring jetsam|not memory-managed')
        if printf '%s\n' "$target_lines" | /usr/bin/grep -qiE 'exceeded the memory high watermark|ReportMemoryException'; then
            echo "memory high-watermark termination reported for target pid (see system-log.txt)"
        elif printf '%s\n' "$target_lines" | /usr/bin/grep -Ei 'kernel\[.*(memorystatus|jetsam|lowswap)' \
                | /usr/bin/grep -qiE '(^|[^a-z])(killing|killed)([^a-z]|$)'; then
            echo "memory-pressure kill reported for target pid (see system-log.txt)"
        elif printf '%s\n' "$target_lines" | /usr/bin/grep -qE 'EXC_BAD_ACCESS|SIGSEGV|SIGABRT|SIGBUS|SIGILL|SIGTRAP'; then
            echo "native crash reported for target pid (see system-log.txt and native crash reports)"
        elif printf '%s\n' "$target_lines" | /usr/bin/grep -qiE 'SIGKILL|exited due to signal 9([^0-9]|$)'; then
            echo "SIGKILL reported for target pid; sender and cause unconfirmed (see system-log.txt)"
        else
            echo "unconfirmed (no clean shutdown; inspect native crash reports and system-log.txt)"
        fi
    }
    """#

    private static let watchdogScript = exitReasonScript + "\n" + #"""
    target_pid="$1"
    report_root="$2"
    executable="$3"
    app_version="$4"
    app_build="$5"
    native_crash_root="$6"
    sentry_cache="$7"
    app_commit="${8:-unknown}"
    reported=0
    last_heartbeat="none"
    expected_reason=""
    # Wall-clock time of the last heartbeat, from bash's $SECONDS so the
    # 1 Hz loop never forks. Used to ignore timeouts caused by system sleep.
    start_epoch=$(/bin/date +%s)
    last_heartbeat_epoch=$start_epoch
    umask 077
    /bin/mkdir -p "$report_root" || exit 1
    watchdog_log="$report_root/watchdog.log"
    printf '%s pid=%s event=started version=%s build=%s commit=%s\n' \
        "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$app_version" "$app_build" "$app_commit" \
        >> "$watchdog_log"

    while true; do
        if ! /bin/kill -0 "$target_pid" 2>/dev/null; then
            if [ -n "$expected_reason" ]; then
                # The app announced an expected termination (update install,
                # system shutdown/restart/logout) but the OS killed it before
                # the clean shutdown heartbeat. Not a fault.
                printf '%s pid=%s event=expected-exit reason=%s last_heartbeat=%s\n' \
                    "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$expected_reason" "$last_heartbeat" \
                    >> "$watchdog_log"
                exit 0
            fi
            if [ "$reported" -eq 0 ]; then
                timestamp=$(/bin/date '+%Y%m%d-%H%M%S')
                report_dir="$report_root/$timestamp-pid-$target_pid-unexpected-exit"
                /bin/mkdir -p "$report_dir" || exit 1
                # Persist identity before running slower diagnostic tools.
                {
                    echo "status=unexpected-exit"
                    echo "captured_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')"
                    echo "pid=$target_pid"
                    echo "version=$app_version"
                    echo "build=$app_build"
                    echo "commit=$app_commit"
                    echo "executable=$executable"
                    echo "last_heartbeat=$last_heartbeat"
                    echo "native_crash_root=$native_crash_root"
                    echo "sentry_cache=$sentry_cache"
                    /usr/bin/dwarfdump --uuid "$executable" 2>&1
                } > "$report_dir/metadata.txt"

                # Snapshot system memory pressure at the moment of death: this
                # is the evidence that tells a jetsam/low-memory kill apart from
                # a manual Force Quit. Cheap, so gather it before anything else.
                {
                    /usr/bin/vm_stat
                    echo "---"
                    /usr/sbin/sysctl vm.swapusage vm.page_free_count hw.memsize kern.memorystatus_level 2>&1
                    echo "---"
                    /usr/bin/memory_pressure 2>&1 | /usr/bin/head -n 20
                } > "$report_dir/system-memory.txt" 2>&1

                # These lists provide context, not proof of the exit cause.
                # Native envelopes may only be exported on the next launch.
                {
                    /bin/ls -lt /Library/Logs/DiagnosticReports 2>/dev/null | /usr/bin/head -n 20
                    echo "--- user ---"
                    /bin/ls -lt "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null | /usr/bin/head -n 20
                    echo "--- native crashes ---"
                    /bin/ls -lt "$native_crash_root" 2>/dev/null | /usr/bin/head -n 20
                    echo "--- sentry crash marker (correlate timestamp and pid) ---"
                    /bin/cat "$sentry_cache/last_crash" 2>/dev/null
                } > "$report_dir/recent-diagnostics.txt" 2>&1

                # Unfiltered recent system log lines mentioning memory pressure,
                # jetsam, RunningBoard terminations, or our own name. This is
                # where a jetsam kill or a RunningBoard/parent SIGKILL shows up;
                # the pid-scoped query below stops the instant the pid is gone.
                /usr/bin/log show --last 3m --style compact \
                    --predicate 'eventMessage CONTAINS[c] "jetsam" OR eventMessage CONTAINS[c] "memorystatus" OR eventMessage CONTAINS[c] "lowswap" OR eventMessage CONTAINS[c] "memory pressure" OR eventMessage CONTAINS[c] "adeck" OR processID == '"$target_pid"'' \
                    > "$report_dir/system-log.txt" 2>&1

                reason=$(classify_exit "$report_dir/system-log.txt" "$target_pid")
                echo "reason=$reason" >> "$report_dir/metadata.txt"
                /usr/bin/log show --last 5m --style compact \
                    --predicate "processIdentifier == $target_pid" \
                    > "$report_dir/unified.log" 2>&1
                printf '%s pid=%s event=unexpected-exit report=%s last_heartbeat=%s reason=%s\n' \
                    "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$report_dir" "$last_heartbeat" "$reason" \
                    >> "$watchdog_log"
            else
                printf '%s pid=%s event=parent-exited\n' \
                    "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" >> "$watchdog_log"
            fi
            exit 0
        fi

        IFS= read -r -t 4 heartbeat
        read_status=$?

        if [ "$read_status" -eq 0 ]; then
            if [ "$heartbeat" = "shutdown" ]; then
                printf '%s pid=%s event=stopped\n' \
                    "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" >> "$watchdog_log"
                exit 0
            fi
            case "$heartbeat" in
                "expected-exit reason="*)
                    # Remember why an upcoming termination is expected. Do not
                    # treat this as a live heartbeat.
                    expected_reason="${heartbeat#expected-exit reason=}"
                    printf '%s pid=%s event=expected-termination reason=%s\n' \
                        "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$expected_reason" \
                        >> "$watchdog_log"
                    continue
                    ;;
            esac
            # A real heartbeat means the app is alive and responsive again, so
            # any earlier expected-termination marker is stale (the quit was
            # aborted) and must not mask a later true kill.
            expected_reason=""
            last_heartbeat="$heartbeat"
            last_heartbeat_epoch=$((start_epoch + SECONDS))
            reported=0
            continue
        fi

        if ! /bin/kill -0 "$target_pid" 2>/dev/null; then
            continue
        fi

        # A missed heartbeat that spans a system sleep (including DarkWake
        # maintenance wakes) is not a hang: the whole machine was paused.
        # Earlier reports were dominated by these, sampled 15-30 minutes late.
        wake_epoch=$(/usr/sbin/sysctl -n kern.waketime 2>/dev/null \
            | /usr/bin/sed -n 's/^{ sec = \([0-9]*\),.*/\1/p')
        if [ -n "$wake_epoch" ] && [ "$wake_epoch" -ge "$((last_heartbeat_epoch - 1))" ]; then
            if [ "$reported" -eq 0 ]; then
                printf '%s pid=%s event=sleep-wake-gap last_heartbeat=%s\n' \
                    "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$last_heartbeat" \
                    >> "$watchdog_log"
            fi
            last_heartbeat_epoch=$((start_epoch + SECONDS))
            continue
        fi

        if [ "$reported" -eq 1 ]; then
            /bin/sleep 1
            continue
        fi
        reported=1

        timestamp=$(/bin/date '+%Y%m%d-%H%M%S')
        report_dir="$report_root/$timestamp-pid-$target_pid"
        /bin/mkdir -p "$report_dir" || continue
        printf '%s pid=%s event=hang-detected report=%s last_heartbeat=%s\n' \
            "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$report_dir" "$last_heartbeat" \
            >> "$watchdog_log"

        {
            echo "status=collecting"
            echo "reason=main thread heartbeat missing for at least 4 seconds"
            echo "captured_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')"
            echo "pid=$target_pid"
            echo "version=$app_version"
            echo "build=$app_build"
            echo "commit=$app_commit"
            echo "executable=$executable"
            echo "last_heartbeat=$last_heartbeat"
            /usr/bin/uname -a
            /usr/bin/sw_vers
            /usr/bin/stat -f 'binary_mtime=%Sm' -t '%Y-%m-%dT%H:%M:%S%z' "$executable"
            /usr/bin/file "$executable"
            /usr/bin/codesign -dvv "$executable" 2>&1
            /usr/bin/dwarfdump --uuid "$executable" 2>&1
        } > "$report_dir/metadata.txt" 2>&1

        /bin/ps -axo pid,ppid,pgid,tpgid,tty,state,%cpu,%mem,etime,comm \
            > "$report_dir/processes.txt" 2>&1
        /usr/bin/top -l 1 -pid "$target_pid" -stats pid,command,cpu,mem,threads,state,time \
            > "$report_dir/top.txt" 2>&1

        /usr/bin/sample "$target_pid" 2 2 -mayDie -file "$report_dir/sample-1.txt" \
            > "$report_dir/sample-1-command.txt" 2>&1

        if /bin/kill -0 "$target_pid" 2>/dev/null; then
            /bin/sleep 1
            /usr/bin/sample "$target_pid" 3 5 -mayDie -file "$report_dir/sample-2.txt" \
                > "$report_dir/sample-2-command.txt" 2>&1
        fi

        if /bin/kill -0 "$target_pid" 2>/dev/null; then
            /bin/sleep 1
            /usr/bin/sample "$target_pid" 5 10 -mayDie -file "$report_dir/sample-3.txt" \
                > "$report_dir/sample-3-command.txt" 2>&1
            /usr/bin/vmmap -summary "$target_pid" > "$report_dir/vmmap.txt" 2>&1
        fi

        /usr/bin/log show --last 5m --style compact \
            --predicate "processIdentifier == $target_pid" \
            > "$report_dir/unified.log" 2>&1

        {
            echo "status=complete"
            echo "completed_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')"
        } > "$report_dir/status.txt"
        printf '%s pid=%s event=report-complete report=%s\n' \
            "$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" "$target_pid" "$report_dir" \
            >> "$watchdog_log"
    done
    """#
}
#endif
