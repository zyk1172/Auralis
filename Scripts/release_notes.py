#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""从 CHANGELOG 生成 GitHub Release 说明，并附上本次版本的产物清单。

用法：python3 Scripts/release_notes.py <version> <tag>
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main(version: str, tag: str) -> int:
    changelog = ROOT / "CHANGELOG.md"
    body = "_本版本没有 CHANGELOG 条目。_"
    if changelog.is_file():
        text = changelog.read_text(encoding="utf-8")
        match = re.search(rf"^## {re.escape(version)}[^\n]*\n(.*?)(?=^## |\Z)", text, re.MULTILINE | re.DOTALL)
        if match and match.group(1).strip():
            body = match.group(1).strip()

    dmg = f"Auralis-{tag}-macOS-unsigned.dmg"
    mobile = f"Auralis-{tag}-Android-Mobile.apk"
    tv = f"Auralis-{tag}-Android-TV.apk"
    sums = f"Auralis-{tag}-SHA256SUMS.txt"

    lines = [
        body,
        "",
        "## 下载",
        "",
        "| 平台 | 文件 | 说明 |",
        "| --- | --- | --- |",
        f"| macOS | `{dmg}` | 未签名、未公证；首次打开需右键「打开」，或执行 "
        "`xattr -dr com.apple.quarantine /Applications/Auralis.app` |",
        f"| Android 手机 | `{mobile}` | debug 签名，可直接安装 |",
        f"| Android TV | `{tv}` | debug 签名，可直接安装 |",
        "",
        f"iOS / iPadOS `{version}` 通过 App Store Connect API 上传，不在本 Release 附件中分发。",
        "",
        f"校验：`shasum -a 256 -c {sums}`",
        "",
    ]
    sys.stdout.write("\n".join(lines))
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("用法：release_notes.py <version> <tag>", file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(main(sys.argv[1], sys.argv[2]))
