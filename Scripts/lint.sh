#!/bin/bash
# Fails when Swift code force unwraps, force casts, force tries or declares an implicitly
# unwrapped optional. Uses the swift-format bundled with Xcode; its layout warnings, which
# no setting turns off, are left out.
set -euo pipefail
cd "$(dirname "$0")/.."

rules='{"version": 1, "rules": {"NeverForceUnwrap": true, "NeverUseForceTry": true, "NeverUseImplicitlyUnwrappedOptionals": true}}'

files=()
while IFS= read -r -d '' file; do
  # A file deleted but not committed yet is still listed.
  if [ -f "$file" ]; then files+=("$file"); fi
done < <(git ls-files -z --cached --others --exclude-standard -- 'Cue/*.swift')
if [ ${#files[@]} -eq 0 ]; then
  echo "No Swift file found."
  exit 1
fi

if ! report=$(xcrun swift-format lint --parallel --configuration "$rules" "${files[@]}" 2>&1); then
  echo "$report" | grep -v ': warning: ' || true
  echo "swift-format could not read the code."
  exit 1
fi

if echo "$report" | grep -E '\[(NeverForceUnwrap|NeverUseForceTry|NeverUseImplicitlyUnwrappedOptionals)\]'; then
  exit 1
fi
echo "${#files[@]} Swift files, no forced unwrap, cast or try."
