package metadata

import (
	"errors"
	"net"
	"net/http"
	"net/url"
	"time"
)

// NewTransport gives native clients and opt-in provider checks the same network
// budgets. The app supplies its system proxy resolver. A nil resolver keeps
// the default transport's proxy settings.
func NewTransport(proxy func(*http.Request) (*url.URL, error)) http.RoundTripper {
	base, ok := http.DefaultTransport.(*http.Transport)
	if !ok {
		return http.DefaultTransport
	}
	t := base.Clone()
	if proxy != nil {
		t.Proxy = proxy
	}
	// A 30-second connect budget can outlive an eight-second request on the
	// first address. A shorter dial budget lets net.Dialer try other addresses.
	d := &net.Dialer{Timeout: 3 * time.Second, KeepAlive: 30 * time.Second}
	t.DialContext = d.DialContext
	t.TLSHandshakeTimeout = 6 * time.Second
	t.MaxIdleConnsPerHost = 2
	t.IdleConnTimeout = 45 * time.Second
	return retryDial{t}
}

// Retry a failed connection only before a request reaches the provider.
// The second dial shares the original deadline and provider rate limit.
type retryDial struct{ http.RoundTripper }

func (r retryDial) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := r.RoundTripper.RoundTrip(req)
	op, ok := errors.AsType[*net.OpError](err)
	if resp != nil || !ok || op.Op != "dial" || req.Method != http.MethodGet || req.Body != nil || req.Context().Err() != nil {
		return resp, err
	}
	if dns, ok := errors.AsType[*net.DNSError](err); ok && dns.IsNotFound {
		return nil, err
	}
	timer := time.NewTimer(250 * time.Millisecond)
	defer timer.Stop()
	select {
	case <-req.Context().Done():
		return nil, req.Context().Err()
	case <-timer.C:
		return r.RoundTripper.RoundTrip(req.Clone(req.Context()))
	}
}
