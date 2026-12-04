#!/usr/bin/env python3
"""核对插件声明的下载地址和校验和。

索引里最容易被利用的一环是 `download.sha256`：字节到了用户机器上要被编译并加载，
所以「这个 zip 确实是作者声称的那一份」必须在这里确认，而不是信任填写值。

用法：

    python3 scripts/verify-plugin-downloads.py                      # 校验全部
    python3 scripts/verify-plugin-downloads.py --changed-since SHA  # 只校验改过的

只校验 PR 改动的插件，是为了不在每次提交时下载整个注册表。
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLUGINS_DIR = ROOT / "plugins"

# 插件 zip 很小，但要防止一个畸形条目把 CI 拖死。
MAX_BYTES = 50 * 1024 * 1024
TIMEOUT_SECONDS = 60


def changed_plugin_directories(since: str) -> set[str]:
    """自 `since` 以来在 plugins/ 下有改动的目录名。"""
    try:
        output = subprocess.run(
            ["git", "diff", "--name-only", since, "HEAD", "--", "plugins/"],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    except subprocess.CalledProcessError as error:
        print(f"错误：无法读取改动文件：{error}", file=sys.stderr)
        sys.exit(1)

    names: set[str] = set()
    for line in output.splitlines():
        parts = Path(line).parts
        # plugins/<目录>/plugin.json
        if len(parts) >= 3 and parts[0] == "plugins":
            names.add(parts[1])
    return names


def download(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "RideCPP-plugin-ci"})
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
        if response.status != 200:
            raise RuntimeError(f"HTTP {response.status}")
        chunks: list[bytes] = []
        total = 0
        while True:
            chunk = response.read(65536)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_BYTES:
                raise RuntimeError(f"超过 {MAX_BYTES // (1024 * 1024)} MB 上限")
            chunks.append(chunk)
        return b"".join(chunks)


def verify(directory: Path) -> list[str]:
    """校验一个插件目录，返回问题列表。"""
    manifest_path = directory / "plugin.json"
    if not manifest_path.is_file():
        return []  # 结构问题由生成索引的脚本报告

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []  # 同上

    download_info = manifest.get("download")
    if not isinstance(download_info, dict):
        return []

    url = download_info.get("url")
    expected = (download_info.get("sha256") or "").strip().lower()
    if not isinstance(url, str) or not expected:
        return []

    try:
        body = download(url)
    except (urllib.error.URLError, RuntimeError) as error:
        return [f"下载失败：{error}"]

    actual = hashlib.sha256(body).hexdigest()
    if actual != expected:
        return [
            f"校验和不匹配。\n"
            f"  声明：{expected}\n"
            f"  实际：{actual}\n"
            f"  请确认 zip 没有重新打包，并更新 plugin.json 里的 sha256。"
        ]

    return check_archive(body, manifest)


def check_archive(body: bytes, manifest: dict) -> list[str]:
    """确认包里真的有应用要加载的那个 dylib。

    校验和只能证明「这份 zip 是作者给的那份」，不能证明它内容对。缺了入口文件时，
    用户会装上一个点开没反应的空插件 —— 在 CI 里拦下来比让用户去猜好。
    """
    entry = (manifest.get("entry") or "").strip()
    if not entry:
        return ["缺少 `entry` 字段（dylib 的模块名）"]

    try:
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            names = archive.namelist()
            broken = archive.testzip()
    except zipfile.BadZipFile:
        return ["下载的文件不是有效的 zip"]

    if broken:
        return [f"zip 内文件损坏：{broken}"]

    expected = f"{entry}.dylib"
    if not any(Path(name).name == expected for name in names):
        listing = ", ".join(sorted(Path(n).name for n in names if not n.endswith("/"))[:8])
        return [
            f"zip 里没有 {expected}。\n"
            f"  包内文件：{listing or '（空）'}\n"
            f"  插件必须导出一个名为 {expected} 的库，且 plugin.json 的 entry 要与之对应。"
        ]

    # 插件会导出 C 符号，缺了它装上也加载不了。
    with zipfile.ZipFile(io.BytesIO(body)) as archive:
        target = next(name for name in names if Path(name).name == expected)
        library_bytes = archive.read(target)
    if b"ridecpp_plugin_entry" not in library_bytes:
        return [
            f"{expected} 里没有导出符号 ridecpp_plugin_entry。\n"
            f"  用 @_cdecl(\"ridecpp_plugin_entry\") 声明入口函数。"
        ]
    return []


def main() -> int:
    parser = argparse.ArgumentParser(description="校验插件下载")
    parser.add_argument("--changed-since", metavar="SHA",
                        help="只校验自该提交以来改动的插件")
    args = parser.parse_args()

    if not PLUGINS_DIR.is_dir():
        print("没有 plugins/ 目录，跳过。")
        return 0

    target_names = changed_plugin_directories(args.changed_since) if args.changed_since else None
    if target_names is not None and not target_names:
        print("本次没有插件改动，跳过下载校验。")
        return 0

    problems: list[str] = []
    checked = 0
    for directory in sorted(PLUGINS_DIR.iterdir()):
        if not directory.is_dir() or directory.name.startswith((".", "_")):
            continue
        if target_names is not None and directory.name not in target_names:
            continue
        checked += 1
        for problem in verify(directory):
            problems.append(f"{directory.name}/：{problem}")

    if problems:
        for problem in problems:
            print(f"错误：{problem}", file=sys.stderr)
        return 1

    print(f"下载校验通过：{checked} 个插件。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
