// Package supportreadback validates complete OVH support-ticket reads before
// they can be used as reply evidence. It does not send replies.
package supportreadback

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"unicode/utf8"

	ovhsdk "github.com/ovh/go-ovh/ovh"
)

const (
	maxBodyBytes = 1 << 20 // Per response, including whitespace and error bodies.
	maxDepth     = 64      // Includes the root container.
)

var (
	ErrInvalid  = errors.New("invalid OVH support response")
	ErrTicketID = errors.New("OVH support response has missing or mismatched ticket ID")
	ErrTooLarge = errors.New("OVH support response exceeds size limit")
	ErrRead     = errors.New("could not read complete OVH support response")
)

// Ticket reads and verifies the ticket object and its exact internal ID. Pass
// the existing request-local support client; do not share it concurrently.
func Ticket(ctx context.Context, client *ovhsdk.Client, id int64) (json.RawMessage, error) {
	if id <= 0 {
		return nil, ErrTicketID
	}
	want := strconv.FormatInt(id, 10)
	body, err := read(ctx, client, "/support/tickets/"+want, '{')
	if err != nil {
		return nil, err
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(body, &fields); err != nil {
		return nil, ErrInvalid
	}
	if raw := fields["ticketId"]; string(raw) != want {
		var text string
		if json.Unmarshal(raw, &text) != nil || text != want {
			return nil, ErrTicketID
		}
	}
	return body, nil
}

// Messages reads and verifies an array of message objects for the internal ID.
// It validates structure, not sender, message identity, or reply attribution.
// As with Ticket, the request-local support client must not be used concurrently.
func Messages(ctx context.Context, client *ovhsdk.Client, id int64) (json.RawMessage, error) {
	if id <= 0 {
		return nil, ErrTicketID
	}
	return read(ctx, client, "/support/tickets/"+strconv.FormatInt(id, 10)+"/messages", '[')
}

func read(ctx context.Context, client *ovhsdk.Client, path string, root json.Delim) (json.RawMessage, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// Match GetWithContext's signing and execution path, but take ownership
	// of the response before the SDK's single-value JSON decode.
	req, err := client.NewRequest(http.MethodGet, path, nil, true)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req.WithContext(ctx))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBodyBytes+1))
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		return nil, ErrRead
	}
	if len(body) > maxBodyBytes {
		return nil, ErrTooLarge
	}
	if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
		// Preserve the SDK's API status/error handling using only the already
		// bounded bytes; UnmarshalResponse closes this in-memory body itself.
		bounded := *resp
		bounded.Body = io.NopCloser(bytes.NewReader(body))
		err := client.UnmarshalResponse(&bounded, nil)
		// The SDK's error decode can overwrite Code from a JSON field.
		var apiErr *ovhsdk.APIError
		if errors.As(err, &apiErr) {
			apiErr.Code = resp.StatusCode
		}
		return nil, err
	}
	if !valid(body, root) {
		return nil, ErrInvalid
	}
	return body, nil
}

func valid(body []byte, root json.Delim) bool {
	// Check the original bytes, including trailing bytes. Token alone accepts
	// sequential values and encoding/json otherwise replaces invalid UTF-8.
	if !utf8.Valid(body) || !json.Valid(body) {
		return false
	}
	d := json.NewDecoder(bytes.NewReader(body))
	d.UseNumber()
	first, err := d.Token()
	return err == nil && first == root && container(d, root, 1)
}

func container(d *json.Decoder, open json.Delim, depth int) bool {
	if depth > maxDepth {
		return false
	}
	var seen map[string]struct{}
	close := json.Delim(']')
	if open == '{' {
		seen = make(map[string]struct{})
		close = '}'
	}
	for d.More() {
		if seen != nil {
			tok, err := d.Token()
			key, ok := tok.(string)
			if err != nil || !ok {
				return false
			}
			if _, duplicate := seen[key]; duplicate {
				return false
			}
			seen[key] = struct{}{}
		}
		value, err := d.Token()
		if err != nil || (depth == 1 && open == '[' && value != json.Delim('{')) {
			return false
		}
		if nested, ok := value.(json.Delim); ok && !container(d, nested, depth+1) {
			return false
		}
	}
	last, err := d.Token()
	return err == nil && last == close
}
