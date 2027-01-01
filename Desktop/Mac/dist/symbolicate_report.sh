#!/usr/bin/env bash
# Symbolicate stripped Adeck Release hang samples (`sample-*.txt`),
# HangDiagnostics report directories, or macOS `.ips` crash reports using the
# matching Mach-O UUID `Adeck.app.dSYM` (or archived `.dSYM.zip`).
#
# Usage:
#   Desktop/Mac/dist/symbolicate_report.sh <path-to-hang-dir | sample.txt | crash.ips>
#                                          [--dsym <path-to-.dSYM-or-.zip>]
#                                          [--output <path>] [--stdout]
#
# Automatic dSYM discovery order (by Mach-O UUID):
#   1. --dsym <path>
#   2. ${ADECK_DSYM_ARCHIVE_DIR:-~/.local/share/adeck/dsyms}
#   3. <repo>/out/mac/Adeck.app.dSYM(.zip)
#   4. <repo>/Desktop/Mac/build/{ReleaseLocal,Release,Debug}/Adeck.app.dSYM
#   5. macOS Spotlight (`mdfind "com_apple_xcode_dsym_uuids == '<UUID>'"`)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

exec python3 - "$REPO_ROOT" "$@" <<'PY'
import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Dict, List, Optional, Tuple


UUID_HYPHEN_RE = re.compile(
    r"([0-9A-Fa-f]{8})-?([0-9A-Fa-f]{4})-?([0-9A-Fa-f]{4})-?([0-9A-Fa-f]{4})-?([0-9A-Fa-f]{12})"
)


def normalize_uuid(raw: str) -> Optional[str]:
    m = UUID_HYPHEN_RE.search(raw or "")
    if not m:
        return None
    return "-".join(g.upper() for g in m.groups())


def dwarfdump_uuids(path: Path) -> Dict[str, str]:
    """Return {UUID: arch} for a Mach-O binary or .dSYM bundle."""
    try:
        out = subprocess.check_output(
            ["/usr/bin/dwarfdump", "--uuid", str(path)],
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except Exception:
        return {}
    result: Dict[str, str] = {}
    for line in out.splitlines():
        # Format: UUID: XXXXXXXX-... (arm64) /path/to/DWARF/adeck
        m = re.match(r"^UUID:\s+([0-9A-Fa-f-]+)\s+\(([^)]+)\)", line.strip())
        if m:
            u = normalize_uuid(m.group(1))
            if u:
                result[u] = m.group(2).strip()
    return result


def dwarf_binary_inside_dsym(dsym_dir: Path, target_name: str = "adeck") -> Optional[Path]:
    dwarf_dir = dsym_dir / "Contents" / "Resources" / "DWARF"
    if not dwarf_dir.is_dir():
        return None
    exact = dwarf_dir / target_name
    if exact.is_file():
        return exact
    entries = [p for p in dwarf_dir.iterdir() if p.is_file()]
    return entries[0] if entries else None


def find_dsym_for_uuid(
    target_uuid: str,
    repo_root: Path,
    explicit_dsym: Optional[str],
    temp_dirs: List[Path],
    target_name: str = "adeck",
) -> Optional[Tuple[Path, str]]:
    """Locate a DWARF binary matching `target_uuid`. Returns (dwarf_path, arch)."""
    target_uuid = target_uuid.upper()

    def check_candidate(cand: Path) -> Optional[Tuple[Path, str]]:
        if not cand.exists():
            return None
        if cand.is_file() and cand.suffix == ".zip":
            tmp = Path(tempfile.mkdtemp(prefix="adeck-dsym-"))
            temp_dirs.append(tmp)
            proc = subprocess.run(
                ["/usr/bin/ditto", "-x", "-k", str(cand), str(tmp)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if proc.returncode != 0:
                return None
            for dsym in tmp.rglob("*.dSYM"):
                hit = check_candidate(dsym)
                if hit:
                    return hit
            return None
        if cand.is_dir() and cand.suffix == ".dSYM":
            uuids = dwarfdump_uuids(cand)
            if target_uuid in uuids:
                dwarf = dwarf_binary_inside_dsym(cand, target_name)
                if dwarf:
                    return dwarf, uuids[target_uuid]
            return None
        if cand.is_file():
            uuids = dwarfdump_uuids(cand)
            if target_uuid in uuids:
                return cand, uuids[target_uuid]
        return None

    # 1. Explicit --dsym
    if explicit_dsym:
        hit = check_candidate(Path(explicit_dsym).expanduser())
        if hit:
            return hit

    # 2. Local dSYM archive (~/.local/share/adeck/dsyms or ADECK_DSYM_ARCHIVE_DIR)
    archive_dir = Path(
        os.environ.get("ADECK_DSYM_ARCHIVE_DIR") or (Path.home() / ".local" / "share" / "adeck" / "dsyms")
    ).expanduser()
    if archive_dir.is_dir():
        # Fast path: filename contains UUID
        fast_matches = sorted(
            [p for p in archive_dir.iterdir() if target_uuid.lower() in p.name.lower()],
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        for cand in fast_matches:
            hit = check_candidate(cand)
            if hit:
                return hit
        # Fallback: inspect remaining archives/bundles in archive_dir
        for cand in sorted(archive_dir.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
            if cand in fast_matches:
                continue
            if cand.suffix in (".zip", ".dSYM"):
                hit = check_candidate(cand)
                if hit:
                    return hit

    # 3. Repo build directories and out/mac
    repo_candidates = [
        repo_root / "out" / "mac" / "Adeck.app.dSYM",
        repo_root / "out" / "mac" / "Adeck.app.dSYM.zip",
        repo_root / "Desktop" / "Mac" / "build" / "ReleaseLocal" / "Adeck.app.dSYM",
        repo_root / "Desktop" / "Mac" / "build" / "Release" / "Adeck.app.dSYM",
        repo_root / "Desktop" / "Mac" / "build" / "Debug" / "Adeck.app.dSYM",
    ]
    for cand in repo_candidates:
        hit = check_candidate(cand)
        if hit:
            return hit

    # 4. Spotlight search by Xcode dSYM UUID metadata
    try:
        spotlight = subprocess.check_output(
            ["/usr/bin/mdfind", f"com_apple_xcode_dsym_uuids == '{target_uuid}'"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        for line in spotlight.splitlines():
            p = Path(line.strip())
            hit = check_candidate(p)
            if hit:
                return hit
    except Exception:
        pass

    return None


def batch_atos(dwarf: Path, arch: str, load_addr: str, addrs: List[str]) -> Dict[str, str]:
    if not addrs:
        return {}
    unique_addrs = list(dict.fromkeys(addrs))
    mapping: Dict[str, str] = {}
    # Chunk in batches of 500 addresses to avoid argv limits.
    chunk_size = 500
    for i in range(0, len(unique_addrs), chunk_size):
        batch = unique_addrs[i : i + chunk_size]
        cmd = ["/usr/bin/atos", "-o", str(dwarf), "-arch", arch, "-l", load_addr, *batch]
        out = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)
        lines = out.splitlines()
        for addr, sym in zip(batch, lines):
            mapping[addr] = sym.strip()
    return mapping


def parse_sample_binary_image(text: str, image_name: str = "adeck") -> Optional[Tuple[str, str, str]]:
    """Extract (load_addr, arch, uuid) for `image_name` from `Binary Images:` in a sample file."""
    in_images = False
    # Example line:
    #        0x102874000 -        0x10557bfff +dev.adeck.mac (0.2.6 - 660) <UUID> /Applications/Adeck.app/Contents/MacOS/adeck
    img_re = re.compile(
        r"^\s*(0x[0-9a-fA-F]+)\s+-\s+0x[0-9a-fA-F]+\s+.*?<([0-9A-Fa-f-]+)>\s+(.*)$"
    )
    arch = "arm64"
    arch_match = re.search(r"^Code Type:\s+([A-Za-z0-9_-]+)", text, re.M)
    if arch_match:
        ct = arch_match.group(1).upper()
        if "X86" in ct:
            arch = "x86_64"
        elif "ARM" in ct:
            arch = "arm64"

    for line in text.splitlines():
        if line.startswith("Binary Images:"):
            in_images = True
            continue
        if not in_images:
            continue
        m = img_re.match(line)
        if not m:
            continue
        load_addr, raw_uuid, path_str = m.groups()
        if path_str.strip().endswith("/" + image_name) or path_str.strip() == image_name:
            u = normalize_uuid(raw_uuid)
            if u:
                return load_addr, arch, u
    return None


def symbolicate_sample_text(
    text: str,
    repo_root: Path,
    explicit_dsym: Optional[str],
    temp_dirs: List[Path],
    fallback_uuid: Optional[str] = None,
) -> Tuple[str, int, str]:
    image = parse_sample_binary_image(text, "adeck")
    load_addr: Optional[str] = None
    arch = "arm64"
    uuid = fallback_uuid

    if image:
        load_addr, arch, uuid = image
    else:
        # Fallback: find load address inline from frames if Binary Images was truncated.
        m_load = re.search(r"\(in adeck\)\s+load address\s+(0x[0-9a-fA-F]+)", text)
        if m_load:
            load_addr = m_load.group(1)

    if not uuid or not load_addr:
        raise RuntimeError(
            "Could not extract adeck Mach-O UUID and load address from sample report."
        )

    found = find_dsym_for_uuid(uuid, repo_root, explicit_dsym, temp_dirs, "adeck")
    if not found:
        raise RuntimeError(
            f"No matching Adeck.app.dSYM found for UUID {uuid}.\n"
            f"Pass --dsym <path-to-Adeck.app.dSYM-or-zip> or ensure the build's dSYM is in "
            f"${{ADECK_DSYM_ARCHIVE_DIR:-~/.local/share/adeck/dsyms}}."
        )
    dwarf, dsym_arch = found
    arch = dsym_arch or arch

    # Match stripped frames belonging to `adeck`:
    # e.g. "    +   100 ???  (in adeck)  load address 0x100000000 + 0x12345  [0x100012345]"
    # or   "    +   100 ???  (in adeck)  [0x100012345]"
    frame_re = re.compile(
        r"^(\s*[+!:| ]*\d+\s+)\?\?\?\s+\(in adeck\)(?:\s+load address\s+0x[0-9a-fA-F]+\s*\+\s*0x[0-9a-fA-F]+)?\s+\[(0x[0-9a-fA-F]+)\](.*)$"
    )
    # Also resolve frames that have only symbol + offset without line numbers if desired;
    # focus on stripped `???` frames first, plus bare hex `0x... (in adeck)` frames.
    alt_frame_re = re.compile(
        r"^(\s*[+!:| ]*\d+\s+)0x[0-9a-fA-F]+\s+\(in adeck\)\s+\[(0x[0-9a-fA-F]+)\](.*)$"
    )

    lines = text.splitlines()
    addrs: List[str] = []
    for line in lines:
        m = frame_re.match(line) or alt_frame_re.match(line)
        if m:
            addrs.append(m.group(2))

    resolved = batch_atos(dwarf, arch, load_addr, addrs)
    replaced = 0
    out_lines: List[str] = []
    for line in lines:
        m = frame_re.match(line) or alt_frame_re.match(line)
        if m:
            prefix, addr, suffix = m.groups()
            sym = resolved.get(addr)
            if sym and not sym.startswith("0x"):
                out_lines.append(f"{prefix}{sym}  [{addr}]{suffix}")
                replaced += 1
                continue
        out_lines.append(line)

    info = f"UUID={uuid} arch={arch} dSYM={dwarf} resolved={replaced} frames"
    return "\n".join(out_lines) + "\n", replaced, info


def symbolicate_ips_file(
    ips_path: Path,
    repo_root: Path,
    explicit_dsym: Optional[str],
    temp_dirs: List[Path],
) -> Tuple[str, str]:
    raw = ips_path.read_text(encoding="utf-8", errors="replace")
    # macOS .ips v2 consists of a 1-line JSON header followed by a JSON payload.
    first_nl = raw.find("\n")
    if first_nl == -1:
        raise RuntimeError("Invalid .ips file (missing JSON body)")
    header = json.loads(raw[:first_nl])
    body = json.loads(raw[first_nl + 1 :])

    used_images = body.get("usedImages", [])
    adeck_idx = None
    adeck_img = None
    for idx, img in enumerate(used_images):
        name = (img.get("name") or "").lower()
        path = (img.get("path") or "").lower()
        if name == "adeck" or path.endswith("/adeck"):
            adeck_idx = idx
            adeck_img = img
            break

    if adeck_idx is None or adeck_img is None:
        raise RuntimeError("Could not find 'adeck' image in .ips usedImages")

    uuid = normalize_uuid(adeck_img.get("uuid", ""))
    base = adeck_img.get("base")
    arch = adeck_img.get("arch") or "arm64"
    if not uuid or base is None:
        raise RuntimeError("adeck image entry in .ips is missing uuid or base address")

    found = find_dsym_for_uuid(uuid, repo_root, explicit_dsym, temp_dirs, "adeck")
    if not found:
        raise RuntimeError(
            f"No matching Adeck.app.dSYM found for UUID {uuid}.\n"
            f"Pass --dsym <path-to-Adeck.app.dSYM-or-zip>."
        )
    dwarf, dsym_arch = found
    arch = dsym_arch or arch
    load_addr = hex(int(base))

    # Collect all frame addresses belonging to adeck.
    addrs: List[str] = []
    threads = body.get("threads", [])
    for thr in threads:
        for fr in thr.get("frames", []):
            if fr.get("imageIndex") == adeck_idx and "imageOffset" in fr:
                addrs.append(hex(int(base) + int(fr["imageOffset"])))
    for fr in body.get("lastExceptionBacktrace", []) or []:
        if fr.get("imageIndex") == adeck_idx and "imageOffset" in fr:
            addrs.append(hex(int(base) + int(fr["imageOffset"])))

    resolved = batch_atos(dwarf, arch, load_addr, addrs)

    out: List[str] = []
    out.append(f"Process:     {header.get('app_name', body.get('procName', 'Adeck'))}")
    out.append(
        f"Version:     {header.get('app_version', '?')} (Build {header.get('build_version', '?')})"
    )
    out.append(f"Date/Time:   {header.get('timestamp', body.get('captureTime', '?'))}")
    out.append(f"UUID:        {uuid} ({arch})")
    out.append(f"dSYM:        {dwarf}")
    exc = body.get("exception", {})
    if exc:
        out.append(f"Exception:   {exc.get('type', '?')} / {exc.get('signal', '?')} ({exc.get('subtype', '')})")
    term = body.get("termination", {})
    if term:
        out.append(f"Termination: {term.get('namespace', '')} {term.get('indicator', '')} {term.get('byProc', '')}")
    faulting = body.get("faultingThread")
    out.append(f"Crashed Thread: {faulting}")
    out.append("")

    def format_frame(i: int, fr: dict) -> str:
        img_i = fr.get("imageIndex")
        img_name = (
            used_images[img_i].get("name", f"img#{img_i}")
            if isinstance(img_i, int) and 0 <= img_i < len(used_images)
            else "?"
        )
        offset = fr.get("imageOffset", 0)
        if img_i == adeck_idx:
            addr = hex(int(base) + int(offset))
            sym = resolved.get(addr) or f"0x{offset:x}"
            return f"  {i:<3d} {img_name:<24s} {addr}  {sym}"
        sym = fr.get("symbol")
        loc = fr.get("symbolLocation")
        if sym:
            tail = f"{sym} + {loc}" if loc is not None else sym
        else:
            tail = f"0x{offset:x}"
        return f"  {i:<3d} {img_name:<24s} {tail}"

    if body.get("lastExceptionBacktrace"):
        out.append("Last Exception Backtrace:")
        for i, fr in enumerate(body["lastExceptionBacktrace"]):
            out.append(format_frame(i, fr))
        out.append("")

    # Put crashing thread first for fast triage.
    ordered_threads = list(enumerate(threads))
    if isinstance(faulting, int) and 0 <= faulting < len(ordered_threads):
        ordered_threads = [ordered_threads[faulting]] + [
            t for t in ordered_threads if t[0] != faulting
        ]

    for idx, thr in ordered_threads:
        crashed_tag = " CRASHED" if idx == faulting or thr.get("triggered") else ""
        tname = thr.get("name") or thr.get("queue") or ""
        label = f"Thread {idx}{crashed_tag}" + (f" ({tname})" if tname else "")
        out.append(label + ":")
        for i, fr in enumerate(thr.get("frames", [])):
            out.append(format_frame(i, fr))
        out.append("")

    info = f"UUID={uuid} arch={arch} dSYM={dwarf} resolved={len(resolved)} unique adeck frames"
    return "\n".join(out), info


def read_hang_metadata(meta_path: Path) -> Dict[str, str]:
    info: Dict[str, str] = {}
    if not meta_path.is_file():
        return info
    for line in meta_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line and not line.startswith("UUID:"):
            k, v = line.split("=", 1)
            info[k.strip()] = v.strip()
        elif line.startswith("UUID:"):
            u = normalize_uuid(line)
            if u:
                info["uuid"] = u
    return info


def main() -> int:
    repo_root = Path(sys.argv[1])
    parser = argparse.ArgumentParser(
        prog="symbolicate_report.sh",
        description="Symbolicate Adeck Release hang samples, HangDiagnostics folders, or .ips crash logs.",
    )
    parser.add_argument("target", help="HangDiagnostics directory, sample-*.txt, or *.ips file")
    parser.add_argument("--dsym", help="Explicit path to Adeck.app.dSYM or Adeck.app.dSYM.zip")
    parser.add_argument("--output", "-o", help="Write symbolicated output to this path (single file mode)")
    parser.add_argument("--stdout", action="store_true", help="Print symbolicated output to stdout")
    args = parser.parse_args(sys.argv[2:])

    target = Path(args.target).expanduser().resolve()
    if not target.exists():
        print(f"error: target not found: {target}", file=sys.stderr)
        return 1

    temp_dirs: List[Path] = []
    try:
        if target.is_dir():
            meta = read_hang_metadata(target / "metadata.txt")
            if meta:
                print(
                    f"Hang report: version={meta.get('version', '?')} build={meta.get('build', '?')} "
                    f"commit={meta.get('commit', '?')} uuid={meta.get('uuid', '?')}",
                    file=sys.stderr,
                )
            samples = sorted(
                p for p in target.glob("sample-*.txt")
                if not p.name.endswith(".symbolicated.txt") and not p.name.endswith("-command.txt")
            )
            if not samples:
                print(f"error: no sample-*.txt files found in {target}", file=sys.stderr)
                return 1
            for sample in samples:
                text = sample.read_text(encoding="utf-8", errors="replace")
                sym_text, replaced, info = symbolicate_sample_text(
                    text, repo_root, args.dsym, temp_dirs, fallback_uuid=meta.get("uuid")
                )
                if args.stdout:
                    print(f"===== {sample.name} ({info}) =====")
                    print(sym_text)
                else:
                    dest = sample.with_suffix(".symbolicated.txt")
                    dest.write_text(sym_text, encoding="utf-8")
                    print(f"wrote {dest} ({info})", file=sys.stderr)
            return 0

        if target.suffix == ".ips":
            sym_text, info = symbolicate_ips_file(target, repo_root, args.dsym, temp_dirs)
            if args.stdout or not args.output:
                if args.output:
                    Path(args.output).write_text(sym_text, encoding="utf-8")
                    print(f"wrote {args.output} ({info})", file=sys.stderr)
                elif args.stdout:
                    print(sym_text)
                else:
                    dest = target.with_suffix(".symbolicated.txt")
                    dest.write_text(sym_text, encoding="utf-8")
                    print(f"wrote {dest} ({info})", file=sys.stderr)
            else:
                Path(args.output).write_text(sym_text, encoding="utf-8")
                print(f"wrote {args.output} ({info})", file=sys.stderr)
            return 0

        # Standalone sample text file
        text = target.read_text(encoding="utf-8", errors="replace")
        sym_text, replaced, info = symbolicate_sample_text(
            text, repo_root, args.dsym, temp_dirs
        )
        if args.output:
            Path(args.output).write_text(sym_text, encoding="utf-8")
            print(f"wrote {args.output} ({info})", file=sys.stderr)
        elif args.stdout:
            print(sym_text)
        else:
            dest = target.with_suffix(".symbolicated.txt")
            dest.write_text(sym_text, encoding="utf-8")
            print(f"wrote {dest} ({info})", file=sys.stderr)
        return 0
    except RuntimeError as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
    finally:
        for td in temp_dirs:
            shutil.rmtree(td, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
PY
