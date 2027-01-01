#!/usr/bin/env python3
"""
Generate Markdown and HTML reports from a pipeline run's `results.jsonl`.
"""

from __future__ import annotations

import datetime
import html
import json
import sys
from pathlib import Path
from typing import Any


def load_results(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    rows: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            pass
    return rows


def build_summary(run_dir: Path, rows: list[dict[str, Any]]) -> dict[str, Any]:
    passed = sum(1 for r in rows if r.get("status") == "PASS")
    failed = sum(1 for r in rows if r.get("status") == "FAIL")
    skipped = sum(1 for r in rows if r.get("status") == "SKIP")
    total_sec = round(sum(float(r.get("duration_sec", 0.0)) for r in rows), 2)
    verdict = "FAIL" if failed > 0 else ("PASS" if passed > 0 else "EMPTY")
    return {
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "run_dir": str(run_dir),
        "verdict": verdict,
        "counts": {
            "total": len(rows),
            "passed": passed,
            "failed": failed,
            "skipped": skipped,
        },
        "duration_sec": total_sec,
        "results": rows,
    }


def write_markdown(summary: dict[str, Any], out_path: Path) -> None:
    c = summary["counts"]
    lines = [
        f"# Adeck Automated Test Pipeline Report — {summary['verdict']}",
        "",
        f"- **Generated (UTC)**: `{summary['generated_at']}`",
        f"- **Run Directory**: `{summary['run_dir']}`",
        f"- **Summary**: `{c['passed']} PASS` / `{c['failed']} FAIL` / `{c['skipped']} SKIP` (Total `{c['total']}`, `{summary['duration_sec']}s`)",
        "",
        "| Scenario | Layer | Status | Duration | Details |",
        "| :--- | :---: | :---: | ---: | :--- |",
    ]
    for r in summary["results"]:
        icon = {"PASS": "PASS", "FAIL": "**FAIL**", "SKIP": "SKIP"}.get(r.get("status", ""), r.get("status", ""))
        detail = str(r.get("detail", "")).replace("\n", " ").replace("|", "\\|")
        lines.append(
            f"| `{r.get('id', '')}` | `{r.get('layer', '')}` | {icon} | {float(r.get('duration_sec', 0.0)):.1f}s | {detail} |"
        )

    screenshots = sorted(Path(summary["run_dir"]).rglob("*.png"))
    if screenshots:
        lines.extend(["", "## Captured Screenshots", ""])
        for png in screenshots:
            lines.append(f"- `{png}`")

    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def write_html(summary: dict[str, Any], out_path: Path) -> None:
    c = summary["counts"]
    verdict = summary["verdict"]
    badge_color = "#16a34a" if verdict == "PASS" else ("#dc2626" if verdict == "FAIL" else "#64748b")

    rows_html = []
    for r in summary["results"]:
        st = r.get("status", "")
        st_color = "#16a34a" if st == "PASS" else ("#dc2626" if st == "FAIL" else "#64748b")
        log_file = r.get("log_file", "")
        log_cell = (
            f'<a href="{html.escape(Path(log_file).name)}">{html.escape(Path(log_file).name)}</a>'
            if log_file
            else ""
        )
        rows_html.append(
            "<tr>"
            f"<td><code>{html.escape(str(r.get('id', '')))}</code></td>"
            f"<td><code>{html.escape(str(r.get('layer', '')))}</code></td>"
            f"<td style='color:{st_color};font-weight:600'>{html.escape(st)}</td>"
            f"<td style='text-align:right'>{float(r.get('duration_sec', 0.0)):.1f}s</td>"
            f"<td>{html.escape(str(r.get('detail', '')))}</td>"
            f"<td>{log_cell}</td>"
            "</tr>"
        )

    screenshots = sorted(Path(summary["run_dir"]).rglob("*.png"))
    gallery_html = ""
    if screenshots:
        cards = []
        for png in screenshots:
            rel = png.relative_to(Path(summary["run_dir"]))
            cards.append(
                "<figure style='margin:0;border:1px solid #e2e8f0;border-radius:8px;padding:8px;background:#fff'>"
                f"<img src='{html.escape(str(rel))}' style='max-width:420px;height:auto;display:block;border-radius:4px'/>"
                f"<figcaption style='font-size:12px;color:#475569;margin-top:6px'>{html.escape(str(rel))}</figcaption>"
                "</figure>"
            )
        gallery_html = (
            "<h2>Captured Screenshots</h2>"
            "<div style='display:flex;flex-wrap:wrap;gap:12px'>" + "".join(cards) + "</div>"
        )

    doc = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<title>Adeck Pipeline Report — {html.escape(verdict)}</title>
<style>
  body {{ font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 28px; color: #0f172a; background: #f8fafc; }}
  h1 {{ display: flex; align-items: center; gap: 12px; margin-bottom: 8px; }}
  .badge {{ background: {badge_color}; color: #fff; padding: 4px 12px; border-radius: 999px; font-size: 14px; }}
  .meta {{ color: #475569; font-size: 13px; margin-bottom: 20px; }}
  table {{ border-collapse: collapse; width: 100%; background: #fff; border-radius: 8px; overflow: hidden; box-shadow: 0 1px 2px rgba(0,0,0,0.06); }}
  th, td {{ border-bottom: 1px solid #e2e8f0; padding: 10px 12px; text-align: left; font-size: 13px; vertical-align: top; }}
  th {{ background: #f1f5f9; font-weight: 600; }}
  code {{ background: #f1f5f9; padding: 2px 5px; border-radius: 4px; font-size: 12px; }}
</style>
</head>
<body>
  <h1>Adeck Automated Test Pipeline <span class="badge">{html.escape(verdict)}</span></h1>
  <div class="meta">
    Generated: <code>{html.escape(summary['generated_at'])}</code> ·
    <strong>{c['passed']} PASS</strong> / <strong>{c['failed']} FAIL</strong> / <strong>{c['skipped']} SKIP</strong> ·
    Total {summary['duration_sec']}s
  </div>
  <table>
    <thead>
      <tr><th>Scenario</th><th>Layer</th><th>Status</th><th style="text-align:right">Duration</th><th>Details</th><th>Log</th></tr>
    </thead>
    <tbody>
      {"".join(rows_html)}
    </tbody>
  </table>
  {gallery_html}
</body>
</html>
"""
    out_path.write_text(doc, encoding="utf-8")


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: report.py <run_dir>", file=sys.stderr)
        return 1
    run_dir = Path(sys.argv[1]).resolve()
    rows = load_results(run_dir / "results.jsonl")
    summary = build_summary(run_dir, rows)
    (run_dir / "report.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    write_markdown(summary, run_dir / "report.md")
    write_html(summary, run_dir / "report.html")
    print(f"[report] Verdict={summary['verdict']} ({summary['counts']['passed']}/{summary['counts']['total']} passed)")
    print(f"[report] Markdown : {run_dir / 'report.md'}")
    print(f"[report] HTML     : {run_dir / 'report.html'}")
    return 0 if summary["verdict"] != "FAIL" else 1


if __name__ == "__main__":
    sys.exit(main())
