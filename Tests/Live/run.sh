#!/bin/bash
# Whole requests, a real model and Apple's own apps, in a simulator of their own.
# Uses the plan of the Claude Code or Codex on this Mac: bash Tests/Live/run.sh [model]
set -euo pipefail
cd "$(dirname "$0")/../.."
model="${1:-claude:sonnet}"; [[ $# -gt 0 ]] && shift
# One simulator, kept between runs so the Mac isn't busy booting. Remove it with:
# xcrun simctl delete "Mobile Dive live"
d="$PWD/build/Live"; bridge=
trap '[[ -z "$bridge" ]] || kill $bridge 2>/dev/null || true' EXIT
trap 'exit 1' ALRM TERM INT
mkdir -p "$d"
rm -rf "$d/Live" "$d/Host"
mkdir "$d/Live" "$d/Host"
cp Tests/Live/*.swift iOS/App/KeyboardLayouts.json "$d/Live/"
cp iOS/App/{DiveLog,PhoneMove,LaunchName,Channel,TypingLayout,FlightPolicy,LiveVoice,OwnerAsk,FlightFault,FlightOpening,ScreenPatch,ScreenFrame,ScreenPose,ThermalEnvelope}.swift "$d/Live/"
cp iOS/App/Planner/{PlanStep,ScreenText,PlanExecutor,RouteMemory,PlanPrompt,Provider,MacLink,ChatGPTPlan,ModelLine,PlanCall,Steering}.swift "$d/Live/"
sed -i '' 's/Bundle\.main/Bundle(for: PhoneCapture.self)/' "$d/Live/TypingLayout.swift"
sed -e '/^extension SoloAudio/d' -e '/^extension PhoneSession/,/^}$/d' iOS/App/PhoneCall.swift > "$d/Live/PhoneCall.swift"
cat > "$d/Host/App.swift" <<'S'
import SwiftUI
@main struct Host: App { var body: some Scene { WindowGroup { Color.white } } }
S
port=${PORT:-$((20000 + RANDOM % 20000))}
key=$(node -e 'console.log(crypto.randomBytes(32).toString("base64url"))')
link="mobiledive://mac?h=127.0.0.1&p=$port&k=$key"
# AWAY=name:port asks over the internet route only: the local address leads nowhere.
# PORT says where that route hands on to on this Mac.
[[ -z "${AWAY:-}" ]] || link="mobiledive://mac?h=192.0.2.1&p=9&k=$key&a=$AWAY"
cat > "$d/bridge.mjs" <<S
import { serve } from '$PWD/Bridge/mac.mjs'; import { Claude } from '$PWD/Bridge/claude.mjs'; import { Codex } from '$PWD/Bridge/codex.mjs';
const engines = { claude: new Claude(), codex: new Codex() };
serve(Buffer.from('$key', 'base64url'), engines, { log: l => console.log(l), outside: ${AWAY:+!}false }).listen($port, '127.0.0.1');
process.on('SIGTERM', () => { Object.values(engines).forEach(e => e.close()); process.exit(0); });
S
node "$d/bridge.mjs" > "$d/bridge.log" 2>&1 & bridge=$!
cat > "$d/Live/Vault.swift" <<S
import Foundation
enum ProviderVault {
    static func data(_ name: String) -> Data? { name == "mac" ? try? JSONEncoder().encode(MacPair("$link")) : nil }
    static func write(_ data: Data, _ name: String) throws {}
    static func clear(_ name: String) throws {}
    static func key(_ kind: ProviderKind) -> String? { nil }
    static func ready(_ kind: ProviderKind, _ book: ProviderBook = .saved) -> Bool { kind == .mac }
}
extension LiveChecks { static var book: ProviderBook { var book = ProviderBook(); book.chosen = .mac; book[.mac].model = "$model"; return book } }
S
sed -i '' 's/PlanCall(book: ProviderBook.saved)/PlanCall(book: Self.book)/' "$d/Live/Live.swift"
cat > "$d/project.yml" <<'S'
name: Live
options: {deploymentTarget: {iOS: '27.0'}}
settings: {base: {SWIFT_VERSION: '5.0', SWIFT_STRICT_CONCURRENCY: minimal, GENERATE_INFOPLIST_FILE: YES, SUPPORTED_PLATFORMS: iphonesimulator, PRODUCT_BUNDLE_IDENTIFIER: 'test.$(TARGET_NAME)', TARGETED_DEVICE_FAMILY: '1'}}
targets:
  Host: {type: application, platform: iOS, sources: [Host]}
  LiveChecks: {type: bundle.ui-testing, platform: iOS, sources: [Live], dependencies: [{target: Host}]}
schemes: {Live: {build: {targets: {Host: all, LiveChecks: [test]}}, test: {targets: [LiveChecks]}}}
S
cd "$d"
xcodegen generate >/dev/null
runtime=$(xcrun simctl list runtimes | grep -oE 'com.apple.CoreSimulator.SimRuntime.iOS-27-[0-9]+' | tail -1)
sim=$(xcrun simctl list devices | grep "Mobile Dive live (" | grep -oE '[0-9A-F-]{36}' | head -1 || true)
[[ -n "$sim" ]] || sim=$(xcrun simctl create "Mobile Dive live" com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro "$runtime")
xcrun simctl bootstatus "$sim" -b >/dev/null
[[ "${BOOT_ONLY:-}" ]] && exit
# A test authority for a stand-in relay: CA=file.pem
[[ -z "${CA:-}" ]] || xcrun simctl keychain "$sim" add-root-cert "$CA"
xcodebuild -scheme Live -project Live.xcodeproj -destination "platform=iOS Simulator,id=$sim" -derivedDataPath Derived CODE_SIGNING_ALLOWED=NO build-for-testing > build.log 2>&1 || { grep -E "error:" build.log | sort -u | head -20; exit 1; }
[[ "${BUILD_ONLY:-}" ]] && exit
only=(); for t in "$@"; do only+=("-only-testing:LiveChecks/LiveChecks/$t"); done
xcodebuild -scheme Live -project Live.xcodeproj -destination "platform=iOS Simulator,id=$sim" -derivedDataPath Derived ${only[@]+"${only[@]}"} \
    -collect-test-diagnostics never test-without-building > run.log 2>&1 || true
grep -E "^LIVE|error:|Fatal|Test Case.*(passed|failed)" run.log
echo "Bridge:"; cat bridge.log
echo "Logs in $d"
