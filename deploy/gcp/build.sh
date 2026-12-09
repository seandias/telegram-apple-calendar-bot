#!/usr/bin/env bash
# Builds dist/setup-calbot.sh: the setup script with the bot's code (current commit) inside.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
SHA=$(git rev-parse --short=7 HEAD)
MSG=$(git log -1 --format=%s | tr -d '"$`\\' | cut -c1-80)
mkdir -p dist
OUT=dist/setup-calbot.sh
sed -e "s|__BOT_VERSION__|$SHA|" -e "s|__BOT_VERSION_MESSAGE__|$MSG|" deploy/gcp/setup-template.sh > "$OUT"
git archive --format=tar.gz HEAD -- bot.py event_parser.py icloud_calendar.py watcher.py requirements.txt \
  | base64 -w 76 >> "$OUT"
chmod +x "$OUT"
echo "Built $OUT for $SHA ($MSG)"
