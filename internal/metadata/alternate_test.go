package metadata

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

const alternateTestImageURL = "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/aa/bb/cc/invented-cover.jpg/3000x3000bb.jpg"

func alternateTestResponse(r *http.Request, status int, kind string, data []byte) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {kind}}, Body: io.NopCloser(bytes.NewReader(data)), Request: r}
}
func alternateTestRecord() map[string]any {
	return map[string]any{"title": "纸船与晨星", "artist": "测试歌手甲", "album": "纸上旅行", "lyrics": "[ti:纸船与晨星]\n[ar:测试歌手甲]\n[al:纸上旅行]\n[00:01.00]自造备用测试第一句\n[00:02.00]自造备用测试第二句"}
}
func alternateTestJSON(t *testing.T, r *http.Request, records ...any) *http.Response {
	t.Helper()
	if records == nil {
		records = []any{}
	}
	data, err := json.Marshal(records)
	if err != nil {
		t.Fatal(err)
	}
	return alternateTestResponse(r, 200, "application/json; charset=utf-8", data)
}

func TestAlternateCoverPreviewUsesOnlyTrustedHostsAndDoesNotAssertIdentity(t *testing.T) {
	picture := testCoverImage(t, "jpeg", 32, 32)
	calls := 0
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.Method != http.MethodGet || r.URL.Scheme != "https" {
			t.Fatal("unsafe preview method or scheme")
		}
		if r.Header.Get("Authorization") != "" || r.Header.Get("Authentication") != "" || r.Header.Get("Cookie") != "" || r.Header.Get("Referer") != "" {
			t.Fatal("credentials or query referrer forwarded")
		}
		if r.URL.Host == "api.lrc.cx" {
			if r.URL.Path != "/cover" || len(r.URL.Query()) != 3 || r.URL.Query().Get("title") != "纸船与晨星" || r.URL.Query().Has("path") {
				t.Fatalf("unexpected metadata query %v", r.URL)
			}
			response := alternateTestResponse(r, 301, "text/plain", nil)
			response.Header.Set("Location", alternateTestImageURL)
			return response, nil
		}
		if r.URL.String() != alternateTestImageURL {
			t.Fatal("untrusted host fetched")
		}
		return alternateTestResponse(r, 200, "image/jpeg", picture), nil
	})}
	candidate, data, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行")
	if err != nil || !bytes.Equal(data, picture) || candidate.Confident || candidate.URL != alternateTestImageURL || calls != 2 {
		t.Fatalf("candidate %+v bytes %d err %v calls %d", candidate, len(data), err, calls)
	}
}

func TestAlternateCoverPreviewAcceptsDirectSafeImageAnd404(t *testing.T) {
	picture := testCoverImage(t, "png", 32, 32)
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		return alternateTestResponse(r, 200, "image/png", picture), nil
	})}
	candidate, data, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", "")
	if err != nil || len(data) == 0 || candidate.Confident || !strings.HasPrefix(candidate.URL, "https://api.lrc.cx/cover?") {
		t.Fatalf("got %+v %v", candidate, err)
	}
	client.Transport = lyricTransport(func(r *http.Request) (*http.Response, error) {
		return alternateTestResponse(r, 404, "text/html", []byte("not found")), nil
	})
	candidate, data, err = client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", "")
	if err != nil || len(data) != 0 || candidate != (CoverCandidate{}) {
		t.Fatalf("404 got %+v %v", candidate, err)
	}
}

func TestAlternateCoverRejectsUnsafeRedirects(t *testing.T) {
	for _, destination := range []string{
		"http://is1-ssl.mzstatic.com/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://is0-ssl.mzstatic.com/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://is10-ssl.mzstatic.com/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://is1-ssl.mzstatic.com.evil.invalid/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://user:secret@is1-ssl.mzstatic.com/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://is1-ssl.mzstatic.com:443/image/thumb/Music126/v4/a/b/3000x3000bb.jpg",
		"https://is1-ssl.mzstatic.com/image/thumb/Movies126/v4/a/b/3000x3000bb.jpg",
		"https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/a/b/song.mp3",
		alternateTestImageURL + "?token=secret",
		"https://evil.invalid/cover.jpg",
	} {
		t.Run(destination, func(t *testing.T) {
			calls := 0
			client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
				calls++
				response := alternateTestResponse(r, 302, "text/plain", nil)
				response.Header.Set("Location", destination)
				return response, nil
			})}
			if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); !errors.Is(err, ErrCoverUnsafeURL) || calls != 1 {
				t.Fatalf("unsafe redirect got %v calls %d", err, calls)
			}
		})
	}
}

func TestAlternateCoverRedirectLimitAndInvalidImage(t *testing.T) {
	calls := 0
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		response := alternateTestResponse(r, 302, "text/plain", nil)
		response.Header.Set("Location", alternateTestImageURL)
		return response, nil
	})}
	if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); !errors.Is(err, ErrCoverUnsafeURL) || calls > 4 {
		t.Fatalf("redirect limit got %v calls %d", err, calls)
	}
	for _, body := range [][]byte{[]byte("invalid picture"), make([]byte, maxCoverBytes+1)} {
		client.Transport = lyricTransport(func(r *http.Request) (*http.Response, error) {
			return alternateTestResponse(r, 200, "image/jpeg", body), nil
		})
		if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); err == nil {
			t.Fatal("invalid image accepted")
		}
	}
}

func TestAlternatePrivateMetadataNeverLeavesDevice(t *testing.T) {
	calls := 0
	transport := lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		t.Fatal("private or insufficient metadata was queried")
		return nil, nil
	})
	cover, lyrics := CoverClient{Transport: transport}, LyricsClient{Transport: transport}
	for _, title := range []string{"", "未知标题", "/private/song.mp3", `C:\private\song.mp3`, "https://private/song", "file:///private/song.mp3"} {
		if _, _, err := cover.Preview(t.Context(), title, "/private/artist", "/private/album"); err != nil {
			t.Fatal(err)
		}
		if _, err := lyrics.Alternatives(t.Context(), title, "测试歌手甲", "", 0); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := lyrics.Alternatives(t.Context(), "纸船与晨星", "未知艺术家", "", 0); err != nil {
		t.Fatal(err)
	}
	if calls != 0 {
		t.Fatal("unexpected request")
	}
}

func TestAlternateLyricsRequiresIndependentIdentityAndRemainsManual(t *testing.T) {
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Scheme != "https" || r.URL.Host != "api.lrc.cx" || r.URL.Path != "/jsonapi" || len(r.URL.Query()) != 3 || r.URL.Query().Has("path") || r.Header.Get("Authorization") != "" {
			t.Fatal("unsafe lyric query")
		}
		return alternateTestJSON(t, r, alternateTestRecord()), nil
	})}
	found, err := client.Alternatives(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行", 180000)
	if err != nil || len(found) != 1 || !found[0].Synced || found[0].Confident || found[0].DurationMS != 0 {
		t.Fatalf("got %+v %v", found, err)
	}
}

func TestAlternateLyricsRejectsEchoedTitleOtherArtistVersionsAndErrors(t *testing.T) {
	cases := []struct {
		name   string
		change func(map[string]any)
	}{
		{"echoed query title", func(record map[string]any) {
			record["lyrics"] = "[ti:别的自造歌]\n[ar:测试歌手甲]\n[00:01.00]无关自造内容"
		}},
		{"missing independent title", func(record map[string]any) { record["lyrics"] = "[00:01.00]缺少身份的自造文本" }},
		{"wrong artist", func(record map[string]any) { record["artist"] = "测试歌手乙" }},
		{"wrong embedded artist", func(record map[string]any) {
			record["lyrics"] = "[ti:纸船与晨星]\n[ar:测试歌手乙]\n[00:01.00]自造文本"
		}},
		{"partial artists", func(record map[string]any) { record["artist"] = "测试歌手甲、测试歌手乙" }},
		{"live version", func(record map[string]any) { record["title"] = "纸船与晨星 (Live)" }},
		{"embedded cover version", func(record map[string]any) {
			record["lyrics"] = "[ti:纸船与晨星（翻唱）]\n[00:01.00]自造文本"
		}},
		{"missing metadata", func(record map[string]any) { delete(record, "title"); delete(record, "artist") }},
		{"HTML", func(record map[string]any) {
			record["lyrics"] = "[ti:纸船与晨星]\n<html><body>error</body></html>"
		}},
		{"escaped HTML", func(record map[string]any) { record["lyrics"] = "[ti:纸船与晨星]\n&lt;span&gt;error&lt;/span&gt;" }},
		{"error text", func(record map[string]any) { record["lyrics"] = "[ti:纸船与晨星]\n[00:00.00]Lyrics not found." }},
		{"empty", func(record map[string]any) { record["lyrics"] = "" }},
		{"metadata only", func(record map[string]any) { record["lyrics"] = "[ti:纸船与晨星][ar:测试歌手甲]" }},
		{"contradictory tags", func(record map[string]any) {
			record["lyrics"] = "[ti:纸船与晨星]\n[ti:另一自造歌曲]\n[00:01.00]自造文本"
		}},
		{"far beyond duration", func(record map[string]any) { record["lyrics"] = "[ti:纸船与晨星]\n[10:00.00]自造文本" }},
		{"wrong field type", func(record map[string]any) { record["title"] = 42 }},
	}
	// Pure matching regression tests avoid repeated HTTP calls entirely.
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			record := alternateTestRecord()
			tt.change(record)
			raw, err := json.Marshal(record)
			if err != nil {
				t.Fatal(err)
			}
			if candidate, ok := alternateLyric(raw, identify("纸船与晨星", "测试歌手甲"), 180000); ok {
				t.Fatalf("unsafe candidate %+v", candidate)
			}
		})
	}
}

func TestAlternateLyricsPlainTextMultipleArtistsAndDeduplication(t *testing.T) {
	record := alternateTestRecord()
	record["artist"] = "测试歌手乙 & 测试歌手甲"
	record["lyrics"] = "[ti:纸船与晨星]\n[ar:测试歌手甲、测试歌手乙]\n自造纯文本第一句\n自造纯文本第二句"
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		return alternateTestJSON(t, r, record, record, map[string]any{"lyrics": "unidentified"}), nil
	})}
	found, err := client.Alternatives(t.Context(), "纸船与晨星", "测试歌手甲、测试歌手乙", "", 0)
	if err != nil || len(found) != 1 || found[0].Confident || found[0].Synced {
		t.Fatalf("got %+v %v", found, err)
	}
}

func TestAlternateLyricsRejectsRedirectsMalformedJSONAnd404(t *testing.T) {
	for _, tt := range []struct {
		status     int
		body, kind string
		wantError  bool
	}{
		{200, "[]", "application/json", false}, {404, "not found", "text/html", false}, {200, "<html>error</html>", "text/html", true}, {200, "{}", "application/json", true}, {200, "null", "application/json", true}, {200, "private invalid JSON", "application/json", true}, {302, "", "application/json", true},
	} {
		client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
			response := alternateTestResponse(r, tt.status, tt.kind, []byte(tt.body))
			if tt.status == 302 {
				response.Header.Set("Location", "https://evil.invalid/lyrics")
			}
			return response, nil
		})}
		found, err := client.Alternatives(t.Context(), "纸船与晨星", "测试歌手甲", "", 0)
		if (err != nil) != tt.wantError || len(found) != 0 {
			t.Fatalf("status %d got %+v %v", tt.status, found, err)
		}
		if err != nil && strings.Contains(err.Error(), "private") {
			t.Fatal("remote body leaked")
		}
	}
}

func TestAlternateCancellationAndNetworkPrivacy(t *testing.T) {
	client := CoverClient{Timeout: 5 * time.Millisecond, Transport: lyricTransport(func(r *http.Request) (*http.Response, error) { <-r.Context().Done(); return nil, r.Context().Err() })}
	if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("got %v", err)
	}
	client.Timeout = 0
	client.Transport = lyricTransport(func(*http.Request) (*http.Response, error) { return nil, errors.New("private URL credentials") })
	if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); !errors.Is(err, ErrCoverUnavailable) || strings.Contains(err.Error(), "private") {
		t.Fatalf("got %v", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	lyrics := LyricsClient{Transport: client.Transport}
	if _, err := lyrics.Alternatives(ctx, "纸船与晨星", "测试歌手甲", "", 0); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}

func TestAlternateRateLimitDoesNotRepeatProviderRequest(t *testing.T) {
	// Clear only this mock provider's cooldown when this test finishes.
	t.Cleanup(func() {
		alternateLimiter.gate <- struct{}{}
		clear(alternateLimiter.cooldowns)
		<-alternateLimiter.gate
	})
	calls := 0
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		response := alternateTestResponse(r, 429, "text/plain", nil)
		response.Header.Set("Retry-After", "120")
		return response, nil
	})}
	for range 2 {
		if _, _, err := client.Preview(t.Context(), "纸船与晨星", "测试歌手甲", ""); err == nil {
			t.Fatal("rate limit missing")
		}
	}
	if calls != 1 {
		t.Fatal("ignored Retry-After")
	}
}

func TestAlternateWithoutShortTitleTagRequiresIndependentMetadata(t *testing.T) {
	cases := []struct {
		name   string
		change func(map[string]any)
		want   bool
	}{
		{"long embedded tags", func(record map[string]any) {
			record["lyrics"] = "[title:纸船与晨星]\n[artist:测试歌手甲]\n[album:纸上旅行]\n[00:01.00]自造长标签文本"
		}, true},
		{"independent track", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["track"] = map[string]any{"title": "纸船与晨星", "artist": "测试歌手甲", "album": "纸上旅行"}
		}, true},
		{"independent metadata only", func(record map[string]any) {
			delete(record, "title")
			delete(record, "artist")
			record["lyrics"] = "自造无时间测试正文"
			record["metadata"] = map[string]any{"title": "纸船与晨星", "artist": "测试歌手甲", "album": "纸上旅行"}
		}, true},
		{"partial metadata cannot prove title", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["metadata"] = map[string]any{"artist": "测试歌手甲", "album": "纸上旅行"}
		}, false},
		{"opaque id is not identity", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["id"] = "invented-opaque-id"
		}, false},
		{"source label is not identity", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["source"] = "kugou"
		}, false},
		{"echoed title contradicts actual track", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造不相关文本"
			record["track"] = map[string]any{"title": "另一自造歌曲", "artist": "测试歌手甲"}
		}, false},
		{"independent wrong artist", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["track"] = map[string]any{"title": "纸船与晨星", "artist": "测试歌手乙"}
		}, false},
		{"independent wrong version", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["track"] = map[string]any{"title": "纸船与晨星 (Live)", "artist": "测试歌手甲"}
		}, false},
		{"contradicting independent objects", func(record map[string]any) {
			record["lyrics"] = "[00:01.00]自造无标题标签文本"
			record["track"] = map[string]any{"title": "纸船与晨星", "artist": "测试歌手甲"}
			record["metadata"] = map[string]any{"title": "另一自造歌曲", "artist": "测试歌手甲"}
		}, false},
		{"conflicting long and short tags", func(record map[string]any) {
			record["lyrics"] = "[title:纸船与晨星]\n[ti:另一自造歌曲]\n[00:01.00]自造正文"
		}, false},
		{"partial optional metadata preserves valid tags", func(record map[string]any) { record["metadata"] = map[string]any{"album": "纸上旅行"} }, true},
	}
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			record := alternateTestRecord()
			tt.change(record)
			raw, err := json.Marshal(record)
			if err != nil {
				t.Fatal(err)
			}
			candidate, ok := alternateLyric(raw, identify("纸船与晨星", "测试歌手甲"), 180000)
			if ok != tt.want {
				t.Fatalf("got candidate %+v accepted %t, want %t", candidate, ok, tt.want)
			}
			if ok && (candidate.Source != "LrcAPI" || candidate.Confident) {
				t.Fatalf("manual provenance or confidence incorrect: %+v", candidate)
			}
		})
	}
}
