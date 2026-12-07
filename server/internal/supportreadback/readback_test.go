package supportreadback

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	ovhsdk "github.com/ovh/go-ovh/ovh"
)

type transportFunc func(*http.Request) (*http.Response, error)

func (f transportFunc) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

type trackedBody struct {
	io.Reader
	closed bool
}

func (b *trackedBody) Close() error { b.closed = true; return nil }

type contextKey struct{}

const fixtureConsumer = "synthetic-consumer"
const fixtureQuery = "synthetic-query"

func fixture(t *testing.T, wantPath string, status int, body io.Reader) (*ovhsdk.Client, context.Context, *trackedBody, *int) {
	t.Helper()
	client, err := ovhsdk.NewClient("https://support-fixture.invalid/1.0", "synthetic-app", "synthetic-signing-key", fixtureConsumer)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.WithValue(context.Background(), contextKey{}, "fixture")
	tracked := &trackedBody{Reader: body}
	calls := 0
	client.Timeout = 15 * time.Second
	client.Client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	client.Client.Transport = transportFunc(func(req *http.Request) (*http.Response, error) {
		if req.Method != http.MethodGet || req.URL.Host != "support-fixture.invalid" {
			t.Fatalf("unexpected fixture request: %s %s", req.Method, req.URL)
		}
		if client.Client.Timeout != client.Timeout {
			t.Fatal("SDK timeout not applied")
		}
		if req.URL.Path == "/1.0/auth/time" {
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("1700000000"))}, nil
		}
		calls++
		if req.URL.Path != wantPath || req.URL.RawQuery != "" || req.Context().Value(contextKey{}) != "fixture" || req.Header.Get("X-Ovh-Consumer") != fixtureConsumer || !strings.HasPrefix(req.Header.Get("X-Ovh-Signature"), "$1$") {
			t.Fatalf("request lost scope, context, or SDK authentication: %s", req.URL)
		}
		return &http.Response{StatusCode: status, Header: http.Header{"X-Ovh-Queryid": {fixtureQuery}, "Location": {"/unexpected"}}, Body: tracked}, nil
	})
	return client, ctx, tracked, &calls
}

func TestTicketRequiresOriginalCompleteBody(t *testing.T) {
	const ticket = `{"ticketId":9007199254740993,"state":"open"}`
	for _, tc := range []struct {
		name, wire string
		wantErr    error
	}{
		{"valid whitespace preserved", "\t" + ticket + "\r\n", nil},
		{"string identity", `{"ticketId":"9007199254740993"}`, nil},
		{"second value", ticket + "\n{}", ErrInvalid},
		{"incomplete suffix", ticket + "\n[", ErrInvalid},
		{"non JSON whitespace", ticket + "\u00a0", ErrInvalid},
		{"nested duplicate", `{"ticketId":9007199254740993,"x":[{"n":1,"\u006e":2}]}`, ErrInvalid},
		{"invalid UTF8", `{"ticketId":9007199254740993,"x":"` + "\xff" + `"}`, ErrInvalid},
		{"wrong shape", `[]`, ErrInvalid},
		{"empty", "", ErrInvalid},
		{"missing identity", `{}`, ErrTicketID},
		{"different identity", `{"ticketId":9007199254740992}`, ErrTicketID},
		{"fractional identity", `{"ticketId":9007199254740993.0}`, ErrTicketID},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client, ctx, body, calls := fixture(t, "/1.0/support/tickets/9007199254740993", 200, strings.NewReader(tc.wire))
			got, err := Ticket(ctx, client, 9007199254740993)
			if !errors.Is(err, tc.wantErr) || (err == nil && string(got) != tc.wire) || (err != nil && got != nil) {
				t.Fatalf("unexpected result: body length %d, error %v", len(got), err)
			}
			if !body.closed || *calls != 1 {
				t.Fatal("response not closed or unexpected dispatch count")
			}
		})
	}
}

func TestMessagesShapeAndBounds(t *testing.T) {
	for _, tc := range []struct {
		name, wire string
		wantErr    error
	}{
		{"empty array", `[]`, nil},
		{"message array", `[{"body":"example","meta":{"id":1}}]`, nil},
		{"null", `null`, ErrInvalid},
		{"scalar row", `[{},null]`, ErrInvalid},
		{"truncated", `[{}`, ErrInvalid},
		{"suffix", `[] false`, ErrInvalid},
		{"duplicate", `[{"id":1,"\u0069d":2}]`, ErrInvalid},
		{"depth", `[{"x":` + strings.Repeat("[", 70) + "0" + strings.Repeat("]", 70) + `}]`, ErrInvalid},
		{"exact limit", `[]` + strings.Repeat(" ", maxBodyBytes-2), nil},
		{"over limit", `[]` + strings.Repeat(" ", maxBodyBytes-1), ErrTooLarge},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client, ctx, body, calls := fixture(t, "/1.0/support/tickets/42/messages", 200, strings.NewReader(tc.wire))
			got, err := Messages(ctx, client, 42)
			if !errors.Is(err, tc.wantErr) || (err == nil && string(got) != tc.wire) || (err != nil && got != nil) || !body.closed || *calls != 1 {
				t.Fatalf("unexpected result: body length %d, error %v, closed %t, calls %d", len(got), err, body.closed, *calls)
			}
		})
	}
}

func TestSDKGetDecodesOnlyFirstValue(t *testing.T) {
	client, ctx, _, _ := fixture(t, "/1.0/support/tickets/42", 200, strings.NewReader(`{"ticketId":42} {}`))
	var raw json.RawMessage
	if err := client.GetWithContext(ctx, "/support/tickets/42", &raw); err != nil || string(raw) != `{"ticketId":42}` {
		t.Fatalf("pinned SDK decode behavior changed: %s, %v", raw, err)
	}
}

func TestStatusAndReadFailure(t *testing.T) {
	t.Run("redirect not followed", func(t *testing.T) {
		client, ctx, body, calls := fixture(t, "/1.0/support/tickets/42", 302, strings.NewReader(`{"message":"fixture"}`))
		got, err := Ticket(ctx, client, 42)
		var apiErr *ovhsdk.APIError
		if got != nil || !errors.As(err, &apiErr) || apiErr.Code != 302 || apiErr.QueryID != fixtureQuery || !body.closed || *calls != 1 {
			t.Fatalf("unexpected redirect result: %v", err)
		}
	})
	t.Run("HTTP status is authoritative", func(t *testing.T) {
		client, ctx, _, _ := fixture(t, "/1.0/support/tickets/42", 502, strings.NewReader(`{"message":"fixture","code":404}`))
		got, err := Ticket(ctx, client, 42)
		var apiErr *ovhsdk.APIError
		if got != nil || !errors.As(err, &apiErr) || apiErr.Code != 502 {
			t.Fatalf("unexpected status result: %v", err)
		}
	})
	t.Run("bounded API error", func(t *testing.T) {
		client, ctx, body, _ := fixture(t, "/1.0/support/tickets/42", 502, strings.NewReader(strings.Repeat("x", maxBodyBytes+1)))
		got, err := Ticket(ctx, client, 42)
		if got != nil || !errors.Is(err, ErrTooLarge) || !body.closed {
			t.Fatalf("unexpected oversized error result: %v", err)
		}
	})
	t.Run("read error after valid prefix", func(t *testing.T) {
		client, ctx, body, _ := fixture(t, "/1.0/support/tickets/42", 200, io.MultiReader(strings.NewReader(`{"ticketId":42}`), failingReader{}))
		got, err := Ticket(ctx, client, 42)
		if got != nil || !errors.Is(err, ErrRead) || !body.closed {
			t.Fatalf("unexpected read failure result: %v", err)
		}
	})
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }
