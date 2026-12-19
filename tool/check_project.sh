#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
flutter_bin="${FLUTTER_BIN:-flutter}"
if ! command -v "$flutter_bin" >/dev/null 2>&1; then
  echo 'Flutter SDK not found. Set FLUTTER_BIN or add Flutter to PATH.' >&2
  exit 1
fi
if ! grep -Eq '^name:[[:space:]]+mobileapp_purchase_sdk[[:space:]]*$' pubspec.yaml; then
  echo 'The root pubspec package name must remain mobileapp_purchase_sdk.' >&2
  exit 1
fi
"$flutter_bin" --version
"$flutter_bin" pub get
(cd example && "$flutter_bin" pub get)
"$flutter_bin" analyze
"$flutter_bin" test
(cd example && "$flutter_bin" analyze)
