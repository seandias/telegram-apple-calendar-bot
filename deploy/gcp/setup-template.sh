#!/usr/bin/env bash
# Sets up (or updates) the calendar bot on a Google Cloud free-tier server.
# Run it in Google Cloud Shell:  bash setup-calbot.sh
# Safe to run again later to install a newer version: your settings are kept.
set -euo pipefail

BOT_VERSION="__BOT_VERSION__"
BOT_VERSION_MESSAGE="__BOT_VERSION_MESSAGE__"
VM="calbot"
ZONE="us-central1-a"          # free tier: us-west1, us-central1 or us-east1 only
PROJECT_NAME="Calendar bot"

say()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mStopped:\033[0m %s\n' "$*"; exit 1; }

command -v gcloud >/dev/null || die "Run this in Google Cloud Shell (shell.cloud.google.com)."

WORK="$(mktemp -d)"; chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- unpack the bot's code
ARCHIVE_LINE=$(awk '/^__ARCHIVE_BELOW__$/ {print NR + 1; exit 0}' "$0")
tail -n +"$ARCHIVE_LINE" "$0" | base64 -d > "$WORK/calbot.tgz" || die "This file looks damaged. Download it again."

# ---------------------------------------------------------------- project + billing
say "Finding (or creating) the Google Cloud project"
PROJECT=$(gcloud projects list --filter="name='$PROJECT_NAME'" --format='value(projectId)' --limit=1 2>/dev/null || true)
if [ -z "$PROJECT" ]; then
  PROJECT="calbot-$(date +%s | tail -c 7)$RANDOM"
  gcloud projects create "$PROJECT" --name="$PROJECT_NAME" --quiet
fi
gcloud config set project "$PROJECT" --quiet >/dev/null
echo "Project: $PROJECT"

BILLING=$(gcloud billing projects describe "$PROJECT" --format='value(billingAccountName)' 2>/dev/null || true)
if [ -z "$BILLING" ]; then
  ACC=$(gcloud billing accounts list --filter='open=true' --format='value(name)' --limit=1 2>/dev/null || true)
  [ -n "$ACC" ] || die "No billing account found. Finish the Google Cloud free sign-up (it asks for a card to verify you), then run this again."
  ACC="${ACC#billingAccounts/}"
  gcloud billing projects link "$PROJECT" --billing-account="$ACC" --quiet >/dev/null
  BILLING="billingAccounts/$ACC"
fi

say "Turning on the server service (takes a minute the first time)"
gcloud services enable compute.googleapis.com --quiet

# A $1 budget alert, so you get an email if anything ever starts costing money
if gcloud services enable billingbudgets.googleapis.com --quiet >/dev/null 2>&1; then
  if ! gcloud billing budgets list --billing-account="${BILLING#billingAccounts/}" \
        --format='value(displayName)' 2>/dev/null | grep -qx "Calendar bot alert"; then
    gcloud billing budgets create --billing-account="${BILLING#billingAccounts/}" \
      --display-name="Calendar bot alert" --budget-amount=1USD \
      --threshold-rule=percent=0.01 --threshold-rule=percent=1.0 --quiet >/dev/null 2>&1 \
      && echo "Budget alert set: you'll get an email if charges ever pass 1 cent." \
      || warn "Couldn't set the budget alert automatically (you can add one under Billing > Budgets)."
  fi
fi

# ---------------------------------------------------------------- settings
VM_EXISTS=0
gcloud compute instances describe "$VM" --zone="$ZONE" >/dev/null 2>&1 && VM_EXISTS=1

KEEP_SETTINGS=0
if [ "$VM_EXISTS" = 1 ]; then
  read -rp $'\nThe bot server already exists. Keep its current settings and just update the code? [Y/n] ' ans
  [[ "${ans:-Y}" =~ ^[Nn] ]] || KEEP_SETTINGS=1
fi

if [ "$KEEP_SETTINGS" = 0 ]; then
  say "Your bot settings (typed straight onto the server, not stored anywhere else)"
  read -rsp "Telegram bot token (from @BotFather, hidden as you type): " TG_TOKEN; echo
  [ -n "$TG_TOKEN" ] || die "The bot token is needed."
  read -rp  "Telegram username allowed to use the bot [sean_dias]: " TG_USER; TG_USER="${TG_USER:-sean_dias}"
  read -rp  "Apple ID email [seankdias@gmail.com]: " APPLE_ID; APPLE_ID="${APPLE_ID:-seankdias@gmail.com}"
  read -rsp "Apple app-specific password (xxxx-xxxx-xxxx-xxxx, hidden): " APPLE_PW; echo
  [ -n "$APPLE_PW" ] || die "The app-specific password is needed."
  read -rp  "Calendar to add events to (blank = first one): " CAL_NAME
  read -rp  "NOTIFY_CHAT_ID for alerts (blank if unsure; /start in the bot shows it): " NOTIFY
  read -rp  "Google calendar secret iCal link (optional, blank to skip): " GOOGLE_ICS

  umask 077
  {
    echo "TELEGRAM_BOT_TOKEN=$TG_TOKEN"
    echo "ALLOWED_TELEGRAM_USERNAMES=$TG_USER"
    echo "APPLE_ID=$APPLE_ID"
    echo "APPLE_APP_PASSWORD=$APPLE_PW"
    echo "CALENDAR_NAME=$CAL_NAME"
    echo "NOTIFY_CHAT_ID=$NOTIFY"
    [ -n "$GOOGLE_ICS" ] && echo "EXTRA_ICS_URLS=Google|$GOOGLE_ICS"
    echo "TIMEZONE=Asia/Singapore"
    echo "WATCH_MINUTES=5"
  } > "$WORK/calbot.env"
fi

# ---------------------------------------------------------------- the server
if [ "$VM_EXISTS" = 0 ]; then
  say "Creating the free server (e2-micro, $ZONE, standard disk)"
  gcloud compute instances create "$VM" --zone="$ZONE" \
    --machine-type=e2-micro \
    --image-family=debian-12 --image-project=debian-cloud \
    --boot-disk-type=pd-standard --boot-disk-size=10GB \
    --quiet
fi

say "Connecting to the server (the first time, it may ask you to press Enter for a key)"
for i in $(seq 1 20); do
  gcloud compute ssh "$VM" --zone="$ZONE" --quiet --command=true >/dev/null 2>&1 && break
  [ "$i" = 20 ] && die "Couldn't connect to the server. Wait a minute and run this again."
  sleep 10
done

say "Copying the bot to the server"
FILES=("$WORK/calbot.tgz")
[ -f "$WORK/calbot.env" ] && FILES+=("$WORK/calbot.env")
gcloud compute scp "${FILES[@]}" "$VM:/tmp/" --zone="$ZONE" --quiet

say "Installing (about 2 minutes)"
gcloud compute ssh "$VM" --zone="$ZONE" --quiet --command="sudo bash -s" <<REMOTE
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# 1 GB of swap so installs don't run out of memory on the small server
if [ ! -f /swapfile ]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

apt-get update -qq
apt-get install -y -qq python3-venv >/dev/null

id calbot >/dev/null 2>&1 || useradd --system --home /opt/calbot --shell /usr/sbin/nologin calbot

rm -rf /opt/calbot.new && mkdir -p /opt/calbot.new
tar xzf /tmp/calbot.tgz -C /opt/calbot.new
python3 -m venv /opt/calbot.new/.venv
/opt/calbot.new/.venv/bin/pip install -q --upgrade pip
/opt/calbot.new/.venv/bin/pip install -q -r /opt/calbot.new/requirements.txt
rm -rf /opt/calbot.old; [ -d /opt/calbot ] && mv /opt/calbot /opt/calbot.old
mv /opt/calbot.new /opt/calbot
chown -R calbot:calbot /opt/calbot
rm -f /tmp/calbot.tgz

if [ -f /tmp/calbot.env ]; then
  install -m 600 -o root -g root /tmp/calbot.env /etc/calbot.env
  shred -u /tmp/calbot.env 2>/dev/null || rm -f /tmp/calbot.env
fi
[ -f /etc/calbot.env ] || { echo "No settings on the server yet: run the script again and answer N to keep settings."; exit 1; }

# version shown by /version
sed -i '/^BOT_VERSION=/d;/^BOT_VERSION_MESSAGE=/d' /etc/calbot.env
echo "BOT_VERSION=$BOT_VERSION" >> /etc/calbot.env
echo "BOT_VERSION_MESSAGE=$BOT_VERSION_MESSAGE" >> /etc/calbot.env

cat > /etc/systemd/system/calbot.service <<'UNIT'
[Unit]
Description=Telegram calendar bot
After=network-online.target
Wants=network-online.target

[Service]
User=calbot
WorkingDirectory=/opt/calbot
EnvironmentFile=/etc/calbot.env
ExecStart=/opt/calbot/.venv/bin/python bot.py
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
UNIT

# keep logs small
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=100M\n' > /etc/systemd/journald.conf.d/calbot.conf
systemctl restart systemd-journald

systemctl daemon-reload
systemctl enable calbot >/dev/null 2>&1
systemctl restart calbot
sleep 20
if systemctl is-active --quiet calbot; then
  echo "BOT_RUNNING"
  journalctl -u calbot -n 5 --no-pager -o cat | grep -E "Connected to iCloud|Bot running" || true
else
  echo "BOT_FAILED"
  journalctl -u calbot -n 30 --no-pager -o cat
fi
REMOTE

say "Done"
cat <<EOF
The bot runs on Google's free server now. It restarts by itself if it crashes or the server reboots.

  Check it:     send /version to your bot. It should say: Running: ${BOT_VERSION} ...
  See its log:  gcloud compute ssh $VM --zone=$ZONE --command="sudo journalctl -u calbot -n 50 --no-pager"
  Change a setting (e.g. a new password):
                gcloud compute ssh $VM --zone=$ZONE --command="sudo nano /etc/calbot.env && sudo systemctl restart calbot"

If Telegram shows "Conflict" errors in the log, another copy is still running somewhere (Railway or your Mac). Stop it.
EOF
exit 0
__ARCHIVE_BELOW__
