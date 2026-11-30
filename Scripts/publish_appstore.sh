#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#
# 通过 App Store Connect API 上传 iOS/iPadOS 构建（不使用 Xcode 图形界面）。
#
# 需要的环境变量：
#   ASC_KEY_ID       App Store Connect API Key 的 Key ID（10 位）
#   ASC_ISSUER_ID    Issuer ID（UUID，团队级）
#   ASC_KEY_PATH     AuthKey_<KEY_ID>.p8 的本地路径
#   APPLE_TEAM_ID    开发者团队 ID（用于导出选项）
# 可选：
#   EXPORT_METHOD    默认 app-store-connect
#
# 前提：本机 keychain 里已有该团队的 Apple Distribution 证书与描述文件
# （CI 由 publish-ios.yml 从 secrets 临时导入），且已用 XcodeGen 生成工程。
#
# 用法：
#   Scripts/publish_appstore.sh [--version 1.1.1] [--build 5] [--skip-upload]
#
# 上传成功只代表构建已进入 App Store Connect 处理队列，不等于已上架：
# 还需要在 App Store Connect 里填写版本信息并提交审核。

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

version=""
build_number=""
skip_upload="false"
output_dir="build/release"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) version="$2"; shift 2 ;;
        --build) build_number="$2"; shift 2 ;;
        --output-dir) output_dir="$2"; shift 2 ;;
        --skip-upload) skip_upload="true"; shift ;;
        -h|--help)
            sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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

missing=()
for name in ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH APPLE_TEAM_ID; do
    if [[ -z "${!name:-}" ]]; then missing+=("${name}"); fi
done
if (( ${#missing[@]} > 0 )); then
    echo "error: 缺少环境变量：${missing[*]}" >&2
    echo "       App Store Connect API 上传需要这四项；详见 Docs/Release.md。" >&2
    exit 1
fi
if [[ ! -f "${ASC_KEY_PATH}" ]]; then
    echo "error: 找不到 API Key 文件：${ASC_KEY_PATH}" >&2
    exit 1
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/auralis-asc.XXXXXX")"
trap 'rm -rf "${work_dir}"' EXIT

mkdir -p "${output_dir}"
archive_path="${work_dir}/Auralis-iOS.xcarchive"
export_dir="${work_dir}/export"
export_options="${work_dir}/ExportOptions.plist"

echo "==> 归档 iOS ${version} (${build_number})"
# DEVELOPMENT_TEAM 在仓库里被刻意留空（见 Config/Base.xcconfig），CI 上必须由这里补上，
# 否则自动签名找不到团队，archive 直接失败。
xcodebuild \
    -project Auralis.xcodeproj \
    -scheme Auralis \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "${archive_path}" \
    -derivedDataPath "${work_dir}/DerivedData" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "${ASC_KEY_PATH}" \
    -authenticationKeyID "${ASC_KEY_ID}" \
    -authenticationKeyIssuerID "${ASC_ISSUER_ID}" \
    MARKETING_VERSION="${version}" \
    CURRENT_PROJECT_VERSION="${build_number}" \
    DEVELOPMENT_TEAM="${APPLE_TEAM_ID}" \
    CODE_SIGN_STYLE=Automatic \
    archive \
    | tail -20

app_path="${archive_path}/Products/Applications/Auralis.app"
app_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_path}/Info.plist")"
app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${app_path}/Info.plist")"
if [[ "${app_version}" != "${version}" || "${app_build}" != "${build_number}" ]]; then
    echo "error: 归档版本是 ${app_version} (${app_build})，期望 ${version} (${build_number})" >&2
    exit 1
fi

cat > "${export_options}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>${EXPORT_METHOD:-app-store-connect}</string>
    <key>teamID</key>
    <string>${APPLE_TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>uploadSymbols</key>
    <true/>
    <key>destination</key>
    <string>export</string>
</dict>
</plist>
PLIST

echo "==> 导出 IPA"
mkdir -p "${export_dir}"
xcodebuild \
    -exportArchive \
    -archivePath "${archive_path}" \
    -exportPath "${export_dir}" \
    -exportOptionsPlist "${export_options}" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "${ASC_KEY_PATH}" \
    -authenticationKeyID "${ASC_KEY_ID}" \
    -authenticationKeyIssuerID "${ASC_ISSUER_ID}" \
    | tail -10

ipa="$(find "${export_dir}" -maxdepth 1 -type f -name '*.ipa' -print -quit)"
if [[ -z "${ipa}" ]]; then
    echo "error: 导出目录里没有 IPA" >&2
    exit 1
fi
cp "${ipa}" "${output_dir}/Auralis-v${version}-iOS.ipa"

if [[ "${skip_upload}" == "true" ]]; then
    echo "==> 已跳过上传（--skip-upload），IPA：${output_dir}/Auralis-v${version}-iOS.ipa"
    exit 0
fi

echo "==> 通过 App Store Connect API 上传"
# altool 的 --apiKey 没有「密钥路径」参数，它只在固定目录里找 p8：
#   ~/.appstoreconnect/private_keys/ 、 ~/private_keys/ 、 ./private_keys/
# 因此先把密钥放到它认的位置，再用 --apiKey 引用。
altool_key_dir="${HOME}/.appstoreconnect/private_keys"
altool_key="${altool_key_dir}/AuthKey_${ASC_KEY_ID}.p8"
copied_key="false"
if [[ ! -f "${altool_key}" ]]; then
    mkdir -p "${altool_key_dir}"
    cp "${ASC_KEY_PATH}" "${altool_key}"
    chmod 600 "${altool_key}"
    copied_key="true"
fi
if [[ "${copied_key}" == "true" ]]; then
    trap 'rm -rf "${work_dir}"; rm -f "${altool_key}"' EXIT
fi

xcrun altool --upload-app \
    --file "${ipa}" \
    --type ios \
    --apiKey "${ASC_KEY_ID}" \
    --apiIssuer "${ASC_ISSUER_ID}" \
    --verbose

echo "完成：构建已上传，等待 App Store Connect 处理（这还不是上架）。"
