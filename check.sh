#!/bin/zsh
# Every check a change must pass. CI runs this same script, so a clean run
# here means a clean run there.
#   ./check.sh          everything
#   ./check.sh fast     skip the optimised app build
set -euo pipefail
cd "$(dirname "$0")"

MIN_COVERAGE=85   # percent of lines in TextProcessing.swift
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() { print -P "\n%B==> $1%b"; }

# Fixed versions, verified by checksum, kept in .tools (not in Git).
fetch() { # name, url, sha256
  local name=$1 url=$2 sha=$3 dir=".tools/$1-${3[1,12]}"
  if [[ ! -x "$dir/$name" ]]; then
    rm -rf "$dir"; mkdir -p "$dir"
    curl -fsSL --retry 3 -o "$WORK/$name.pkg" "$url"
    echo "$sha  $WORK/$name.pkg" | shasum -a 256 -c - >/dev/null
    if [[ "$url" == *.zip ]]; then unzip -qo "$WORK/$name.pkg" -d "$dir"
    else tar -xzf "$WORK/$name.pkg" -C "$dir"; fi
  fi
  TOOL="$PWD/$dir/$name"
}

step "Lint Swift"
fetch swiftlint https://github.com/realm/SwiftLint/releases/download/0.65.1/portable_swiftlint.zip \
  c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0
"$TOOL" lint --strict --quiet

step "Lint workflows, scripts and Info.plist"
fetch actionlint https://github.com/rhysd/actionlint/releases/download/v1.7.12/actionlint_1.7.12_darwin_arm64.tar.gz \
  aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f
"$TOOL"
zsh -n build.sh
zsh -n check.sh
plutil -lint Info.plist

step "Scan the history and working files for secrets"
fetch gitleaks https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_darwin_arm64.tar.gz \
  b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5
"$TOOL" git --no-banner --redact --log-level warn .
"$TOOL" dir --no-banner --redact --log-level warn Sources

step "Compile with warnings as errors"
swiftc -Onone -warnings-as-errors -parse-as-library -target arm64-apple-macos26.0 \
  -profile-generate -profile-coverage-mapping Sources/*.swift -o "$WORK/OpenWhisper"

step "Self tests"
LLVM_PROFILE_FILE="$WORK/tests.profraw" "$WORK/OpenWhisper" --selftest > "$WORK/tests.txt" || {
  grep -v '^PASS' "$WORK/tests.txt"; exit 1; }
tail -1 "$WORK/tests.txt"
echo "$(grep -c '^PASS' "$WORK/tests.txt") checks"

step "Coverage of the decision logic"
xcrun llvm-profdata merge -sparse "$WORK/tests.profraw" -o "$WORK/tests.profdata"
COVERED=$(xcrun llvm-cov export -summary-only "$WORK/OpenWhisper" -instr-profile "$WORK/tests.profdata" \
  Sources/TextProcessing.swift | plutil -extract data.0.totals.lines.percent raw -o - -)
printf 'TextProcessing.swift: %.1f%% of lines (minimum %d%%)\n' "$COVERED" "$MIN_COVERAGE"
(( COVERED >= MIN_COVERAGE )) || { echo "Add tests for the new logic."; exit 1; }

if [[ "${1:-}" != fast ]]; then
  step "Build the app"
  ./build.sh
  codesign --verify --strict OpenWhisper.app
  ./OpenWhisper.app/Contents/MacOS/OpenWhisper --selftest | tail -1
  ./OpenWhisper.app/Contents/MacOS/OpenWhisper --version
fi

print -P "\n%F{green}All checks passed.%f"
