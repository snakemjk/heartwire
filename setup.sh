#!/bin/bash
#
# setup.sh — installs health-monitor.sh onto this machine and schedules it via cron.
# Run with: sudo bash setup.sh

set -euo pipefail

INSTALL_DIR="/opt/health-monitor"
SCRIPT_NAME="health-monitor.sh"

if [ "$EUID" -ne 0 ]; then
    echo "Please run this with sudo: sudo bash setup.sh"
    exit 1
fi

mkdir -p "$INSTALL_DIR"
mkdir -p /var/lib/health-monitor
touch /var/log/health-monitor.log

cp "$(dirname "$0")/${SCRIPT_NAME}" "${INSTALL_DIR}/${SCRIPT_NAME}"
chmod +x "${INSTALL_DIR}/${SCRIPT_NAME}"

ENV_FILE="${INSTALL_DIR}/health-monitor.env"
if [ ! -f "$ENV_FILE" ]; then
    cat > "$ENV_FILE" <<'EOF'
# Telegram credentials — keep this file out of version control.
TELEGRAM_BOT_TOKEN="PUT_YOUR_BOT_TOKEN_HERE"
TELEGRAM_CHAT_ID="PUT_YOUR_CHAT_ID_HERE"
EOF
    chmod 600 "$ENV_FILE"
fi

if [ -d /etc/logrotate.d ]; then
    cat > /etc/logrotate.d/health-monitor <<'EOF'
/var/log/health-monitor.log /var/log/health-monitor-cron.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
EOF
fi

echo ""
echo "Installed to ${INSTALL_DIR}/${SCRIPT_NAME}"
echo ""
echo "IMPORTANT: edit ${ENV_FILE} and fill in:"
echo "  TELEGRAM_BOT_TOKEN"
echo "  TELEGRAM_CHAT_ID"
echo "(see README.md for how to get these)"
echo ""

# Install cron job: run every 5 minutes
CRON_LINE="*/5 * * * * ${INSTALL_DIR}/${SCRIPT_NAME} >> /var/log/health-monitor-cron.log 2>&1"
( crontab -l 2>/dev/null | grep -v "${SCRIPT_NAME}" ; echo "$CRON_LINE" ) | crontab -

echo "Cron job installed — will run every 5 minutes."
echo "Check current crontab with: crontab -l"
echo ""
echo "Once you've added your Telegram token/chat ID, test it manually with:"
echo "  sudo ${INSTALL_DIR}/${SCRIPT_NAME}"
echo "and then check: tail -f /var/log/health-monitor.log"
