#!/usr/bin/env python3
"""Generate dynamic GitHub Release notes, title, and ios-update.json metadata from git history."""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import subprocess
from pathlib import Path


def run_git(*args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    if result.returncode != 0:
        return ""
    return result.stdout.strip()


def find_previous_tag(current_tag: str) -> str | None:
    raw = run_git("tag", "--merged", "HEAD", "--sort=-creatordate", "--list", "v*")
    for line in raw.splitlines():
        tag = line.strip()
        if not tag or tag == current_tag:
            continue
        if re.fullmatch(r"v\d+\.\d+\.\d+(-b\d+)?", tag):
            return tag
    return None


def read_plist_version(ref: str) -> str | None:
    result = subprocess.run(
        ["git", "show", f"{ref}:App/Info.plist"],
        capture_output=True,
        check=False,
    )
    if result.returncode != 0 or not result.stdout:
        return None
    try:
        data = plistlib.loads(result.stdout)
        return str(data.get("CFBundleShortVersionString") or "").strip() or None
    except Exception:
        return None


def parse_commits(raw: str) -> list[tuple[str, str]]:
    items: list[tuple[str, str]] = []
    for line in raw.splitlines():
        if "\t" not in line:
            continue
        sha, subject = line.split("\t", 1)
        sha = sha.strip()
        subject = subject.strip()
        if sha and subject:
            items.append((sha, subject))
    return items


def upstream_priority(subject: str) -> int:
    lower = subject.lower()
    if lower.startswith(("feat", "fix", "perf")):
        return 0
    if any(word in subject for word in ("修复", "新增", "改善", "优化", "恢复", "支持", "加入")):
        return 1
    if lower.startswith(("chore", "docs", "test", "build", "ci")):
        return 3
    if any(word in subject for word in ("赞赏名单", "准备", "更新记录", "文案")):
        return 4
    return 2


def select_upstream_highlights(commits: list[tuple[str, str]], limit: int = 12) -> list[tuple[str, str]]:
    seen_subjects: set[str] = set()
    filtered: list[tuple[int, int, str, str]] = []
    for index, (sha, subject) in enumerate(commits):
        if subject.startswith("Merge pull request ") or subject.startswith("Merge "):
            continue
        if "赞赏名单" in subject or "校验基线" in subject:
            continue
        norm = re.sub(r"\s+", " ", subject)
        if norm in seen_subjects:
            continue
        seen_subjects.add(norm)
        filtered.append((upstream_priority(subject), index, sha, subject))
    filtered.sort(key=lambda item: (item[0], item[1]))
    chosen = filtered[:limit]
    chosen.sort(key=lambda item: item[1])
    return [(sha, subject) for _, _, sha, subject in chosen]


def human_label(subject: str) -> str:
    lower = subject.lower()
    if "音量键" in lower or "volume mode" in lower or "volume-mode" in lower:
        return "独立蓝牙音量键模式"
    if "speed-based automatic media volume" in lower or "speed auto-volume" in lower:
        return "随速音量优化"
    if "dynamic changelog" in lower or "release notes" in lower:
        return "动态更新日志"
    if "keep-alive" in lower or "lock-screen" in lower or "audioplaybackintent" in lower:
        return "锁屏后台保活"
    if "congestion" in lower or "enobufs" in lower:
        return "2.4GHz 抗拥塞"
    if "sync-upstream" in lower or "upstream" in lower:
        return "上游同步优化"
    text = re.sub(r"^(feat|fix|perf|chore|docs|build|refactor)(\([^)]+\))?:\s*", "", subject, flags=re.I)
    return text[:22].rstrip(" ,.;:：，。")


def format_size_mb(size_bytes: int) -> str:
    return f"{size_bytes / (1024 * 1024):.2f} MB"


def build_outputs(args: argparse.Namespace) -> tuple[str, str, dict[str, object]]:
    prev_tag = find_previous_tag(args.tag)
    prev_version = read_plist_version(prev_tag) if prev_tag else None
    upstream_bumped = bool(prev_version and prev_version != args.version)

    if prev_tag:
        commit_range = f"{prev_tag}..HEAD"
        local_commits = parse_commits(
            run_git("log", "--first-parent", "--no-merges", "--pretty=format:%h%x09%s", commit_range)
        )
        merge_lines = parse_commits(
            run_git("log", "--first-parent", "--merges", "--pretty=format:%H%x09%s", commit_range)
        )
        shortstat = run_git("diff", "--shortstat", commit_range)
    else:
        local_commits = parse_commits(
            run_git("log", "--first-parent", "--no-merges", "-n", "10", "--pretty=format:%h%x09%s")
        )
        merge_lines = []
        shortstat = ""

    upstream_commits: list[tuple[str, str]] = []
    seen_up_sha: set[str] = set()
    for merge_sha, merge_subject in merge_lines:
        if "upstream" not in merge_subject.lower() and "carwithin" not in merge_subject.lower():
            continue
        raw = run_git("log", "--no-merges", "--pretty=format:%h%x09%s", f"{merge_sha}^1..{merge_sha}^2")
        for sha, subject in parse_commits(raw):
            if sha not in seen_up_sha:
                seen_up_sha.add(sha)
                upstream_commits.append((sha, subject))

    upstream_highlights = select_upstream_highlights(upstream_commits, limit=12)

    title_parts: list[str] = []
    if upstream_bumped:
        title_parts.append(f"同步上游 {args.version}")
    elif upstream_highlights:
        title_parts.append("合入上游修复")

    for _, subject in local_commits:
        label = human_label(subject)
        if label and label not in title_parts:
            title_parts.append(label)
        if len(title_parts) >= 3:
            break

    suffix = " + ".join(title_parts) if title_parts else f"构建 {args.short_sha}"
    title = f"CarWithin Yadea v{args.version} (b{args.build}) · {suffix}"

    summary_bits: list[str] = []
    if prev_tag and prev_version:
        if upstream_bumped:
            summary_bits.append(f"上游基线 **{prev_version} → {args.version}**")
        else:
            summary_bits.append(f"基于上游 **{args.version}**")
    else:
        summary_bits.append(f"基于上游 **{args.version}**")
    if local_commits:
        summary_bits.append(f"含 **{len(local_commits)}** 项本仓库优化提交")
    if upstream_commits:
        summary_bits.append(f"合入 **{len(upstream_commits)}** 个上游提交")
    if shortstat:
        summary_bits.append(f"`{shortstat}`")

    md_lines: list[str] = [
        f"## {title}",
        "",
        " · ".join(summary_bits) + "。",
        "",
    ]

    if local_commits:
        md_lines.append("### 本仓库新增与优化")
        for sha, subject in local_commits[:15]:
            md_lines.append(f"- {subject} (`{sha}`)")
        if len(local_commits) > 15:
            md_lines.append(f"- … 以及另外 {len(local_commits) - 15} 项提交")
        md_lines.append("")

    if upstream_highlights:
        heading = "### 同步上游 CarWithin 更新"
        if upstream_bumped and prev_version:
            heading += f"（{prev_version} → {args.version}）"
        md_lines.append(heading)
        for sha, subject in upstream_highlights:
            md_lines.append(f"- {subject} (`{sha}`)")
        if len(upstream_commits) > len(upstream_highlights):
            md_lines.append(f"- … 共合并 {len(upstream_commits)} 个上游提交")
        md_lines.append("")

    if not local_commits and not upstream_highlights:
        md_lines.append("### 本次变更")
        md_lines.append(f"- 基于提交 `{args.short_sha}` 重新构建并发布（无新增代码差异）。")
        md_lines.append("")

    compare_url = (
        f"https://github.com/{args.repo}/compare/{prev_tag}...{args.tag}" if prev_tag else None
    )
    md_lines.extend(
        [
            "### 构建与安装信息",
            f"- **版本 / 构建号**: `{args.version}` (`{args.build}`)",
            f"- **最低系统**: iOS `{args.min_os}`+",
            f"- **提交**: `{args.short_sha}`",
            f"- **Bundle ID**: `{args.bundle_id}`",
            f"- **安装包**: `{args.ipa_name}` ({format_size_mb(args.ipa_size)})",
            f"- **SHA-256**: `{args.sha256}`",
            f"- **MFi 身份**: {args.mfi_status}",
            f"- **OTA 状态**: {args.ota_status}",
        ]
    )
    if compare_url:
        md_lines.append(f"- **完整对比**: {compare_url}")
    md_lines.extend(
        [
            "",
            "> 未签名 IPA：安装前请使用个人签名工具签名；首次使用 SideStore 弹窗建议选第 2 项（保留灵动岛）或第 3 项（单 App ID）。",
            "",
        ]
    )
    release_md = "\n".join(md_lines)

    ota_lines: list[str] = [f"CarWithin Yadea {args.version}（构建 {args.build}）"]
    if upstream_bumped and prev_version:
        ota_lines.append(f"- 同步上游 {prev_version} → {args.version}（共 {len(upstream_commits)} 个上游提交）")
    elif upstream_commits:
        ota_lines.append(f"- 合并上游 {len(upstream_commits)} 个更新提交")

    for _, subject in local_commits[:5]:
        ota_lines.append(f"- {subject}")
    if upstream_highlights and len(ota_lines) < 7:
        for _, subject in upstream_highlights[: 7 - len(ota_lines)]:
            ota_lines.append(f"- [上游] {subject}")

    if len(ota_lines) == 1:
        ota_lines.append(f"- 提交 {args.short_sha} 常规构建更新")

    metadata: dict[str, object] = {
        "schemaVersion": 1,
        "product": "CarWithin",
        "platform": "ios",
        "version": args.version,
        "build": int(args.build),
        "minimumOSVersion": args.min_os,
        "releaseTag": args.tag,
        "ipaName": args.ipa_name,
        "size": int(args.ipa_size),
        "sha256": args.sha256,
        "notes": "\n".join(ota_lines),
    }

    return title, release_md, metadata


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--min-os", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--ipa-name", required=True)
    parser.add_argument("--ipa-size", type=int, required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--short-sha", required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--mfi-status", required=True)
    parser.add_argument("--ota-status", required=True)
    parser.add_argument("--repo", default="xiaoming-crypto/carwithin-yadea")
    parser.add_argument("--out-json", required=True)
    parser.add_argument("--out-md", required=True)
    parser.add_argument("--out-title", required=True)
    args = parser.parse_args()

    title, release_md, metadata = build_outputs(args)
    Path(args.out_title).write_text(title + "\n", encoding="utf-8")
    Path(args.out_md).write_text(release_md, encoding="utf-8")
    Path(args.out_json).write_text(
        json.dumps(metadata, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
