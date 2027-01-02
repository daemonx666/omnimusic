package app

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestMatchingFailureNotices(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("inspects local UI state")
	}
	data, dir := sample(t, false)
	_, a := render(t, data, dir, 390, 844, core.OSAndroid)
	limited := &metadata.CoverHTTPError{StatusCode: 503, RetryAfter: time.Minute}
	if message := a.matchError(errors.Join(limited, context.DeadlineExceeded)); !strings.Contains(message, "暂不可用") || !strings.Contains(message, "超时") {
		t.Fatalf("missing provider failure detail: %s", message)
	}
	if message := a.coverSaveError(os.ErrPermission); !strings.Contains(message, "目录权限") {
		t.Fatalf("wrong storage failure: %s", message)
	}
	if message := a.matchError(&metadata.LyricsHTTPError{StatusCode: 429}); !strings.Contains(message, "稍后重试") {
		t.Fatalf("missing retry hint: %s", message)
	}
}

func TestFailedPlaybackKeepsMatchingAccessible(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("simulates an unavailable decoder")
	}
	data, dir := sample(t, false)
	var a *client
	view := nsgotest.Start(t, func(cx *core.Scope) core.Node {
		a = newClient(cx, nil)
		a.dataDir = dir
		a.install(data)
		return a.view()
	}, nsgotest.Size(390, 844), nsgotest.Environment(core.Environment{OS: core.OSAndroid, Audio: true}))
	// No entry in AudioDurations means the simulated file cannot be decoded.
	view.WaitUntil(4*time.Second, func() bool { return a.state.Error != "" })
	count := len(view.Players)
	view.Press("id:now")
	view.WaitFor("id:cover-picker", time.Second)
	if len(view.Players) != count {
		t.Fatal("opening the track unexpectedly retried playback")
	}
	view.Press("id:show-lyrics")
	view.Press("id:find-lyrics")
	view.WaitFor("id:online-search", time.Second)
	view.Press("id:back")
	view.Press("id:play")
	view.WaitUntil(3*time.Second, func() bool { return len(view.Players) > count })
}

// Use the real search UI, providers, parser, cover file commit and player
// controls with fixed in-memory replies. No user data or network is needed.
func TestMatchingOnDevice(t *testing.T) {
	data, dir := sample(t, false)
	picture, err := os.ReadFile(data.Tracks[0].Cover)
	if err != nil {
		t.Fatal(err)
	}
	data.Tracks[0].Cover = ""
	data.Session.Volume = 0
	data.Session.Queue = data.Session.Queue[:1]
	const lyrics = `[{"trackName":"潮汐之后","artistName":"岛屿计划","albumName":"沿海公路","duration":16,"syncedLyrics":"[00:00.00]风在窗边停了一会儿\n[00:03.00]蓝色信封落进船舱\n[00:07.00]我把海岸画在背面"}]`
	const group = `{"release-groups":[{"id":"11111111-1111-4111-8111-111111111111","title":"沿海公路","artist-credit":[{"name":"岛屿计划"}]}]}`
	fake := transportFunc(func(r *http.Request) (*http.Response, error) {
		var body io.Reader
		kind := "application/json"
		switch r.URL.Host {
		case "lrclib.net":
			body = strings.NewReader(lyrics)
		case "musicbrainz.org":
			body = strings.NewReader(group)
		case "coverartarchive.org":
			if strings.HasSuffix(r.URL.Path, "/front-500") {
				body = bytes.NewReader(picture)
				kind = "image/png"
			} else {
				body = strings.NewReader(`{"images":[{"front":true,"approved":true}]}`)
			}
		default:
			return nil, errors.New("unexpected metadata provider")
		}
		return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {kind}}, Body: io.NopCloser(body)}, nil
	})
	v := nsgotest.Start(t, func(cx *core.Scope) core.Node {
		a := newClient(cx, nil)
		a.dataDir = dir
		a.covers.Transport = fake
		a.lyrics.Transport = fake
		a.install(data)
		return a.view()
	}, nsgotest.Size(390, 844), func(a *nsgotest.App) {
		if nsgotest.Target() == "" {
			nsgotest.Environment(core.Environment{OS: core.OSAndroid, Audio: true, NowPlaying: true})(a)
		}
		a.AudioDurations = map[string]time.Duration{data.Tracks[0].Path: 16 * time.Second}
	})
	press := func(id string) {
		t.Helper()
		v.WaitFor("id:"+id, 8*time.Second)
		v.Press("id:" + id)
	}
	press("now")
	press("show-lyrics")
	press("find-lyrics")
	press("online-search")
	press("candidate-0")
	press("lyric-1")
	v.WaitUntil(5*time.Second, func() bool { return v.Find("id:elapsed").Text == "0:03" })
	press("show-lyrics")
	press("cover-picker")
	press("online-search")
	press("candidate-0")
	press("cover-picker")
	press("reset-binding")
	press("show-lyrics")
	// Resetting the selected image must leave the independently bound LRC.
	press("lyric-2")
	v.WaitUntil(5*time.Second, func() bool { return v.Find("id:elapsed").Text == "0:07" })
}

func TestEditableFilenameMatch(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("inspects local query state")
	}
	data, dir := sample(t, false)
	const original = "潮汐之后 - 岛屿计划"
	data.Tracks[0].Title, data.Tracks[0].Artist = original, "未知歌手"
	v, a := render(t, data, dir, 390, 844, core.OSAndroid)
	v.Press("id:now")
	v.Press("id:show-lyrics")
	v.Press("id:find-lyrics")
	m := a.match
	if m.title.GetUntracked() != "岛屿计划" || m.artist.GetUntracked() != "潮汐之后" {
		t.Fatal("filename was not split into editable fields")
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	a.manualCancel = cancel
	m.busy = true
	m.lyrics = []metadata.LyricCandidate{{Title: "old result"}}
	v.Press("id:swap-match")
	if ctx.Err() == nil || m.busy || len(m.lyrics) != 0 {
		t.Fatal("swap kept stale search")
	}
	v.Press("id:match-cover")
	if m.title.GetUntracked() != "潮汐之后" || m.artist.GetUntracked() != "岛屿计划" {
		t.Fatal("tab switch lost corrected query")
	}
	if song, ok := a.current(); !ok || song.Title != original || song.Artist != "未知歌手" {
		t.Fatal("editing changed original tags")
	}
}
