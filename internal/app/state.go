// Package app binds the native views to the local library and audio engine.
// All mutable UI state is owned by the engine goroutine.
package app

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/daemonx666/omnimusic/internal/art"
	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/daemonx666/omnimusic/internal/playback"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/ui"
)

type track = library.Track
type place struct{ page, key string }

type client struct {
	cx                                    *core.Scope
	ctx                                   context.Context
	dataDir                               string
	assets                                fs.FS
	writes                                *checkpoints
	applying                              bool
	hasPreviousAndroidLibrary             bool
	session                               catalog.Session
	originals                             map[string]track
	bindings                              map[string]catalog.Binding
	tracks                                []track
	index                                 map[string]int
	player                                *playback.Player
	state                                 playback.State
	page                                  *core.Signal[place]
	backstack                             []place
	ready, scanning                       *core.Signal[bool]
	mini                                  *core.Signal[bool]
	showLines                             *core.Signal[bool]
	language                              *core.Signal[string]
	previousFrame                         core.WindowFrame
	volume                                *core.Signal[float64]
	lastVolume                            float64
	remote                                *remoteLibrary
	startupError, notice, query           *core.Signal[string]
	revision, transport, position, active *core.Signal[int]
	searchField                           core.Ref
	notifyID                              int
	lastPlayed                            string
	lastIndex, checkpoint                 int
	lines                                 []metadata.Line
	synced                                bool
	match                                 *matcher
	draft                                 *playlistDraft
	lyrics                                metadata.LyricsClient
	covers                                metadata.CoverClient
	manualCancel, autoCancel              context.CancelFunc
	autoID, manualID                      int
	sortOrder                             int
	sleepStop                             func() bool
	sleepEnd                              time.Time
}

func Root(cx *core.Scope, assets fs.FS) core.Node {
	ui.SetAdapt(cx, ui.Adapt{Touch: ui.TouchAuto, Compact: ui.CompactAuto})
	a := newClient(cx, assets)
	a.start()
	return a.view()
}

func newClient(cx *core.Scope, assets fs.FS) *client {
	a := &client{
		cx: cx, ctx: cx.Context(), dataDir: cx.DataDir(), assets: assets,
		session: catalog.DefaultSession(), index: make(map[string]int), originals: make(map[string]track), bindings: make(map[string]catalog.Binding),
		page: core.NewSignal(cx, place{page: "home"}), ready: core.NewSignal(cx, false), scanning: core.NewSignal(cx, false),
		mini: core.NewSignal(cx, false), volume: core.NewSignal(cx, .85),
		showLines: core.NewSignal(cx, false), language: core.NewSignal(cx, ""),
		startupError: core.NewSignal(cx, ""), notice: core.NewSignal(cx, ""), query: core.NewSignal(cx, ""),
		revision: core.NewSignal(cx, 0), transport: core.NewSignal(cx, 0), position: core.NewSignal(cx, 0), active: core.NewSignal(cx, -1), lastIndex: -1,
	}
	a.covers.Transport = metadataTransport()
	a.lyrics.Transport = metadataTransport()
	a.player = playback.New(cx, a.onPlayback, a.onProgress)
	a.state = a.player.Snapshot()
	a.keys()
	cx.Cleanup(func() {
		if a.manualCancel != nil {
			a.manualCancel()
		}
		if a.autoCancel != nil {
			a.autoCancel()
		}
		if a.writes != nil {
			a.save(nil, nil)
			a.writes.close()
		}
	})
	return a
}

func (a *client) start() {
	a.openLibrary(true)
}

func (a *client) openLibrary(migrate bool) {
	a.startupError.Set("")
	go func() {
		art.Load()
		db, data, err := openClientLibrary(a.ctx, a.dataDir, migrate)
		if err != nil {
			a.cx.Post(func() {
				if migrate {
					a.startupError.Set(a.t("读取曲库失败。旧库已保留，也可稍后在设置中手动导入。", "Could not read the library. Your old data is intact. You can import it later in Settings."))
				} else {
					a.startupError.Set(a.t("无法打开新版曲库，请检查磁盘空间和目录权限。", "Cannot open the new library. Check storage and folder access."))
				}
			})
			return
		}
		// If the window closes between Open and Post, no engine callback will
		// consume the connection. Transfer its ownership exactly once.
		previousAndroid := false
		if runtime.GOOS == "android" && migrate {
			info, e := os.Lstat(filepath.Join(a.dataDir, "music.sqlite"))
			previousAndroid = e == nil && info.Mode().IsRegular()
		}
		accepted := make(chan struct{})
		a.cx.Post(func() {
			close(accepted)
			a.hasPreviousAndroidLibrary = previousAndroid
			a.writes = newCheckpoints(db, func() {
				a.cx.Post(func() { a.toast(a.t("保存失败，请检查磁盘空间", "Save failed. Check available space.")) })
			})
			a.install(data)
		})
		select {
		case <-accepted:
		case <-a.ctx.Done():
			select {
			case <-accepted:
			default:
				_ = db.Close()
			}
		}
	}()
}

func (a *client) install(data catalog.Library) {
	a.applying = true
	a.session = data.Session
	a.language.Set(a.session.Language)
	if data.Bindings != nil {
		a.bindings = data.Bindings
	}
	a.theme()
	a.merge(data.Tracks)
	a.player.SetVolume(a.session.Volume)
	a.player.SetRate(a.session.Rate)
	a.player.SetMode(a.session.Mode)
	queue, index, pos := a.session.Resolve(a.byID)
	if len(queue) > 0 || len(a.state.Queue) > 0 {
		a.player.Restore(queue, index, pos)
	}
	a.state = a.player.Snapshot()
	t, _ := a.current()
	a.setLines(t)
	a.ready.Set(true)
	a.applying = false
	a.autoID = 0
	a.onPlayback()
	a.reopenFolders()
}

func (a *client) byID(id string) (track, bool) {
	i, ok := a.index[id]
	if !ok {
		return track{}, false
	}
	return a.tracks[i], true
}
func (a *client) resolve(ids []string) []track {
	out := make([]track, 0, len(ids))
	for _, id := range ids {
		if t, ok := a.byID(id); ok {
			out = append(out, t)
		}
	}
	return out
}

type trackLocation struct {
	path  string
	start int
	cue   bool
}

func locationOf(t track) trackLocation { return trackLocation{t.Path, t.CueStartMS, t.CueSheet != ""} }

func (a *client) merge(rows []track) {
	byPath := make(map[trackLocation]string, len(a.tracks))
	for _, t := range a.tracks {
		if t.Path != "" {
			byPath[locationOf(t)] = t.ID
		}
	}
	updates := make(map[string]track)
	for i, t := range rows {
		if id, ok := byPath[locationOf(t)]; ok {
			t.ID = id
		}
		if old, ok := a.originals[t.ID]; ok {
			t.Added = old.Added
		}
		rows[i] = t
		a.originals[t.ID] = t
		shown := a.bindings[t.ID].Apply(t)
		if at, ok := a.index[t.ID]; ok {
			changed := a.tracks[at] != shown
			a.tracks[at] = shown
			if a.ready.GetUntracked() && changed && !a.applying {
				updates[t.ID] = shown
			}
		} else {
			a.index[t.ID] = len(a.tracks)
			a.tracks = append(a.tracks, shown)
		}
	}
	slices.SortStableFunc(a.tracks, func(x, y track) int { return cmp.Compare(y.Added, x.Added) })
	for i, t := range a.tracks {
		a.index[t.ID] = i
	}
	if len(updates) > 0 {
		a.player.UpdateMany(updates)
	}
	a.redraw()
}

func (a *client) save(rows []track, changes map[string]catalog.Binding) {
	if a.writes == nil || !a.ready.GetUntracked() || a.applying {
		return
	}
	s := a.currentSession()
	a.writes.submit(catalog.Change{Session: &s, Tracks: rows, Bindings: changes})
}

func (a *client) currentSession() catalog.Session {
	s := a.session.Clone()
	s.Queue = make([]string, len(a.state.Queue))
	for i, t := range a.state.Queue {
		s.Queue[i] = t.ID
	}
	s.Index, s.PositionMS = a.state.Index, a.position.GetUntracked()
	s.Mode, s.Rate, s.Volume = a.state.Mode, a.state.Rate, a.state.Volume
	return s
}

func (a *client) redraw()                { a.revision.Set(a.revision.GetUntracked() + 1) }
func (a *client) current() (track, bool) { return a.player.Current() }
func (a *client) onPlayback() {
	previous := a.state
	a.state = a.player.Snapshot()
	a.volume.Set(a.state.Volume)
	if !a.ready.GetUntracked() || a.applying {
		return
	}
	if a.state.Volume != previous.Volume && a.state.Index == previous.Index && a.state.Playing == previous.Playing {
		a.save(nil, nil)
		return
	}
	t, ok := a.current()
	oldID := ""
	if previous.Index >= 0 && previous.Index < len(previous.Queue) {
		oldID = previous.Queue[previous.Index].ID
	}
	if t.ID != oldID || a.lines == nil || (ok && previous.Index >= 0 && previous.Index < len(previous.Queue) && previous.Queue[previous.Index].Lyrics != t.Lyrics) {
		a.setLines(t)
	}
	if t.ID != oldID || a.autoID == 0 {
		a.fetchMissing(t)
	}
	if !ok || a.state.Index != previous.Index || oldID != t.ID {
		a.lastPlayed = ""
	}
	if a.state.Playing && (a.lastPlayed != t.ID || a.lastIndex != a.state.Index) && ok {
		a.lastPlayed, a.lastIndex = t.ID, a.state.Index
		a.session.History = slices.DeleteFunc(a.session.History, func(id string) bool { return id == t.ID })
		a.session.History = slices.Insert(a.session.History, 0, t.ID)
		a.session.Plays[t.ID]++
		if len(a.session.History) > 500 {
			a.session.History = a.session.History[:500]
		}
		a.redraw()
	}
	if a.state.Error != "" && a.state.Error != previous.Error {
		a.toast(a.state.Error)
	}
	a.transport.Set(a.transport.GetUntracked() + 1)
	a.onProgress()
	a.save(nil, nil)
}

func (a *client) setLines(t track) {
	a.lines = metadata.ParseLyrics(t.Lyrics)
	a.synced = len(a.lines) > 0 && (a.lines[0].MS != 0 || a.lines[len(a.lines)-1].MS != 0 || strings.Contains(t.Lyrics, "[00:00"))
	if a.synced && t.CueSheet != "" && a.bindings[t.ID].Lyrics == "" {
		// A sidecar for a whole CD uses absolute timestamps. User bindings
		// and online results already have the individual song's time base.
		part := a.lines[:0]
		for _, line := range a.lines {
			if line.MS >= t.CueStartMS && (t.CueEndMS <= 0 || line.MS < t.CueEndMS) {
				line.MS -= t.CueStartMS
				part = append(part, line)
			}
		}
		a.lines = part
		a.synced = len(part) > 0
	}
	a.active.Set(-1)
}

func (a *client) onProgress() {
	pos, _ := a.player.Progress()
	a.position.Set(pos)
	if a.synced {
		t, _ := a.current()
		at := pos - a.bindings[t.ID].OffsetMS
		i, _ := slices.BinarySearchFunc(a.lines, at+1, func(l metadata.Line, n int) int { return cmp.Compare(l.MS, n) })
		a.active.Set(i - 1)
	}
	if pos/10000 != a.checkpoint {
		a.checkpoint = pos / 10000
		a.save(nil, nil)
	}
}

func (a *client) liked(id string) bool { return a.session.Likes[id] }
func (a *client) like(t track) {
	if a.liked(t.ID) {
		delete(a.session.Likes, t.ID)
	} else {
		a.session.Likes[t.ID] = true
	}
	a.redraw()
	a.save(nil, nil)
}
func (a *client) bind(id string, b catalog.Binding) {
	a.bindMany(map[string]catalog.Binding{id: b})
}

func (a *client) bindMany(changes map[string]catalog.Binding) {
	updates := make(map[string]track, len(changes))
	for id, b := range changes {
		base, ok := a.originals[id]
		if !ok {
			delete(changes, id)
			continue
		}
		a.bindings[id] = b
		shown := b.Apply(base)
		a.tracks[a.index[id]] = shown
		updates[id] = shown
	}
	if len(updates) == 0 {
		return
	}
	a.applying = true
	a.player.UpdateMany(updates)
	a.applying = false
	if current, ok := a.current(); ok {
		if shown, changed := updates[current.ID]; changed {
			a.setLines(shown)
		}
		a.onProgress()
	}
	a.transport.Set(a.transport.GetUntracked() + 1)
	a.redraw()
	a.save(nil, changes)
}

func (a *client) toast(message string) {
	a.notifyID++
	token := a.notifyID
	a.notice.Set(message)
	a.cx.AfterFunc(4*time.Second, func() {
		if token == a.notifyID {
			a.notice.Set("")
		}
	})
}
func (a *client) t(zh, en string) string {
	if a.language.Get() == "en" {
		return en
	}
	return zh
}
func (a *client) goTo(page, key string) {
	dest := place{page, key}
	prev := a.page.GetUntracked()
	if dest == prev {
		return
	}
	if prev.page == "match" && page != "match" {
		a.cancelManual()
		a.match = nil
	}
	a.draft = nil
	if prev.page != "match" && prev.page != "actions" && prev.page != "newList" && prev.page != "editList" && prev.page != "filter" {
		a.backstack = append(a.backstack, prev)
		if len(a.backstack) > 60 {
			a.backstack = a.backstack[1:]
		}
	}
	a.page.Set(dest)
}
func (a *client) back() bool {
	if a.mini.GetUntracked() {
		a.toggleMini()
		return true
	}
	prev := a.page.GetUntracked()
	if prev.page == "match" {
		a.cancelManual()
		a.match = nil
	}
	a.draft = nil
	if n := len(a.backstack); n > 0 {
		a.page.Set(a.backstack[n-1])
		a.backstack = a.backstack[:n-1]
		return true
	}
	if prev.page != "home" {
		a.page.Set(place{page: "home"})
		return true
	}
	return false
}
func (a *client) keys() {
	a.cx.OnBackPress(a.back)
	a.cx.OnKey("Escape", func() { a.back() })
	a.cx.OnKeyWith("Space", core.KeyOptions{When: core.KeyNotEditing}, a.player.Toggle)
	a.cx.OnKey("mod+right", a.player.Next)
	a.cx.OnKey("mod+left", a.player.Previous)
	a.cx.OnKey("mod+f", a.find)
	a.cx.OnKey("mod+o", a.pickFolder)
	a.cx.OnKey("mod+l", func() { a.goTo("now", "") })
	a.cx.OnKey("mod+shift+q", func() { a.goTo("queue", "") })
}
func (a *client) find() {
	a.goTo("search", "")
	a.cx.AfterFunc(20*time.Millisecond, func() { a.searchField.Focus() })
}
func (a *client) coverDir() string { return filepath.Join(a.dataDir, "covers") }
func (a *client) errorText(err error) string {
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return a.t("连接超时，请重试", "Timed out. Retry.")
	case errors.Is(err, fs.ErrPermission):
		return a.t("请重新选择并授权文件夹", "Select the folder again to grant access.")
	case errors.Is(err, fs.ErrNotExist):
		return a.t("找不到文件，请检查位置", "File missing. Check its location.")
	default:
		return a.t("操作失败，请重试", "Could not complete the action. Try again.")
	}
}
func clock(ms int) string { n := max(ms, 0) / 1000; return fmt.Sprintf("%d:%02d", n/60, n%60) }
