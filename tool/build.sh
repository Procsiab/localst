#!/usr/bin/env bash
# Analyze every application and test source, then build a debug APK.
set -euo pipefail
cd -- "$(dirname "$0")/.."
if [[ ! -f pubspec.yaml || ! -f lib/main.dart || ! -f lib/cast.dart || ! -f test/cast_test.dart ]] ||
    ! grep -Eq '^name:[[:space:]]+localst[[:space:]]*$' pubspec.yaml; then
  echo 'Run this script from the extracted localst directory containing pubspec.yaml, lib and test.' >&2
  exit 2
fi
if ! command -v flutter >/dev/null; then
  echo 'Flutter is missing from PATH.' >&2
  exit 2
fi
log="$(mktemp ./localst-build-XXXXXX.log)"
printf 'Build log: %s\n' "$log"
exec > >(tee -a "$log") 2>&1
stage='checking the Flutter version'
trap 'status=$?; printf "\nStopped while %s (exit %s). Log: %s\n" "$stage" "$status" "$log" >&2; exit "$status"' ERR
flutter --version
stage='resolving project dependencies'
flutter pub get
stage='analyzing lib and test'
printf '\nChecking all Dart sources under lib/ and test/\n'
flutter analyze --no-pub --no-fatal-infos lib test
stage='running Flutter tests'
flutter test --no-pub --reporter expanded
stage='building the debug APK'
flutter build apk --debug --no-pub
apk=build/app/outputs/flutter-apk/app-debug.apk
stage='checking APK output'
test -s "$apk"
printf '\nAPK ready at %s\n' "$apk"
