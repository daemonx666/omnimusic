package metadata

import (
	"context"
	"errors"
	"net"
	"net/http"
	"testing"
)

func TestProviderDialRetry(t *testing.T) {
	for _, tc := range []struct {
		name, op string
		status   int
		cancel   bool
		want     int
	}{
		{"temporary connection failure", "dial", 0, false, 2},
		{"already sent", "read", 0, false, 1},
		{"cancelled", "dial", 0, true, 1},
		{"rate limited", "", 429, false, 1},
		{"server busy", "", 503, false, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			request, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://example.invalid/", nil)
			calls := 0
			tr := retryDial{lyricTransport(func(r *http.Request) (*http.Response, error) {
				calls++
				if tc.cancel {
					cancel()
				}
				if tc.status != 0 {
					return &http.Response{StatusCode: tc.status}, nil
				}
				if calls == 1 {
					return nil, &net.OpError{Op: tc.op, Err: errors.New("temporary")}
				}
				return &http.Response{StatusCode: 200}, nil
			})}
			resp, err := tr.RoundTrip(request)
			if calls != tc.want || (tc.want == 2 && (err != nil || resp.StatusCode != 200)) {
				t.Fatalf("calls=%d err=%v", calls, err)
			}
		})
	}
}
