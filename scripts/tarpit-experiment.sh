#!/usr/bin/env bash
#
# tarpit-experiment.sh — does the receiving MX count CONNECTIONS or MESSAGES?
#
# THE QUESTION
#
# Measured against gmail-smtp-in.l.google.com from a cold IP:
#
#   20 connections back to back   -> tarpit from connection 6, ~8s each
#    8 connections, 3s apart      -> tarpit from connection 6, ~8s each
#
# Spacing changed nothing, which kills the rate hypothesis: the threshold
# tracks the COUNT of connections in a window. If that holds, reusing one
# connection for many messages should avoid the tarpit entirely.
#
# THE EXPERIMENT
#
#   --mode persistent       1 connection, N transactions, RSET between
#   --mode per-connection   N connections, 1 transaction each (the control)
#
#   --dry-run   MAIL FROM / RCPT TO / RSET, never DATA. A complete transaction
#               with nothing delivered. Costs no reputation.
#
# USAGE
#
#   ./tarpit-experiment.sh --mode persistent --dry-run \
#       --to you@gmail.com --from test@send.example.com
#
# CHANGELOG
#   v2 — v1's detector fired a false positive on its own first real run. It
#        used `elapsed > baseline * 4` with an 88ms baseline, so a single 490ms
#        network blip read as "5x baseline" and the script printed HYPOTHESIS
#        REFUTED over data that supported it.
#
#        A real tarpit is orders of magnitude, sustained: 88ms -> 8200ms and it
#        stays there. A blip is one sample that returns to baseline.
#        Detection now requires three things together:
#
#          1. a multiple of baseline    (>= 4x)
#          2. an absolute floor         (>= 2000ms) — a ratio over a small
#                                        baseline is meaningless on its own
#          3. persistence               (2 consecutive slow samples)
#
#        This is §6.2 of the design doc arriving early: "latency deviation from
#        a per-destination baseline" sounds sufficient on paper and produces a
#        false positive on first contact with real data. The classifier in the
#        engine needs the same three conditions.
#
# License: MIT

set -uo pipefail

TO=""
FROM=""
COUNT=8
MODE="persistent"
DRY_RUN=0
EHLO_NAME="$(hostname -f 2>/dev/null || hostname)"
OUTDIR="./tarpit-$(date +%Y%m%d-%H%M%S)"

# Detection thresholds. All three must hold — see CHANGELOG.
TARPIT_RATIO=4        # multiple of baseline
TARPIT_FLOOR_MS=2000  # absolute minimum to count as a stall
TARPIT_RUN=2          # consecutive slow samples required

while [[ $# -gt 0 ]]; do
  case "$1" in
    --to)       TO="$2"; shift 2 ;;
    --from)     FROM="$2"; shift 2 ;;
    --count)    COUNT="$2"; shift 2 ;;
    --mode)     MODE="$2"; shift 2 ;;
    --ehlo)     EHLO_NAME="$2"; shift 2 ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --floor)    TARPIT_FLOOR_MS="$2"; shift 2 ;;
    -h|--help)  sed -n '2,45p' "$0"; exit 0 ;;
    *)          echo "unknown argument: $1"; exit 1 ;;
  esac
done

[[ "$MODE" =~ ^(persistent|per-connection)$ ]] || {
  echo "--mode must be 'persistent' or 'per-connection'"; exit 1; }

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
head_ "0. Setup"
# ---------------------------------------------------------------------------

for cmd in dig openssl; do
  command -v "$cmd" >/dev/null 2>&1 || { bad "missing $cmd"; exit 1; }
done

[[ -z "$TO"   ]] && { bad "--to is required (a mailbox you control)"; exit 1; }
[[ -z "$FROM" ]] && { bad "--from is required (a domain you own)"; exit 1; }

TO_DOMAIN="${TO##*@}"
FROM_DOMAIN="${FROM##*@}"

MX=$(dig +short MX "$TO_DOMAIN" | sort -n | head -1 | awk '{print $2}' | sed 's/\.$//')
[[ -z "$MX" ]] && { bad "could not resolve MX for $TO_DOMAIN"; exit 1; }

mkdir -p "$OUTDIR"

ok "destination: $MX"
ok "mode: $MODE, $COUNT transactions"
if (( DRY_RUN )); then
  ok "DRY RUN — reset before DATA, nothing delivered"
else
  warn "LIVE — $COUNT real messages will be delivered"
fi
info "detector: >= ${TARPIT_RATIO}x baseline AND >= ${TARPIT_FLOOR_MS}ms AND ${TARPIT_RUN} in a row"
info "transcripts: $OUTDIR/"

# ---------------------------------------------------------------------------
# Persistent SMTP session over a coprocess.
#
# A heredoc piped into openssl closes the socket when it ends, which makes a
# multi-transaction session impossible. A coprocess keeps both directions open.
# ---------------------------------------------------------------------------

SESSION_LOG=""

# Read one complete SMTP reply. Multiline replies use "250-" to continue and
# "250 " (space) on the final line — that space is the terminator.
read_reply() {
  local timeout=${1:-30} line last=""
  while IFS= read -r -t "$timeout" line <&"${SMTP[0]}"; do
    line="${line%$'\r'}"
    [[ -n "$SESSION_LOG" ]] && printf 'S: %s\n' "$line" >> "$SESSION_LOG"
    last="$line"
    [[ "$line" =~ ^[0-9]{3}[[:space:]] ]] && break
  done
  printf '%s' "$last"
}

send_line() {
  [[ -n "$SESSION_LOG" ]] && printf 'C: %s\n' "$1" >> "$SESSION_LOG"
  printf '%s\r\n' "$1" >&"${SMTP[1]}"
}

open_session() {
  SESSION_LOG="$1"
  coproc SMTP { openssl s_client -quiet -crlf -starttls smtp \
                  -connect "$MX:25" 2>/dev/null; }
  sleep 2   # let the STARTTLS handshake settle

  # RFC 3207: session state resets after STARTTLS, so EHLO must be repeated.
  send_line "EHLO $EHLO_NAME"
  local reply
  reply=$(read_reply 20)
  [[ "$reply" =~ ^250 ]] || return 1
  return 0
}

close_session() {
  send_line "QUIT" 2>/dev/null
  read_reply 5 >/dev/null 2>&1
  [[ -n "${SMTP_PID:-}" ]] && kill "$SMTP_PID" 2>/dev/null
  wait "$SMTP_PID" 2>/dev/null
  SESSION_LOG=""
}

do_transaction() {
  local n=$1 reply

  send_line "MAIL FROM:<$FROM>"
  reply=$(read_reply 30)
  [[ "$reply" =~ ^2 ]] || { printf '%s' "$reply"; return; }

  send_line "RCPT TO:<$TO>"
  reply=$(read_reply 30)
  [[ "$reply" =~ ^2 ]] || { printf '%s' "$reply"; return; }

  if (( DRY_RUN )); then
    send_line "RSET"
    read_reply 30
    return
  fi

  send_line "DATA"
  reply=$(read_reply 30)
  [[ "$reply" =~ ^3 ]] || { printf '%s' "$reply"; return; }

  send_line "From: delivv experiment <$FROM>"
  send_line "To: <$TO>"
  send_line "Subject: tarpit experiment $MODE $n of $COUNT"
  send_line "Date: $(date -R)"
  send_line "Message-ID: <exp-$(date +%s)-$n@$FROM_DOMAIN>"
  send_line "MIME-Version: 1.0"
  send_line "Content-Type: text/plain; charset=utf-8"
  send_line ""
  send_line "Transaction $n of $COUNT, mode=$MODE."
  send_line "."

  reply=$(read_reply 60)
  printf '%s' "$reply"

  send_line "RSET"
  read_reply 15 >/dev/null
}

# ---------------------------------------------------------------------------
head_ "1. Running"
# ---------------------------------------------------------------------------

if (( ! DRY_RUN )); then
  printf '\n%sThis delivers %d real messages. Continue? [y/N] %s' "$B" "$COUNT" "$N"
  read -r c
  [[ "$c" =~ ^[yY]$ ]] || { echo "Aborted."; exit 0; }
fi

printf '\n  %-3s %-9s %-6s %s\n' "#" "time" "code" "reply"
printf '  %s\n' "$(printf '%.0s-' {1..70})"

declare -a TIMES CODES
BASELINE=0
SLOW_RUN=0
TARPIT_AT=0
SESSION_ID=""

if [[ "$MODE" == "persistent" ]]; then
  t0=$(now_ms)
  if ! open_session "$OUTDIR/session.log"; then
    bad "could not open session — raise the sleep after coproc and retry"
    exit 1
  fi
  t1=$(now_ms)
  info "session established in $(( t1 - t0 ))ms — reused for all $COUNT"
  printf '\n'
fi

for n in $(seq 1 "$COUNT"); do
  if [[ "$MODE" == "per-connection" ]]; then
    open_session "$OUTDIR/conn-$(printf '%02d' "$n").log" || {
      printf '  %-3d %-9s %sopen failed%s\n' "$n" "-" "$R" "$N"
      TIMES+=("0"); CODES+=("---"); continue; }
  fi

  t0=$(now_ms)
  reply=$(do_transaction "$n")
  t1=$(now_ms)
  elapsed=$(( t1 - t0 ))

  [[ "$MODE" == "per-connection" ]] && close_session

  code=$(grep -oE '^[0-9]{3}' <<<"$reply" || echo "---")

  # Gmail echoes a session id in the reply; capture it to prove reuse.
  if [[ -z "$SESSION_ID" ]]; then
    SESSION_ID=$(grep -oE '[0-9a-z]{10,}si[0-9]+' <<<"$reply" | head -1 || true)
  fi

  # Baseline from the first transaction, which excludes session setup.
  (( n == 1 )) && BASELINE=$elapsed

  # All three conditions, or it is not a tarpit.
  IS_SLOW=0
  if (( BASELINE > 0 && elapsed >= BASELINE * TARPIT_RATIO && elapsed >= TARPIT_FLOOR_MS )); then
    IS_SLOW=1
    SLOW_RUN=$(( SLOW_RUN + 1 ))
  else
    SLOW_RUN=0
  fi

  if (( IS_SLOW && SLOW_RUN >= TARPIT_RUN && TARPIT_AT == 0 )); then
    TARPIT_AT=$(( n - TARPIT_RUN + 1 ))
  fi

  case "${code:0:1}" in
    2|3) color="$G" ;;
    4)   color="$Y" ;;
    5)   color="$R" ;;
    *)   color="$R" ;;
  esac

  mark=""
  if (( IS_SLOW )); then
    color="$Y"
    mark="  <- ${elapsed}ms, $(( elapsed / BASELINE ))x baseline"
  elif (( BASELINE > 0 && elapsed > BASELINE * TARPIT_RATIO )); then
    # Above the ratio but under the floor: noise, and labelled as such.
    mark="  (blip, under ${TARPIT_FLOOR_MS}ms floor)"
  fi

  printf '  %-3d %-9s %s%-6s%s %s%s\n' \
    "$n" "${elapsed}ms" "$color" "$code" "$N" "$(cut -c5-42 <<<"$reply")" "$mark"

  TIMES+=("$elapsed")
  CODES+=("$code")
done

[[ "$MODE" == "persistent" ]] && close_session

# ---------------------------------------------------------------------------
head_ "2. Verdict"
# ---------------------------------------------------------------------------

SUM=0; MAXV=0
for t in "${TIMES[@]}"; do
  SUM=$(( SUM + t ))
  (( t > MAXV )) && MAXV=$t
done
MEAN=$(( SUM / ${#TIMES[@]} ))

printf '  baseline %dms   mean %dms   max %dms\n\n' "$BASELINE" "$MEAN" "$MAXV"
[[ -n "$SESSION_ID" ]] && info "server session id: $SESSION_ID"

if (( TARPIT_AT == 0 )); then
  ok "no tarpit across $COUNT transactions"
  if [[ "$MODE" == "persistent" ]]; then
    info ""
    info "HYPOTHESIS SUPPORTED. $COUNT transactions on ONE connection drew no"
    info "stall, while separate connections tarpit from the sixth onward."
    info "The counter is on CONNECTIONS, not on transactions or messages."
    info ""
    info "Engine consequence: pool connections per destination domain and drain"
    info "the queue through them, RSET between transactions. A connection-per-"
    info "message design hits the tarpit at message 6 however slowly it sends."
    info ""
    info "Run --mode per-connection now for the control. Two columns, same"
    info "machine, same destination, same minute — only the shape differs."
  else
    info ""
    info "No stall even one-connection-per-transaction. Either the window has"
    info "expired since the last run, or the threshold is higher than measured."
  fi
else
  warn "tarpit from transaction $TARPIT_AT ($TARPIT_RUN consecutive stalls)"
  if [[ "$MODE" == "persistent" ]]; then
    info ""
    info "HYPOTHESIS REFUTED. The stall appeared INSIDE a single connection, so"
    info "the counter is on transactions, not connections. Pooling will not"
    info "avoid it; the engine needs a per-destination rate limit, ceiling"
    info "around $(( TARPIT_AT - 1 )) transactions."
  else
    info ""
    info "Reproduces the known behaviour: separate connections stall from"
    info "roughly the sixth onward."
  fi
fi

printf '\n'
info "Transcripts: $OUTDIR/"
