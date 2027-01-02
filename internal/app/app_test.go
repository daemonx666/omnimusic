package app

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"image"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/daemonx666/omnimusic/internal/art"
	"github.com/daemonx666/omnimusic/internal/catalog"
	_ "github.com/nsgo-dev/nsgo" // Link the native target test host.
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestMain(m *testing.M) { nsgotest.Main(m) }

func silence(t *testing.T, dir string) string {
	t.Helper()
	const n = 8000 * 16
	data := make([]byte, n+44)
	copy(data, "RIFF")
	binary.LittleEndian.PutUint32(data[4:], n+36)
	copy(data[8:], "WAVEfmt ")
	binary.LittleEndian.PutUint32(data[16:], 16)
	binary.LittleEndian.PutUint16(data[20:], 1)
	binary.LittleEndian.PutUint16(data[22:], 1)
	binary.LittleEndian.PutUint32(data[24:], 8000)
	binary.LittleEndian.PutUint32(data[28:], 8000)
	binary.LittleEndian.PutUint16(data[32:], 1)
	binary.LittleEndian.PutUint16(data[34:], 8)
	copy(data[36:], "data")
	binary.LittleEndian.PutUint32(data[40:], n)
	for i := 44; i < len(data); i++ {
		data[i] = 128
	}
	path := filepath.Join(dir, "silent.wav")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func sample(t *testing.T, withLyrics bool) (catalog.Library, string) {
	dir := t.TempDir()
	path := silence(t, dir)
	rows := []track{}
	titles := []string{"潮汐之后", "去远方的信", "夏末来电", "无人岛", "入夜之前", "光晕", "月光车站", "旅行的鱼", "星环旅人"}
	artists := []string{"岛屿计划", "North Lake", "橘子海岸", "Mono Room", "北方来客", "拾光者", "North Lake", "岛屿计划", "Atlas"}
	albums := []string{"沿海公路", "The long way home", "落日来信", "静默日记", "蓝色时刻", "光的形状", "回到夜里", "潮间带", "新星"}
	for i, name := range titles {
		song := track{ID: fmt.Sprintf("l:sample%d", i), Title: name, Artist: artists[i], Album: albums[i], DurationMS: 16000, Added: int64(1000 - i), Path: path, Format: "WAV"}
		if i != 0 {
			song.Path = filepath.Join(dir, fmt.Sprintf("fixture%d.wav", i))
		}
		// Give the test library its own local covers, independent of hash order.
		artPath := filepath.Join(dir, fmt.Sprintf("album-%d.png", i))
		f, err := os.Create(artPath)
		if err != nil {
			t.Fatal(err)
		}
		if err = png.Encode(f, art.Load()[[]int{0, 6, 1, 3, 2, 4, 5, 7, 8}[i]]); err != nil {
			t.Fatal(err)
		}
		if err = f.Close(); err != nil {
			t.Fatal(err)
		}
		song.Cover = artPath
		if withLyrics && i == 0 {
			song.Lyrics = "[00:00.00]清晨的渔船靠向旧堤\n[00:02.00]有人在沙滩画下岛屿\n[00:04.00]海鸥穿过<00:04.60>余下的<00:05.25>雾气\n[00:06.00]再等一阵风，<00:07.10>等潮汐退去\n[00:08.00]把今天装进蓝色的信封\n[00:10.00]在下一个港口寄给你\n[00:12.00]落日照亮最后一班船"
		}
		rows = append(rows, song)
	}
	s := catalog.DefaultSession()
	for _, song := range rows {
		s.Queue = append(s.Queue, song.ID)
	}
	s.Likes[rows[0].ID] = true
	s.Likes[rows[3].ID] = true
	s.History = []string{rows[0].ID, rows[1].ID, rows[2].ID, rows[3].ID, rows[4].ID, rows[5].ID, rows[6].ID}
	s.Lists = []catalog.Playlist{{ID: "sunrise", Name: "晨间散步", Tracks: []string{rows[0].ID, rows[2].ID}}, {ID: "drive", Name: "夜间公路", Tracks: []string{rows[3].ID}}}
	s.PositionMS = 6000
	return catalog.Library{Tracks: rows, Session: s}, dir
}
func render(t *testing.T, data catalog.Library, dir string, w, h pt, osKind core.OS) (*nsgotest.App, *client) {
	t.Helper()
	var a *client
	app := nsgotest.Start(t, func(cx *core.Scope) core.Node {
		a = newClient(cx, nil)
		a.dataDir = dir
		a.install(data)
		return a.view()
	}, nsgotest.Size(w, h), nsgotest.Environment(core.Environment{OS: osKind, Audio: true, NowPlaying: true}), func(app *nsgotest.App) {
		app.AudioDurations = map[string]time.Duration{}
		for _, t := range data.Tracks {
			app.AudioDurations[t.Path] = time.Duration(t.DurationMS) * time.Millisecond
		}
	})
	return app, a
}

func TestDesktopFlow(t *testing.T) {
	data, dir := sample(t, true)
	view, a := render(t, data, dir, 1280, 810, core.OSMacOS)
	view.WaitFor("id:hero-play", 4*time.Second)
	if nsgotest.Target() != "" {
		view.WaitForGone("text:正在加载…", 12*time.Second)
		view.Screenshot("home")
	}
	view.Press("id:right-history")
	view.WaitUntil(3*time.Second, func() bool { return view.Find("id:shelf-history").Offset.X > 1 })
	view.Press("id:left-history")
	view.WaitUntil(3*time.Second, func() bool { return view.Find("id:shelf-history").Offset.X < 1 })
	view.Press("id:now")
	view.WaitFor("id:lyric-lines", 3*time.Second)
	if nsgotest.Target() != "" {
		view.Screenshot("now-playing")
		view.Press("id:change-cover")
		view.WaitFor("id:match-cover", 3*time.Second)
		view.Screenshot("artwork")
		view.Press("id:nav-library")
		view.WaitFor("id:songs", 3*time.Second)
		view.Screenshot("library")
		view.Press("id:nav-settings")
		view.Press("id:appearance")
		view.Press("id:nav-home")
		view.WaitFor("id:feature", 3*time.Second)
		view.Screenshot("light")
		return
	}
	view.Press("id:lyric-2")
	if pos, _ := a.player.Progress(); pos != 4000 {
		t.Fatalf("lyric seek %d", pos)
	}
	view.Press("id:late")
	if a.bindings[data.Tracks[0].ID].OffsetMS != 250 {
		t.Fatal("offset not saved")
	}
	view.Press("id:reset-timing")
	if a.bindings[data.Tracks[0].ID].OffsetMS != 0 {
		t.Fatal("offset did not return to the file timeline")
	}
	view.Press("id:nav-search")
	view.Type("id:query", "北方 入夜")
	if !view.Exists("text:入夜之前") {
		t.Fatal("multi-field search lost result")
	}
	view.Press("id:more-0")
	view.Press("id:play-next")
	if len(a.state.Queue) != 10 || a.state.Queue[1].Title != "入夜之前" {
		t.Fatal("next did not preserve queue")
	}
	view.Press("id:queue")
	view.Press("id:remove-1")
	if len(a.state.Queue) != 9 {
		t.Fatal("queue removal failed")
	}
	view.Press("id:nav-library")
	view.Press("id:like-1")
	if !a.liked(data.Tracks[1].ID) {
		t.Fatal("like not bound")
	}
	view.Press("id:nav-settings")
	view.Press("id:appearance")
	if a.session.Appearance != "light" {
		t.Fatal("appearance not switched")
	}
}

func TestMobileFlow(t *testing.T) {
	data, dir := sample(t, false)
	view, a := render(t, data, dir, 390, 844, core.OSAndroid)
	if nsgotest.Target() != "" {
		view.WaitFor("id:now", 8*time.Second)
		view.WaitForGone("text:正在加载…", 12*time.Second)
		view.Screenshot("mobile-home")
		view.Press("id:now")
		view.WaitFor("id:show-lyrics", 3*time.Second)
		view.Screenshot("mobile-player")
		view.Press("id:show-lyrics")
		view.Press("id:find-lyrics")
		view.WaitFor("id:online-search", 3*time.Second)
		view.Screenshot("mobile-match")
		return
	}
	for _, size := range [][2]pt{{320, 568}, {390, 844}, {768, 650}, {1024, 680}, {1440, 900}, {390, 844}} {
		view.Resize(size[0], size[1])
		if !view.Exists("id:hero-play") {
			t.Fatalf("missing mix at %v", size)
		}
	}
	view.Press("id:now")
	view.Press("id:show-lyrics")
	view.Press("id:find-lyrics")
	if !view.Exists("id:online-search") || !view.Exists("id:local-match") {
		t.Fatal("match controls missing")
	}
	view.Press("id:match-cover")
	if a.match.tab.GetUntracked() != "cover" {
		t.Fatal("wrong tab")
	}
	view.Press("id:back")
	view.Press("id:back")
	view.Press("id:nav-library")
	view.Press("id:library-liked")
	if !view.Exists("id:song-1") {
		t.Fatal("mobile liked filter lost tracks")
	}
}

type transportFunc func(*http.Request) (*http.Response, error)

func (f transportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestManualLookupEndToEnd(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("uses a mock transport")
	}
	data, dir := sample(t, false)
	data.Tracks[0].Cover = ""
	view, a := render(t, data, dir, 1100, 800, core.OSWindows)
	var count atomic.Int32
	var img bytes.Buffer
	if err := png.Encode(&img, image.NewRGBA(image.Rect(0, 0, 60, 60))); err != nil {
		t.Fatal(err)
	}
	fake := transportFunc(func(r *http.Request) (*http.Response, error) {
		count.Add(1)
		mime, body := "application/json", ""
		switch r.URL.Host {
		case "lrclib.net":
			body = `[{"trackName":"潮汐之后","artistName":"岛屿计划","albumName":"沿海公路","duration":16,"syncedLyrics":"[00:01]测试句甲\n[00:02]测试句乙"}]`
		case "musicbrainz.org":
			body = `{"release-groups":[{"id":"11111111-1111-4111-8111-111111111111","title":"沿海公路","artist-credit":[{"name":"岛屿计划"}]}]}`
		case "coverartarchive.org":
			if strings.HasSuffix(r.URL.Path, "front-500") {
				mime = "image/png"
				body = img.String()
			} else {
				body = `{"images":[{"front":true,"approved":true}]}`
			}
		default:
			return nil, fmt.Errorf("unexpected host")
		}
		return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {mime}}, Body: io.NopCloser(strings.NewReader(body))}, nil
	})
	a.covers.Transport = fake
	a.lyrics.Transport = fake
	view.Press("id:now")
	view.Press("id:find-lyrics")
	if count.Load() != 0 {
		t.Fatal("query before consent")
	}
	view.Press("id:online-search")
	view.WaitFor("id:candidate-0", 6*time.Second)
	requests := count.Load()
	view.Type("id:match-album", " ")
	if view.Exists("id:candidate-0") || count.Load() != requests {
		t.Fatal("editing a query must invalidate the previous choices without doing a lookup")
	}
	view.Type("id:match-album", "\n")
	view.WaitFor("id:candidate-0", 6*time.Second)
	view.Press("id:candidate-0")
	if !view.Exists("id:lyric-lines") || len(a.lines) != 2 {
		t.Fatal("lyrics were not applied to current song")
	}
	view.Press("id:change-cover")
	view.Press("id:online-search")
	view.WaitFor("id:candidate-0", 6*time.Second)
	view.Press("id:candidate-0")
	view.WaitForGone("id:candidate-0", 5*time.Second)
	tr, _ := a.current()
	if tr.Cover == "" || tr.Lyrics == "" || a.match != nil {
		t.Fatal("queue did not receive both bindings")
	}
	if _, err := os.Stat(tr.Cover); err != nil {
		t.Fatal(err)
	}
	view.Press("id:change-cover")
	view.Press("id:reset-binding")
	tr, _ = a.current()
	if tr.Cover != "" || tr.Lyrics == "" {
		t.Fatal("reset touched the other binding")
	}
}

func TestEmptyAndRestoreSession(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("uses a temporary SQLite database")
	}
	v := nsgotest.Start(t, func(cx *core.Scope) core.Node { return Root(cx, nil) }, nsgotest.Size(960, 680))
	v.WaitFor("id:feature", 10*time.Second)
	v.Press("id:nav-library")
	if !v.Exists("id:empty-folder") {
		t.Fatal("missing empty library call to action")
	}
}
