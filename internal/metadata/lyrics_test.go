package metadata

import (
	"context"
	"encoding/json/v2"
	"errors"
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"
)

// All track names and lyric text are invented fixtures. No test contacts a
// remote service; the HTTP transport is always explicitly replaced.
type lyricTransport func(*http.Request) (*http.Response, error)

func (f lyricTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func fixture() map[string]any {
	return map[string]any{"trackName": "纸船与晨星", "artistName": "测试歌手甲", "albumName": "纸上旅行", "duration": 180,
		"syncedLyrics": "[00:01.00]自造测试纸船第一行\n[00:02.00]自造测试晨星第二行", "plainLyrics": "自造测试纸船第一行\n自造测试晨星第二行"}
}
func changed(key string, value any) map[string]any { r := fixture(); r[key] = value; return r }
func jsonResponse(t *testing.T, records ...any) *http.Response {
	t.Helper()
	if records == nil {
		records = []any{}
	}
	data, err := json.Marshal(records)
	if err != nil {
		t.Fatal(err)
	}
	return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json; charset=utf-8"}}, Body: io.NopCloser(strings.NewReader(string(data)))}
}
func clientWith(t *testing.T, records ...any) *LyricsClient {
	t.Helper()
	return &LyricsClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) { return jsonResponse(t, records...), nil })}
}

func TestLyricsExplicitMetadataRequest(t *testing.T) {
	calls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.Scheme != "https" || r.URL.Host != "lrclib.net" || r.URL.Path != "/api/search" || r.Method != http.MethodGet {
			t.Fatalf("unsafe request: %v", r.URL)
		}
		if r.URL.Query().Get("track_name") != "纸船与晨星" || r.URL.Query().Get("artist_name") != "测试歌手甲" || len(r.URL.Query()) != 2 {
			t.Fatalf("unexpected metadata: %v", r.URL.Query())
		}
		if r.Header.Get("User-Agent") == "" || r.Header.Get("Authorization") != "" {
			t.Fatal("invalid identification")
		}
		return jsonResponse(t, fixture()), nil
	})}
	if calls != 0 {
		t.Fatal("construction performed lookup")
	}
	got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", "错误专辑", 180300)
	if err != nil || len(got) != 1 || !got[0].Confident || !got[0].Synced || got[0].DurationMS != 180000 || got[0].Source != "LRCLIB" || calls != 1 {
		t.Fatalf("got %+v, %v, calls %d", got, err, calls)
	}
}

func TestLyricsRankingAndConfidence(t *testing.T) {
	cases := []struct {
		name, title, artist, album string
		duration                   int
		records                    []any
		confident                  bool
		firstTitle, firstArtist    string
	}{
		{"identity before sync", "纸船与晨星", "测试歌手甲", "", 180000, []any{changed("artistName", "测试歌手乙"), changed("trackName", "纸船与晨星 (Live)"), changed("duration", 210), changed("syncedLyrics", nil)}, true, "纸船与晨星", "测试歌手甲"},
		{"Chinese punctuation", "测试歌手甲 - 纸船与晨星", "测试歌手甲", "", 180000, []any{changed("trackName", "纸船，与晨星！")}, true, "纸船，与晨星！", "测试歌手甲"},
		{"inferred artist", "测试歌手甲 - 纸船与晨星", "未知艺术家", "", 180000, []any{fixture()}, false, "纸船与晨星", "测试歌手甲"},
		{"multiple artists", "纸船与晨星", "测试歌手甲、测试歌手乙", "", 180000, []any{fixture(), changed("artistName", "测试歌手乙 & 测试歌手甲")}, true, "纸船与晨星", "测试歌手乙 & 测试歌手甲"},
		{"matching album no duration", "纸船与晨星", "测试歌手甲", "纸上旅行", 0, []any{fixture()}, true, "纸船与晨星", "测试歌手甲"},
		{"duration contradiction", "纸船与晨星", "测试歌手甲", "纸上旅行", 230000, []any{fixture()}, false, "纸船与晨星", "测试歌手甲"},
		{"candidate missing duration", "纸船与晨星", "测试歌手甲", "纸上旅行", 180000, []any{changed("duration", 0)}, false, "纸船与晨星", "测试歌手甲"},
		{"no corroboration", "纸船与晨星", "测试歌手甲", "", 0, []any{fixture()}, false, "纸船与晨星", "测试歌手甲"},
		{"different live recording", "纸船与晨星 (Live 2026)", "测试歌手甲", "", 180000, []any{fixture(), changed("trackName", "纸船与晨星 (Live 2025)"), changed("trackName", "纸船与晨星（Live 2026）")}, true, "纸船与晨星（Live 2026）", "测试歌手甲"},
		{"cover version", "纸船与晨星（翻唱）", "测试歌手甲", "", 180000, []any{fixture()}, false, "纸船与晨星", "测试歌手甲"},
	}
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			got, err := clientWith(t, tt.records...).Search(t.Context(), tt.title, tt.artist, tt.album, tt.duration)
			if err != nil || len(got) == 0 {
				t.Fatalf("got %+v, %v", got, err)
			}
			if got[0].Confident != tt.confident || got[0].Title != tt.firstTitle || got[0].Artist != tt.firstArtist {
				t.Fatalf("wrong best match: %+v", got[0])
			}
			for _, candidate := range got[1:] {
				if candidate.Confident {
					t.Fatalf("unexpected additional confidence %+v", candidate)
				}
			}
		})
	}
}

func TestLyricsFallbackWithoutAlbum(t *testing.T) {
	calls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.Query().Has("album_name") {
			t.Fatal("album must not prevent discovery")
		}
		if r.URL.Query().Has("artist_name") {
			return jsonResponse(t), nil
		}
		return jsonResponse(t, changed("artistName", "测试歌手乙 & 测试歌手甲")), nil
	})}
	got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲 / 测试歌手乙", "错误专辑", 180000)
	if err != nil || len(got) != 1 || !got[0].Confident || calls != 2 {
		t.Fatalf("got %+v, %v calls %d", got, err, calls)
	}
}

func TestLyricsInvalidAndPlainCandidates(t *testing.T) {
	plain := changed("syncedLyrics", "没有时间的自造文字")
	plain["plainLyrics"] = "自造纯文本"
	empty := changed("syncedLyrics", "[00:01.00]")
	empty["plainLyrics"] = nil
	got, err := clientWith(t, plain, empty, changed("instrumental", true), changed("trackName", "完全不同自造曲名"), map[string]any{"trackName": 7}, nil).Search(t.Context(), "纸船与晨星", "测试歌手甲", "", 180000)
	if err != nil || len(got) != 1 || got[0].Synced || got[0].LRC != "自造纯文本" {
		t.Fatalf("got %+v, %v", got, err)
	}
}

func TestLyricsPrivateTagsNeverSent(t *testing.T) {
	calls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) { calls++; return jsonResponse(t), nil })}
	for _, title := range []string{"", "未知标题", "/Users/private/song.mp3", `C:\private\song.mp3`, "file:///private/song.mp3", "https://private/song", "private\nmetadata", strings.Repeat("x", 241)} {
		got, err := client.Search(t.Context(), title, "", "", 0)
		if err != nil || len(got) != 0 {
			t.Fatalf("unexpected %v %v", got, err)
		}
	}
	if calls != 0 {
		t.Fatalf("sent %d private requests", calls)
	}
	client.Transport = lyricTransport(func(r *http.Request) (*http.Response, error) {
		if len(r.URL.Query()) != 1 || r.URL.Query().Get("track_name") != "纸船与晨星" {
			t.Fatal("private artist/album sent")
		}
		return jsonResponse(t), nil
	})
	if _, err := client.Search(t.Context(), "纸船与晨星", "/private/artist", "/private/album", 0); err != nil {
		t.Fatal(err)
	}
}

func TestLyricsResponseFailuresAndRateLimit(t *testing.T) {
	for _, status := range []int{301, 302, 403, 429, 500, 503} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			calls := 0
			client := LyricsClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) {
				calls++
				return &http.Response{StatusCode: status, Header: http.Header{"Retry-After": {"120"}, "Location": {"https://other.invalid/"}}, Body: io.NopCloser(strings.NewReader("private response"))}, nil
			})}
			_, err := client.Search(t.Context(), "纸船与晨星", "", "", 0)
			if err == nil || strings.Contains(err.Error(), "private") || calls != 1 {
				t.Fatalf("unexpected %v calls %d", err, calls)
			}
			if status == 429 || status == 503 {
				_, err = client.Search(t.Context(), "纸船与晨星", "", "", 0)
				if err == nil || calls != 1 {
					t.Fatalf("ignored retry-after: %v calls %d", err, calls)
				}
			}
		})
	}
}

func TestLyricsMalformedPayload(t *testing.T) {
	cases := []struct{ body, kind string }{
		{"private invalid JSON", "application/json"}, {"{}", "application/json"}, {"null", "application/json"}, {"[]", "text/html"}, {strings.Repeat("x", maxLyricsBytes+1), "application/json"}, {"[\xff]", "application/json"},
	}
	for _, tt := range cases {
		client := LyricsClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {tt.kind}}, Body: io.NopCloser(strings.NewReader(tt.body))}, nil
		})}
		_, err := client.Search(t.Context(), "纸船与晨星", "", "", 0)
		if !errors.Is(err, ErrLyricsInvalidResponse) || strings.Contains(err.Error(), "private") {
			t.Fatalf("unexpected %v", err)
		}
	}
}

func TestLyricsCancellationAndNetworkErrorPrivacy(t *testing.T) {
	client := LyricsClient{Timeout: 5 * time.Millisecond, Transport: lyricTransport(func(r *http.Request) (*http.Response, error) { <-r.Context().Done(); return nil, r.Context().Err() })}
	if _, err := client.Search(t.Context(), "纸船与晨星", "", "", 0); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("got %v", err)
	}
	// A privacy check should exercise the transport error, independently of
	// the deliberately short deadline and rate limit used above.
	unavailable := LyricsClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) { return nil, errors.New("private URL and metadata") })}
	if _, err := unavailable.Search(t.Context(), "纸船与晨星", "", "", 0); !errors.Is(err, ErrLyricsUnavailable) || strings.Contains(err.Error(), "private") {
		t.Fatalf("got %v", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := client.Search(ctx, "纸船与晨星", "", "", 0); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}

func TestLyricsDeduplicateAndLimit(t *testing.T) {
	records := []any{fixture(), fixture()}
	for i := range 30 {
		records = append(records, changed("albumName", strings.Repeat("甲", i+1)))
	}
	got, err := clientWith(t, records...).Search(t.Context(), "纸船与晨星", "测试歌手甲", "", 0)
	if err != nil || len(got) != 20 {
		t.Fatalf("got %d, %v", len(got), err)
	}
	seen := map[string]bool{}
	for _, candidate := range got {
		if seen[candidate.Album] {
			t.Fatal("duplicate record")
		}
		seen[candidate.Album] = true
	}
}

func TestParseLyrics(t *testing.T) {
	cases := []struct {
		name, raw string
		want      []Line
	}{
		{"empty", "", []Line{}},
		{"plain and BOM", "\ufeff自造第一行\r\n自造第二行", []Line{{Text: "自造第一行"}, {Text: "自造第二行"}}},
		{"metadata only", "[ti:自造曲]\n[ar:测试歌手]", []Line{}},
		{"sorted fractional times", "[00:05.00]自造第二句\n[00:01.5]自造第一句", []Line{{MS: 1500, Text: "自造第一句"}, {MS: 5000, Text: "自造第二句"}}},
		{"repeated timestamps and offset", "[offset:+500]\n[00:10.00][01:10.00]自造重复句", []Line{{MS: 9500, Text: "自造重复句"}, {MS: 69500, Text: "自造重复句"}}},
		{"translation and duplicate", "[00:01.00]自造正文\n[00:01.00]自造译文\n[00:01.00]自造正文\n[00:01.00]自造译文\n[00:01.00]另一译文", []Line{{MS: 1000, Text: "自造正文", Translation: "自造译文\n另一译文"}}},
		{"word stamps and closing timestamp", "[00:01.00]<00:01.10>自造<00:01.50>文本[00:02.00]", []Line{{MS: 1000, Text: "自造文本", Words: []Word{{100, 6}, {500, 12}}}}},
		{"untimed preface excluded", "前言\n[00:01.00]自造测试句", []Line{{MS: 1000, Text: "自造测试句"}}},
		{"negative offset", "[offset:-200]\n[00:00.50]自造测试句", []Line{{MS: 700, Text: "自造测试句"}}},
	}
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			if got := ParseLyrics(tt.raw); !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("got %+v want %+v", got, tt.want)
			}
		})
	}
}

func TestLyricsFeaturedCreditsAcrossCatalogLayouts(t *testing.T) {
	for _, tt := range []struct {
		name, title, artist, candidateTitle, candidateArtist string
		confident                                            bool
	}{
		{"credit in query title", "纸船与晨星 (feat. 测试歌手乙)", "测试歌手甲", "纸船与晨星", "测试歌手甲 & 测试歌手乙", true},
		{"credit in result title", "纸船与晨星", "测试歌手甲、测试歌手乙", "纸船与晨星（ft. 测试歌手乙）", "测试歌手甲", true},
		{"credit in both fields", "纸船与晨星 (Featuring 测试歌手乙)", "测试歌手甲 & 测试歌手乙", "纸船与晨星", "测试歌手乙 & 测试歌手甲", true},
		{"same live version", "纸船与晨星 - Live (feat. 测试歌手乙)", "测试歌手甲", "纸船与晨星 - Live", "测试歌手甲 & 测试歌手乙", true},
		{"missing featured artist", "纸船与晨星 (feat. 测试歌手乙)", "测试歌手甲", "纸船与晨星", "测试歌手甲", false},
		{"different featured artist", "纸船与晨星 [feat. 测试歌手乙]", "测试歌手甲", "纸船与晨星 (feat. 测试歌手丙)", "测试歌手甲", false},
		{"version mismatch", "纸船与晨星 (feat. 测试歌手乙) (Live)", "测试歌手甲", "纸船与晨星", "测试歌手甲 & 测试歌手乙", false},
		{"missing lead artist", "纸船与晨星 (feat. 测试歌手乙)", "未知艺术家", "纸船与晨星", "测试歌手乙", false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			record := fixture()
			record["trackName"], record["artistName"] = tt.candidateTitle, tt.candidateArtist
			got, err := clientWith(t, record).Search(t.Context(), tt.title, tt.artist, "", 180000)
			if err != nil || len(got) != 1 || got[0].Confident != tt.confident {
				t.Fatalf("got %+v, %v", got, err)
			}
		})
	}
}

func TestLyricsFeaturedCreditFallbackQuery(t *testing.T) {
	calls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		switch r.URL.Query().Get("track_name") {
		case "纸船与晨星 (feat. 测试歌手乙)":
			return jsonResponse(t), nil
		case "纸船与晨星":
			return jsonResponse(t, changed("artistName", "测试歌手甲 & 测试歌手乙")), nil
		default:
			t.Fatalf("unexpected query %v", r.URL.Query())
			return nil, nil
		}
	})}
	got, err := client.Search(t.Context(), "纸船与晨星 (feat. 测试歌手乙)", "测试歌手甲", "", 180000)
	if err != nil || len(got) != 1 || !got[0].Confident || calls != 2 {
		t.Fatalf("got %+v, %v, calls %d", got, err, calls)
	}
}

func TestLyricsCanonicalUnicodeIdentity(t *testing.T) {
	record := fixture()
	record["trackName"], record["artistName"] = "Café de papier", "Étoile test"
	got, err := clientWith(t, record).Search(t.Context(), "Cafe\u0301 de papier", "E\u0301toile test", "", 180000)
	if err != nil || len(got) != 1 || !got[0].Confident {
		t.Fatalf("got %+v, %v", got, err)
	}
	// Canonical equivalence preserves accents, so a distinct unaccented
	// artist still needs manual confirmation.
	got, err = clientWith(t, record).Search(t.Context(), "Cafe\u0301 de papier", "Etoile test", "", 180000)
	if err != nil || len(got) != 1 || got[0].Confident {
		t.Fatalf("got %+v, %v", got, err)
	}
}
