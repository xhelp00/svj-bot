#!/bin/bash
#
# Health watchdog for the SVJ bot.
#
# Why this exists: the bot has gone dark silently twice. Once when the Gemini
# prepay credits ran out — found two days later, from a resident's complaint.
# Once when the WhatsApp session was unlinked — found 32 hours later, by chance.
# Nothing told us either time.
#
# Alerts go through ntfy.sh rather than the bot's own WhatsApp DM, because the
# DM path is dead in exactly the case that matters most: the bot logged out.
#
# Runs from cron. Notifies only when the status CHANGES, so a long outage pages
# once instead of every ten minutes, and recovery is reported too.
#
# The ntfy topic lives in /etc/svj-bot-ntfy.conf, not here — this repo is public
# and anyone who knows a topic name can read its messages.

set -uo pipefail

COMPOSE_DIR="/opt/svj-bot"
STATE_FILE="/var/lib/svj-bot-health.state"
CONF="/etc/svj-bot-ntfy.conf"
WINDOW="15m"          # how far back to read the logs
GEMINI_TOLERANCE=3    # ignore the odd blip, flag a pattern

if [ ! -r "$CONF" ]; then
  echo "healthcheck: missing or unreadable $CONF" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "$CONF"

cd "$COMPOSE_DIR" || exit 1

problems=()

# --- are both containers running? ---
running="$(docker compose ps --services --status running 2>/dev/null)"
for svc in python-api whatsapp-bridge; do
  if ! grep -qx "$svc" <<<"$running"; then
    problems+=("Kontejner $svc neběží.")
  fi
done

# --- does the Python API answer? ---
if ! curl -sf -m 10 http://127.0.0.1:8080/ >/dev/null 2>&1; then
  problems+=("python-api neodpovídá na health endpoint.")
fi

# --- is the WhatsApp session alive? a logged-in client never prints a QR ---
# Counted rather than matched with `grep -q`: -q exits on the first hit, the
# SIGPIPE fails the upstream `docker compose logs`, and pipefail then reports
# the whole pipeline as failed — so the test never fired.
qr=$(docker compose logs whatsapp-bridge --since "$WINDOW" 2>/dev/null \
     | grep -c "Scan this QR")
if [ "${qr:-0}" -gt 0 ]; then
  problems+=("WhatsApp je odhlášený a čeká na naskenování QR kódu.")
fi

# --- is Gemini failing? ---
gem=$(docker compose logs python-api --since "$WINDOW" 2>/dev/null \
      | grep -cE "Gemini error|Classifier error|Fact-check error")
if [ "${gem:-0}" -ge "$GEMINI_TOLERANCE" ]; then
  problems+=("Gemini vrací chyby — $gem za posledních $WINDOW.")
fi

# --- did loading the documents from Drive fail? ---
# No tolerance here, unlike Gemini: the reload runs once or twice a day, so
# three failures could never accumulate inside one window. This is the quiet
# failure mode — with an empty knowledge base the bot keeps answering, it just
# says everything is not in the documents, and nothing looks broken.
drive=$(docker compose logs python-api --since "$WINDOW" 2>/dev/null \
        | grep -cE "\[ERROR\] drive_loader|No documents found")
if [ "${drive:-0}" -gt 0 ]; then
  problems+=("Načtení dokumentů z Drive selhalo — bot může běžet s prázdnou znalostní bází.")
fi

# --- compare with the previous run; notify only on a change ---
if [ "${#problems[@]}" -eq 0 ]; then
  status="OK"
  title="SVJ bot: OK"
  prio="default"
  tags="white_check_mark"
  body="Bot zase jede, vsechny kontroly prosly."
else
  status="FAIL"
  title="SVJ bot: problem"
  prio="urgent"
  tags="rotating_light"
  body="$(printf '%s\n' "${problems[@]}")"
fi

prev="$(cat "$STATE_FILE" 2>/dev/null || echo UNKNOWN)"
printf '%s' "$status" > "$STATE_FILE"

# First ever run only records the state; it does not page.
[ "$prev" = "UNKNOWN" ] && exit 0
[ "$status" = "$prev" ] && exit 0

curl -s -m 15 \
  -H "Title: $title" \
  -H "Priority: $prio" \
  -H "Tags: $tags" \
  --data-binary "$body" \
  "https://ntfy.sh/${NTFY_TOPIC}" >/dev/null
