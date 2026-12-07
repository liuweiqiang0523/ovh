# OVH support reply evidence prerequisite

`Ticket` and `Messages` are read-only adapters for the two support evidence
GETs. They use the existing request-local, isolated SDK client sequentially,
without replacing the account transport.

In go-ovh v1.5.1, `GetWithContext` calls `NewRequest`, attaches the context,
calls `Do`, then calls `UnmarshalResponse`. The latter reads the whole response
but decodes only one value; even a `json.RawMessage` loses any suffix. This
adapter uses the same exported signing and sending methods, then reads the
original response body through EOF before interpreting successful JSON. It
inherits the account transport (proxy, fingerprint and watchdog), redirect
policy, SDK timeout and signing behavior. The SDK's signing-time `/auth/time`
request is unchanged, including its lack of the caller's context; the limit
below is for the two support responses, not SDK clock sync.

The local guard is 1 MiB per body, including whitespace and non-2xx bodies, and
64 levels of JSON containers. A response over the limit, interrupted read,
invalid JSON/UTF-8, repeated decoded object member at any level, or wrong root
shape produces no evidence. Ticket identity is the exact positive decimal
internal ID, either a JSON integer or a string. A message list must be an array
of objects; `[]` is valid, but `null` is not. This does not validate individual
message IDs, author, or body, or attribute an observed message to a particular
send. For bounded non-2xx responses, the SDK error type is retained, with the
actual HTTP status authoritative. SDK error strings may contain upstream data;
do not expose them as reply evidence or diagnostic payloads for a native client.

## Panel reply v1 candidate

The existing panel API registers both methods together at
`/api/ovh/support/tickets/:ticket_id/reply/v1?account=<id>`, under its existing
panel authentication policy. Both require exactly one explicit account query
value (form-url-encode it) and a canonical positive decimal internal ticket ID
in the path. Account lookup is case-sensitive and never uses the default on
the v1 routes. Each workflow uses one isolated client pinned to the resolved
account snapshot.

- **GET** returns `accountId`, `accountName`, `ticketId` (canonical decimal
  string), `ticket`, `messages`, and `replyVersion: 1`. Both vendor reads must
  pass before the capability is emitted. The version denotes the available
  contract, not that this ticket can currently be replied to. The same GET is
  used for preflight display and independent reconciliation.
- **POST** accepts exactly `{"body":"<approved text>"}` (1 MiB request limit;
  invalid UTF-8, unpaired UTF-16 escapes, and blank text are rejected; otherwise
  text is passed unchanged). The handler
  reads the exact ticket again and checks the exact `state` field only after
  strict validation, then submits at most one OVH reply if `state == "open"`.
  The state check is not atomic with the write. A `409 SUPPORT_STATE_CONFLICT`
  from this handler occurs before any vendor POST. Other failures after the
  send attempt use `SUPPORT_SUBMISSION_UNCONFIRMED`; do not automatically retry.
  The reply POST uses the pinned SDK client for signing and transport. Its real
  HTTP status governs the result (upstream 4xx are preserved; other failures
  map to 502). Only a 2xx with a complete response no larger than 1 MiB is
  acknowledged; no response JSON shape is required.
- A successful POST returns `replyVersion: 1`, `accountId`, `ticketId` (string)
  and `status: "submitted"`. It is acknowledgment only, not message visibility
  or attribution. There is no server idempotency key or automatic reconciliation.
  Versioned responses are `Cache-Control: no-store`; errors do not expose raw
  OVH diagnostics. Invalid evidence fails with `502 SUPPORT_DETAIL_INVALID`.

Legacy detail and reply preflight share the strict adapter. Their routes,
legacy account resolution, reply trimming, SDK POST flow and successful
envelope remain; legacy responses never advertise v1. Sanitized read errors
use localized wording without requiring upstream detail. List, create, close and reopen still
use their existing flows. Native remains read-only in this candidate: never
infer v1 from legacy success or fall back to the legacy reply action.

## Offline checks

From `server/` (Bash), using only cached pinned modules:

```sh
export GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off GOFLAGS=-mod=readonly
go test -race -count=1 ./internal/supportreadback
GIN_MODE=release go test -race -count=1 \
  internal/handlers/{support,support_reply_v1,util,service_billing,support_test,support_reply_v1_test}.go \
  -run '^TestSupport'
```

This file-list run exercises actual Gin route registration, panel auth,
account resolution, SDK signing and strict reads through an injected in-memory
OVH transport (including clock sync). It does not build or start the full
server. The ordinary handlers package build is blocked by uncached
`github.com/shirou/gopsutil/v4@v4.26.4` from `system_metrics.go`. The server entry
point additionally needs uncached `gin-contrib/cors@v1.7.2` and
`joho/godotenv@v1.5.1`; its group registration is source-reviewed, not executed.
