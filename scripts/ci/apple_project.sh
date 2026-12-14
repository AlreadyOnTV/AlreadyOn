#!/usr/bin/env bash
set -euo pipefail

project_dir=$1
tool_dir=$(mktemp -d "$RUNNER_TEMP/alreadyon-xcodegen.XXXXXX")
archive="$tool_dir/xcodegen.zip"
# The digest is published on the corresponding GitHub release asset.
curl --fail --silent --show-error --location --retry 3 \
  https://github.com/yonaskolb/XcodeGen/releases/download/2.46.0/xcodegen.zip \
  -o "$archive"
printf '%s  %s\n' 4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806 "$archive" |
  shasum -a 256 -c -
unzip -q "$archive" -d "$tool_dir"
xcodebuild -version
cd "$project_dir"
if [[ ${2:-} == --simulator-fixture ]]; then
  command -v ffmpeg >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 brew install ffmpeg
  mkdir -p Resources
  ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=320x180:rate=24 \
    -f lavfi -i sine=frequency=440:sample_rate=48000 -t 20 \
    -c:v libx264 -pix_fmt yuv420p -c:a aac Resources/household.mp4
fi
"$tool_dir/xcodegen/bin/xcodegen" generate
