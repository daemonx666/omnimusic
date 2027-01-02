package app

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/http/httptrace"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

// Run inside the target app's own network stack, with public metadata only.
// Report phase names, response codes and elapsed time, never URLs or addresses.
func TestNativeProviders(t *testing.T) {
	if nsgotest.Target() == "" || os.Getenv("OMNIMUSIC_CHECK_PROVIDERS") != "1" {
		t.Skip("explicitly opt in on a native test target")
	}
	v := nsgotest.Start(t, func(cx *core.Scope) core.Node {
		return core.Text{Content: "OmniMusic"}
	}, nsgotest.Size(390, 844))
	v.WaitFor("text:OmniMusic", 8*time.Second)
	transport := transportFunc(func(r *http.Request) (*http.Response, error) {
		start := time.Now()
		var mu sync.Mutex
		stage := "request"
		attempts, addresses := 0, 0
		note := func(v string) {
			mu.Lock()
			stage = v
			mu.Unlock()
		}
		trace := &httptrace.ClientTrace{
			DNSStart: func(httptrace.DNSStartInfo) { note("resolving") },
			DNSDone: func(info httptrace.DNSDoneInfo) {
				mu.Lock()
				addresses = len(info.Addrs)
				mu.Unlock()
				if info.Err != nil {
					note("dns error")
				} else {
					note("resolved")
				}
			},
			ConnectStart: func(string, string) {
				mu.Lock()
				attempts++
				mu.Unlock()
				note("connecting")
			},
			ConnectDone: func(_, _ string, err error) {
				if err != nil {
					note("connection error")
				} else {
					note("connected")
				}
			},
			TLSHandshakeStart: func() { note("TLS") },
			TLSHandshakeDone: func(_ tls.ConnectionState, err error) {
				if err != nil {
					note("TLS error")
				} else {
					note("TLS ready")
				}
			},
			WroteRequest:         func(httptrace.WroteRequestInfo) { note("sent") },
			GotFirstResponseByte: func() { note("response") },
		}
		response, err := metadataTransport().RoundTrip(r.WithContext(httptrace.WithClientTrace(r.Context(), trace)))
		code := 0
		if response != nil {
			code = response.StatusCode
		}
		_, dnsErr := errors.AsType[*net.DNSError](err)
		mu.Lock()
		t.Logf("%s %s %d %s (%T, DNS error=%v, addresses=%d, attempts=%d)", r.URL.Hostname(), stage, code, time.Since(start).Round(time.Millisecond), err, dnsErr, addresses, attempts)
		mu.Unlock()
		return response, err
	})
	lyrics := metadata.LyricsClient{Transport: transport}
	ctx, cancel := context.WithTimeout(t.Context(), 50*time.Second)
	defer cancel()
	hits, err := lyrics.Search(ctx, "OmniMusic provider check 96F3DB0D", "OmniMusic checksum probe", "", 0)
	if err != nil || len(hits) != 0 {
		t.Errorf("empty lyrics search: %v, returned %d matches", err, len(hits))
	}
	covers := metadata.CoverClient{Transport: transport}
	n := 0
	err = covers.FindArtwork(ctx, "", "Pink Floyd", "The Dark Side of the Moon", 0, func(choice metadata.Artwork) {
		if _, err := metadata.SaveCover(t.TempDir(), choice.Data); err != nil {
			t.Errorf("saving provider artwork: %v", err)
			return
		}
		n++
		t.Logf("%s returned a valid %d-byte image", choice.Source, len(choice.Data))
	})
	if n == 0 || err != nil {
		t.Errorf("artwork search: %v, saved %d images", err, n)
	}
}
