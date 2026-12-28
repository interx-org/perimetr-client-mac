#!/bin/sh
# Собирает «Периметр Облако» из этой папки, ставит в ~/Applications и открывает.
#
#   ./install.sh
#
# Работает от обычного пользователя. Flutter скачивается в папку .sdk рядом с
# этим файлом, больше ничего в системе не меняется. Если чего-то не хватает,
# скрипт называет шаг и останавливается до первых изменений.
set -eu
umask 022
export LC_ALL=en_US.UTF-8
unset CDPATH
here=$(cd "$(dirname "$0")" && pwd -P)

FLUTTER=3.50.4
SHA256_ARM64=1a2b7f8d79929ac65234d9e779f88be6f7ef94b1244abd694637c371ed72f8ed
SHA256_X64=e8bda45ddb055a6358e5d466f98390a713e52de3703980fd248e9660be03a539
ARCHIVES=https://storage.googleapis.com/flutter_infra_release/releases/stable/macos

NAME='Периметр Облако'
BUNDLE=org.interx.perimetr.cloud
MACOS=14
SDK_MB=9000
BUILD_MB=3000

folder=$HOME/Applications
app=$folder/$NAME.app
sdk=$here/.sdk
flutter=$sdk/flutter-$FLUTTER
stamp=$sdk/installed

missing=
need() {
  missing="$missing
- $1
    $2
"
}
stop() {
  printf '\nОстановлено: %s\n' "$1" >&2
  exit 1
}

running() { pgrep -f "^$app/Contents/MacOS/" >/dev/null 2>&1; }
bundle_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || :; }
# Подпись меняется с каждым отличием в программе, поэтому узнаёт точную сборку.
build_of() { codesign -d -vvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }

# Что именно собрано: точный коммит. Пусто, если файлы изменены или это не клон.
source_now() {
  git -C "$here" rev-parse --show-prefix >/dev/null 2>&1 || return 0
  [ -z "$(git -C "$here" status --porcelain -- . 2>/dev/null)" ] || return 0
  git -C "$here" rev-parse 'HEAD:./' 2>/dev/null || :
}

find_xcode() {
  selected=$(xcode-select -p 2>/dev/null || :)
  for DEVELOPER_DIR in "${DEVELOPER_DIR-}" "$selected" /Applications/Xcode.app/Contents/Developer; do
    # У инструментов командной строки xcodebuild есть, но собирать он не умеет.
    [ -d "$DEVELOPER_DIR/Platforms/MacOSX.platform" ] || continue
    # Только для этого скрипта: выбранный в системе Xcode не меняется.
    export DEVELOPER_DIR
    return 0
  done
  unset DEVELOPER_DIR
  return 1
}

check() {
  [ "$(uname -s)" = Darwin ] || stop 'этот скрипт работает только на macOS.'
  [ "$(id -u)" != 0 ] || stop 'запустите от обычного пользователя, без sudo.'
  case $(uname -m) in
    arm64) archive=flutter_macos_arm64_$FLUTTER-stable.zip sha=$SHA256_ARM64 ;;
    x86_64) archive=flutter_macos_$FLUTTER-stable.zip sha=$SHA256_X64 ;;
    *) stop "неизвестный процессор $(uname -m)." ;;
  esac

  version=$(sw_vers -productVersion)
  [ "${version%%.*}" -ge $MACOS ] ||
    need "Нужна macOS $MACOS или новее, здесь $version." 'Системные настройки → Основные → Обновление ПО'

  if ! find_xcode; then
    need 'Нет Xcode. Инструментов командной строки недостаточно.' \
      'Установите Xcode из App Store и один раз откройте его'
  elif ! xcodebuild -license check >/dev/null 2>&1; then
    need 'Не принято соглашение Xcode.' 'Откройте Xcode и примите соглашение'
  elif ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
    need 'Xcode ещё не закончил установку своих частей.' 'Откройте Xcode и дождитесь окна приветствия'
  elif ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    need 'В Xcode нет частей для сборки программ macOS.' 'Xcode → Settings → Components → macOS'
  fi

  want=$BUILD_MB
  [ -d "$flutter" ] || want=$((want + SDK_MB))
  free=$(df -Pm "$here" | awk 'NR == 2 { print $4 }')
  [ "$free" -ge $want ] ||
    need "На диске свободно $free МБ, для сборки нужно $want МБ." 'Освободите место на диске'

  if [ -e "$app" ] && [ "$(bundle_of "$app")" != $BUNDLE ]; then
    need "$app — это другая программа." 'Переместите её из папки ~/Applications'
  fi
  if running; then
    need "«${NAME}» сейчас открыта." 'Закройте документы и завершите программу: Command-Q'
  fi

  [ -z "$missing" ] || stop "не хватает следующего. Ничего не изменено.
$missing
Сделайте это и запустите ./install.sh ещё раз."
}

get_flutter() {
  [ ! -d "$flutter" ] || return 0
  echo "Скачиваем Flutter $FLUTTER, около 2 ГБ"
  part=$sdk/part
  rm -rf "$part"
  mkdir -p "$part"
  curl -fL --proto '=https' --retry 3 --progress-bar -o "$part/$archive" "$ARCHIVES/$archive" ||
    stop 'Flutter не скачался. Проверьте интернет и повторите.'
  [ "$(shasum -a 256 "$part/$archive" | cut -d' ' -f1)" = "$sha" ] ||
    stop 'скачанный Flutter не совпал с ожидаемой контрольной суммой. Он не используется.'
  echo 'Распаковываем'
  ditto -x -k "$part/$archive" "$part/new" || stop 'Flutter не распаковался.'
  mv "$part/new/flutter" "$flutter"
  rm -rf "$part"
}

build() {
  echo 'Собираем программу, первый раз это несколько минут'
  log=$sdk/build.log
  # Настройки и пакеты Flutter тоже остаются в .sdk.
  export PUB_CACHE="$sdk/pub-cache" XDG_CONFIG_HOME="$sdk/config" FLUTTER_SUPPRESS_ANALYTICS=true CI=true
  unset FLUTTER_ROOT PUB_HOSTED_URL FLUTTER_STORAGE_BASE_URL DYLD_INSERT_LIBRARIES
  # Повторная сборка не обновляет подпись, если изменился только код на Dart.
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
  [ "$(bundle_of "$built")" = $BUNDLE ] || stop 'собрана не та программа.'
}

place() {
  running && stop "«${NAME}» открыли во время сборки. Завершите её и запустите ./install.sh ещё раз."
  mkdir -p "$folder"
  fresh=$folder/.$BUNDLE.new
  old=$folder/.$BUNDLE.old
  rm -rf "$fresh"
  ditto "$built" "$fresh"
  # Если прошлую замену прервали, рабочая программа лежит в $old.
  if [ -e "$app" ]; then
    rm -rf "$old"
    mv "$app" "$old"
  fi
  mv "$fresh" "$app" || {
    [ ! -e "$old" ] || mv "$old" "$app"
    stop "не удалось записать в $folder."
  }
  rm -rf "$old"
  printf '%s %s\n' "$now" "$(build_of "$app")" >"$stamp"
}

check
now=$(source_now)
if [ -n "$now" ] && [ -d "$app" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$now $(build_of "$app")" ]; then
  echo "«${NAME}» уже собрана из этой версии."
else
  update=
  [ ! -d "$app" ] || update=1
  mkdir -p "$sdk"
  get_flutter
  build
  place
  echo "Готово: $app"
  [ -z "$update" ] || echo 'После обновления программа один раз спросит пароль. Папки на этом Mac сохраняются.'
fi
open "$app"
