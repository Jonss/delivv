# delivv

Self-hosted MTA in Go. Speaks SMTP directly to recipient MX on port 25.
Single-tenant, single-process. Full ADRs in `docs/adr/`.

## Build

    go build ./cmd/delivv
    go test ./...

## Hard rules

- Dial `tcp4` explicitly. IPv6 is dormant; Gmail applies stricter rules to it.
- Never write key material to Postgres or an env var. Mounted file only.
- Never log a full message body. Transcripts hold envelope and headers.
- Failure classification lives in `internal/taxonomy`. No reply-code string
  literals anywhere else in the tree.

## Decisions

Pool connections per destination domain, RSET between transactions — ADR-0004

Not yet written up. Treat as settled; ask before contradicting:
- Single-tenant, self-hosted only. No hosted multi-tenant service.
- MIT licence.
- DKIM private key on a mounted file. Never Postgres, never env.
- DKIM selector recorded per send attempt, not per message.
- Only synchronous bounces are observable. No inbound port 25.

## Reviewing my code

I write it, you review. Focus on: does this still match the ADRs.
Say so plainly when it doesn't, rather than adapting to what's there.