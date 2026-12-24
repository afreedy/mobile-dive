#!/bin/bash
# Build and install on your own iPhone with a free Apple account.
#   TEAM=ABCDE12345 DEVICE=<udid> bash Tools/personal.sh
# Free accounts can't sign Network Extensions, so this leaves the VPN out and
# borrows one from another app. See "Free Apple account" in Docs/Development.md.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${TEAM:?Your Apple team id}"
repo="$PWD"
bash Tools/prepare.sh
src="$repo/build/TestFlight/src"
small=$(tr 'A-Z' 'a-z' <<<"$TEAM")
/usr/bin/ruby -ryaml - "$src/project.yml" "$src/personal.yml" "$TEAM" "${BUNDLE:-dev.mobiledive.$small}" <<'R'
from, to, team, bundle = ARGV
p = YAML.load_file(from)
base = p["settings"]["base"]
base["DEVELOPMENT_TEAM"] = team
p["name"] = "Personal"
p["targets"].delete("MobileDiveRoute")
app, controls = p["targets"].values_at("MobileDive", "DiveControls")
app["dependencies"].reject! { |d| d["target"] == "MobileDiveRoute" }
app["entitlements"]["properties"].delete("com.apple.developer.networking.networkextension")
app["entitlements"]["path"] = "Personal.entitlements"
set = app["settings"]["base"]
set["PRODUCT_BUNDLE_IDENTIFIER"] = bundle
set["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] += " DIVE_BORROWED_VPN"
controls["settings"]["base"]["PRODUCT_BUNDLE_IDENTIFIER"] = bundle + ".Controls"
File.write(to, YAML.dump(p))
R
cd "$src"
xcodegen generate --spec personal.yml >/dev/null
log="$repo/build/personal.log"
xcodebuild -project Personal.xcodeproj -scheme MobileDive -configuration "${CONFIG:-Release}" \
    -destination "generic/platform=iOS" -derivedDataPath "$repo/build/personal" \
    -allowProvisioningUpdates build >"$log" 2>&1 || { grep -E "error:|requires|No profiles" "$log" | sort -u | tail -20; exit 1; }
app="$repo/build/personal/Build/Products/${CONFIG:-Release}-iphoneos/MobileDive.app"
codesign --verify --deep --strict "$app"
echo "Built $app"
[[ -z "${DEVICE:-}" ]] || xcrun devicectl device install app --device "$DEVICE" "$app" | grep -E "installed|bundleID|ERROR"
