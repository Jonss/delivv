# ADR-0004: Pool connections per destination domain

**Status:** accepted
**Date:** 2026-08-20

## Context

Gmail tarpits a cold IP. Measured against `gmail-smtp-in.l.google.com` from a
freshly provisioned address:

| Run | Shape | Result |
|---|---|---|
| 1 | 20 connections, back to back | Stall from connection 6, ~8s each; silence from 11 |
| 2 | 8 connections, 3s apart | Stall from connection 6, ~8s each |
| 3 | 8 transactions, one connection, RSET between | 85–178ms throughout, no stall |
| 4 | 8 connections, 1 transaction each | 5 succeeded, connection 6 onward failed to open |

Run 2 was meant to be the fix for run 1 and changed nothing, which rules out
rate as the mechanism. Run 3 against run 4 isolates the variable: same machine,
same destination, same minute, differing only in how many sockets were opened.

Two properties of the stall matter for the design:

**No error code is ever emitted.** The server answers `220` normally and simply
takes eight seconds to do it. There is no reply the client can branch on. This
is unlike HTTP, where exceeding a limit returns `429` with semantics attached.

**The stall progresses to silence.** Run 1 showed ~8s responses at connections
6–10 and no response at all from 11. Run 4 showed the same progression compressed:
five normal, then connection failures. Rising latency and failure to connect are
the same event at different stages, not two separate conditions.

The server session id in run 3 was identical across all eight replies
(`90c5f2791a3si4`), confirming a single reused session rather than a silent
reconnect.

## Decision

One connection pool per destination domain. Transactions are separated by `RSET`
on the open session. A connection is reused until the server closes it or the
queue for that domain drains.

## Alternatives rejected

**One connection per message.** This was the original design. Run 4 kills it:
the tarpit arrives at the sixth connection regardless of how slowly messages are
sent, so a connection-per-message engine cannot deliver more than five messages
to a given destination inside the counting window.

**Rate limiting by messages per minute.** Measures the wrong quantity. Run 2
spaced connections three seconds apart and hit the same wall at the same
position. Slowing down does not help when each message opens a socket.

**Spacing connections further apart.** A variant of the above. Untested beyond
three seconds, but the mechanism is a count within a window, so the required
spacing would have to exceed the window itself — which would cap throughput far
below what a pooled connection achieves.

## Consequences

**The 20 messages/minute ceiling in the design doc is wrong.** It was derived
from connection measurements before pooling was understood. Run 3 sustained
eight transactions with no degradation and no upper bound found. The ceiling
must be re-derived, and the design doc's §3 revised.

**The classifier must correlate signal types, not just messages.** Because the
stall progresses from latency to connection failure, treating "slow" and
"connection failed" as independent classes loses the causal link. Rising latency
followed by connection failures against the same destination inside one window
is a single tarpit event. This sharpens §6.3 of the design doc: correlation is
needed across *kinds of signal*, not only across messages.

**Tarpit detection needs three conditions, not one.** The first detector used
`elapsed > baseline * 4` and produced a false positive on its first real run —
a 490ms blip against an 88ms baseline read as 5x and printed the wrong verdict
over data that supported the hypothesis. Detection requires a multiple of
baseline, an absolute floor (2000ms), and persistence (two consecutive samples).
A ratio over a small baseline carries no information on its own.

This partially answers §6.2 of the design doc. The cold-start problem remains:
these thresholds are constants derived from one destination on one IP. A learned
per-destination baseline is the correct long-term answer and does not fit in the
240-hour budget; the shipped version uses configurable constants with these
measurements as defaults.

**Pool state must survive process restart, or be cheap to rebuild.** Per-domain
backoff state is small (~100–200 domains) and lives in memory, but a restart
that forgets an active backoff will walk straight back into the tarpit. See
§5.3 of the design doc.

## Evidence

Raw transcripts: `docs/notes/tarpit-experiment.md`

The experiment was run with `--dry-run`, which completes `MAIL FROM` and
`RCPT TO` and then aborts with `RSET` before `DATA`. Full transactions, no mail
delivered, no reputation spent.