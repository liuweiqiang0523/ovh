package handlers

import (
	"crypto/sha1"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/ovh-buy/server/internal/auth"
)

func TestSupportVersionedCapabilityIsScopedAndAuthenticated(t *testing.T) {
	st, legacy, m := supportFixture(t)
	w := supportRequest(legacy, http.MethodGet, "/tickets/123?account=us", "")
	if w.Code != 200 || strings.Contains(w.Body.String(), `"replyVersion"`) {
		t.Fatal(w.Code, w.Body)
	}
	m.calls = nil
	r := gin.New()
	r.Use(auth.Middleware(auth.Config{Enabled: true, WhitelistPaths: auth.DefaultWhitelist(), DeviceTokenValid: func(token string) (int64, bool) {
		return 1, token == "synthetic-support-device"
	}}))
	RegisterSupportReplyV1(r.Group("/api/ovh/support"), st)
	const path = "/api/ovh/support/tickets/123/reply/v1?account=us"
	for _, method := range []string{http.MethodGet, http.MethodPost} {
		w := supportRequest(r, method, path, `{"body":"test"}`)
		if w.Code != http.StatusUnauthorized || strings.Contains(w.Body.String(), `"replyVersion"`) || len(m.calls) != 0 {
			t.Fatal(method, w.Code, w.Body, m.calls)
		}
	}
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer synthetic-support-device")
	w = httptest.NewRecorder()
	r.ServeHTTP(w, req)
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" || !strings.Contains(w.Body.String(), `"replyVersion":1`) || len(m.posts()) != 0 {
		t.Fatal(w.Code, w.Header(), w.Body)
	}
}

func TestSupportVersionedReplyReadAndWrite(t *testing.T) {
	_, r, m := supportFixture(t)
	m.ticketJSON = `{"ticketId":9007199254740993,"state":"open","ticketNumber":123}`
	m.messagesJSON = `[{"messageId":9007199254740994}]`
	const path = "/tickets/9007199254740993/reply/v1?account=us"
	w := supportRequest(r, http.MethodGet, path, "")
	var result struct {
		ReplyVersion     int    `json:"replyVersion"`
		AccountID        string `json:"accountId"`
		TicketID         string `json:"ticketId"`
		Ticket, Messages json.RawMessage
	}
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.ReplyVersion != 1 || result.AccountID != "us" || result.TicketID != "9007199254740993" || string(result.Ticket) != m.ticketJSON || string(result.Messages) != m.messagesJSON || len(m.posts()) != 0 {
		t.Fatal(w.Code, w.Body)
	}
	m.calls = nil
	w = supportRequest(r, http.MethodPost, path, `{"body":"  Exact\ntext \uD83D\uDE80 \uFFFD \\uD800  "}`)
	var receipt struct {
		ReplyVersion int    `json:"replyVersion"`
		AccountID    string `json:"accountId"`
		TicketID     string `json:"ticketId"`
		Status       string
	}
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &receipt) != nil || receipt.ReplyVersion != 1 || receipt.Status != "submitted" || receipt.AccountID != "us" || receipt.TicketID != "9007199254740993" {
		t.Fatal(w.Code, w.Body)
	}
	var calls []string
	for _, call := range m.calls {
		if call.Host != "api.us.ovhcloud.com" {
			t.Fatal("wrong OVH account", call)
		}
		if !strings.HasSuffix(call.Path, "/auth/time") {
			calls = append(calls, call.Method+" "+call.Path)
		}
	}
	if strings.Join(calls, ",") != "GET /1.0/support/tickets/9007199254740993,POST /1.0/support/tickets/9007199254740993/reply" || len(m.posts()) != 1 || m.posts()[0].Body["body"] != "  Exact\ntext 🚀 � \\uD800  " {
		t.Fatal(calls, m.posts())
	}
}

func TestSupportReplyMalformedPreflightNeverWrites(t *testing.T) {
	for _, raw := range []string{
		`{"ticketId":123,"state":"open"} {}`,
		`{"ticketId":123,"state":"open"} garbage`,
		`{"ticketId":123,"state":"closed","st\u0061te":"open"}`,
		`{"ticketId":123,"state":"open","nested":{"sentinel":1,"sentinel":2}}`,
		`{"ticketId":123.0,"state":"open"}`,
		`{"ticketId":124,"state":"open"}`,
		`{"ticketNumber":123,"state":"open"}`,
		`{"ticketId":123,"State":"open"}`,
		`{"ticketId":123,"state":null}`,
		`{"ticketId":123,"state":true}`,
		`{"ticketId":123,"state":"open"}` + strings.Repeat(" ", 1<<20),
	} {
		_, r, m := supportFixture(t)
		m.ticketJSON = raw
		for _, request := range []struct{ path, body string }{
			{"/tickets/123?account=us", `{"action":"reply","body":"text"}`},
			{"/tickets/123/reply/v1?account=us", `{"body":"text"}`},
		} {
			w := supportRequest(r, http.MethodPost, request.path, request.body)
			if w.Code != 502 || len(m.posts()) != 0 || !strings.Contains(w.Body.String(), `"code":"SUPPORT_DETAIL_INVALID"`) || strings.Contains(w.Body.String(), `"params"`) {
				t.Fatalf("%s %.150q: %d %s, POSTs=%d", request.path, raw, w.Code, w.Body, len(m.posts()))
			}
		}
	}
}

func TestSupportDetailRejectsInvalidReadbackWithoutCapability(t *testing.T) {
	for _, tc := range []struct{ ticket, messages string }{
		{`{"ticketId":123,"state":"open"} []`, `[]`},
		{`{"ticketId":123,"state":"open"}`, `[] {}`},
		{`{"ticketId":123,"state":"open"}`, `null`},
		{`{"ticketId":123,"state":"open"}`, `[null]`},
		{`{"ticketId":123,"state":"open"}`, `[{"body":"one","b\u006fdy":"two"}]`},
	} {
		_, r, m := supportFixture(t)
		m.ticketJSON, m.messagesJSON = tc.ticket, tc.messages
		for _, path := range []string{"/tickets/123?account=us", "/tickets/123/reply/v1?account=us"} {
			w := supportRequest(r, http.MethodGet, path, "")
			if w.Code != 502 || len(m.posts()) != 0 || strings.Contains(w.Body.String(), `"replyVersion"`) || strings.Contains(w.Body.String(), `"messages"`) {
				t.Fatal(path, w.Code, w.Body)
			}
		}
	}
}

func TestSupportVersionedReplyRequiresUnambiguousScopeAndPayload(t *testing.T) {
	for _, tc := range []struct{ path, body string }{
		{"/tickets/123/reply/v1", `{"body":"text"}`},
		{"/tickets/123/reply/v1?account=", `{"body":"text"}`},
		{"/tickets/123/reply/v1?account=US", `{"body":"text"}`},
		{"/tickets/123/reply/v1?account=eu&%61ccount=us", `{"body":"text"}`},
		{"/tickets/123/reply/v1?account=us&junk=%zz", `{"body":"text"}`},
		{"/tickets/0123/reply/v1?account=us", `{"body":"text"}`},
		{"/tickets/+123/reply/v1?account=us", `{"body":"text"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"one","b\u006fdy":"two"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"one"} {}`},
		{"/tickets/123/reply/v1?account=us", `{"Body":"one"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"one","action":"close"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"  "}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"before\uD800 after"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"\uDC00"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"\uD800\u0041"}`},
		{"/tickets/123/reply/v1?account=us", `{"body":"\uDC00\uD800"}`},
		{"/tickets/123/reply/v1?account=us", "{\"body\":\"\xff\"}"},
	} {
		_, r, m := supportFixture(t)
		w := supportRequest(r, http.MethodPost, tc.path, tc.body)
		if w.Code != 400 || len(m.calls) != 0 {
			t.Fatal(tc, w.Code, w.Body, m.calls)
		}
	}
}

func TestSupportVersionedReplySeparatesPreflightAndSubmissionFailures(t *testing.T) {
	const path = "/tickets/123/reply/v1?account=us"
	for _, tc := range []struct {
		name, state              string
		get, post, status, calls int
		code                     string
	}{
		{"closed", "closed", 200, 200, 409, 0, "SUPPORT_STATE_CONFLICT"},
		{"forbidden", "open", 403, 200, 403, 0, "SUPPORT_REQUEST_FAILED"},
		{"rejected", "open", 200, 403, 403, 1, "SUPPORT_SUBMISSION_UNCONFIRMED"},
		{"ambiguous", "open", 200, 503, 502, 1, "SUPPORT_SUBMISSION_UNCONFIRMED"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, r, m := supportFixture(t)
			m.status, m.ticketCode, m.postCode = tc.state, tc.get, tc.post
			w := supportRequest(r, http.MethodPost, path, `{"body":"fixture draft"}`)
			if w.Code != tc.status || len(m.posts()) != tc.calls || !strings.Contains(w.Body.String(), `"code":"`+tc.code+`"`) || strings.Contains(w.Body.String(), `"params"`) || strings.Contains(w.Body.String(), "fixture") {
				t.Fatal(w.Code, w.Body, len(m.posts()))
			}
		})
	}
}

type supportReplyResponseBody struct {
	io.Reader
	read   int
	closed bool
}

func (b *supportReplyResponseBody) Read(p []byte) (int, error) {
	n, err := b.Reader.Read(p)
	b.read += n
	return n, err
}

func (b *supportReplyResponseBody) Close() error { b.closed = true; return nil }

type supportReplyInterrupted struct{}

func (supportReplyInterrupted) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

func TestSupportVersionedReplyUsesBoundedHTTPResponse(t *testing.T) {
	const cap = 1 << 20
	for _, tc := range []struct {
		name           string
		upstream, want int
		body           io.Reader
	}{
		{"real 403", 403, 403, strings.NewReader(`{"code":503,"message":"private diagnostic"}`)},
		{"real 503", 503, 502, strings.NewReader(`{"code":403,"message":"private diagnostic"}`)},
		{"vendor 409", 409, 409, strings.NewReader(`{"code":404}`)},
		{"redirect", 307, 502, strings.NewReader(`{"code":403}`)},
		{"redirect to GET", 302, 502, strings.NewReader(`{"code":403}`)},
		{"empty success", 204, 200, strings.NewReader("")},
		{"opaque success", 201, 200, strings.NewReader("not a receipt")},
		{"limit success", 200, 200, strings.NewReader(strings.Repeat("x", cap))},
		{"oversize success", 200, 502, strings.NewReader(strings.Repeat("x", 2*cap))},
		{"oversize rejection", 403, 403, strings.NewReader(strings.Repeat("x", 2*cap))},
		{"interrupted success", 200, 502, supportReplyInterrupted{}},
		{"interrupted rejection", 403, 403, supportReplyInterrupted{}},
		{"transport error", 0, 502, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, r, m := supportFixture(t)
			body := &supportReplyResponseBody{Reader: tc.body}
			m.replyResponse = func(req *http.Request) (*http.Response, error) {
				timestamp := req.Header.Get("X-Ovh-Timestamp")
				sig := sha1.Sum([]byte("test+test+POST+" + req.URL.String() + `+{"body":"private draft"}+` + timestamp))
				if req.Header.Get("X-Ovh-Application") != "test" || req.Header.Get("X-Ovh-Consumer") != "test" || req.Header.Get("X-Ovh-Signature") != fmt.Sprintf("$1$%x", sig) || timestamp == "" || req.URL.Host != "api.us.ovhcloud.com" {
					t.Error("reply lost selected-account transport or SDK signing")
				}
				if tc.upstream == 0 {
					return nil, io.ErrUnexpectedEOF
				}
				return &http.Response{StatusCode: tc.upstream, Header: http.Header{"Location": {"/1.0/support/tickets/123/reply"}, "X-Ovh-Queryid": {"private query"}}, Body: body, Request: req}, nil
			}
			w := supportRequest(r, http.MethodPost, "/tickets/123/reply/v1?account=us", `{"body":"private draft"}`)
			want := `"code":"SUPPORT_SUBMISSION_UNCONFIRMED"`
			if tc.want == http.StatusOK {
				want = `"status":"submitted"`
			}
			if w.Code != tc.want || !strings.Contains(w.Body.String(), want) || strings.Contains(w.Body.String(), "private") || strings.Contains(w.Body.String(), "params") || len(m.posts()) != 1 {
				t.Fatalf("status %d, body %s, posts %d", w.Code, w.Body, len(m.posts()))
			}
			if tc.body != nil && (!body.closed || body.read > cap+1) {
				t.Fatalf("response not closed or bounded: closed=%t read=%d", body.closed, body.read)
			}
		})
	}
}
