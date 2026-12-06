package handlers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

const (
	rescueExitServerPath = "/dedicated/server/ns-fixture"
	rescueExitV2Path     = "/api/server-control/ns-fixture/rescue/exit/v2"
	rescueExitValidBody  = `{"confirm":true,"expectedBoot":22,"bootId":42}`
)

// The fake has no transport. Unexpected calls fail rather than falling through to OVH.
type fakeRescueExit struct {
	t                 *testing.T
	reads             map[string]string
	writes            []string
	bootRecord        int64
	putErr, rebootErr error
	taskBody          string
	resolved          int
}

func newFakeRescueExit(t *testing.T) *fakeRescueExit {
	return &fakeRescueExit{t: t, reads: map[string]string{
		rescueExitServerPath:              `{"bootId":22}`,
		rescueExitServerPath + "/boot/22": `{"bootId":22,"bootType":"rescue"}`,
		rescueExitServerPath + "/boot/42": `{"bootId":42,"bootType":"harddisk"}`,
		// 1 is also a disk, but was not reviewed and must never be selected.
		rescueExitServerPath + "/boot/1": `{"bootId":1,"bootType":"harddisk"}`,
	}, taskBody: `{"taskId":95,"status":"todo"}`}
}

func (f *fakeRescueExit) GetWithContext(_ context.Context, path string, out any) error {
	if len(f.writes) > 0 {
		f.t.Errorf("read after mutation: %s", path)
	}
	if body, ok := f.reads[path]; ok {
		return json.Unmarshal([]byte(body), out)
	}
	return fmt.Errorf("fixture has no response for %s", path)
}

func (f *fakeRescueExit) PutWithContext(_ context.Context, path string, input, _ any) error {
	body, err := json.Marshal(input)
	if err != nil {
		return err
	}
	f.writes = append(f.writes, "PUT "+path+" "+string(body))
	return f.putErr
}

func (f *fakeRescueExit) PostWithContext(_ context.Context, path string, input, out any) error {
	f.writes = append(f.writes, "POST "+path)
	if input != nil || f.bootRecord != 42 {
		f.t.Errorf("reboot payload=%v, recorded boot=%d", input, f.bootRecord)
	}
	if f.rebootErr != nil {
		return f.rebootErr
	}
	if f.taskBody == "" {
		return nil // Model SDK success without a decoded receipt.
	}
	return json.Unmarshal([]byte(f.taskBody), out)
}

func TestRescueExitV2UntrackableRebootReceiptIsPartialFailure(t *testing.T) {
	for _, tc := range []struct{ name, body string }{
		{"no decoded body", ""},
		{"null receipt", `null`},
		{"empty object", `{}`},
		{"missing task ID", `{"status":"todo"}`},
		{"null task ID", `{"taskId":null}`},
		{"zero task ID", `{"taskId":0}`},
		{"negative task ID", `{"taskId":-1}`},
		{"fractional task ID", `{"taskId":95.5}`},
		{"exponent task ID", `{"taskId":95e0}`},
		{"quoted task ID", `{"taskId":"95"}`},
		{"boolean task ID", `{"taskId":true}`},
		{"wrong field casing", `{"TaskId":95}`},
		{"overflowing task ID", `{"taskId":9223372036854775808}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFakeRescueExit(t)
			f.taskBody = tc.body
			w, result := f.request("?account=eu", rescueExitValidBody)
			wantWrites := []string{`PUT ` + rescueExitServerPath + ` {"bootId":42}`, `POST ` + rescueExitServerPath + `/reboot`}
			_, hasTask := result["task"]
			if w.Code != 502 || result["code"] != "RESCUE_EXIT_REBOOT_UNTRACKABLE" || result["success"] != false || result["bootChanged"] != true || result["bootId"] != float64(42) || hasTask || !reflect.DeepEqual(f.writes, wantWrites) || f.bootRecord != 42 {
				t.Fatalf("status=%d response=%s writes=%v bootRecord=%d", w.Code, w.Body, f.writes, f.bootRecord)
			}
		})
	}
}

func TestRescueExitV2ReturnsExactLongTaskID(t *testing.T) {
	f := newFakeRescueExit(t)
	f.taskBody = `{"taskId":9223372036854775807,"status":"todo"}`
	w, _ := f.request("?account=eu", rescueExitValidBody)
	var result struct {
		Success bool `json:"success"`
		Task    struct {
			ID int64 `json:"taskId"`
		} `json:"task"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || w.Code != 200 || !result.Success || result.Task.ID != 9223372036854775807 {
		t.Fatalf("status=%d response=%s decode error=%v", w.Code, w.Body, err)
	}
}

func TestRescueExitV2MalformedRebootReceiptIsPartialFailure(t *testing.T) {
	f := newFakeRescueExit(t)
	f.taskBody = `[]`
	w, result := f.request("?account=eu", rescueExitValidBody)
	if w.Code != 502 || result["code"] != "RESCUE_EXIT_REBOOT_FAILED" || result["success"] != false || result["bootChanged"] != true || result["task"] != nil || len(f.writes) != 2 {
		t.Fatalf("status=%d response=%s writes=%v", w.Code, w.Body, f.writes)
	}
}

func (f *fakeRescueExit) request(query, body string) (*httptest.ResponseRecorder, map[string]any) {
	f.t.Helper()
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, rescueExitV2Path+query, strings.NewReader(body))
	serveRescueExitV2(w, r, "ns-fixture", func(account string) (rescueExitClient, error) {
		f.resolved++
		if account != "eu" {
			f.t.Errorf("resolved account %q", account)
		}
		return f, nil
	}, func(bootID int64) { f.bootRecord = bootID }, func(err error) bool {
		return errors.Is(err, errFixtureRebootPending)
	})
	var result map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil {
		f.t.Fatalf("expected JSON, got %d %s: %v", w.Code, w.Body, err)
	}
	return w, result
}

var errFixtureRebootPending = errors.New("fixture: reboot already requested")

func TestRescueExitV2WritesExactlyReviewedDiskThenReturnsTask(t *testing.T) {
	f := newFakeRescueExit(t)
	w, result := f.request("?account=eu", rescueExitValidBody)
	wantWrites := []string{`PUT ` + rescueExitServerPath + ` {"bootId":42}`, `POST ` + rescueExitServerPath + `/reboot`}
	wantTask := map[string]any{"taskId": float64(95), "status": "todo"}
	if w.Code != 200 || result["success"] != true || result["bootId"] != float64(42) || result["bootChanged"] != true || !reflect.DeepEqual(result["task"], wantTask) || !reflect.DeepEqual(f.writes, wantWrites) {
		t.Fatalf("status=%d response=%s writes=%v", w.Code, w.Body, f.writes)
	}
}

func TestRescueExitV2RejectsUnreviewableRequestsBeforeResolvingClient(t *testing.T) {
	for _, tc := range []struct{ name, query, body string }{
		{"no account", "", rescueExitValidBody},
		{"blank account", "?account=%20", rescueExitValidBody},
		{"duplicate account", "?account=eu&account=other", rescueExitValidBody},
		{"malformed query", "?account=eu&account=%FF%ZZ", rescueExitValidBody},
		{"no confirmation", "?account=eu", `{"expectedBoot":22,"bootId":42}`},
		{"no expected boot", "?account=eu", `{"confirm":true,"bootId":42}`},
		{"no target", "?account=eu", `{"confirm":true,"expectedBoot":22}`},
		{"negative target", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":-2}`},
		{"null target", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":null}`},
		{"same target", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":22}`},
		{"fractional target", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":42.5}`},
		{"duplicate target", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":1,"bootId":42}`},
		{"unexpected field", "?account=eu", `{"confirm":true,"expectedBoot":22,"bootId":42,"rescueMail":"fixture@example.org"}`},
		{"trailing value", "?account=eu", rescueExitValidBody + ` {}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFakeRescueExit(t)
			w, result := f.request(tc.query, tc.body)
			if w.Code != 400 || result["code"] != "RESCUE_EXIT_INVALID_REQUEST" || f.resolved != 0 {
				t.Fatalf("status=%d response=%s resolutions=%d", w.Code, w.Body, f.resolved)
			}
		})
	}
}

func TestRescueExitV2PreflightFailureMakesNoMutations(t *testing.T) {
	for _, tc := range []struct {
		name, path, response string
		status               int
		code                 string
	}{
		{"stale boot", "", `{"bootId":1}`, 409, "RESCUE_EXIT_BOOT_CHANGED"},
		{"missing current boot", "", `{}`, 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"unavailable current boot", "", "", 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"current not rescue", "/boot/22", `{"bootId":22,"bootType":"harddisk"}`, 409, "RESCUE_EXIT_SOURCE_NOT_RESCUE"},
		{"wrong source ID", "/boot/22", `{"bootId":23,"bootType":"rescue"}`, 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"wrong target role", "/boot/42", `{"bootId":42,"bootType":"network"}`, 409, "RESCUE_EXIT_TARGET_NOT_HARDDISK"},
		{"wrong target ID", "/boot/42", `{"bootId":1,"bootType":"harddisk"}`, 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"missing target ID", "/boot/42", `{"bootType":"harddisk"}`, 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"missing target role", "/boot/42", `{"bootId":42}`, 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
		{"unavailable target detail", "/boot/42", "", 502, "RESCUE_EXIT_PREFLIGHT_FAILED"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFakeRescueExit(t)
			path := rescueExitServerPath + tc.path
			if tc.response == "" {
				delete(f.reads, path)
			} else {
				f.reads[path] = tc.response
			}
			w, result := f.request("?account=eu", rescueExitValidBody)
			if w.Code != tc.status || result["code"] != tc.code || result["success"] != false || len(f.writes) != 0 || f.bootRecord != 0 {
				t.Fatalf("status=%d response=%s writes=%v bootRecord=%d", w.Code, w.Body, f.writes, f.bootRecord)
			}
		})
	}
}

func TestRescueExitV2PutFailureDoesNotRebootOrRecord(t *testing.T) {
	f := newFakeRescueExit(t)
	f.putErr = errors.New("fixture: PUT response unavailable")
	w, result := f.request("?account=eu", rescueExitValidBody)
	if w.Code != 502 || result["code"] != "RESCUE_EXIT_BOOT_WRITE_FAILED" || result["success"] != false || result["bootChanged"] != nil || len(f.writes) != 1 || f.bootRecord != 0 {
		t.Fatalf("status=%d response=%s writes=%v bootRecord=%d", w.Code, w.Body, f.writes, f.bootRecord)
	}
}

func TestRescueExitV2RebootFailureReportsAppliedBootChange(t *testing.T) {
	f := newFakeRescueExit(t)
	f.rebootErr = errors.New("fixture: no reboot receipt")
	w, result := f.request("?account=eu", rescueExitValidBody)
	if w.Code != 502 || result["code"] != "RESCUE_EXIT_REBOOT_FAILED" || result["success"] != false || result["bootChanged"] != true || result["bootId"] != float64(42) || result["task"] != nil || len(f.writes) != 2 || f.bootRecord != 42 {
		t.Fatalf("status=%d response=%s writes=%v bootRecord=%d", w.Code, w.Body, f.writes, f.bootRecord)
	}
}

func TestRescueExitV2AlreadyRequestedReportsNoNewTask(t *testing.T) {
	f := newFakeRescueExit(t)
	f.rebootErr = errFixtureRebootPending
	w, result := f.request("?account=eu", rescueExitValidBody)
	if w.Code != 200 || result["code"] != "RESCUE_EXIT_REBOOT_ALREADY_REQUESTED" || result["success"] != true || result["bootChanged"] != true || result["bootId"] != float64(42) || result["task"] != nil || len(f.writes) != 2 || f.bootRecord != 42 {
		t.Fatalf("status=%d response=%s writes=%v bootRecord=%d", w.Code, w.Body, f.writes, f.bootRecord)
	}
}
