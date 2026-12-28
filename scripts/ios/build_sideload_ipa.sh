#!/bin/bash
# Build an unsigned, unencrypted iPhone IPA for user-side signing (not TestFlight).
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
output_dir="${1:-$repo_root/build/sideload}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
derived_dir="$output_dir/DerivedData"
staging_dir="$(mktemp -d)"
trap 'rm -rf "$staging_dir"' EXIT
xcodegen generate --spec "$repo_root/platforms/ios/project.yml"
xcodebuild -project "$repo_root/platforms/ios/MotoGPS.xcodeproj" \
  -scheme MotoGPS -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$derived_dir" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build
app_path="$derived_dir/Build/Products/Release-iphoneos/MOTO GPS.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_path/Info.plist")"
build_number="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_path/Info.plist")"
mkdir -p "$staging_dir/Payload"
ditto "$app_path" "$staging_dir/Payload/MOTO GPS.app"
ipa_path="$output_dir/MOTO-GPS-$version-$build_number-unsigned.ipa"
ditto -c -k --keepParent "$staging_dir/Payload" "$ipa_path"
python3 "$repo_root/scripts/ios/verify_sideload_ipa.py" "$ipa_path"
notes_path="$output_dir/MOTO-GPS-$version-$build_number-release.txt"
{
  echo "MOTO GPS iPhone sideload build"
  echo "version: $version"
  echo "build: $build_number"
  echo "generated_utc: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "gateway: https://nav.moto-gps.top/"
  echo "in_app_version: 我的圆屏 -> 手机 App 版本"
  echo "changes:"
  echo "  - 修复气象局逐 3 小时数据直接上屏导致的时间与温度错位：按当前整点重采样为连续小时，温度线性插值，当前实况锚定"
  echo "  - 天气数据源为中国气象局 weather.cma.cn：实况温度、未来两天高低温与天气现象、逐小时温度曲线"
  echo "  - 按手机定位自动匹配最近的气象局站点，站点表本地缓存 7 天；接口异常自动回退 Open-Meteo"
  echo "  - 保留 0.4.10(35) 的蓝牙重连重放、后台保活与 20s 连接超时修复"
} > "$notes_path"
(cd "$output_dir" && shasum -a 256 "$(basename "$ipa_path")" > SHA256SUMS.txt)
echo "Unsigned IPA: $ipa_path"
