#!/bin/zsh
# Build the split-output FineTune fork (see Helper/README.md) into a signed, staged app.
#   scripts/build-split.sh            build + stage at ~/Library/Caches/finetune-split/stage/FineTune.app
#   scripts/build-split.sh install    also replace /Applications/FineTune.app (original kept once in the cache dir)
# Optional signing env vars: CODESIGN_IDENTITY (default: "-" ad-hoc), CODESIGN_KEYCHAIN.
set -euo pipefail
REPO=${0:A:h:h}
B=${BUILD_CACHE_DIR:-$HOME/Library/Caches/finetune-split}
ID=${CODESIGN_IDENTITY:--}
KC=${CODESIGN_KEYCHAIN:-}
APP=$B/stage/FineTune.app
mkdir -p $B

echo "== xcodebuild"
# The project builds Release with ENABLE_CODE_COVERAGE / CLANG_COVERAGE_MAPPING = YES: coverage counters
# (-profile-generate) in every function, real-time paths included. Off here (re-review 3 max MIN-10).
xcodebuild -project $REPO/FineTune.xcodeproj -scheme FineTune -configuration Release -derivedDataPath $B/DerivedData \
  ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO CLANG_ENABLE_CODE_COVERAGE=NO \
  -skipPackagePluginValidation -skipMacroValidation CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO build > $B/build.log 2>&1 || { grep -E 'error:' $B/build.log | sort -u | head -20; exit 1; }

if nm -m $B/DerivedData/Build/Products/Release/FineTune.app/Contents/MacOS/FineTune | grep -q __llvm_profile; then
  echo "coverage instrumentation still in the binary; stopping" >&2; exit 1
fi

echo "== helper"
clang -O2 -Wall -Wextra -Werror -o $B/FineTuneOutputHelper $REPO/Helper/FineTuneOutputHelper.c -framework CoreAudio -framework CoreFoundation

echo "== stage"
rm -rf $B/stage && mkdir -p $B/stage
ditto $B/DerivedData/Build/Products/Release/FineTune.app $APP
mkdir -p $APP/Contents/Helpers
cp $B/FineTuneOutputHelper $APP/Contents/Helpers/FineTuneOutputHelper

echo "== sign"
sign() {
  if [[ -n "$KC" ]]; then
    codesign --force --keychain "$KC" -s "$ID" "$@"
  else
    codesign --force -s "$ID" "$@"
  fi
}
for f in $APP/Contents/Frameworks/*(N); do sign --deep $f; done
sign -i com.finetuneapp.FineTune.OutputHelper $APP/Contents/Helpers/FineTuneOutputHelper
sign --entitlements $REPO/FineTune/FineTune.entitlements $APP
codesign --verify --deep --strict $APP || { echo "signature check FAILED" >&2; exit 1; }
echo "signature ok: $(codesign -d -r- $APP 2>&1 | tail -1)"

if [[ ${1:-} == install ]]; then
  echo "== install"
  osascript -e 'tell application "FineTune" to quit' 2>/dev/null || true
  for i in {1..20}; do pgrep -x FineTune >/dev/null || break; sleep 0.5; done
  if pgrep -x FineTune >/dev/null; then
    echo "FineTune did not quit within 10 s; /Applications not touched (quit it, then run again)" >&2
    exit 1
  fi
  pkill -x FineTuneOutputHelper 2>/dev/null || true
  if [[ ! -d $B/FineTune-original.app && -d /Applications/FineTune.app ]]; then
    ditto /Applications/FineTune.app $B/FineTune-original.app      # keep official backup once for rolling back
  fi
  rm -rf /Applications/FineTune.app
  ditto $APP /Applications/FineTune.app
  open -g -a /Applications/FineTune.app
  echo "installed and started"
fi
