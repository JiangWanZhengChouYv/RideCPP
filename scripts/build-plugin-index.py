#!/usr/bin/env python3
"""生成 plugins.json 插件索引。

这是插件注册表唯一的产物：`plugins/` 下每个 `plugin.json` 是一个条目，
本脚本把它们合并成应用读取的索引。

用法：

    python3 scripts/build-plugin-index.py            # 打印到 stdout
    python3 scripts/build-plugin-index.py --write    # 写入仓库根目录的 plugins.json
    python3 scripts/build-plugin-index.py --check    # 只校验，有问题返回非零

CI 在合并后的 main 上带 --write 运行。PR 上带 --check 运行，校验失败则 MR 不通过。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLUGINS_DIR = ROOT / "plugins"
OUTPUT = ROOT / "plugins.json"

# 与 EditorCore 的 PluginManifest.isValidIdentifier 保持一致。
ID_PATTERN = re.compile(r"^[a-z0-9._][a-z0-9._-]{0,127}$")
ID_MUST_CONTAIN_ALNUM = re.compile(r"[a-z0-9]")
SEMVER_PATTERN = re.compile(r"^\d+\.\d+\.\d+$")
HEX64_PATTERN = re.compile(r"^[0-9a-f]{64}$")

KNOWN_CAPABILITIES = {"command", "theme", "language", "formatter", "build"}


class Problem(Exception):
    """一条校验错误。带上具体位置，提 PR 的人才知道改哪里。"""


def read_manifest(path: Path) -> dict:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise Problem(f"读不到文件：{error}") from error
    try:
        value = json.loads(text)
    except json.JSONDecodeError as error:
        raise Problem(f"JSON 格式错误（第 {error.lineno} 行）：{error.msg}") from error
    if not isinstance(value, dict):
        raise Problem("顶层必须是一个 JSON 对象")
    return value


def require_string(manifest: dict, key: str) -> str:
    value = manifest.get(key)
    if not isinstance(value, str) or not value.strip():
        raise Problem(f"缺少必填字段 `{key}`（非空字符串）")
    return value.strip()


def validate(manifest: dict, directory: Path) -> dict:
    """校验一份注册申请，返回规范化的索引条目。

    这里只做机械校验。代码是否安全是人工审查的事，脚本不该假装能判断。
    """
    plugin_id = require_string(manifest, "id")
    if not ID_PATTERN.match(plugin_id) or not ID_MUST_CONTAIN_ALNUM.search(plugin_id):
        raise Problem(f"`id` 不合法：{plugin_id!r}（只能用小写字母、数字和 . - _）")

    # 目录名必须等于 id：两者不一致时，改 id 而不改目录会静默产生孤儿条目。
    if directory.name != plugin_id:
        raise Problem(f"目录名 {directory.name!r} 与 id {plugin_id!r} 不一致")

    name = require_string(manifest, "name")
    version = require_string(manifest, "version")
    if not SEMVER_PATTERN.match(version):
        raise Problem(f"`version` 必须是 主.次.修订，收到 {version!r}")

    author = require_string(manifest, "author")
    entry = require_string(manifest, "entry")

    download = manifest.get("download")
    if not isinstance(download, dict):
        raise Problem("缺少 `download` 对象")
    url = download.get("url")
    if not isinstance(url, str) or not url.strip():
        raise Problem("缺少 `download.url`")
    if not url.lower().startswith("https://"):
        raise Problem("`download.url` 必须使用 https")

    checksum = download.get("sha256")
    if not isinstance(checksum, str):
        raise Problem("缺少 `download.sha256`")
    checksum = checksum.strip().lower()
    if not HEX64_PATTERN.match(checksum):
        raise Problem("`download.sha256` 必须是 64 位十六进制")

    capabilities = manifest.get("capabilities", [])
    if not isinstance(capabilities, list) or any(not isinstance(c, str) for c in capabilities):
        raise Problem("`capabilities` 必须是字符串数组")
    unknown = sorted(set(capabilities) - KNOWN_CAPABILITIES)
    if unknown:
        raise Problem(f"未知能力：{', '.join(unknown)}（可用：{', '.join(sorted(KNOWN_CAPABILITIES))}）")

    entry_point = {
        "id": plugin_id,
        "name": name,
        "version": version,
        "author": author,
        "summary": (manifest.get("description") or "").strip(),
        "entry": entry,
        # The field name must match what the app's PluginIndex parser reads. It does
        # not: this generator wrote `downloadURL` while the app read `download`, and
        # nothing compared the two — CI validated the plugin files and the app failed
        # to parse the result.
        "download": url.strip(),
        "sha256": checksum,
        "capabilities": sorted(set(capabilities)),
        "homepage": (manifest.get("repository") or "").strip() or None,
    }
    return entry_point


def collect() -> tuple[list[dict], list[str]]:
    """收集全部插件。返回 (条目, 问题列表)。"""
    entries: list[dict] = []
    problems: list[str] = []
    seen: dict[str, Path] = {}

    if not PLUGINS_DIR.is_dir():
        return entries, problems

    for directory in sorted(PLUGINS_DIR.iterdir()):
        if not directory.is_dir():
            continue
        # README 和隐藏目录不是插件。
        if directory.name.startswith(".") or directory.name.startswith("_"):
            continue
        manifest_path = directory / "plugin.json"
        if not manifest_path.is_file():
            problems.append(f"{directory.name}/：没有 plugin.json")
            continue
        try:
            entry = validate(read_manifest(manifest_path), directory)
        except Problem as problem:
            problems.append(f"{directory.name}/：{problem}")
            continue
        if entry["id"] in seen:
            problems.append(
                f"{directory.name}/：id {entry['id']!r} 与 {seen[entry['id']].name}/ 重复"
            )
            continue
        seen[entry["id"]] = directory
        entries.append(entry)

    entries.sort(key=lambda item: item["name"].lower())
    return entries, problems


def build_document(entries: list[dict]) -> dict:
    return {"format": 1, "plugins": entries}


def main() -> int:
    parser = argparse.ArgumentParser(description="生成插件索引")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--write", action="store_true", help="写入 plugins.json")
    group.add_argument("--check", action="store_true", help="只校验插件，不写文件")
    group.add_argument("--verify-index", action="store_true",
                       help="校验插件，并确认已提交的 plugins.json 没有过期")
    args = parser.parse_args()

    entries, problems = collect()
    for problem in problems:
        print(f"错误：{problem}", file=sys.stderr)

    if problems:
        print(f"\n共 {len(problems)} 个问题，索引未生成。", file=sys.stderr)
        return 1

    document = build_document(entries)
    rendered = json.dumps(document, ensure_ascii=False, indent=2) + "\n"

    if args.check:
        # Only the plugin files. A pull request that adds a plugin legitimately has
        # an out-of-date index — CI regenerates it after the merge — so requiring
        # freshness here would fail every correct submission.
        print(f"校验通过：{len(entries)} 个插件。")
        return 0

    if args.verify_index:
        # After the merge: the committed index must match what the plugin files
        # produce. This is what catches a hand-edited index.
        if OUTPUT.is_file():
            current = OUTPUT.read_text(encoding="utf-8")
            if current != rendered:
                print(
                    "错误：plugins.json 与 plugins/ 不一致。"
                    "不要手工编辑 plugins.json，它由 CI 生成。",
                    file=sys.stderr,
                )
                return 1
        print(f"索引一致：{len(entries)} 个插件。")
        return 0

    if args.write:
        OUTPUT.write_text(rendered, encoding="utf-8")
        print(f"已写入 {OUTPUT.name}：{len(entries)} 个插件。")
        return 0

    sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    sys.exit(main())
