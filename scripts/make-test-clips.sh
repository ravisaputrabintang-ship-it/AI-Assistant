#!/bin/bash
# Writes the same question in English, Indonesian and Japanese as AIFF clips,
# spoken by built-in macOS voices, for testing speech-to-text without a microphone.
# usage: scripts/make-test-clips.sh <output dir>
set -euo pipefail
out="${1:?usage: $0 <output dir>}"
mkdir -p "$out"

# voice|file|question
clips=(
  "Samantha|en.aiff|What is on my screen right now?"
  "Damayanti|id.aiff|Apa yang ada di layar saya sekarang?"
  "Kyoko|ja.aiff|今、私の画面には何が表示されていますか？"
)

for entry in "${clips[@]}"; do
  IFS='|' read -r voice file text <<< "$entry"
  if ! say -v '?' | grep -q "^$voice "; then
    echo "missing voice: $voice (System Settings → Accessibility → Spoken Content → System voice → Manage Voices)" >&2
    exit 1
  fi
  say -v "$voice" -o "$out/$file" "$text"
  echo "$out/$file  ($voice): $text"
done
