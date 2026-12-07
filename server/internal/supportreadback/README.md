# OVH support reply evidence prerequisite

`Ticket` and `Messages` are deliberately unwired read-only adapters for the two
support evidence GETs. Use only the existing request-local SDK client from
`supportClient`, sequentially. Do not create a new HTTP client or transport.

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

## Handler integration still required

- In `handlers/support.go`, keep account resolution, `supportClient` and the
  request context. Replace the two evidence reads in `GetSupportTicket` with
  `supportreadback.Ticket(ctx, client, id)` and then
  `supportreadback.Messages(ctx, client, id)`. Return neither as a successful
  snapshot if either fails. Keep raw JSON as `json.RawMessage` or extract exact
  fields from the validated values rather than decoding numbers as floats.
- In the reply-only preflight of `UpdateSupportTicket`, use `Ticket` and read
  the exact `state` member as a string from the validated object; permit the
  existing single POST only when the preflight identifies this ticket and
  proves `state == "open"`. Do not route close/reopen or any POST through this
  reader. Keep acknowledgments separate from observation; never retry a POST.
- Map invalid shape, ID, size and incomplete-read failures to a content-free
  support failure; preserve actual upstream status mapping without forwarding
  raw diagnostics. Verify handler routing and zero POST on invalid preflight
  with injected fixtures before considering any native reply capability.

No handler changes were made: the package cannot currently be built offline
because `github.com/shirou/gopsutil/v4@v4.26.4`, imported by
`internal/handlers/system_metrics.go`, is not cached. To exercise the adapter
itself, run from `server/`:

```sh
GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off go test -mod=readonly -race -count=1 ./internal/supportreadback
```

The tests use the pinned SDK with an in-memory `RoundTripper` (including a clock
fixture); they do not open sockets or issue real requests.
