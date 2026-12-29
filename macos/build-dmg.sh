#!/bin/sh
# Собирает образ диска Perimetr-Cloud-<версия>-macos-arm64.dmg для выпуска.
#
#   sh macos/build-dmg.sh
#
# Работает от обычного пользователя на Mac с Apple silicon (arm64) и Xcode.
# Flutter скачивается в папку .sdk рядом с программой и проверяется по SHA-256.
set -eu
umask 022
export LC_ALL=en_US.UTF-8
export COPYFILE_DISABLE=1
unset CDPATH
macos_dir=$(cd "$(dirname "$0")" && pwd -P)
here=$(dirname "$macos_dir")

FLUTTER=3.50.4
SHA256_ARM64=1a2b7f8d79929ac65234d9e779f88be6f7ef94b1244abd694637c371ed72f8ed
ARCHIVES=https://storage.googleapis.com/flutter_infra_release/releases/stable/macos

NAME='Периметр Облако'
BUNDLE=org.interx.perimetr.cloud
MACOS=14
SDK_MB=9000
BUILD_MB=3000

sdk=$here/.sdk
flutter=$sdk/flutter-$FLUTTER

stop() {
  printf '\nОстановлено: %s\n' "$1" >&2
  exit 1
}

bundle_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || :; }

find_xcode() {
  selected=$(xcode-select -p 2>/dev/null || :)
  for DEVELOPER_DIR in "${DEVELOPER_DIR-}" "$selected" /Applications/Xcode.app/Contents/Developer; do
    [ -d "$DEVELOPER_DIR/Platforms/MacOSX.platform" ] || continue
    export DEVELOPER_DIR
    return 0
  done
  unset DEVELOPER_DIR
  return 1
}

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] ||
  stop 'нужен Mac с процессором Apple silicon (arm64).'
[ "$(id -u)" != 0 ] || stop 'запустите от обычного пользователя, без sudo.'
release=$(sw_vers -productVersion)
[ "${release%%.*}" -ge $MACOS ] || stop "нужна macOS $MACOS или новее, здесь $release."
find_xcode || stop 'нет Xcode. Установите Xcode из App Store и один раз откройте его.'
xcodebuild -license check >/dev/null 2>&1 || stop 'откройте Xcode и примите лицензионное соглашение.'
xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || stop 'откройте Xcode и дождитесь установки его компонентов.'
xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 || stop 'в Xcode нет компонентов macOS.'

version=$(sed -n 's/^version:[[:space:]]*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' "$here/pubspec.yaml" | head -n 1)
[ -n "$version" ] || stop 'в pubspec.yaml нет версии.'

want=$BUILD_MB
[ -d "$flutter" ] || want=$((want + SDK_MB))
free=$(df -Pm "$here" | awk 'NR == 2 { print $4 }')
[ "$free" -ge "$want" ] || stop "на диске свободно $free МБ, для сборки нужно $want МБ."

mkdir -p "$sdk"
if [ ! -d "$flutter" ]; then
  archive=flutter_macos_arm64_$FLUTTER-stable.zip
  echo "Скачиваем Flutter $FLUTTER"
  part=$sdk/part
  rm -rf "$part"
  mkdir -p "$part"
  curl -fL --proto '=https' --retry 3 --progress-bar -o "$part/$archive" "$ARCHIVES/$archive" ||
    stop 'Flutter не скачался.'
  [ "$(shasum -a 256 "$part/$archive" | cut -d' ' -f1)" = "$SHA256_ARM64" ] ||
    stop 'контрольная сумма Flutter не совпала.'
  ditto -x -k "$part/$archive" "$part/new" || stop 'Flutter не распаковался.'
  mv "$part/new/flutter" "$flutter"
  rm -rf "$part"
fi

echo "Собираем программу $version"
log=$sdk/build-dmg.log
export PUB_CACHE="$sdk/pub-cache" XDG_CONFIG_HOME="$sdk/config" FLUTTER_SUPPRESS_ANALYTICS=true CI=true
unset FLUTTER_ROOT PUB_HOSTED_URL FLUTTER_STORAGE_BASE_URL DYLD_INSERT_LIBRARIES
rm -rf "$here/build"
(
  cd "$here"
  "$flutter/bin/flutter" --suppress-analytics pub get --enforce-lockfile &&
    "$flutter/bin/flutter" --suppress-analytics build macos --release
) >"$log" 2>&1 || {
  tail -n 20 "$log" >&2
  stop "сборка не удалась. Полный журнал: $log"
}

built=$here/build/macos/Build/Products/Release/$NAME.app
codesign --verify --deep --strict "$built" 2>/dev/null || stop 'у собранной программы неверная подпись.'
[ "$(bundle_of "$built")" = "$BUNDLE" ] || stop 'собрана не та программа.'

stage=$here/build/dmg-stage
rm -rf "$stage"
mkdir -p "$stage"
ditto "$built" "$stage/$NAME.app"
if [ -f "$here/LICENSE" ]; then cp "$here/LICENSE" "$stage/LICENSE.txt"; fi

dmg=$here/build/Perimetr-Cloud-$version-macos-arm64.dmg
hdiutil create -volname "$NAME $version" -srcfolder "$stage" -ov -format UDZO -quiet "$dmg"
rm -rf "$stage"
[ -f "$dmg" ] || stop 'образ диска не появился.'

sum=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
echo "Готово: $dmg"
echo "SHA-256: $sum"
