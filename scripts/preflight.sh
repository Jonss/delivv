#!/usr/bin/env bash
#
# preflight.sh — validate a VPS before writing a single line of mail server code.
#
# Read-only. Sends no mail, changes no configuration, installs nothing.
# Safe to run repeatedly against a machine you own.
#
# Checks, in order:
#   1. Machine identity      — public IPv4/IPv6, NAT detection
#   2. Host surface          — firewall rules, SSH exposure, anything bound to 25
#   3. Outbound port 25      — real SMTP conversation with three major MX hosts
#   4. IP reputation         — five DNS blocklists, with the public-resolver caveat
#   5. PTR and FCrDNS        — forward-confirmed reverse DNS via external resolver
#
# Usage:
#   sudo ./preflight.sh mail.example.com    # full run — recommended
#        ./preflight.sh mail.example.com    # skips privileged checks, says so
#
# Dependencies (Debian/Ubuntu):
#   apt-get install -y dnsutils netcat-openbsd curl iproute2
#
# CHANGELOG
#   v3 — Three bugs found by real use, all of the same family: the script
#        measured one thing and reported another.
#        * ufw/nft/iptables live in /usr/sbin, which is absent from a non-root
#          PATH on Debian. `command -v ufw` failed, the flow fell through to
#          `else`, and the script printed "ufw inactive or absent" about a
#          firewall that was active. A check that cannot run must not pass.
#        * Privileged checks now sit behind an explicit guard that reports
#          SKIPPED rather than silently passing.
#        * Added SSH exposure checks. The previous version validated the mail
#          surface obsessively and ignored port 22 — reporting "No blockers"
#          on a host accepting root login with a password.
#   v2 — FCrDNS verified through an external resolver. The systemd-resolved
#        stub reads /etc/hosts first, where Debian maps the hostname to
#        127.0.1.1, producing a false FCrDNS failure.
#
# License: MIT

set -uo pipefail

# ufw, nft and iptables live in /usr/sbin, which is not on a non-root PATH on
# Debian. Without this, `command -v` fails and the checks below silently pass.
PATH="$PATH:/usr/sbin:/sbin"

EHLO_NAME="${1:-$(hostname -f 2>/dev/null || hostname)}"

# Blocklist lookups need the LOCAL resolver — Spamhaus refuses queries from
# public resolvers. Reverse-DNS checks need an EXTERNAL one, to bypass
# /etc/hosts. Opposite requirements; hence two paths.
EXT_RESOLVERS=(1.1.1.1 9.9.9.9 8.8.8.8)

PASS=0
WARN=0
FAIL=0
SKIP=0
MX_OK=0
MX_TRIED=0

if [[ -t 1 ]]; then
  G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=""; Y=""; R=""; C=""; B=""; N=""
fi

ok()    { printf '%s  PASS%s  %s\n' "$G" "$N" "$1"; PASS=$((PASS+1)); }
warn()  { printf '%s  WARN%s  %s\n' "$Y" "$N" "$1"; WARN=$((WARN+1)); }
bad()   { printf '%s  FAIL%s  %s\n' "$R" "$N" "$1"; FAIL=$((FAIL+1)); }
skip()  { printf '%s  SKIP%s  %s\n' "$C" "$N" "$1"; SKIP=$((SKIP+1)); }
info()  { printf '        %s\n' "$1"; }
head_() { printf '\n%s== %s ==%s\n' "$B" "$1" "$N"; }

dig_ext() {
  local type=$1 name=$2 out r
  for r in "${EXT_RESOLVERS[@]}"; do
    out=$(dig "@$r" +short +time=4 +tries=1 "$type" "$name" 2>/dev/null | head -1)
    [[ -n "$out" ]] && { printf '%s' "$out"; return 0; }
  done
  return 1
}

# Run a command with privilege if we have it. Never prompts: `sudo -n` fails
# rather than blocking a non-interactive run.
priv() {
  if [[ $EUID -eq 0 ]]; then "$@" 2>/dev/null
  else sudo -n "$@" 2>/dev/null; fi
}

# ---------------------------------------------------------------------------
head_ "0. Dependencies"
# ---------------------------------------------------------------------------

MISSING=()
for cmd in dig nc curl ss; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done

if (( ${#MISSING[@]} )); then
  bad "missing commands: ${MISSING[*]}"
  info "apt-get update && apt-get install -y dnsutils netcat-openbsd curl iproute2"
  exit 1
fi
ok "dig, nc, curl and ss available"

CAN_PRIV=0
if [[ $EUID -eq 0 ]] || sudo -n true 2>/dev/null; then
  CAN_PRIV=1
  ok "running with privilege — all checks available"
else
  warn "no passwordless root — privileged checks will be SKIPPED, not passed"
  info "For a complete run: sudo $0 $EHLO_NAME"
fi

# ---------------------------------------------------------------------------
head_ "1. Machine identity"
# ---------------------------------------------------------------------------

IP4=$(curl -4 -s --max-time 10 https://api.ipify.org || true)
if [[ -z "$IP4" ]]; then
  bad "could not determine public IPv4 (no outbound connectivity?)"
  exit 1
fi
ok "public IPv4: $IP4"

LOCAL4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
if [[ -n "$LOCAL4" && "$LOCAL4" != "$IP4" ]]; then
  warn "local IP ($LOCAL4) differs from public ($IP4) — machine is behind NAT"
  info "NAT complicates reverse DNS and reputation; confirm with your provider"
else
  ok "public IP bound directly to the interface (no NAT)"
fi

IP6=$(curl -6 -s --max-time 6 https://api64.ipify.org 2>/dev/null || true)
[[ "$IP6" == "$IP4" ]] && IP6=""
if [[ -n "$IP6" ]]; then
  warn "outbound IPv6 active: $IP6"
  info "Force tcp4 in your MTA's dialer. Gmail applies stricter rules to IPv6"
  info "senders: SPF or DKIM mandatory, consistent rDNS, no tolerance."
else
  ok "no outbound IPv6 — simpler for the first phase"
fi

info "name that will be announced in EHLO: $EHLO_NAME"

# ---------------------------------------------------------------------------
head_ "2. Host surface"
# ---------------------------------------------------------------------------

if (( CAN_PRIV )); then

  # --- Firewall -------------------------------------------------------------
  if priv ufw status | grep -q "Status: active"; then
    UFW_OUT=$(priv ufw status verbose | grep -i 'Default:')
    if grep -qi 'allow (outgoing)' <<<"$UFW_OUT"; then
      ok "ufw active, outbound allowed"
      priv ufw status | sed -n '/^To/,$p' | sed 's/^/        /'
    else
      bad "ufw active and outbound is NOT allowed — this will block port 25"
      info "$UFW_OUT"
    fi
  else
    ok "ufw inactive or absent"
  fi

  if [[ -n "$(priv nft list ruleset)" ]]; then
    warn "nftables has rules loaded — inspect the output chain"
  else
    ok "nftables has no rules"
  fi

  DROPS=$(priv iptables -S OUTPUT | grep -c -- "-j \(DROP\|REJECT\)" || true)
  if [[ "${DROPS:-0}" -gt 0 ]]; then
    warn "iptables has $DROPS DROP/REJECT rule(s) in the OUTPUT chain"
  else
    ok "iptables has no outbound blocks"
  fi

  # --- SSH exposure ---------------------------------------------------------
  # The mail surface gets validated obsessively while port 22 sits open to the
  # world. `sshd -T` shows the EFFECTIVE config, after Includes are resolved —
  # a file under sshd_config.d/ wins over sshd_config, because SSH honours the
  # FIRST directive it finds and the Include sits at the top.
  SSHD=$(priv sshd -T)
  if [[ -z "$SSHD" ]]; then
    warn "could not read sshd config"
  else
    if grep -qi '^permitrootlogin yes' <<<"$SSHD"; then
      bad "SSH permits root login"
      info "PermitRootLogin no — and check /etc/ssh/sshd_config.d/ for overrides"
    else
      ok "SSH root login disabled"
    fi

    if grep -qi '^passwordauthentication yes' <<<"$SSHD"; then
      bad "SSH permits password authentication"
      info "Install your key first, verify it works, THEN disable passwords."
      info "Put it in /etc/ssh/sshd_config.d/00-hardening.conf — cloud-init"
      info "rewrites its own 50-cloud-init.conf on rebuild."
    else
      ok "SSH is key-only"
    fi
  fi

else
  skip "ufw state (needs root)"
  skip "nftables ruleset (needs root)"
  skip "iptables OUTPUT chain (needs root)"
  skip "SSH root login and password authentication (needs root)"
  info "These are SKIPPED, not passed. A check that cannot run is not a pass."
fi

# ss works unprivileged; without root it just omits the process name.
LISTEN25=$(ss -lntp 2>/dev/null | awk '$4 ~ /:25$/ {print}' || true)
if [[ -n "$LISTEN25" ]]; then
  warn "something is already listening on port 25 (inbound surface):"
  printf '%s\n' "$LISTEN25" | sed 's/^/        /'
  info "Debian often ships exim4. Disable it: systemctl disable --now exim4"
else
  ok "nothing listening on 25 — no inbound surface, as expected"
fi

# ---------------------------------------------------------------------------
head_ "3. Outbound port 25 (the critical test)"
# ---------------------------------------------------------------------------

probe_mx() {
  local domain=$1 mx reply banner
  MX_TRIED=$((MX_TRIED+1))

  mx=$(dig +short MX "$domain" 2>/dev/null | sort -n | head -1 | awk '{print $2}' | sed 's/\.$//')
  if [[ -z "$mx" ]]; then
    warn "$domain: could not resolve MX (DNS problem, not a port problem)"
    return
  fi

  reply=$(printf 'EHLO %s\r\nQUIT\r\n' "$EHLO_NAME" \
            | timeout 25 nc -w 12 "$mx" 25 2>/dev/null || true)

  if [[ -z "$reply" ]]; then
    bad "$domain ($mx): no response — egress blocked or connection dropped"
    return
  fi

  if grep -q '^220' <<<"$reply"; then
    banner=$(grep -m1 '^220' <<<"$reply" | tr -d '\r' | cut -c1-70)
    ok "$domain ($mx): $banner"
    MX_OK=$((MX_OK+1))
    grep -qi 'STARTTLS' <<<"$reply" && info "STARTTLS advertised"
    if grep -qiE '^5[0-9]{2}.*(blocked|blacklist|spam|reputation|not allowed)' <<<"$reply"; then
      warn "server responded but flagged a reputation problem:"
      grep -iE '^5[0-9]{2}' <<<"$reply" | tr -d '\r' | sed 's/^/        /'
    fi
  else
    warn "$domain ($mx): unexpected response"
    printf '%s\n' "$reply" | tr -d '\r' | head -5 | sed 's/^/        /'
  fi
}

for d in gmail.com outlook.com yahoo.com; do
  probe_mx "$d"
done

printf '\n'
if (( MX_OK == 0 )); then
  bad "VERDICT: outbound port 25 BLOCKED (0 of $MX_TRIED responded)"
  info "Open a ticket with your provider before doing anything else."
elif (( MX_OK < MX_TRIED )); then
  warn "VERDICT: egress works ($MX_OK of $MX_TRIED) — isolated failure at that host"
else
  ok "VERDICT: outbound 25 confirmed across all $MX_TRIED destinations"
fi

# ---------------------------------------------------------------------------
head_ "4. IP reputation across blocklists"
# ---------------------------------------------------------------------------

# Spamhaus refuses queries from public resolvers and answers 127.255.255.254,
# which looks like a listing but is not. Use the local/provider resolver here.
RESOLVERS=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')

if grep -q '127\.0\.0\.53' <<<"$RESOLVERS" && command -v resolvectl >/dev/null 2>&1; then
  UPSTREAM=$(resolvectl status 2>/dev/null \
               | awk '/DNS Servers:/ {$1="";$2="";print}' | tr -s ' ' | tr '\n' ' ')
  info "systemd-resolved stub; real upstream: ${UPSTREAM:-unknown}"
  RESOLVERS="$UPSTREAM"
fi
info "effective resolvers: ${RESOLVERS:-unknown}"

if grep -qE '8\.8\.[84]\.[84]|1\.[01]\.[01]\.1|9\.9\.9\.9' <<<"$RESOLVERS"; then
  info "note: a public resolver is in the rotation. If Spamhaus refuses a query"
  info "it answers 127.255.255.254 — flagged separately below, not as a listing."
fi

reverse_ip() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  printf '%s.%s.%s.%s' "$d" "$c" "$b" "$a"
}

REV=$(reverse_ip "$IP4")

check_bl() {
  local zone=$1 label=$2 result txt
  result=$(dig +short +time=4 +tries=2 A "$REV.$zone" 2>/dev/null | head -3)

  if [[ -z "$result" ]]; then
    ok "$label: clean"
    return
  fi

  case "$result" in
    127.255.255.*)
      warn "$label: query refused ($result) — public resolver or rate limited"
      info "This is NOT a listing. Re-run using the provider's resolver."
      ;;
    *)
      bad "$label: LISTED ($(tr '\n' ' ' <<<"$result"))"
      txt=$(dig +short +time=4 TXT "$REV.$zone" 2>/dev/null | head -1)
      [[ -n "$txt" ]] && info "$txt"
      ;;
  esac
}

check_bl "zen.spamhaus.org"       "Spamhaus ZEN"
check_bl "bl.spamcop.net"         "SpamCop"
check_bl "b.barracudacentral.org" "Barracuda"
check_bl "psbl.surriel.com"       "PSBL"
check_bl "dnsbl.sorbs.net"        "SORBS"

printf '\n'
info "Spamhaus is the one that decides. Barracuda matters in enterprise."
info "Reputation invisible to DNSBLs: Google Postmaster Tools, Microsoft SNDS."

# ---------------------------------------------------------------------------
head_ "5. PTR and FCrDNS"
# ---------------------------------------------------------------------------

# The inverse of section 4: an EXTERNAL resolver is required here, because the
# systemd-resolved stub reads /etc/hosts first — where Debian maps the
# hostname to 127.0.1.1, producing a false FCrDNS failure.

# The EHLO name is an argument, so it can be anything. Verify it exists before
# validating the chain that happens to pass through it.
EHLO_A=$(dig_ext A "$EHLO_NAME" || true)
if [[ -z "$EHLO_A" ]]; then
  warn "$EHLO_NAME has no public A record"
  info "Create it before pointing the PTR at this name — a PTR aimed at a name"
  info "that does not resolve breaks FCrDNS instead of establishing it."
elif [[ "$EHLO_A" == "$IP4" ]]; then
  ok "$EHLO_NAME -> $IP4"
else
  bad "$EHLO_NAME resolves to $EHLO_A, not to this host ($IP4)"
fi

PTR=$(dig +short -x "$IP4" 2>/dev/null | head -1 | sed 's/\.$//')

if [[ -z "$PTR" ]]; then
  bad "no PTR record for $IP4"
  info "Set reverse DNS in your provider's panel, pointing at $EHLO_NAME"
else
  ok "PTR: $IP4 -> $PTR"

  FWD=$(dig_ext A "$PTR" || true)
  if [[ -z "$FWD" ]]; then
    bad "FCrDNS broken: $PTR has no public A record"
    info "Create an A record for $PTR pointing to $IP4"
  elif [[ "$FWD" == "$IP4" ]]; then
    ok "FCrDNS complete: $PTR -> $IP4 (via external resolver)"
  else
    bad "FCrDNS inconsistent: $PTR resolves to $FWD, not $IP4"
  fi

  LOCAL_FWD=$(dig +short A "$PTR" 2>/dev/null | head -1)
  if [[ -n "$LOCAL_FWD" && "$LOCAL_FWD" != "$FWD" ]]; then
    warn "local resolution ($LOCAL_FWD) differs from public ($FWD)"
    info "That's /etc/hosts. On a machine with a permanent IP, use the public"
    info "address there instead of 127.0.1.1:"
    info "  $IP4  $PTR  ${PTR%%.*}"
  fi

  if [[ "$PTR" != "$EHLO_NAME" ]]; then
    warn "PTR ($PTR) differs from EHLO name ($EHLO_NAME)"
    info "When migrating, change PTR and hostname in the SAME window."
  else
    ok "PTR and EHLO match"
  fi
fi

if [[ -n "$IP6" ]]; then
  PTR6=$(dig +short -x "$IP6" 2>/dev/null | head -1 | sed 's/\.$//')
  if [[ -z "$PTR6" ]]; then
    warn "IPv6 has no PTR — one more reason to force tcp4"
  else
    ok "IPv6 PTR: $PTR6"
  fi
fi

# ---------------------------------------------------------------------------
head_ "Summary"
# ---------------------------------------------------------------------------

printf '  %sPASS %d%s   %sWARN %d%s   %sFAIL %d%s' \
  "$G" "$PASS" "$N" "$Y" "$WARN" "$N" "$R" "$FAIL" "$N"
(( SKIP > 0 )) && printf '   %sSKIP %d%s' "$C" "$SKIP" "$N"
printf '\n\n'

if (( SKIP > 0 )); then
  printf '%s%d check(s) were skipped, not passed.%s Re-run with sudo for a full picture.\n' \
    "$B" "$SKIP" "$N"
fi

if (( MX_OK == 0 )); then
  printf '%sCritical: no outbound port 25.%s Nothing else matters until this works.\n' "$B" "$N"
  exit 1
fi

if (( FAIL > 0 )); then
  printf '%sEgress works,%s but %d item(s) above need attention.\n' "$B" "$N" "$FAIL"
  exit 1
fi

if (( WARN > 0 )); then
  printf '%sNo blockers.%s Review the %d warning(s) above.\n' "$B" "$N" "$WARN"
  exit 0
fi

printf '%sMachine is clean. You can start.%s\n' "$B" "$N"
