#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Auralis 版本号的唯一事实来源读写工具。

版本号只写在仓库根目录的 `VERSION` 文件里；Apple 工程的 `project.yml`、
Android Gradle 构建、发布 workflow 与发布 tag 都从它派生，避免各平台漂移。

用法：
    python3 Scripts/version.py show                 # 1.1.1 (5)
    python3 Scripts/version.py tag                  # v1.1.1
    python3 Scripts/version.py export --format env  # shell 可 eval 的变量
    python3 Scripts/version.py export --format github  # GITHUB_OUTPUT 格式
    python3 Scripts/version.py sync                 # 把版本写进 project.yml
    python3 Scripts/version.py check [--tag v1.1.1] # 校验全平台一致

退出码非 0 表示版本不一致，CI 会因此失败。
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VERSION_FILE = ROOT / "VERSION"
PROJECT_YML = ROOT / "project.yml"
CHANGELOG = ROOT / "CHANGELOG.md"

SEMVER_RE = re.compile(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$")


class VersionError(Exception):
    pass


def read_version() -> tuple[str, int]:
    if not VERSION_FILE.is_file():
        raise VersionError(f"缺少版本文件：{VERSION_FILE}")
    values: dict[str, str] = {}
    for raw in VERSION_FILE.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()

    marketing = values.get("MARKETING_VERSION", "")
    build_raw = values.get("BUILD_NUMBER", "")
    if not SEMVER_RE.match(marketing):
        raise VersionError(f"MARKETING_VERSION 必须是 x.y.z 形式：{marketing!r}")
    if not build_raw.isdigit() or int(build_raw) < 1:
        raise VersionError(f"BUILD_NUMBER 必须是正整数：{build_raw!r}")
    return marketing, int(build_raw)


def project_yml_values() -> tuple[str | None, str | None]:
    text = PROJECT_YML.read_text(encoding="utf-8")
    marketing = re.search(r"^\s*MARKETING_VERSION:\s*(\S+)\s*$", text, re.MULTILINE)
    build = re.search(r"^\s*CURRENT_PROJECT_VERSION:\s*(\S+)\s*$", text, re.MULTILINE)
    return (
        marketing.group(1).strip('"\'') if marketing else None,
        build.group(1).strip('"\'') if build else None,
    )


def sync_project_yml(marketing: str, build: int) -> bool:
    text = PROJECT_YML.read_text(encoding="utf-8")
    updated, marketing_hits = re.subn(
        r"^(\s*MARKETING_VERSION:\s*)\S+\s*$", rf"\g<1>{marketing}", text, flags=re.MULTILINE
    )
    updated, build_hits = re.subn(
        r"^(\s*CURRENT_PROJECT_VERSION:\s*)\S+\s*$", rf"\g<1>{build}", updated, flags=re.MULTILINE
    )
    if marketing_hits == 0 or build_hits == 0:
        raise VersionError("project.yml 中找不到 MARKETING_VERSION / CURRENT_PROJECT_VERSION")
    if updated == text:
        return False
    PROJECT_YML.write_text(updated, encoding="utf-8")
    return True


def changelog_has(version: str) -> bool:
    if not CHANGELOG.is_file():
        return False
    text = CHANGELOG.read_text(encoding="utf-8")
    return re.search(rf"^##\s+{re.escape(version)}\b", text, re.MULTILINE) is not None


def check(tag: str | None) -> list[str]:
    problems: list[str] = []
    marketing, build = read_version()

    yml_marketing, yml_build = project_yml_values()
    if yml_marketing != marketing:
        problems.append(
            f"project.yml MARKETING_VERSION={yml_marketing!r} 与 VERSION 的 {marketing!r} 不一致；"
            "运行 python3 Scripts/version.py sync"
        )
    if yml_build != str(build):
        problems.append(
            f"project.yml CURRENT_PROJECT_VERSION={yml_build!r} 与 VERSION 的 BUILD_NUMBER={build} 不一致；"
            "运行 python3 Scripts/version.py sync"
        )
    if not changelog_has(marketing):
        problems.append(f"CHANGELOG.md 缺少 `## {marketing}` 段落")
    if tag is not None and tag != f"v{marketing}":
        problems.append(f"发布 tag {tag!r} 与版本号不匹配，应为 v{marketing}")
    return problems


def export(fmt: str) -> str:
    marketing, build = read_version()
    if fmt == "env":
        return f"MARKETING_VERSION={marketing}\nBUILD_NUMBER={build}\nVERSION_TAG=v{marketing}\n"
    if fmt == "github":
        return f"version_name={marketing}\nversion_code={build}\ntag=v{marketing}\n"
    raise VersionError(f"未知导出格式：{fmt}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Auralis 版本号工具")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("show")
    sub.add_parser("tag")
    export_parser = sub.add_parser("export")
    export_parser.add_argument("--format", choices=["env", "github"], default="env")
    sub.add_parser("sync")
    check_parser = sub.add_parser("check")
    check_parser.add_argument("--tag", default=None)

    args = parser.parse_args(argv)
    try:
        if args.command == "show":
            marketing, build = read_version()
            print(f"{marketing} ({build})")
        elif args.command == "tag":
            marketing, _ = read_version()
            print(f"v{marketing}")
        elif args.command == "export":
            sys.stdout.write(export(args.format))
        elif args.command == "sync":
            marketing, build = read_version()
            changed = sync_project_yml(marketing, build)
            print(
                f"project.yml 已更新为 {marketing} ({build})" if changed
                else f"project.yml 已是 {marketing} ({build})，无需改动"
            )
            if changed:
                print("提示：运行 `xcodegen generate` 重新生成 Auralis.xcodeproj 后再提交。")
        elif args.command == "check":
            problems = check(args.tag)
            if problems:
                for problem in problems:
                    print(f"error: {problem}", file=sys.stderr)
                return 1
            marketing, build = read_version()
            print(f"版本一致：{marketing} ({build})")
    except VersionError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
