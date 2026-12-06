#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-build}"
case "$mode" in
  build|devices|install) ;;
  *) echo "Usage: $0 [build|devices|install]" >&2; exit 2 ;;
esac

if [[ "$(uname -s)" != Darwin ]] || ! command -v xcodebuild >/dev/null || ! xcodebuild -version >/dev/null 2>&1; then
  echo "This command requires macOS with full Xcode selected." >&2
  exit 1
fi

if [[ "$mode" == devices ]]; then
  exec xcrun devicectl list devices
fi

build_dir="$root/.build/ios"
bundle_id="${BUNDLE_ID:-com.meetingrecorder.ios}"
args=(-project "$root/ios/MeetingRecorder.xcodeproj" -scheme MeetingRecorder
      -configuration Debug -derivedDataPath "$build_dir"
      "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id")
if [[ -n "${GOOGLE_CLIENT_ID:-}" ]]; then
  case "$GOOGLE_CLIENT_ID" in
    *.apps.googleusercontent.com)
      args+=("GOOGLE_CLIENT_ID=$GOOGLE_CLIENT_ID"
        "GOOGLE_REVERSED_CLIENT_ID=com.googleusercontent.apps.${GOOGLE_CLIENT_ID%.apps.googleusercontent.com}")
      ;;
    *) echo "GOOGLE_CLIENT_ID must be an iOS OAuth client ID." >&2; exit 2 ;;
  esac
fi

if [[ "$mode" == build ]]; then
  exec xcodebuild "${args[@]}" -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
fi

: "${APPLE_TEAM_ID:?Set APPLE_TEAM_ID to your Apple signing team ID.}"
: "${DEVICE_UDID:?Set DEVICE_UDID to the connected iPhone hardware identifier from Xcode Devices and Simulators.}"
: "${BUNDLE_ID:?Set BUNDLE_ID to your unique app bundle identifier.}"
xcodebuild "${args[@]}" -destination "id=$DEVICE_UDID" "DEVELOPMENT_TEAM=$APPLE_TEAM_ID" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
xcrun devicectl device install app --device "$DEVICE_UDID" "$build_dir/Build/Products/Debug-iphoneos/MeetingRecorder.app"
xcrun devicectl device process launch --device "$DEVICE_UDID" "$bundle_id"
