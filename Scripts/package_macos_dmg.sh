#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#
# 构建未签名的 macOS DMG（长期可分发）。
#
# 明确不做的事：
#   - 不做 codesign（不注入开发者证书、不做 ad-hoc 之外的任何签名）
#   - 不做 notarytool 公证（未签名产物无法公证）
#   - 不使用任何 7 天/临时描述文件方案
# 因此产物可以永久托管在 GitHub Release 上，但首次打开需要用户手动放行
# （DMG 内附「安装说明.txt」，写明右键打开与 xattr 两种方式）。
#
# 用法：
#   Scripts/package_macos_dmg.sh [--version 1.1.1] [--build 5] [--output-dir build/release]

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

output_dir="build/release"
version=""
build_number=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) version="$2"; shift 2 ;;
        --build) build_number="$2"; shift 2 ;;
        --output-dir) output_dir="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done

if [[ -z "${version}" ]]; then
    version="$(python3 Scripts/version.py export --format env | awk -F= '$1=="MARKETING_VERSION"{print $2}')"
fi
if [[ -z "${build_number}" ]]; then
    build_number="$(python3 Scripts/version.py export --format env | awk -F= '$1=="BUILD_NUMBER"{print $2}')"
fi

if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: 版本号必须是 x.y.z，实际：${version}" >&2
    exit 1
fi
if [[ ! "${build_number}" =~ ^[0-9]+$ ]]; then
    echo "error: 构建号必须是正整数，实际：${build_number}" >&2
    exit 1
fi

dmg_name="Auralis-v${version}-macOS-unsigned.dmg"
mkdir -p "${output_dir}"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/auralis-dmg.XXXXXX")"
trap 'rm -rf "${work_dir}"' EXIT

archive_path="${work_dir}/Auralis-macOS.xcarchive"
echo "==> 归档 Auralis ${version} (${build_number})（未签名）"
xcodebuild \
    -project Auralis.xcodeproj \
    -scheme AuralisMac \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -archivePath "${archive_path}" \
    -derivedDataPath "${work_dir}/DerivedData" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    MARKETING_VERSION="${version}" \
    CURRENT_PROJECT_VERSION="${build_number}" \
    archive \
    | tail -20

app_path="${archive_path}/Products/Applications/Auralis.app"
if [[ ! -d "${app_path}" ]]; then
    echo "error: 归档中缺少 Auralis.app：${app_path}" >&2
    exit 1
fi

# 版本自证：DMG 里放的必须是本次要发布的版本，而不是残留的旧构建。
app_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_path}/Contents/Info.plist")"
app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${app_path}/Contents/Info.plist")"
if [[ "${app_version}" != "${version}" || "${app_build}" != "${build_number}" ]]; then
    echo "error: 归档版本是 ${app_version} (${app_build})，期望 ${version} (${build_number})" >&2
    exit 1
fi

staging="${work_dir}/staging"
mkdir -p "${staging}"
ditto "${app_path}" "${staging}/Auralis.app"
ln -s /Applications "${staging}/Applications"
cat > "${staging}/安装说明.txt" <<'NOTE'
Auralis（macOS 未签名安装包）
================================

本安装包没有使用 Apple 开发者证书签名，也没有经过公证。macOS 默认会拦截，
这是 Gatekeeper 的正常行为，不代表文件损坏。

安装
----
1. 把 Auralis.app 拖到左边的「应用程序」文件夹。
2. 首次打开：在 Finder 里按住 Control 点按（或右键）Auralis → 选择「打开」→
   在弹窗中再次点「打开」。之后双击即可正常启动。

如果仍然提示「已损坏」或「无法验证开发者」，打开「终端」执行一次：

    xattr -dr com.apple.quarantine /Applications/Auralis.app

校验
----
发布页的 SHA256SUMS.txt 里有本 DMG 的校验值：

    shasum -a 256 Auralis-v<版本>-macOS-unsigned.dmg
NOTE

dmg_path="${output_dir}/${dmg_name}"
echo "==> 生成 DMG：${dmg_path}"
rm -f "${dmg_path}"
hdiutil create \
    -volname "Auralis ${version}" \
    -srcfolder "${staging}" \
    -ov \
    -format UDZO \
    "${dmg_path}" >/dev/null

hdiutil verify "${dmg_path}" >/dev/null

echo "==> 校验（未签名，期望 0 个签名对象）"
codesign -dv "${app_path}" 2>&1 | grep -E "Signature|Identifier" || echo "    未签名：符合预期"

shasum -a 256 "${dmg_path}" | tee "${dmg_path}.sha256"
echo "完成：${dmg_path}"
