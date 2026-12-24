#!/bin/bash
# The iOS sharing panel, as words and places. No phone.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/flight-share.XXXXXXXX")
trap 'rm -r "$work"' EXIT
sed -n '/^struct ScreenItem/,/^}$/p' iOS/App/Planner/ScreenText.swift > "$work/Item.swift"
grep -q 'struct ScreenItem' "$work/Item.swift"
sed -i '' '1i\
import CoreGraphics
' "$work/Item.swift"
swiftc -swift-version 5 -parse-as-library iOS/App/SharePress.swift "$work/Item.swift" Tests/Flight/Share.swift -o "$work/share"
"$work/share"
