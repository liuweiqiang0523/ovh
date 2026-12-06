# Dedicated rescue exit v2

`POST /api/server-control/{service_name}/rescue/exit/v2?account={account_id}`

Use the same panel authentication as the other dedicated server controls. Supply the exact dedicated service name and one explicit OVH account ID; the endpoint does not use the default account. Obtain the boot options from `GET /api/server-control/{service_name}/boot?account={account_id}` and review the current configured rescue boot and one specific `harddisk` option on that account and service. Do not offer options whose details could not be read.

```json
{"confirm":true,"expectedBoot":22,"bootId":42}
```

- `expectedBoot` is the reviewed **configured next boot**, not the running OS.
- `bootId` is the reviewed destination. Both IDs must be positive, distinct integers. The request accepts only these two fields and `confirm: true`.
- The server reads the two exact service-scoped OVH boot detail resources, requires their returned IDs to match and their roles to be `rescue` and `harddisk`, respectively, and then checks the server's configured boot ID. It never chooses a destination from a list or infers a role from a fallback.
- Only after those checks does it PUT the destination `bootId` (no other fields), record the acknowledged boot change locally, and submit one reboot request. The legacy `POST .../rescue/exit` contract is unchanged. Do not fall back to it if v2 is unavailable.

| HTTP result | Contract |
| --- | --- |
| `400 RESCUE_EXIT_INVALID_REQUEST` or `412 NO_OVH_ACCOUNT` | No boot PUT or reboot request. |
| `409 RESCUE_EXIT_BOOT_CHANGED`, `RESCUE_EXIT_SOURCE_NOT_RESCUE`, or `RESCUE_EXIT_TARGET_NOT_HARDDISK` | No boot PUT or reboot request. Refresh and require a new review. |
| `502 RESCUE_EXIT_PREFLIGHT_FAILED` | A read failed or did not establish an exact ID/role or configured boot. No boot PUT or reboot request. |
| `502 RESCUE_EXIT_BOOT_WRITE_FAILED` | The boot PUT was attempted but not confirmed; no reboot request was made by this call. The PUT may still have applied. |
| `502 RESCUE_EXIT_REBOOT_FAILED` | The PUT was acknowledged (`bootChanged: true`, exact `bootId`), but the SDK returned an error and the reboot request was not confirmed. No rollback is attempted. |
| `502 RESCUE_EXIT_REBOOT_UNTRACKABLE`, `success: false` | The PUT was acknowledged (`bootChanged: true`, exact `bootId`). The SDK returned no error, but the receipt lacked a valid `taskId`, so no `task` is returned. OVH may have accepted the reboot. Re-read boot configuration and task status on the same account and service; do not retry automatically or roll back. |
| `200`, `success: true` | The PUT was acknowledged (`bootChanged: true`, exact `bootId`); `task` is the upstream reboot receipt with an exact `taskId` encoded as a positive JSON integer in OVH's signed 64-bit `long` range. Track it by that ID without rounding it. The receipt does not prove completion. |
| `200 RESCUE_EXIT_REBOOT_ALREADY_REQUESTED`, `success: true` | The PUT was acknowledged, but OVH reports an existing reboot and returned no new task. This does not establish which boot that reboot used. |

## Concurrency and recovery

The OVH flow used here has no known conditional boot PUT or transaction coupling the boot change to the reboot. A different panel request, OVH Manager, or another API client can change the configuration after the checks or between the PUT and the reboot. `bootChanged` means OVH acknowledged this request's PUT, not that the destination is still configured, that a reboot finished, or that the machine is running from disk. On an ambiguous or partial result, re-read the boot configuration and task status on the same account and service before deciding what to do. Do not automatically replay the exit or roll back the boot setting.

## Offline contract test

From `server/internal/handlers`, run `GOPROXY=off GOSUMDB=off GOTOOLCHAIN=local go test -race -cover rescue_exit_v2.go rescue_exit_v2_test.go`. This exercises the HTTP contract against an injected fake with no network transport; it does not build the Gin route or the OVH SDK adapter. The normal `go test ./...` from `server` requires the project's Go modules to be available locally when run offline.
