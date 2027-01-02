package app

import (
	"fmt"
	"slices"
	"testing"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestCheckpointCoalescing(t *testing.T) {
	w := checkpoints{wake: make(chan struct{}, 1)}
	for i := range 1000 {
		s := catalog.DefaultSession()
		s.PositionMS = i
		other := fmt.Sprintf("song-%d", i%7)
		w.submit(catalog.Change{Session: &s, Tracks: []track{{ID: other, Title: fmt.Sprint(i)}}, Bindings: map[string]catalog.Binding{other: {OffsetMS: i}}})
	}
	if len(w.wake) != 1 {
		t.Fatalf("wakeups %d", len(w.wake))
	}
	newer, _ := w.take()
	if newer.Session.PositionMS != 999 || len(newer.Tracks) != 7 || len(newer.Bindings) != 7 {
		t.Fatal("checkpoint lost edits")
	}
	w.submit(newer)
	w.retry(catalog.Change{Session: &catalog.Session{PositionMS: 42}, Bindings: map[string]catalog.Binding{"untouched": {Lyrics: "保留这行"}, "song-5": {OffsetMS: 15}}})
	state, _ := w.take()
	if state.Session.PositionMS != 999 || state.Bindings["untouched"].Lyrics == "" || state.Bindings["song-5"].OffsetMS != 999 {
		t.Fatal("retry rolled a newer field back")
	}
}

func TestBackupUsesLiveQueueAndReinstallsTheme(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("mock audio timeline")
	}
	data, dir := sample(t, false)
	v, a := render(t, data, dir, 1120, 725, core.OSMacOS)
	a.player.Restore([]track{data.Tracks[2], data.Tracks[1], data.Tracks[2]}, 2, 4300)
	v.Settle()
	saved := a.snapshot()
	if saved.Session.PositionMS != 4300 || saved.Session.Index != 2 || !slices.Equal(saved.Session.Queue, []string{"l:sample2", "l:sample1", "l:sample2"}) {
		t.Fatalf("stale backup: %+v", saved.Session)
	}
	saved.Session.Language = "en"
	saved.Session.Appearance = "light"
	a.player.Clear()
	a.install(saved)
	v.Settle()
	if a.language.GetUntracked() != "en" || a.t("首页", "Home") != "Home" || a.state.Index != 2 || len(a.state.Queue) != 3 || a.position.GetUntracked() != 4300 || a.state.Playing {
		t.Fatalf("restore did not apply the saved playback state: %d, %d", a.state.Index, a.position.GetUntracked())
	}
}

func TestCueLyricsUseTrackTime(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("fixture clock")
	}
	data, dir := sample(t, false)
	_, a := render(t, data, dir, 1000, 700, core.OSWindows)
	cue := track{ID: "l:test", CueSheet: "collection.cue", CueStartMS: 60000, CueEndMS: 90000, Lyrics: "[00:59]上一段\n[01:02]这一段\n[01:30]下一段"}
	a.setLines(cue)
	if len(a.lines) != 1 || a.lines[0].MS != 2000 || a.lines[0].Text != "这一段" {
		t.Fatalf("wrong segment: %+v", a.lines)
	}
	cue.Lyrics = "[00:02]手选文本"
	a.bindings[cue.ID] = catalog.Binding{Lyrics: cue.Lyrics}
	a.setLines(cue)
	if len(a.lines) != 1 || a.lines[0].MS != 2000 {
		t.Fatal("manual timing was offset twice")
	}
}
