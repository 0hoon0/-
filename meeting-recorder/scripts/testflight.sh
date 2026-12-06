#!/usr/bin/env bash
set -euo pipefail
umask 077

required=(IOS_DISTRIBUTION_P12_B64 IOS_DISTRIBUTION_P12_PASSWORD IOS_APPSTORE_PROFILE_B64
          IOS_WIDGET_APPSTORE_PROFILE_B64 ASC_API_KEY_P8_B64 ASC_API_KEY_ID ASC_ISSUER_ID)
for name in "${required[@]}"; do
  if [[ -z "${!name:-}" ]]; then
    echo "Missing TestFlight configuration: $name" >&2
    exit 2
  fi
done

version="${GITHUB_REF_NAME#meeting-recorder-testflight-v}"
build="${GITHUB_RUN_NUMBER}.${GITHUB_RUN_ATTEMPT}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo 'Expected a meeting-recorder-testflight-vX.Y.Z tag and GitHub run number.' >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d "${RUNNER_TEMP:-/tmp}/meeting-testflight.XXXXXX")"
keychain="$tmp/signing.keychain-db"
installed_profile=""
installed_widget_profile=""
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  if [[ -n "$installed_profile" ]]; then rm -f "$installed_profile"; fi
  if [[ -n "$installed_widget_profile" ]]; then rm -f "$installed_widget_profile"; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

printf '%s' "$IOS_DISTRIBUTION_P12_B64" | base64 -D > "$tmp/signing.p12"
printf '%s' "$IOS_APPSTORE_PROFILE_B64" | base64 -D > "$tmp/app.mobileprovision"
printf '%s' "$ASC_API_KEY_P8_B64" | base64 -D > "$tmp/AuthKey.p8"
security cms -D -i "$tmp/app.mobileprovision" > "$tmp/profile.plist"
profile_get() { /usr/libexec/PlistBuddy -c "Print $1" "$tmp/profile.plist"; }
profile_id="$(profile_get :UUID)"
team="$(profile_get :TeamIdentifier:0)"
application="$(profile_get :Entitlements:application-identifier)"
bundle_id="${application#*.}"
if [[ ! "$profile_id" =~ ^[A-Fa-f0-9-]+$ || "$application" != "$team."* ||
      ! "$bundle_id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  echo 'Use an App Store provisioning profile for the exact app Bundle ID.' >&2
  exit 2
fi
check_app_store_profile() {
  local plist="$1"
  if /usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$plist" >/dev/null 2>&1 ||
     [[ "$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$plist" 2>/dev/null || true)" == true ||
        "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:get-task-allow' "$plist" 2>/dev/null || true)" == true ]]; then
    echo 'Development, Ad Hoc and Enterprise profiles cannot be used for TestFlight.' >&2
    exit 2
  fi
}
check_app_store_profile "$tmp/profile.plist"
printf '%s' "$IOS_WIDGET_APPSTORE_PROFILE_B64" | base64 -D > "$tmp/widget.mobileprovision"
security cms -D -i "$tmp/widget.mobileprovision" > "$tmp/widget.plist"
check_app_store_profile "$tmp/widget.plist"
widget_profile_id="$(/usr/libexec/PlistBuddy -c 'Print :UUID' "$tmp/widget.plist")"
widget_application="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$tmp/widget.plist")"
if [[ ! "$widget_profile_id" =~ ^[A-Fa-f0-9-]+$ || "$widget_application" != "$application.RecordingActivityWidget" ]]; then
  echo 'Use an App Store provisioning profile for the recording widget Bundle ID.' >&2
  exit 2
fi

profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$profiles"
installed_profile="$profiles/$profile_id.mobileprovision"
cp "$tmp/app.mobileprovision" "$installed_profile"
installed_widget_profile="$profiles/$widget_profile_id.mobileprovision"
cp "$tmp/widget.mobileprovision" "$installed_widget_profile"
password="$(openssl rand -hex 24)"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$tmp/signing.p12" -k "$keychain" -P "$IOS_DISTRIBUTION_P12_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain"
security list-keychains -d user -s "$keychain"
if ! security find-identity -v -p codesigning "$keychain" | grep -q 'Apple Distribution'; then
  echo 'The signing archive must contain an Apple Distribution certificate and its private key.' >&2
  exit 2
fi

args=(-project "$root/ios/MeetingRecorder.xcodeproj" -scheme MeetingRecorder
      -configuration Release -destination 'generic/platform=iOS'
      -archivePath "$tmp/MeetingRecorder.xcarchive"
      "DEVELOPMENT_TEAM=$team" "RECORDER_BUNDLE_ID=$bundle_id"
      "RECORDER_SIGNING_STYLE=Manual" "RECORDER_PROFILE=$profile_id"
      "RECORDER_WIDGET_PROFILE=$widget_profile_id"
      "CODE_SIGN_IDENTITY=Apple Distribution"
      "CURRENT_PROJECT_VERSION=$build" "MARKETING_VERSION=$version")
if [[ -n "${GOOGLE_CLIENT_ID:-}" ]]; then
  case "$GOOGLE_CLIENT_ID" in
    *.apps.googleusercontent.com)
      args+=("GOOGLE_CLIENT_ID=$GOOGLE_CLIENT_ID"
        "GOOGLE_REVERSED_CLIENT_ID=com.googleusercontent.apps.${GOOGLE_CLIENT_ID%.apps.googleusercontent.com}")
      ;;
    *) echo 'GOOGLE_CLIENT_ID is not an iOS OAuth client ID.' >&2; exit 2 ;;
  esac
fi
xcodebuild "${args[@]}" archive

cat > "$tmp/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>provisioningProfiles</key><dict><key>$bundle_id</key><string>$profile_id</string><key>${bundle_id}.RecordingActivityWidget</key><string>$widget_profile_id</string></dict>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$tmp/MeetingRecorder.xcarchive" \
  -exportPath "$tmp/export" -exportOptionsPlist "$tmp/export.plist" \
  -allowProvisioningUpdates -authenticationKeyPath "$tmp/AuthKey.p8" \
  -authenticationKeyID "$ASC_API_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
