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
  echo "  - 新增手动“立即校准圆屏朝向”；BLE 连接成功和偏移/安装方式调整时发送显式校准序号"
  echo "  - 圆屏进入罗盘页时可用最近一次手机真北航向自动校准一次，校准后由圆屏陀螺保持，不持续跟随手机转动"
  echo "  - 保留 0.4.14(43) CompassTelemetry(0x19)/Capability bit14、5Hz 遥测、GPS course/CLHeading 策略"
  echo "  - 版本 0.4.14(44)；需要配套固件支持校准序号与罗盘页进入自动对齐"
  echo "  - 保留 0.4.14(42) 天气地理尾帧及此前蓝牙重连、后台保活修复"
} > "$notes_path"
(cd "$output_dir" && shasum -a 256 "$(basename "$ipa_path")" > SHA256SUMS.txt)
echo "Unsigned IPA: $ipa_path"
