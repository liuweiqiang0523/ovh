package handlers

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
	"github.com/ovh-buy/server/internal/app"
	"github.com/ovh-buy/server/internal/supportreadback"
	"github.com/ovh-buy/server/internal/types"
	ovhsdk "github.com/ovh/go-ovh/ovh"
)

const (
	supportReplyVersion          = 1
	maxSupportReplyResponseBytes = 1 << 20
)

// RegisterSupportReplyV1 mounts both halves of the contract on the existing
// authenticated API group. Only its successful scoped GET advertises v1.
func RegisterSupportReplyV1(group *gin.RouterGroup, state *app.State) {
	const path = "/tickets/:ticket_id/reply/v1"
	group.GET(path, func(c *gin.Context) {
		accountID, id, ok := supportReplyScope(c)
		if !ok {
			return
		}
		acc, client, ok := supportReplyClient(c, state, accountID)
		if !ok {
			return
		}
		detail, ok := supportDetail(c, acc, client, id)
		if !ok {
			return
		}
		detail["replyVersion"] = supportReplyVersion
		detail["ticketId"] = strconv.FormatInt(id, 10)
		c.JSON(http.StatusOK, detail)
	})
	group.POST(path, func(c *gin.Context) {
		accountID, id, ok := supportReplyScope(c)
		if !ok {
			return
		}
		c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 1<<20)
		body, ok := supportReplyBody(c.Request.Body)
		if !ok {
			supportReplyError(c, http.StatusBadRequest, "SUPPORT_PAYLOAD_INVALID", "回复参数格式不正确或正文为空")
			return
		}
		acc, client, ok := supportReplyClient(c, state, accountID)
		if !ok || !supportReplyPreflight(c, client, id) {
			return
		}
		if status, confirmed := postSupportReplyV1(c.Request.Context(), client, id, body); !confirmed {
			supportReplyError(c, supportHTTPErrorStatus(status), "SUPPORT_SUBMISSION_UNCONFIRMED", "提交结果未能确认,请刷新工单核对,避免重复发送")
			return
		}
		c.JSON(http.StatusOK, gin.H{"replyVersion": supportReplyVersion, "accountId": acc.ID, "ticketId": strconv.FormatInt(id, 10), "status": "submitted"})
	})
}

func supportReplyScope(c *gin.Context) (string, int64, bool) {
	c.Header("Cache-Control", "no-store")
	q, err := url.ParseQuery(c.Request.URL.RawQuery)
	if accounts := q["account"]; err != nil || len(accounts) != 1 || strings.TrimSpace(accounts[0]) == "" {
		supportReplyError(c, http.StatusBadRequest, "SUPPORT_ACCOUNT_NOT_FOUND", "必须指定一个有效的 OVH 账户")
		return "", 0, false
	}
	rawID := c.Param("ticket_id")
	id, err := strconv.ParseInt(rawID, 10, 64)
	if err != nil || id <= 0 || strconv.FormatInt(id, 10) != rawID {
		supportReplyError(c, http.StatusBadRequest, "SUPPORT_TICKET_ID_INVALID", "工单内部 ID 无效")
		return "", 0, false
	}
	return q["account"][0], id, true
}

func supportReplyClient(c *gin.Context, state *app.State, accountID string) (types.OVHAccount, *ovhsdk.Client, bool) {
	acc, ok := state.FindAccount(accountID)
	if !ok || acc.ID != accountID {
		supportReplyError(c, http.StatusBadRequest, "SUPPORT_ACCOUNT_NOT_FOUND", "OVH 账户不存在")
		return acc, nil, false
	}
	client, err := supportClientForAccount(state, c, acc)
	return acc, client, err == nil
}

// Only one exact `body` member is allowed. Decode it as text, check EOF, and
// preserve it unchanged; TrimSpace is used only to reject blank replies.
func supportReplyBody(r io.Reader) (string, bool) {
	raw, err := io.ReadAll(r)
	if err != nil || !utf8.Valid(raw) || !json.Valid(raw) || !supportReplyValidEscapes(raw) {
		return "", false
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	if token, err := d.Token(); err != nil || token != json.Delim('{') {
		return "", false
	}
	if token, err := d.Token(); err != nil || token != "body" {
		return "", false
	}
	var body string
	if d.Decode(&body) != nil || strings.TrimSpace(body) == "" {
		return "", false
	}
	if token, err := d.Token(); err != nil || token != json.Delim('}') {
		return "", false
	}
	_, err = d.Token()
	return body, err == io.EOF
}

// Call only after json.Valid. encoding/json accepts unpaired UTF-16 surrogate
// escapes and silently replaces them with U+FFFD when decoding strings.
func supportReplyValidEscapes(raw []byte) bool {
	for i := 0; i < len(raw); i++ {
		if raw[i] != '\\' {
			continue
		}
		i++ // Skip escaped backslashes as well as other non-Unicode escapes.
		if raw[i] != 'u' {
			continue
		}
		unit, _ := strconv.ParseUint(string(raw[i+1:i+5]), 16, 16)
		i += 4
		if unit >= 0xDC00 && unit <= 0xDFFF {
			return false
		}
		if unit >= 0xD800 && unit <= 0xDBFF {
			if i+6 >= len(raw) || raw[i+1] != '\\' || raw[i+2] != 'u' {
				return false
			}
			low, _ := strconv.ParseUint(string(raw[i+3:i+7]), 16, 16)
			if low < 0xDC00 || low > 0xDFFF {
				return false
			}
			i += 6
		}
	}
	return true
}

func supportReplyPreflight(c *gin.Context, client *ovhsdk.Client, id int64) bool {
	// Verify complete JSON and exact internal identity before interpreting state.
	raw, err := supportreadback.Ticket(c.Request.Context(), client, id)
	if err != nil {
		supportEvidenceFailure(c, err)
		return false
	}
	var fields map[string]json.RawMessage
	var state string
	if json.Unmarshal(raw, &fields) != nil || json.Unmarshal(fields["state"], &state) != nil || state == "" {
		supportEvidenceFailure(c, supportreadback.ErrInvalid)
		return false
	}
	if state != "open" {
		supportReplyError(c, http.StatusConflict, "SUPPORT_STATE_CONFLICT", "工单状态已变化或不允许此操作,请刷新后重试")
		return false
	}
	return true
}

func postSupportReplyV1(ctx context.Context, client *ovhsdk.Client, id int64, body string) (status int, confirmed bool) {
	if ctx.Err() != nil {
		return 0, false
	}
	path := "/support/tickets/" + strconv.FormatInt(id, 10) + "/reply"
	req, err := client.NewRequest(http.MethodPost, path, map[string]string{"body": body}, true)
	if err != nil {
		return 0, false
	}
	// The isolated account client disallows redirects; do not make the POST
	// body replayable or fall back to another call on an ambiguous result.
	req.GetBody = nil
	resp, err := client.Do(req.WithContext(ctx))
	if err != nil {
		return 0, false
	}
	defer resp.Body.Close()
	// Use the actual status, not the SDK's APIError.Code (which JSON can
	// overwrite). A 2xx only acknowledges submission when fully read within
	// the limit; the reply endpoint does not require a response JSON shape.
	n, err := io.Copy(io.Discard, io.LimitReader(resp.Body, maxSupportReplyResponseBytes+1))
	return resp.StatusCode, resp.StatusCode >= 200 && resp.StatusCode < 300 && err == nil && n <= maxSupportReplyResponseBytes
}

func supportReplyError(c *gin.Context, status int, code, message string) {
	c.JSON(status, gin.H{"success": false, "error": message, "code": code})
}

func supportEvidenceFailure(c *gin.Context, err error) {
	switch {
	case errors.Is(err, supportreadback.ErrInvalid), errors.Is(err, supportreadback.ErrTicketID), errors.Is(err, supportreadback.ErrRead), errors.Is(err, supportreadback.ErrTooLarge):
		supportReplyError(c, http.StatusBadGateway, "SUPPORT_DETAIL_INVALID", "无法核对工单详情或消息")
	default:
		supportReplyError(c, supportUpstreamStatus(err), "SUPPORT_REQUEST_FAILED", "无法读取 OVH 工单")
	}
}
