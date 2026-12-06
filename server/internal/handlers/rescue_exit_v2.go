package handlers

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

type rescueExitClient interface {
	GetWithContext(context.Context, string, any) error
	PutWithContext(context.Context, string, any, any) error
	PostWithContext(context.Context, string, any, any) error
}

// The adapter mounts this under the existing authenticated, service-name-validated group.
func serveRescueExitV2(w http.ResponseWriter, r *http.Request, service string, resolve func(string) (rescueExitClient, error), record func(int64), alreadyRequested func(error) bool) {
	respond := func(status int, body map[string]any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(body)
	}
	fail := func(status int, code, message string) {
		respond(status, map[string]any{"success": false, "code": code, "error": message})
	}
	query, err := url.ParseQuery(r.URL.RawQuery)
	account := query["account"]
	if err != nil || len(account) != 1 || account[0] == "" || strings.TrimSpace(account[0]) != account[0] {
		fail(http.StatusBadRequest, "RESCUE_EXIT_INVALID_REQUEST", "必须指定一个明确的 OVH 账户")
		return
	}
	expected, target, ok := decodeRescueExitV2(http.MaxBytesReader(w, r.Body, 4096))
	if !ok {
		fail(http.StatusBadRequest, "RESCUE_EXIT_INVALID_REQUEST", "必须确认重启并指定已核对的当前启动项和不同的硬盘启动项")
		return
	}
	client, err := resolve(account[0])
	if err != nil {
		fail(http.StatusPreconditionFailed, "NO_OVH_ACCOUNT", "指定的 OVH 账户不可用或凭据不全")
		return
	}

	ctx := r.Context()
	path := "/dedicated/server/" + service
	var current struct {
		BootID int64 `json:"bootId"`
	}
	// Read exact service-scoped boot details, not a list or a synthesized role.
	// Check the configured boot last to narrow (not close) the race before PUT.
	for _, check := range []struct {
		id                  int64
		role, code, message string
	}{
		{expected, "rescue", "RESCUE_EXIT_SOURCE_NOT_RESCUE", "已核对的当前启动项不是救援启动项"},
		{target, "harddisk", "RESCUE_EXIT_TARGET_NOT_HARDDISK", "所选启动项不是硬盘启动项"},
	} {
		var boot struct {
			ID   int64  `json:"bootId"`
			Role string `json:"bootType"`
		}
		if err := client.GetWithContext(ctx, fmt.Sprintf("%s/boot/%d", path, check.id), &boot); err != nil || boot.ID != check.id || boot.Role == "" {
			fail(http.StatusBadGateway, "RESCUE_EXIT_PREFLIGHT_FAILED", "无法核对该服务器的启动项，未执行操作")
			return
		}
		if boot.Role != check.role {
			fail(http.StatusConflict, check.code, check.message)
			return
		}
	}
	if err := client.GetWithContext(ctx, path, &current); err != nil || current.BootID <= 0 {
		fail(http.StatusBadGateway, "RESCUE_EXIT_PREFLIGHT_FAILED", "无法核对该服务器当前配置的启动项，未执行操作")
		return
	}
	if current.BootID != expected {
		fail(http.StatusConflict, "RESCUE_EXIT_BOOT_CHANGED", "启动配置已变化，请重新核对后再操作")
		return
	}

	// OVH exposes no known conditional boot PUT or atomic PUT+reboot. Do not
	// compensate or retry an ambiguous write, or claim that a reboot ran the disk.
	if err := client.PutWithContext(ctx, path, map[string]int64{"bootId": target}, nil); err != nil {
		fail(http.StatusBadGateway, "RESCUE_EXIT_BOOT_WRITE_FAILED", "未能确认启动项写入；本次未请求重启，请先重新查询启动配置")
		return
	}
	record(target)
	result := map[string]any{"success": true, "bootId": target, "bootChanged": true}
	var task map[string]json.RawMessage
	if err := client.PostWithContext(ctx, path+"/reboot", nil, &task); err != nil {
		if alreadyRequested(err) {
			result["code"] = "RESCUE_EXIT_REBOOT_ALREADY_REQUESTED"
			result["message"] = "硬盘启动项已写入；OVH 报告已有重启请求，未返回新任务，请核对任务和启动状态"
			respond(http.StatusOK, result)
			return
		}
		result["success"] = false
		result["code"] = "RESCUE_EXIT_REBOOT_FAILED"
		result["error"] = "硬盘启动项已写入，但未能确认重启请求；请先查询状态，不要直接重试"
		respond(http.StatusBadGateway, result)
		return
	}
	// OVH's dedicated task ID is a long. Decode only the exact field and
	// keep the receipt raw so large IDs never round through float64.
	var taskID int64
	if err := json.Unmarshal(task["taskId"], &taskID); err != nil || taskID <= 0 {
		result["success"] = false
		result["code"] = "RESCUE_EXIT_REBOOT_UNTRACKABLE"
		result["error"] = "硬盘启动项已写入，重启请求可能已受理，但没有可追踪的任务编号；请先查询状态，不要直接重试"
		respond(http.StatusBadGateway, result)
		return
	}
	result["task"] = task
	result["message"] = "硬盘启动项已写入并提交重启请求，请查看 OVH 任务状态"
	respond(http.StatusOK, result)
}

// Use exact field names and reject duplicates: the mutation must have only one
// interpretation of the reviewed source and destination.
func decodeRescueExitV2(body io.Reader) (expected, target int64, ok bool) {
	d := json.NewDecoder(body)
	if token, err := d.Token(); err != nil || token != json.Delim('{') {
		return 0, 0, false
	}
	seen := make(map[string]bool, 3)
	var confirm bool
	for d.More() {
		token, err := d.Token()
		key, isString := token.(string)
		if err != nil || !isString || seen[key] {
			return 0, 0, false
		}
		seen[key] = true
		switch key {
		case "confirm":
			err = d.Decode(&confirm)
		case "expectedBoot":
			err = d.Decode(&expected)
		case "bootId":
			err = d.Decode(&target)
		default:
			return 0, 0, false
		}
		if err != nil {
			return 0, 0, false
		}
	}
	if token, err := d.Token(); err != nil || token != json.Delim('}') {
		return 0, 0, false
	}
	_, err := d.Token()
	return expected, target, err == io.EOF && confirm && expected > 0 && target > 0 && expected != target
}
