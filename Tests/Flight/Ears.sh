#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/flight-ears.XXXXXX")
trap 'rm -r "$work"' EXIT
index=0
for words in "Turn on dark mode." "How much storage do I have left?" "Open Maps."; do
    index=$((index + 1))
    say -v Samantha -r 175 -o "$work/$index.wav" --data-format=LEI16@48000 "$words"
done
echo 'protocol VoiceInput: AnyObject { func pushPCM(_ pcm: Data); var deliveredFrames: UInt { get }; var droppedFrames: UInt { get } }' > "$work/Voice.swift"
sed -i '' '1s/^/import Foundation\n/' "$work/Voice.swift"
swiftc -swift-version 5 -parse-as-library iOS/App/LiveVoice.swift iOS/App/Planner/VoiceGate.swift iOS/App/Planner/LocalEars.swift "$work/Voice.swift" Tests/Flight/Ears.swift -o "$work/ears"
"$work/ears" "$work"/[123].wav
