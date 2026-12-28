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
  echo "  - 新增彩云天气为主数据源：当前小时起真实逐小时温度/天气、未来两天高低温与白天现象"
  echo "  - 彩云不可用时依次回退中国气象局（3 小时插值）与 Open-Meteo，天气页不停更"
  echo "  - 蓝牙重连 10 分钟内只重发手机缓存天气，不再每次重连都请求接口，节省彩云额度"
  echo "  - 天气定时刷新 15 分钟调整为 20 分钟；保留 0.4.10(35) 重连重放与后台保活修复"
} > "$notes_path"
(cd "$output_dir" && shasum -a 256 "$(basename "$ipa_path")" > SHA256SUMS.txt)
echo "Unsigned IPA: $ipa_path"
