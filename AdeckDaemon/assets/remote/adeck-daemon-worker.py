#!/usr/bin/env python3
"""AdeckDaemon Worker CLI (stdlib-only, local + SSH reverse-UDS).

Gives any supervised CLI worker (local or remote over SSH) a strict,
CLI-agnostic contract to report explicit completion (`done`), progress notes
(`note`), liveness (`heartbeat`), or blocking decision questions (`ask`).
"""

import argparse
import json
import os
import pathlib
import socket
import sys

VERSION = "0.4.0"


def _load_turn_context():
    ctx_path = os.environ.get("ADECK_DAEMON_TURN_CONTEXT_FILE", "").strip()
    if not ctx_path:
        return {}
    try:
        data = json.loads(pathlib.Path(ctx_path).read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _resolve_params(ctx):
    socket_path = (
        ctx.get("socket_path")
        or os.environ.get("ADECK_DAEMON_HOOK_SOCKET_PATH")
        or f"/tmp/adeck-daemon-hook-{os.getuid()}.sock"
    )
    dispatch_id = ctx.get("dispatch_id") or os.environ.get("ADECK_DAEMON_DISPATCH_ID", "")
    lease_token = ctx.get("lease_token") or os.environ.get("ADECK_DAEMON_LEASE_TOKEN", "")
    session_id = ctx.get("session_id") or os.environ.get("ADECK_DAEMON_SESSION_ID", "")
    return socket_path, dispatch_id, session_id, lease_token


def _rpc(socket_path, envelope, timeout):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(socket_path)
        wire = (json.dumps(envelope, ensure_ascii=False) + "\n").encode("utf-8")
        sock.sendall(wire)
        sock.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        if not raw:
            return {"ok": False, "error": "empty_response"}
        return json.loads(raw)
    except Exception as exc:
        return {"ok": False, "error": str(exc)}
    finally:
        try:
            sock.close()
        except Exception:
            pass


def main():
    parser = argparse.ArgumentParser(prog="adeck-daemon-worker")
    parser.add_argument("--version", action="store_true", help="Print version")
    sub = parser.add_subparsers(dest="command")

    p_done = sub.add_parser("done", help="Report explicit dispatch completion")
    p_done.add_argument("--outcome", default="succeeded", choices=["succeeded", "failed", "blocked"])
    p_done.add_argument("--summary", required=True)
    p_done.add_argument("--file", dest="files", action="append", default=[])

    p_note = sub.add_parser("note", help="Post a non-blocking progress note")
    p_note.add_argument("--message", required=True)

    sub.add_parser("heartbeat", help="Refresh worker liveness heartbeat")

    p_ask = sub.add_parser("ask", help="Ask a blocking question and wait for an answer")
    p_ask.add_argument("--question", required=True)
    p_ask.add_argument("--option", dest="options", action="append", default=[])
    p_ask.add_argument("--timeout", type=int, default=600)

    args = parser.parse_args()
    if args.version:
        print(VERSION)
        return 0
    if not args.command:
        parser.print_help()
        return 2

    ctx = _load_turn_context()
    socket_path, dispatch_id, session_id, lease_token = _resolve_params(ctx)
    if not dispatch_id or not lease_token:
        sys.stderr.write("error: missing ADECK_DAEMON_DISPATCH_ID or ADECK_DAEMON_LEASE_TOKEN\n")
        return 2

    base = {
        "dispatch_id": dispatch_id,
        "session_id": session_id,
        "lease_token": lease_token,
    }
    timeout = 30
    if args.command == "done":
        envelope = {
            **base,
            "_kind": "worker_done",
            "outcome": args.outcome,
            "summary": args.summary,
            "files_modified": args.files,
        }
    elif args.command == "note":
        envelope = {
            **base,
            "_kind": "worker_note",
            "message": args.message,
        }
    elif args.command == "heartbeat":
        envelope = {
            **base,
            "_kind": "worker_heartbeat",
        }
    elif args.command == "ask":
        timeout = max(10, args.timeout)
        envelope = {
            **base,
            "_kind": "worker_ask",
            "question": args.question,
            "options": args.options,
            "timeout_secs": timeout,
        }
    else:
        return 2

    resp = _rpc(socket_path, envelope, timeout)
    print(json.dumps(resp, ensure_ascii=False))
    return 0 if resp.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
