#!/bin/zsh
# One-command live acceptance for the Mahjong game.
# Needs the macOS session unlocked and Microsoft Edge installed.
set -e
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
GAME="$ROOT/docs/acceptance/round-09/mahjong.html"
WAIT_STEP="${WAIT_STEP:-540}" open -a "Microsoft Edge" "$GAME"
sleep 2.5
WAIT_STEP="${WAIT_STEP:-540}" python3 -u "$ROOT/tools/qura_live.py" "帮我把当前这局麻将打完，赢下这一局" | tee /tmp/qura_mahjong.out
echo "--- protocol check ---"
python3 "$ROOT/tools/check_mahjong.py" "$HOME/Library/Logs/Qura/trace.jsonl"
