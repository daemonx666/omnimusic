package sources

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

type mockTransport func(*http.Request) (*http.Response, error)

func (transport mockTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	return transport(request)
}
func response(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), ContentLength: int64(len(body))}
}
func mockLoader(handler mockTransport) Loader {
	return Loader{Client: &http.Client{Transport: handler}}
}

func TestPlaylistM3UPLSAndHLSArePureParsing(t *testing.T) {
	cases := []struct {
		name, body   string
		count        int
		title        string
		milliseconds int
	}{
		{"m3u", "#EXTM3U\n#EXTINF:12,Test artist - Invented title\naudio/one.mp3\nhttps://other.test/two.flac\nfile:///private/no.mp3\nhttp://remote.test/no.mp3\nhttps://u:p@other.test/no.mp3\nhttps://other.test/two.flac", 2, "Invented title", 12000},
		{"pls", "[playlist]\nFile2=https://media.test/two.ogg\nTitle2=Second invented item\nLength2=20\nFile1=first.mp3\nTitle1=First invented item\nLength1=10\nNumberOfEntries=2", 2, "First invented item", 10000},
		{"hls", "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nsegment001.ts\n#EXT-X-ENDLIST", 1, "list", 0},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			items, err := ParsePlaylist([]byte(test.body), "https://index.test/library/list.m3u8")
			if err != nil {
				t.Fatal(err)
			}
			if len(items) != test.count || items[0].Title != test.title || items[0].DurationMS != test.milliseconds {
				t.Fatalf("unexpected items: %+v", items)
			}
			for _, item := range items {
				if strings.Contains(item.URL, "@") || !strings.HasPrefix(item.URL, "https://") {
					t.Fatal("unsafe URL escaped parser")
				}
			}
		})
	}
	items, err := ParsePlaylist([]byte("https://media.test/original.mp3"), "")
	if err != nil || len(items) != 1 {
		t.Fatal("absolute HTTPS URL requires no base", err)
	}
	for _, test := range []struct{ body, base string }{{"relative.mp3", ""}, {"https://media.test/one.mp3", "https://user:pass@source.test/list"}, {"#EXTM3U\n#EXT-X-VERSION:3\nsegment.ts", ""}, {"file:///private/audio.wav", ""}} {
		if _, err := ParsePlaylist([]byte(test.body), test.base); err == nil {
			t.Fatal("invalid playlist accepted")
		}
	}
}

func TestPlaylistUTF16AndLimits(t *testing.T) {
	text := "https://media.test/invented.mp3"
	encoded := []byte{255, 254}
	for _, character := range text {
		encoded = append(encoded, byte(character), byte(character>>8))
	}
	if items, err := ParsePlaylist(encoded, ""); err != nil || len(items) != 1 {
		t.Fatal("UTF-16 playlist failed", err)
	}
	if _, err := ParsePlaylist([]byte(strings.Repeat("x", maxResponse+1)), ""); !errors.Is(err, ErrLimit) {
		t.Fatal("response bound missing", err)
	}
	var many strings.Builder
	for i := range maxItems + 1 {
		fmt.Fprintf(&many, "https://media.test/%d.mp3\n", i)
	}
	if _, err := ParsePlaylist([]byte(many.String()), ""); !errors.Is(err, ErrLimit) {
		t.Fatal("item limit missing", err)
	}
}

func TestLoadRSSAndAtomOnlyFetchIndexes(t *testing.T) {
	rss := `<rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>Invented podcast</title><itunes:author>Test host</itunes:author><itunes:image href="https://images.test/cover.png"/><item><guid>episode-1</guid><title>Invented episode</title><itunes:duration>01:02</itunes:duration><enclosure type="audio/mpeg" url="https://media.test/episode.mp3"/></item><item><guid>episode-1</guid><title>Duplicate episode</title><enclosure type="audio/mpeg" url="https://media.test/episode.mp3"/></item><item><title>Video</title><enclosure type="video/mp4" url="https://media.test/video.mp4"/></item><item><title>Unsafe</title><enclosure url="https://user:pass@media.test/private.mp3"/></item></channel></rss>`
	atom := `<feed xmlns="http://www.w3.org/2005/Atom"><title>Invented Atom</title><author><name>Atom host</name></author><entry><id>urn:invented:episode</id><title>Atom episode</title><link rel="enclosure" type="audio/ogg" href="audio/episode.ogg"/></entry></feed>`
	for _, test := range []struct {
		name, body, title, artist string
		duration                  int
	}{{"rss", rss, "Invented episode", "Test host", 62000}, {"atom", atom, "Atom episode", "Atom host", 0}} {
		t.Run(test.name, func(t *testing.T) {
			requests := 0
			loader := mockLoader(func(request *http.Request) (*http.Response, error) {
				requests++
				if request.URL.Host != "feed.test" || request.URL.Path != "/feed" || request.Method != "GET" {
					t.Fatal("attempted to fetch media or artwork", request.URL.Host, request.URL.Path)
				}
				return response(200, test.body), nil
			})
			items, err := loader.Load(t.Context(), Source{Kind: "rss", Name: "Podcast", URL: "https://feed.test/feed"})
			if err != nil {
				t.Fatal(err)
			}
			if requests != 1 || len(items) != 1 || items[0].Title != test.title || items[0].Artist != test.artist || items[0].DurationMS != test.duration {
				t.Fatalf("unexpected feed: %+v / %d", items, requests)
			}
		})
	}
}

func TestWebDAVStaysInsideRootAndNeverFetchesAudio(t *testing.T) {
	root := `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/album/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response><d:response><d:href>https://outside.test/steal.mp3</d:href><d:propstat><d:prop><d:getcontenttype>audio/mpeg</d:getcontenttype></d:prop></d:propstat></d:response><d:response><d:href>/dav/%2e%2e/private/secret.mp3</d:href><d:propstat><d:prop><d:getcontenttype>audio/mpeg</d:getcontenttype></d:prop></d:propstat></d:response></d:multistatus>`
	album := `<multistatus xmlns="DAV:"><response><href>/dav/album/</href><propstat><prop><resourcetype><collection/></resourcetype></prop></propstat></response><response><href>/dav/album/song.mp3</href><propstat><prop><displayname>Invented song</displayname><getcontenttype>audio/mpeg</getcontenttype></prop><status>HTTP/1.1 200 OK</status></propstat></response><response><href>/dav/album/cover.png</href><propstat><prop><getcontenttype>image/png</getcontenttype></prop></propstat></response><response><href>/dav/album/denied.mp3</href><propstat><prop><getcontenttype>audio/mpeg</getcontenttype></prop><status>HTTP/1.1 403 Forbidden</status></propstat></response></multistatus>`
	requests := 0
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		requests++
		user, password, ok := request.BasicAuth()
		if !ok || user != "listener" || password != "private-password" || request.URL.User != nil || request.URL.RawQuery != "" {
			t.Fatal("credential transport invalid")
		}
		if request.URL.Host != "library.test" || request.Method != "PROPFIND" || request.Header.Get("Depth") != "1" {
			t.Fatal("out-of-scope request")
		}
		switch request.URL.Path {
		case "/dav/":
			return response(207, root), nil
		case "/dav/album/":
			return response(207, album), nil
		default:
			t.Fatal("requested an audio/artwork/unapproved path", request.URL.Path)
		}
		return nil, errors.New("unexpected request")
	})
	items, err := loader.Load(t.Context(), Source{Kind: "webdav", Name: "Personal", URL: "https://library.test/dav", Username: "listener", Password: "private-password"})
	if err != nil {
		t.Fatal(err)
	}
	if requests != 2 || len(items) != 1 || items[0].Title != "Invented song" || items[0].Cover != "https://library.test/dav/album/cover.png" || strings.Contains(items[0].URL, "private-password") {
		t.Fatalf("unexpected DAV catalog: %+v/%d", items, requests)
	}
}

func TestCrossOriginRedirectAndCredentialsAreBlocked(t *testing.T) {
	calls := 0
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		calls++
		if request.URL.Host != "private.test" {
			t.Fatal("cross-site redirect was requested")
		}
		res := response(302, "")
		res.Header.Set("Location", "https://outside.test/stolen")
		return res, nil
	})
	_, err := loader.Load(t.Context(), Source{Kind: "rss", URL: "https://private.test/feed?token=do-not-log", Username: "listener", Password: "do-not-log"})
	if !errors.Is(err, ErrRedirect) || calls != 1 || strings.Contains(err.Error(), "do-not-log") {
		t.Fatal("redirect was not safely rejected", err, calls)
	}
	source := Source{Kind: "webdav", URL: "https://private.test/?token=do-not-log", Username: "listener", Password: "do-not-log"}
	if strings.Contains(fmt.Sprintf("%v %#v", source, source), "do-not-log") {
		t.Fatal("diagnostic formatting leaks credentials")
	}
	for _, source := range []Source{{Kind: "webdav", URL: "http://127.0.0.1/dav", Username: "listener", Password: "secret"}, {Kind: "rss", URL: "https://listener:secret@private.test/feed"}, {Kind: "webdav", URL: "https://private.test/dav?token=secret"}, {Kind: "m3u", URL: "file:///private/list.m3u"}, {Kind: "rss", URL: "https://private.test/feed", Username: "listener"}} {
		if _, err := loader.Load(t.Context(), source); err == nil {
			t.Fatal("unsafe source accepted")
		}
	}
	if calls != 1 {
		t.Fatal("validation made a request")
	}
}

func TestSourceErrorRedactionCancellationAndBounds(t *testing.T) {
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		return nil, fmt.Errorf("transport echoed %s and password", request.URL.String())
	})
	_, err := loader.Load(t.Context(), Source{Kind: "rss", URL: "https://private.test/feed?token=sensitive"})
	if !errors.Is(err, ErrRequest) || strings.Contains(err.Error(), "sensitive") {
		t.Fatal("network error leaked private URL", err)
	}
	loader = mockLoader(func(request *http.Request) (*http.Response, error) {
		res := response(200, "")
		res.ContentLength = maxResponse + 1
		return res, nil
	})
	if _, err := loader.Load(t.Context(), Source{Kind: "rss", URL: "https://private.test/feed"}); !errors.Is(err, ErrLimit) {
		t.Fatal("response limit missing", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := loader.Load(ctx, Source{Kind: "rss", URL: "https://private.test/feed"}); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation lost", err)
	}
	for _, body := range []string{`<!DOCTYPE rss [<!ENTITY x SYSTEM "file:///private/secret">]><rss><channel><title>&x;</title></channel></rss>`, `<rss><channel>`, strings.Repeat("<a>", 70) + strings.Repeat("</a>", 70)} {
		if _, err := parseXML([]byte(body)); err == nil {
			t.Fatal("unsafe XML accepted")
		}
	}
}
