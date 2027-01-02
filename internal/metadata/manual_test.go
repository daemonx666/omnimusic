package metadata

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"testing"
)

func TestFindLyricsPromotesIdentifiedAlternativeAndKeepsUncertainPrimary(t *testing.T) {
	alternateCalls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "lrclib.net" {
			return jsonResponse(t, changed("artistName", "测试歌手乙"), changed("trackName", "纸船与晨星 (Live)")), nil
		}
		if r.URL.Host != "api.lrc.cx" || r.URL.Path != "/jsonapi" {
			t.Fatal("unexpected source")
		}
		alternateCalls++
		return alternateTestJSON(t, r, alternateTestRecord()), nil
	})}
	found, summary, err := client.FindLyrics(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行", 180000)
	if err != nil || len(found) != 3 || alternateCalls != 1 {
		t.Fatalf("got %+v source %s err %v alternate calls %d", found, summary, err, alternateCalls)
	}
	if found[0].Source != "LrcAPI" || found[0].Artist != "测试歌手甲" || found[0].Confident {
		t.Fatalf("wrong preferred manual choice %+v", found[0])
	}
	for _, candidate := range found[1:] {
		if candidate.Source != "LRCLIB" || candidate.Confident {
			t.Fatalf("primary result lost provenance %+v", candidate)
		}
	}
	if !strings.Contains(summary, "LrcAPI") || !strings.Contains(summary, "LRCLIB") {
		t.Fatalf("mixed summary misleading: %s", summary)
	}
}

func TestFindLyricsConfidentPrimaryAvoidsAlternativeNetwork(t *testing.T) {
	calls := 0
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.Host != "lrclib.net" {
			t.Fatal("confident primary triggered alternative")
		}
		return jsonResponse(t, fixture()), nil
	})}
	found, source, err := client.FindLyrics(t.Context(), "纸船与晨星", "测试歌手甲", "", 180000)
	if err != nil || len(found) != 1 || !found[0].Confident || found[0].Source != "LRCLIB" || source != "LRCLIB" || calls != 1 {
		t.Fatalf("got %+v source %s err %v calls %d", found, source, err, calls)
	}
}

func TestFindLyricsKeepsPrimaryWhenAlternativeFailsOrCannotIdentify(t *testing.T) {
	for _, fails := range []bool{false, true} {
		client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
			if r.URL.Host == "lrclib.net" {
				return jsonResponse(t, changed("duration", 210)), nil
			}
			if fails {
				return alternateTestResponse(r, 500, "text/plain", []byte("private remote error")), nil
			}
			unknown := alternateTestRecord()
			unknown["lyrics"] = "[00:01.00]无独立身份的自造文本"
			return alternateTestJSON(t, r, unknown), nil
		})}
		found, source, err := client.FindLyrics(t.Context(), "纸船与晨星", "测试歌手甲", "", 180000)
		if err != nil || len(found) != 1 || found[0].Source != "LRCLIB" || found[0].Confident || source != "LRCLIB" {
			t.Fatalf("partial result not preserved: %+v %s %v", found, source, err)
		}
	}
}

func TestFindLyricsAlternativeSurvivesPrimaryNetworkFailure(t *testing.T) {
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "lrclib.net" {
			return nil, errors.New("invented primary network failure")
		}
		return alternateTestJSON(t, r, alternateTestRecord()), nil
	})}
	found, source, err := client.FindLyrics(t.Context(), "纸船与晨星", "测试歌手甲", "", 180000)
	if err != nil || len(found) != 1 || found[0].Confident || found[0].Source != "LrcAPI" || source != "LrcAPI" {
		t.Fatalf("got %+v %s %v", found, source, err)
	}
}

func TestFindLyricsCancellationDiscardsPartialResults(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "lrclib.net" {
			return jsonResponse(t, changed("duration", 210)), nil
		}
		cancel()
		return alternateTestJSON(t, r, alternateTestRecord()), nil
	})}
	found, source, err := client.FindLyrics(ctx, "纸船与晨星", "测试歌手甲", "", 180000)
	if !errors.Is(err, context.Canceled) || len(found) != 0 || source != "" {
		t.Fatalf("cancelled request returned stale results: %+v %s %v", found, source, err)
	}
}

func TestAutomaticSearchDoesNotUseAlternativeForUncertainHits(t *testing.T) {
	client := LyricsClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host != "lrclib.net" {
			t.Fatal("automatic Search used another provider")
		}
		return jsonResponse(t, changed("artistName", "测试歌手乙")), nil
	})}
	found, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", "", 180000)
	if err != nil || len(found) != 1 || found[0].Confident || found[0].Source != "LRCLIB" {
		t.Fatalf("automatic safety changed: %+v %v", found, err)
	}
}
