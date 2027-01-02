package app

import (
	"bytes"
	"context"
	"image"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

// This exercises the same system player and timer as a real local track on
// each target. Its only input is 8-bit PCM silence created in t.TempDir.
func TestNativePlayback(t *testing.T) {
	if nsgotest.Target() == "" {
		t.Skip("run on a target with a native decoder")
	}
	data, dir := sample(t, true)
	// Go's host filesystem and the mobile app sandbox can support different
	// file operations. Exercise the actual downloaded artwork commit here.
	picture, err := os.ReadFile(data.Tracks[0].Cover)
	if err != nil {
		t.Fatal(err)
	}
	coverDir := filepath.Join(dir, "covers")
	saved, err := metadata.SaveCover(coverDir, picture)
	if err != nil {
		t.Fatalf("commit native artwork: %v", err)
	}
	if again, err := metadata.SaveCover(coverDir, picture); err != nil || again != saved {
		t.Fatalf("native artwork reuse: %v", err)
	}
	if loaded, err := os.ReadFile(saved); err != nil || !bytes.Equal(loaded, picture) {
		t.Fatal("native cover did not survive readback")
	}
	data.Tracks[0].Cover = saved
	data.Session.Queue = data.Session.Queue[:1]
	data.Session.Volume = 0
	data.Session.PositionMS = 0
	db, err := catalog.Open(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	if err = db.Save(t.Context(), catalog.Change{Session: &data.Session, Tracks: data.Tracks}); err != nil {
		db.Close()
		t.Fatal(err)
	}
	if err = db.Close(); err != nil {
		t.Fatal(err)
	}
	// Cold-start from the file on this device, including the production
	// bootstrap, restore, decoder and checkpoint paths.
	v := nsgotest.Start(t, func(cx *core.Scope) core.Node {
		a := newClient(cx, nil)
		a.dataDir = dir
		a.start()
		return a.view()
	}, nsgotest.Size(390, 844))
	v.WaitFor("id:now", 12*time.Second)
	v.Press("id:now")
	v.WaitFor("id:elapsed", 5*time.Second)
	v.WaitFor("id:play", 12*time.Second)
	v.Press("id:play")
	v.WaitUntil(15*time.Second, func() bool {
		elapsed := v.Find("id:elapsed").Text
		return elapsed != "" && elapsed != "0:00"
	})
	v.Press("id:play")
	paused := v.Find("id:elapsed").Text
	if paused == "" || paused == "0:00" {
		t.Fatalf("no native progress: %q", paused)
	}
	t.Logf("native decoder progressed to %s and received pause", paused)
	v.WaitFor("id:show-lyrics", 5*time.Second)
	v.Press("id:show-lyrics")
	v.WaitFor("id:lyric-lines", 5*time.Second)
	v.Press("id:lyric-2")
	v.WaitUntil(5*time.Second, func() bool { return v.Find("id:elapsed").Text == "0:04" })
	v.Screenshot("mobile-synced")
}

func TestFolderSidecarsAndPersistence(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("mock native directory picker")
	}
	dir, dbRoot := t.TempDir(), t.TempDir()
	path := silence(t, dir)
	if err := os.WriteFile(filepath.Join(dir, "SILENT.LRC"), []byte("[00:00.00]自造测试文本一\n[00:03.00]自造测试文本二"), 0600); err != nil {
		t.Fatal(err)
	}
	var img bytes.Buffer
	if err := png.Encode(&img, image.NewRGBA(image.Rect(0, 0, 32, 32))); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "Folder.PNG"), img.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	var a *client
	t.Run("import", func(t *testing.T) {
		app := nsgotest.Start(t, func(cx *core.Scope) core.Node {
			a = newClient(cx, nil)
			a.dataDir = dbRoot
			a.start()
			return a.view()
		}, nsgotest.Environment(core.Environment{OS: core.OSMacOS, Audio: true, NowPlaying: true}), nsgotest.Size(1140, 800), func(app *nsgotest.App) {
			app.AudioDurations = map[string]time.Duration{path: 16 * time.Second}
			app.PickDirectories = func(nsgotest.DirectoryPick) []core.Directory { return []core.Directory{{Path: dir, Name: "音频"}} }
		})
		app.WaitFor("id:hero-play", 10*time.Second)
		app.Press("id:hero-play")
		app.WaitUntil(10*time.Second, func() bool { return len(a.tracks) == 1 })
		app.Press("id:nav-library")
		app.Press("id:song-0")
		app.Press("id:like-0")
		app.Press("id:now")
		app.WaitFor("id:lyric-lines", time.Second)
		app.Press("id:late")
		if t0 := a.tracks[0]; t0.Cover == "" || !strings.Contains(t0.Lyrics, "自造测试文本二") {
			t.Fatal("sidecars missing")
		}
		app.Press("id:change-cover")
		app.PickFiles = func(nsgotest.FilePick) []core.File {
			return []core.File{{Name: "preview.png", Path: filepath.Join(dir, "Folder.PNG")}}
		}
		app.Press("id:local-match")
		app.WaitForGone("id:local-match", 5*time.Second)
		if a.bindings[a.tracks[0].ID].Cover == "" {
			t.Fatal("custom cover not bound")
		}
	})
	db, data, err := catalog.Bootstrap(t.Context(), dbRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if len(data.Tracks) != 1 || len(data.Session.Queue) != 1 || len(data.Session.Folders) != 1 {
		t.Fatal("queue, tracks or folders not restored")
	}
	id := data.Tracks[0].ID
	if !data.Session.Likes[id] || data.Bindings[id].OffsetMS != 250 || data.Bindings[id].Cover == "" || data.Session.Plays[id] < 1 {
		t.Fatalf("lost UI changes: binding=%+v, plays=%d", data.Bindings[id], data.Session.Plays[id])
	}
}

func TestLateMetadataCannotOverwriteManualChoice(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("delayed mock reply")
	}
	data, dir := sample(t, false)
	view, a := render(t, data, dir, 1130, 750, core.OSMacOS)
	at := make(chan struct{}, 2)
	done := make(chan struct{})
	a.lyrics.Transport = transportFunc(func(r *http.Request) (*http.Response, error) {
		select {
		case at <- struct{}{}:
		default:
		}
		select {
		case <-r.Context().Done():
			return nil, r.Context().Err()
		case <-done:
		}
		return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json"}}, Body: io.NopCloser(strings.NewReader(`[{"trackName":"潮汐之后","artistName":"岛屿计划","albumName":"沿海公路","duration":16,"syncedLyrics":"[00:01]过时结果"}]`))}, nil
	})
	a.session.AutoLyrics = true
	a.fetchMissing(a.tracks[0])
	select {
	case <-at:
	case <-time.After(4 * time.Second):
		t.Fatal("online lookup never began")
	}
	a.bind(a.tracks[0].ID, catalog.Binding{Lyrics: "[00:01]手动选择", LyricSource: "另选文件"})
	close(done)
	a.player.Next()
	a.session.AutoLyrics = false
	a.fetchMissing(track{})
	view.Settle()
	if !strings.Contains(a.tracks[0].Lyrics, "手动选择") || len(a.lines) != 0 {
		t.Fatal("stale metadata crossed a track boundary")
	}
}

func TestFallbackAndRetry(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("mock transport")
	}
	data, dir := sample(t, false)
	data.Tracks[0].Cover = ""
	v, a := render(t, data, dir, 360, 680, core.OSAndroid)
	var img bytes.Buffer
	if err := png.Encode(&img, image.NewRGBA(image.Rect(0, 0, 60, 60))); err != nil {
		t.Fatal(err)
	}
	a.covers.Transport = transportFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "musicbrainz.org" {
			return nil, context.DeadlineExceeded
		}
		if r.URL.Host != "api.lrc.cx" {
			return nil, context.Canceled
		}
		return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"image/png"}}, Body: io.NopCloser(bytes.NewReader(img.Bytes()))}, nil
	})
	v.Press("id:now")
	v.Press("id:cover-picker")
	v.Press("id:online-search")
	v.WaitFor("id:candidate-0", 6*time.Second)
	v.WaitUntil(3*time.Second, func() bool { return v.Find("id:match-scroll").Offset.Y > 1 })
	if a.tracks[0].Cover != "" {
		t.Fatal("unconfirmed artwork replaced the cover")
	}
	v.Press("id:candidate-0")
	v.WaitForGone("id:online-search", 6*time.Second)
	if a.bindings[a.tracks[0].ID].CoverSource != "LrcAPI" {
		t.Fatal("wrong preview provider")
	}
}
