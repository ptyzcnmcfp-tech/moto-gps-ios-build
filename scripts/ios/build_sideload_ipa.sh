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
  echo "  - 校准前增加手机顶部与圆屏金色基线对齐引导，并显示当前罗盘精度/干扰提示"
  echo "  - 保留手动校准、BLE 连接自动校准、进罗盘页自动校准；校准后由圆屏陀螺保持"
  echo "  - 保留 0.4.14(44) 校准序号、偏移/安装调整即时校准和步行低速陀螺策略"
  echo "  - 保留 0.4.14(43) CompassTelemetry(0x19)/Capability bit14、5Hz 遥测、GPS course/CLHeading 策略"
  echo "  - 版本 0.4.14(45)；需要配套固件显示顶部校准基线并支持罗盘页陀螺积分"
  echo "  - 保留 0.4.14(42) 天气地理尾帧及此前蓝牙重连、后台保活修复"
} > "$notes_path"
(cd "$output_dir" && shasum -a 256 "$(basename "$ipa_path")" > SHA256SUMS.txt)
echo "Unsigned IPA: $ipa_path"
