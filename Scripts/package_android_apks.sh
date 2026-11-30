#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#
# 构建 Android 交付用 APK（mobile + tv）。
#
# 变体选择：
#   perf —— 非 debuggable + R8 优化 + 资源收缩，用 debug 签名，因此无需正式签名
#           也能产出可安装 APK；这是交给测试者/用户判断流畅性与崩溃的产物。
#   debug —— 保留调试能力，单独命名，便于排查问题。
#
# 用法：
#   Scripts/package_android_apks.sh [--version 1.1.1] [--build 5] [--output-dir build/release] [--debug-only]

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
            sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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

android_sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
apksigner="$(find "${android_sdk}/build-tools" -type f -name apksigner -print 2>/dev/null | sort -V | tail -1)"
if [[ -z "${apksigner}" || ! -x "${apksigner}" ]]; then
    echo "error: 找不到 apksigner，请设置 ANDROID_SDK_ROOT 或安装 build-tools" >&2
    exit 1
fi

mkdir -p "${output_dir}"
tag="v${version}"

echo "==> 构建 Android ${version} (${build_number})"
(
    cd android
    ./gradlew --no-daemon --max-workers=2 \
        :app-mobile:assemblePerf \
        :app-tv:assemblePerf \
        -PauralisVersionName="${version}" \
        -PauralisVersionCode="${build_number}" \
        --stacktrace
)

stage() {
    local apk="$1" name="$2"
    if [[ ! -s "${apk}" ]]; then
        echo "error: 没有产出 APK：${apk}" >&2
        exit 1
    fi
    "${apksigner}" verify --verbose "${apk}" >/dev/null
    cp "${apk}" "${output_dir}/${name}"
    echo "    ${name}"
}

mobile_apk="$(find android/app-mobile/build/outputs/apk/perf -maxdepth 1 -type f -name '*.apk' -print -quit)"
tv_apk="$(find android/app-tv/build/outputs/apk/perf -maxdepth 1 -type f -name '*.apk' -print -quit)"

echo "==> 校验并暂存"
stage "${mobile_apk}" "Auralis-${tag}-Android-Mobile.apk"
stage "${tv_apk}" "Auralis-${tag}-Android-TV.apk"

# macOS 只有 shasum，Linux runner 上只有 sha256sum，两边都要能跑。
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    else
        shasum -a 256 "$@"
    fi
}

(
    cd "${output_dir}"
    sha256_of "Auralis-${tag}-Android-Mobile.apk" "Auralis-${tag}-Android-TV.apk" \
        > "Auralis-${tag}-Android-SHA256SUMS.txt"
)
cat "${output_dir}/Auralis-${tag}-Android-SHA256SUMS.txt"
echo "完成：${output_dir}"
