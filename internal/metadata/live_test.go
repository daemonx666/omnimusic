package metadata

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"sync"
	"testing"
	"time"
)

// Opt in to provider reachability checks. No user library is opened. The
// deliberately nonexistent text query must not match an unrelated recording.
func TestProviderReachability(t *testing.T) {
	if os.Getenv("OMNIMUSIC_CHECK_PROVIDERS") != "1" {
		t.Skip("public provider checks are opt-in")
	}
	tr := &traceTransport{base: NewTransport(nil)}
	t.Run("lyrics", func(t *testing.T) {
		client := LyricsClient{Transport: tr}
		ctx, cancel := context.WithTimeout(t.Context(), 28*time.Second)
		defer cancel()
		found, err := client.Search(ctx, "OmniMusic provider check 96F3DB0D", "OmniMusic checksum probe", "", 0)
		if err != nil || len(found) != 0 {
			t.Errorf("unexpected empty-search response: %d matches, %v", len(found), err)
		}
	})
	t.Run("artwork", func(t *testing.T) {
		client := CoverClient{Transport: tr}
		for _, q := range []struct{ artist, album string }{{"周杰倫", "范特西"}, {"Pink Floyd", "The Dark Side of the Moon"}} {
			n := 0
			err := client.FindArtwork(t.Context(), "", q.artist, q.album, 0, func(preview Artwork) {
				n++
				if _, e := validateCover(preview.Data); e != nil {
					t.Error(e)
				}
				t.Logf("%s: source=%s confident=%t valid artwork bytes=%d", q.album, preview.Source, preview.Candidate.Confident, len(preview.Data))
			})
			if err != nil || n == 0 {
				t.Errorf("%s: %d usable covers, %v", q.album, n, err)
			}
		}
	})
	t.Log(tr.events)
}

// Separate a release search outage from an archive redirect, response type,
// image decoding or download failure. These requests use a public release
// group only, with no access to library data or audio.
func TestKnownArchiveFront(t *testing.T) {
	if os.Getenv("OMNIMUSIC_CHECK_PROVIDERS") != "1" {
		t.Skip("public provider checks are opt-in")
	}
	const group = "f5093c06-23e3-404f-aeaa-40f72885ee3a"
	tr := &traceTransport{base: NewTransport(nil)}
	defer func() { t.Log(tr.events) }()
	client := CoverClient{Transport: tr}
	has, approved, err := client.hasFront(t.Context(), "release-group", group)
	if err != nil || !has {
		t.Errorf("front listing: %v, has front=%t", err, has)
	}
	data, err := client.Download(t.Context(), CoverCandidate{URL: "https://coverartarchive.org/release-group/" + group + "/front-500"})
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("archive thumbnail: approved=%t valid artwork bytes=%d", approved, len(data))
}

type traceTransport struct {
	base   http.RoundTripper
	mu     sync.Mutex
	events []string
}

func (tr *traceTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := tr.base.RoundTrip(r)
	tr.mu.Lock()
	defer tr.mu.Unlock()
	status := fmt.Sprintf("%T", err)
	if resp != nil {
		status = resp.Status
	}
	tr.events = append(tr.events, r.URL.Hostname()+" "+status)
	return resp, err
}
