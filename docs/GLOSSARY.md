# delivv — Glossary

Every acronym and technical term used so far, in the order they appeared in
the project. Grouped by area.

---

## Email protocol

**SMTP** — Simple Mail Transfer Protocol. The transport protocol. RFC 5321.

**MTA** — Mail Transfer Agent. A server that sends mail to another server.
This is what delivv is: it looks up the recipient's MX and delivers directly,
with no intermediary.

**MX** — Mail Exchanger. The DNS record that says which server receives mail
for a domain. Also used loosely as shorthand for "the destination server"
(*"Gmail's MX"*).

**MSA** — Mail Submission Agent. A server that accepts a message from an
authenticated client (port 587/465) and hands it off to an MTA. This is the
"path A" we ruled out — a hosting provider's shared SMTP relay.

**MDA** — Mail Delivery Agent. Delivers the message into the end user's
mailbox. Out of scope for delivv (no inbound receiving).

**EHLO** — The opening command of an extended SMTP conversation. The client
announces itself with a name; that name is what preflight validates against
the PTR record.

**DATA** — The SMTP command that starts the message body. Ends with a line
containing a single dot (`.`).

**RCPT TO / MAIL FROM** — SMTP envelope commands declaring recipient and
sender — not the same as the `To:`/`From:` message headers; these are
transaction metadata.

**DSN** — Delivery Status Notification. The formal "bounce" the destination
server sends back, sometimes minutes or hours after the original SMTP
conversation. This is what delivv **cannot** see, since it has no inbound
port 25 — which is why the bounce taxonomy is knowingly incomplete.

**Bounce (hard/soft)** — Hard: permanent rejection (address doesn't exist).
Soft: temporary rejection (mailbox full, server unavailable).

**Deferral** — The recipient asked to retry later (a 4xx code). Different
from throttling: here the party asking for the pause is the recipient, not
your own provider.

**Tarpitting** — The destination server deliberately delays its response,
never issuing an error code, as punishment for burst-like behavior. This is
what you measured against Gmail: 50ms → 8s → silence.

**Relay (open/closed)** — A server that accepts a message from anyone to any
destination is an *open relay* — it becomes a spam cannon. The project's
security rule is to never leave both sides open at once (accept only from
authenticated senders, or only for your own domains).

**Submission vs. Relay** — The two "paths" we distinguished: submission means
being a client of someone else's server (port 587/465, authenticated); relay
means talking directly to the recipient's MX (port 25, unauthenticated). This
is the distinction that corrected the hosting provider's shared-SMTP
misunderstanding.

---

## Email authentication

**SPF** — Sender Policy Framework. A DNS `TXT` record listing which IPs may
send as that domain. RFC 7208. This is what a mailbox provider publishes on
the apex domain, and what delivv publishes separately on its own sending
subdomain, so the two don't share IP authorizations.

**DKIM** — DomainKeys Identified Mail. A cryptographic signature in the
message header, verifiable against a public key published in DNS. RFC 6376.
The only one of the three that delivv actually implements in code.

**DMARC** — Domain-based Message Authentication, Reporting and Conformance.
A policy stating what to do when SPF and DKIM fail to align (`p=none`,
`quarantine`, `reject`). Depends on the other two already working.

**Selector (DKIM selector)** — An identifier pointing to which DKIM key
signed a given message (e.g. `selector._domainkey.example.com`). Allows more
than one key to exist over time without ambiguity — essential for rotation.

**Canonicalization** — How content is normalized before DKIM signing/
verification (whitespace, line breaks). delivv uses `relaxed/relaxed`.

**FCrDNS** — Forward-Confirmed reverse DNS. The IP points to a name (PTR),
and that name points back to the same IP (A record). Both ends must close the
loop — this is what `dig @1.1.1.1` validated on delivv's mail hostname.

**PTR** — Pointer Record. The reverse DNS record: IP → name. Configured in
the VPS provider's panel, not the domain's panel — because whoever controls
the reverse zone is the owner of the IP block, not the domain.

---

## DNS

**TXT** — DNS record type for free-form text. SPF, DKIM, and domain ownership
verification all use this type.

**SOA** — Start of Authority. A record every DNS zone has; used in
diagnostics to confirm a zone exists and is answering (`NOERROR`) even when
other record types come back empty.

**NS** — Name Server. States who is authoritative for the zone.

**TTL** — Time To Live. How long a record stays cached before being
re-queried. We used 300 seconds on new records to propagate quickly during
the tuning phase.

**NXDOMAIN** — A DNS response meaning "this name does not exist." Different
from an empty response with `NOERROR` (the name exists, it just has no record
of that type) — the distinction that resolved an `ANY` query scare on
delivv's own domain.

---

## Reputation and blocklists

**DNSBL** — DNS-based Blackhole List (also called an RBL). A list of IPs
flagged as spam sources, queried via a special reverse-DNS lookup. Spamhaus,
SpamCop, Barracuda, PSBL, and SORBS are examples.

**BRBL** — Barracuda Reputation Block List. The list that caught your
inherited IP.

**Spamhaus ZEN** — The most influential DNSBL, and the one most heavily
weighted by large providers. "Clean" on this one mattered more than any other
in your validation.

**SNDS** — Smart Network Data Services, from Microsoft. Shows per-IP
reputation data no DNSBL reveals — worth registering once you start sending
for real.

**Google Postmaster Tools** — Google's equivalent, focused on per-domain
reputation rather than per-IP.

---

## Command-line tools used in diagnostics

**`dig`** — Queries DNS records. `dig +short` omits the status header; that's
why we switched to `+noall +answer` whenever the status itself mattered.

**`nc`** (netcat) — Opens a raw TCP connection. Used to speak SMTP by hand
against an MX before any Go code existed.

**`ss`** — Lists sockets and ports in use (the modern replacement for
`netstat`).

**`ufw`** — Uncomplicated Firewall, a simple front-end for `iptables`/
`nftables` on Debian/Ubuntu.

**`resolvectl`** — Queries `systemd-resolved`'s state, including the real
upstream resolver behind the `127.0.0.53` stub.

---

## Infrastructure and networking

**VPS** — Virtual Private Server. The machine rented from a hosting provider.

**NAT** — Network Address Translation. When the IP the machine sees
internally differs from its public IP — ruled out in your case by preflight.

**FQDN** — Fully Qualified Domain Name. A complete, unambiguous name like
`mail.example.com` (with the implicit trailing root dot).

**Egress / Ingress** — Outbound and inbound network traffic. The core
distinction in your security question: opening egress on port 25 exposes
nothing; opening ingress does.

**Cattle vs. pet (server)** — Infrastructure metaphor: a "cattle" server is
disposable and reproducible from a script; a "pet" server is unique and
hand-configured, and therefore fragile. The point of `provision.sh` is to
keep the VPS as cattle.

---

## System and SSH

**`sshd_config`** — The SSH server's configuration file.

**`PermitRootLogin`** — Directive that allows or blocks direct root login over
SSH.

**`fail2ban`** — A service that bans IPs after repeated failed login attempts.

**Public/private key pair (SSH)** — An asymmetric pair. The private key never
leaves the machine it was generated on; only the public key goes to the
server, into `~/.ssh/authorized_keys`.

---

## Application architecture

**FOR UPDATE SKIP LOCKED** — A PostgreSQL SQL clause that lets multiple
consumers compete for queue items without blocking each other. Evaluated, and
likely rejected, in delivv's design as over-engineering for a single process.

**Idempotency** — The property of an operation that produces the same result
even if repeated. Relevant both to delivv's API clients (avoiding duplicate
sends) and to the MTA itself (a retry must not duplicate delivery).

**Backoff (exponential, with jitter)** — A retry strategy that waits
progressively longer between attempts, with a random variation (jitter) added
so multiple retries don't land on the same instant and create a new traffic
spike.

---

## Growth and product

**Programmatic SEO** — Automatically generating search-optimized pages from a
structured data source — in this case, one page per error-code-and-provider
combination, generated from the bounce taxonomy.

**ISR** — Incremental Static Regeneration, a Next.js feature for regenerating
static pages on demand without a full site rebuild.

**Funnel** — The sequence of steps a user goes through toward a conversion
(e.g. visit → sign up → first send), measured in PostHog.

**ADR** — Architecture Decision Record. A short document recording a
technical decision and its rationale — what becomes the project's GitHub
Discussions.

---

## Licensing

**MIT** — A permissive license: free use, modification, and redistribution,
including commercial. Chosen for delivv to prioritize adoption.

**AGPL** — Affero GPL. Strong copyleft: whoever *hosts a modified version as a
service* must open-source those modifications. Does not restrict internal
use — the distinction that resolved your concern about cannibalizing Resend's
customers.