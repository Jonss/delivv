#!/usr/bin/env bash
#
# sendtest.sh — measure how this host actually behaves when sending mail.
#
# WARNING: this sends real email. Unlike preflight.sh it is NOT safe to run
# casually. Every message to a major provider from a cold IP without DKIM
# costs a little reputation, and reputation has no undo.
#
# Two phases:
#   1. Connection probe — EHLO/QUIT handshakes, no messages. Detects
#      connection-level throttling and tarpitting.
#   2. Message burst    — N real messages. Detects per-message throttling and
#      gives you a real Authentication-Results header to read.
#
# Usage:
#   ./sendtest.sh --conn-only --to you@gmail.com --from test@send.example.com
#   ./sendtest.sh --to you@gmail.com --from test@send.example.com --count 3
#
# Dependencies (Debian/Ubuntu):
#   apt-get install -y dnsutils netcat-openbsd openssl
#
# CHANGELOG
#   v2 — The v1 header claimed the connection phase had "zero reputation cost".
#        That was wrong, and measuring it proved it: twenty rapid connections
#        to Gmail's MX from a cold IP returned banners at ~50ms for the first
#        five, ~8s for the next five, then silence. Twenty TCP connections in a
#        burst is itself a behavioural signal — no legitimate sender does that.
#        The probe now defaults to 8 connections spaced 3s apart, and says so.
#
# License: MIT

set -uo pipefail

TO=""
FROM=""
COUNT=3
CONN_ONLY=0
CONN_BURST=8
CONN_DELAY=3
EHLO_NAME="$(hostname -f 2>/dev/null || hostname)"
OUTDIR="./sendtest-$(date +%Y%m%d-%H%M%S)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --to)         TO="$2"; shift 2 ;;
    --from)       FROM="$2"; shift 2 ;;
    --count)      COUNT="$2"; shift 2 ;;
    --ehlo)       EHLO_NAME="$2"; shift 2 ;;
    --conn-only)  CONN_ONLY=1; shift ;;
    --burst)      CONN_BURST="$2"; shift 2 ;;
    --delay)      CONN_DELAY="$2"; shift 2 ;;
    -h|--help)    sed -n '2,30p' "$0"; exit 0 ;;
    *)            echo "unknown argument: $1"; exit 1 ;;
  esac
done

if [[ -t 1 ]]; then
  G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=""; Y=""; R=""; B=""; N=""
fi

ok()    { printf '%s  PASS%s  %s\n' "$G" "$N" "$1"; }
warn()  { printf '%s  WARN%s  %s\n' "$Y" "$N" "$1"; }
bad()   { printf '%s  FAIL%s  %s\n' "$R" "$N" "$1"; }
info()  { printf '        %s\n' "$1"; }
head_() { printf '\n%s== %s ==%s\n' "$B" "$1" "$N"; }

now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

# ---------------------------------------------------------------------------
head_ "0. Sanity"
# ---------------------------------------------------------------------------

for cmd in dig nc openssl; do
  command -v "$cmd" >/dev/null 2>&1 || {
    bad "missing $cmd — apt-get install -y dnsutils netcat-openbsd openssl"; exit 1; }
done
ok "dig, nc and openssl available"

if [[ -z "$TO" ]]; then
  bad "--to is required. Use A MAILBOX YOU CONTROL."
  info "Sending test mail to someone else's address is spam, and burns your IP."
  exit 1
fi

if [[ -z "$FROM" ]]; then
  bad "--from is required."
  info "Use a domain you own. Do not use the VPS provider's default hostname —"
  info "that domain is theirs, and sending as it is spoofing."
  exit 1
fi

FROM_DOMAIN="${FROM##*@}"
TO_DOMAIN="${TO##*@}"

MX=$(dig +short MX "$TO_DOMAIN" 2>/dev/null | sort -n | head -1 | awk '{print $2}' | sed 's/\.$//')
[[ -z "$MX" ]] && { bad "could not resolve MX for $TO_DOMAIN"; exit 1; }
ok "destination: $TO via $MX"

IP4=$(curl -4 -s --max-time 10 https://api.ipify.org || true)
ok "sending from: $IP4 announcing $EHLO_NAME"

SPF=$(dig +short TXT "$FROM_DOMAIN" 2>/dev/null | grep -i 'v=spf1' | head -1)
if [[ -z "$SPF" ]]; then
  warn "$FROM_DOMAIN has no SPF record"
  info "Messages will likely land in spam. That is experiment data, not failure."
elif [[ -n "$IP4" ]] && grep -q "$IP4" <<<"$SPF"; then
  ok "SPF authorises this IP: $(cut -c1-55 <<<"$SPF")"
else
  warn "SPF exists but does not name this IP directly: $(cut -c1-55 <<<"$SPF")"
  info "It may still pass via an include. If it resolves to a hard fail, that is"
  info "WORSE than no SPF — an explicit fail is the strongest forgery signal."
fi

DKIM_HINT=$(dig +short TXT "default._domainkey.$FROM_DOMAIN" 2>/dev/null | head -1)
[[ -z "$DKIM_HINT" ]] && info "no DKIM at default._domainkey — expected until week 3"

mkdir -p "$OUTDIR"
info "transcripts in $OUTDIR/"

# ---------------------------------------------------------------------------
head_ "1. Connection probe"
# ---------------------------------------------------------------------------

info "$CONN_BURST handshakes, ${CONN_DELAY}s apart. No messages are sent."
info "Spacing is deliberate: a rapid burst is itself a behavioural signal, and"
info "a cold IP gets tarpitted for it. This phase is low-cost, not free."
printf '\n'

CONN_FAIL=0
FIRST_SLOW=0
BASELINE=0

for i in $(seq 1 "$CONN_BURST"); do
  t0=$(now_ms)
  reply=$(printf 'EHLO %s\r\nQUIT\r\n' "$EHLO_NAME" \
            | timeout 20 nc -w 8 "$MX" 25 2>/dev/null || true)
  t1=$(now_ms)
  elapsed=$(( t1 - t0 ))

  if [[ -z "$reply" ]]; then
    printf '  %2d  %6dms  %sNO RESPONSE%s\n' "$i" "$elapsed" "$R" "$N"
    CONN_FAIL=$(( CONN_FAIL + 1 ))
    (( FIRST_SLOW == 0 )) && FIRST_SLOW=$i
  else
    code=$(grep -m1 -oE '^[0-9]{3}' <<<"$reply" | head -1)
    (( i == 1 )) && BASELINE=$elapsed

    # More than 4x the first connection is the tarpit signature.
    if (( BASELINE > 0 && elapsed > BASELINE * 4 )); then
      printf '  %2d  %6dms  %s%s  <- %dx baseline%s\n' \
        "$i" "$elapsed" "$Y" "${code:-???}" "$(( elapsed / BASELINE ))" "$N"
      (( FIRST_SLOW == 0 )) && FIRST_SLOW=$i
    else
      printf '  %2d  %6dms  %s%s%s\n' "$i" "$elapsed" "$G" "${code:-???}" "$N"
    fi
  fi

  (( i < CONN_BURST )) && sleep "$CONN_DELAY"
done

printf '\n'
if (( CONN_FAIL == 0 && FIRST_SLOW == 0 )); then
  ok "all $CONN_BURST handshakes answered at a steady latency"
  info "No tarpitting at this pace. Baseline: ${BASELINE}ms."
elif (( FIRST_SLOW > 0 )); then
  warn "latency climbed from connection $FIRST_SLOW onward"
  info "That is tarpitting: the server stalls instead of refusing, and emits no"
  info "error code. It must be inferred from latency, never from a reply code."
  info "Correct response is to stop this destination, not to retry the message."
fi

if (( CONN_ONLY )); then
  printf '\n%s--conn-only: stopping here. Nothing was sent.%s\n' "$B" "$N"
  exit 0
fi

# ---------------------------------------------------------------------------
head_ "2. Message burst (real sending)"
# ---------------------------------------------------------------------------

printf '\n%sAbout to send %d real message(s) from %s to %s.%s\n' \
  "$B" "$COUNT" "$FROM" "$TO" "$N"
printf 'Each one costs a little reputation on a cold IP. Continue? [y/N] '
read -r CONFIRM
[[ "$CONFIRM" =~ ^[yY]$ ]] || { echo "Aborted."; exit 0; }

send_one() {
  local n=$1 log="$OUTDIR/msg-$(printf '%02d' "$n").log"
  local msgid="test-$(date +%s)-$n@$FROM_DOMAIN"

  {
    sleep 1
    printf 'EHLO %s\r\n' "$EHLO_NAME";     sleep 1
    printf 'MAIL FROM:<%s>\r\n' "$FROM";   sleep 1
    printf 'RCPT TO:<%s>\r\n' "$TO";       sleep 1
    printf 'DATA\r\n';                     sleep 1
    printf 'From: delivv sendtest <%s>\r\n' "$FROM"
    printf 'To: <%s>\r\n' "$TO"
    printf 'Subject: sendtest %d of %d\r\n' "$n" "$COUNT"
    printf 'Date: %s\r\n' "$(date -R)"
    printf 'Message-ID: <%s>\r\n' "$msgid"
    printf 'MIME-Version: 1.0\r\n'
    printf 'Content-Type: text/plain; charset=utf-8\r\n'
    printf '\r\n'
    printf 'Message %d of %d from the delivv throughput test.\r\n' "$n" "$COUNT"
    printf 'Origin: %s (%s)\r\n' "$EHLO_NAME" "$IP4"
    printf '.\r\n';                        sleep 2
    printf 'QUIT\r\n';                     sleep 1
  } | timeout 90 openssl s_client -quiet -crlf -starttls smtp \
        -connect "$MX:25" > "$log" 2>&1
}

printf '\n  %-3s %-9s %-6s %s\n' "#" "time" "code" "server response"
printf '  %s\n' "$(printf '%.0s-' {1..66})"

declare -a RESULTS
for n in $(seq 1 "$COUNT"); do
  t0=$(now_ms)
  send_one "$n"
  t1=$(now_ms)
  elapsed=$(( t1 - t0 ))

  log="$OUTDIR/msg-$(printf '%02d' "$n").log"
  final=$(grep -E '^(250|4[0-9]{2}|5[0-9]{2})' "$log" | tail -1 | tr -d '\r')
  code=$(grep -oE '^[0-9]{3}' <<<"$final")

  case "${code:0:1}" in
    2) color="$G" ;;
    4) color="$Y" ;;
    5) color="$R" ;;
    *) color="$R"; final="no response — connection dropped"; code="---" ;;
  esac

  printf '  %-3d %-9s %s%-6s%s %s\n' \
    "$n" "${elapsed}ms" "$color" "${code:-???}" "$N" "$(cut -c5-60 <<<"$final")"

  RESULTS+=("$n|$elapsed|${code:-000}")
  (( n < COUNT )) && sleep 5
done

# ---------------------------------------------------------------------------
head_ "3. Reading the results"
# ---------------------------------------------------------------------------

ACCEPTED=0; DEFERRED=0; REJECTED=0; DEAD=0; FIRST_PROBLEM=0

for r in "${RESULTS[@]}"; do
  IFS='|' read -r n _ code <<<"$r"
  case "${code:0:1}" in
    2) ACCEPTED=$(( ACCEPTED + 1 )) ;;
    4) DEFERRED=$(( DEFERRED + 1 )); (( FIRST_PROBLEM == 0 )) && FIRST_PROBLEM=$n ;;
    5) REJECTED=$(( REJECTED + 1 )); (( FIRST_PROBLEM == 0 )) && FIRST_PROBLEM=$n ;;
    *) DEAD=$(( DEAD + 1 ));         (( FIRST_PROBLEM == 0 )) && FIRST_PROBLEM=$n ;;
  esac
done

printf '  accepted (2xx): %d\n' "$ACCEPTED"
printf '  deferred (4xx): %d\n' "$DEFERRED"
printf '  rejected (5xx): %d\n' "$REJECTED"
printf '  no response:    %d\n\n' "$DEAD"

if (( FIRST_PROBLEM == 0 )); then
  ok "all $COUNT accepted at the SMTP level"
  info "Acceptance is not delivery. The server took the message; it may still"
  info "file it as spam, or bounce it asynchronously — which you cannot see"
  info "without inbound port 25. Check the mailbox to find out."
else
  warn "problems from message $FIRST_PROBLEM onward"
  info "Read the transcript. Distinguish throttling aimed at YOU from a"
  info "rejection aimed at the RECIPIENT — they need different retry strategies."
fi

if (( DEAD > 0 )); then
  info ""
  info "'No response' is the most misleading failure mode. If your own provider"
  info "cut you off, that is NOT a recipient deferral. Do not classify them"
  info "as the same event in the MTA taxonomy."
fi

printf '\n'
info "Full transcripts: $OUTDIR/msg-*.log"
info "Look for: banner, EHLO response, TLS chain, queue ID in the 250."
printf '\n'
info "Now open the destination mailbox and answer:"
info "  1. Did it arrive? How long did it take?"
info "  2. Inbox or spam?"
info "  3. In Authentication-Results: what does it say for spf and dkim?"
info "  4. Does Received-SPF name $IP4 correctly?"
