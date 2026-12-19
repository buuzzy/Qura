#!/bin/bash
# Local development only. No DMG, installer, dependency downloads or permission resets.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
OUT="$ROOT/build"
APP="$OUT/Qura.app"
MODE="${1:-run}"
fail() { printf '%s\n' "$*" >&2; exit 1; }
case "$MODE" in
  run|build|test|doctor) [ "$#" -le 1 ] || fail '参数过多，请运行 bash dev.sh help' ;;
  lab)
    shift
    RAW=0
    if [ "${1:-}" = --jsonl ]; then RAW=1; shift; fi
    if [ "$#" -eq 0 ]; then set -- demo; fi
    if [ "$RAW" = 1 ] && [ "$1" = models ]; then fail 'models 只返回目录摘要，不接受 --jsonl。'; fi
    case "$1" in
      demo) [ "$#" -eq 1 ] || fail 'demo 仅支持离线演练。' ;;
      models|holo|qwen|compare)
        if [ "$#" -eq 2 ] && [ "$2" = --online ]; then :
        elif [ "$#" -eq 3 ] && [ "$1" != models ] && [ "$2" = --suite ] && [ "$3" = --online ]; then :
        else fail '联网测试必须明确指定 --online，参见 bash dev.sh help。'; fi ;;
      *) fail '未知实验命令，请运行 bash dev.sh help' ;;
    esac
    # Keep build messages out of the optional machine-readable result stream.
    exec 3>&1 1>&2
    ;;
  help|-h|--help)
    printf '%s\n' 'bash dev.sh [run|build|test|doctor|lab]' \
      'run: 首次构建或复用同一路径的应用并打开；仅修改 core/ 时按住 Option 打开更多，选「开发者工具 → 重载核心」。' \
      'build: 仅在本机原生源码或签名选项变动时构建；改动前先退出正在运行的 Qura。' \
      'test: 离线 Python 测试；Apple Silicon 上同时编译原生代码并执行离线自测。' \
      'doctor: 检查环境，不读密钥、不申请系统权限。' \
      'lab demo: 离线合成界面与模拟落点；不使用真实桌面或 Key。' \
      'lab models --online: 读本机 Holo Key，向 H 查询模型目录，不推理。' \
      'lab holo|qwen|compare [--suite] --online: 仅发送合成图和目标。每模型默认 1 次，--suite 最多 6 次。Qwen VL 使用高清输入，可能增加费用。' \
      'lab --jsonl demo 或 lab --jsonl compare --suite --online：仅输出逐例 JSON 行，构建消息与错误走 stderr。' \
      '可选：QURA_PYTHON 指定 Python 绝对路径；QURA_SIGN_ID 指定本机签名身份或 -。'
    exit 0 ;;
  *) fail '未知参数，请运行 bash dev.sh help' ;;
esac

# Check the toolchain before invoking Apple's python3 stub on an unprepared Mac.
if [ "$(uname -s)" = Darwin ]; then
  xcode-select -p >/dev/null 2>&1 || fail '未找到 Apple 开发工具。请先在已配置 Xcode 或 Command Line Tools 的 Mac 上运行。'
fi
PY="${QURA_PYTHON:-}"
if [ -z "$PY" ]; then
  PY="$(command -v python3 || command -v python || true)"
fi
[ -n "$PY" ] && [ -x "$PY" ] || fail '需要可运行的 Python 3.9+；可用 QURA_PYTHON 指定路径。'
"$PY" -I -B -S -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || fail '需要 Python 3.9 或更新版本。'
if [ "$MODE" = test ]; then
  "$PY" -I -B -S -m unittest discover -s "$ROOT/tests" -p 'test_*.py' -v
fi
if [ "$(uname -s)" != Darwin ]; then
  if [ "$MODE" = test ]; then
    printf '%s\n' '非 macOS：仅运行了 Python 离线测试，未编译或运行 Swift。'
    exit 0
  fi
  fail 'Qura 原生应用需在 Apple Silicon Mac 上构建；仅离线测试可跨平台。'
fi
[ "$(uname -m)" = arm64 ] || fail '请使用 Apple Silicon 原生终端，不要在 Rosetta 下构建。'
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail '需要 macOS 14 或更新版本。'
PY="$("$PY" -I -B -S -c 'import os,sys; print(os.path.abspath(sys.executable))')"
[ -x "$PY" ] && [[ "$PY" = /* ]] || fail '无法确定 Python 解释器的绝对路径。'
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC="$(xcrun --sdk macosx --find swiftc)"
SDK_VER="$(xcrun --sdk macosx --show-sdk-version)"
[ "${SDK_VER%%.*}" -ge 14 ] || fail '需要 macOS 14+ SDK。'
SIGN='-'
if [ -f "$OUT/last-sign-id" ]; then SIGN="$(<"$OUT/last-sign-id")"; fi
SIGN="${QURA_SIGN_ID:-$SIGN}"
if [ "$MODE" = doctor ]; then
  printf 'macOS %s · %s · SDK %s\n' "$(sw_vers -productVersion)" "$(uname -m)" "$SDK_VER"
  "$SWIFTC" --version
  "$PY" -I -B -S --version
  /usr/bin/plutil -lint "$ROOT/mac/Info.plist"
  if [ "$SIGN" = '-' ]; then printf '%s\n' '签名：临时（原生重编译可能重新授权）。'; else printf '%s\n' '签名：指定的本机身份。'; fi
  if [ -d "$APP" ]; then /usr/bin/codesign --verify --strict --verbose=2 "$APP"; fi
  exit 0
fi
[ ! -L "$OUT" ] || fail 'build 不能是符号链接。'
mkdir -p "$OUT"
[ ! -L "$APP" ] || fail 'Qura.app 不能是符号链接。'
# Offline checks use a separate path file so trying a different interpreter in
# test mode cannot change the one used by an existing app on its next reload.
PYFILE="$OUT/python-path"
if [ "$MODE" = test ]; then PYFILE="$OUT/test-python-path"; fi
PYTMP="$(mktemp "$OUT/python-path.XXXXXXXX")"
printf '%s\n' "$PY" > "$PYTMP"
mv -f "$PYTMP" "$PYFILE"
SOURCES=()
for f in "$ROOT"/mac/*.swift; do
  if [ "${f##*/}" != main.swift ]; then SOURCES+=("$f"); fi
done
FLAGS=(-parse-as-library -swift-version 5 -target arm64-apple-macosx14.0 -sdk "$SDK" -module-cache-path "$OUT/modules"
       -framework AppKit -framework AVFoundation -framework AVKit -framework CryptoKit -framework CoreMedia -framework CoreImage -framework ApplicationServices -framework Carbon -framework CoreGraphics
       -framework CoreText -framework CoreVideo -framework ImageIO -framework ScreenCaptureKit -framework Security -framework ServiceManagement -framework UniformTypeIdentifiers)
/usr/bin/plutil -lint "$ROOT/mac/Info.plist"
if [ "$MODE" = test ]; then
  "$SWIFTC" "${FLAGS[@]}" -typecheck "${SOURCES[@]}" "$ROOT/mac/main.swift"
  "$SWIFTC" "${FLAGS[@]}" "${SOURCES[@]}" "$ROOT/tests/MacChecks.swift" -o "$OUT/OfflineChecks"
  "$OUT/OfflineChecks" "$OUT" | "$PY" -I -B -S -X utf8 "$ROOT/tools/score.py"
  printf '%s\n' 'Mac 离线检查通过；未测试设备权限、真实模型或点击。'
  exit 0
fi
# Changes in core/, docs/ and tests/ deliberately do not enter this fingerprint.
STAMP="$( { /usr/bin/shasum -a 256 "$ROOT"/mac/*.swift "$ROOT/mac/Info.plist"; printf '%s\n' "$SIGN" "${FLAGS[@]}"; } | /usr/bin/shasum -a 256 | cut -d' ' -f1 )"
if [ ! -x "$APP/Contents/MacOS/Qura" ] || [ ! -f "$OUT/native.sha256" ] || [ "$(<"$OUT/native.sha256")" != "$STAMP" ]; then
  if /usr/bin/pgrep -x Qura >/dev/null; then fail 'Qura 正在运行。请在菜单退出，再构建原生改动。'; fi
  STAGE="$(mktemp -d "$OUT/stage.XXXXXXXX")"
  NEXT="$STAGE/Qura.app"
  mkdir -p "$NEXT/Contents/MacOS" "$NEXT/Contents/Resources"
  cp "$ROOT/mac/Info.plist" "$NEXT/Contents/Info.plist"
  "$SWIFTC" "${FLAGS[@]}" -module-name Qura "${SOURCES[@]}" "$ROOT/mac/main.swift" -o "$NEXT/Contents/MacOS/Qura"
  if [ "$SIGN" = '-' ]; then printf '%s\n' '使用临时签名，原生重编后系统可能要求重新授权。'; fi
  /usr/bin/codesign --force --sign "$SIGN" --timestamp=none "$NEXT"
  /usr/bin/codesign --verify --strict --verbose=2 "$NEXT"
  if [ -e "$APP" ]; then mv "$APP" "$STAGE/previous.bundle"; fi
  if ! mv "$NEXT" "$APP"; then
    if [ -d "$STAGE/previous.bundle" ]; then mv "$STAGE/previous.bundle" "$APP"; fi
    fail '未能替换应用，请检查 build 目录。'
  fi
  printf '%s\n' "$SIGN" > "$OUT/last-sign-id"
  printf '%s\n' "$STAMP" > "$OUT/native.sha256"
  rm -rf -- "$STAGE"
  printf '原生应用已构建：%s\n' "$APP"
else
  /usr/bin/codesign --verify --strict "$APP"
  printf '%s\n' '复用现有签名应用，未重新编译。若改了 Python，请在悬浮菜单选择「重载核心」。'
fi
if [ "$MODE" = lab ]; then
  BIN="$APP/Contents/MacOS/Qura"
  if [ "$RAW" = 1 ] || [ "$1" = models ]; then
    exec "$BIN" --qura-lab "$@" >&3 3>&-
  fi
  # Never catch an error by retrying an online command. PIPESTATUS retains
  # the app's status even when it stops before producing its first record.
  [ -r "$ROOT/tools/score.py" ] || fail '未找到离线评分脚本，未启动测试。'
  set +e
  "$BIN" --qura-lab "$@" 3>&- | "$PY" -I -B -S -X utf8 "$ROOT/tools/score.py" >&3 3>&-
  RESULT=("${PIPESTATUS[@]}")
  set -e
  if [ "${RESULT[0]}" -ne 0 ]; then exit "${RESULT[0]}"; fi
  exit "${RESULT[1]}"
fi
if [ "$MODE" = run ]; then /usr/bin/open "$APP"; fi
