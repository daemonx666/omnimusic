package app

import (
	"slices"
	"testing"

	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestEditPlaylistCommitsOnlyOnSave(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("simulated keyboard and resizing")
	}
	data, dir := sample(t, false)
	initial := []string{data.Tracks[0].ID, data.Tracks[1].ID, data.Tracks[0].ID}
	data.Session.Lists[0].Tracks = slices.Clone(initial)
	v, a := render(t, data, dir, 1080, 760, core.OSMacOS)
	v.Press("id:nav-list-sunrise")
	v.Press("id:edit-list")
	v.Press("id:drop-2")
	v.Press("id:back")
	if !slices.Equal(a.session.Lists[0].Tracks, initial) {
		t.Fatal("discarded edit removed a track")
	}
	v.Press("id:edit-list")
	v.Clear("id:list-name")
	v.Type("id:list-name", "晨光")
	v.Press("id:down-0")
	v.Resize(390, 840)
	v.Press("id:drop-2")
	v.Press("id:save-list")
	list := a.session.Lists[0]
	if list.Name != "晨光" || !slices.Equal(list.Tracks, []string{initial[1], initial[0]}) || a.page.GetUntracked().page != "list" {
		t.Fatalf("rename/reorder failed: %+v", list)
	}
	if len(a.state.Queue) != len(data.Session.Queue) || len(a.tracks) != len(data.Tracks) {
		t.Fatal("editing a playlist mutated the library or queue")
	}
}

func TestSmartRuleGrowsWhileSnapshotStaysFixed(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("simulated keyboard and resizing")
	}
	data, dir := sample(t, false)
	v, a := render(t, data, dir, 390, 844, core.OSAndroid)
	v.Press("id:nav-lists")
	v.Press("id:new-rule")
	v.Type("id:rule-name", "夜间")
	v.Type("id:artist", "North Lake")
	v.Type("id:from", "2099")
	v.Type("id:until", "2000")
	if v.Exists("id:save-filter") {
		t.Fatal("reversed year range can be saved")
	}
	v.Clear("id:from")
	v.Clear("id:until")
	v.Resize(1160, 805)
	v.Press("id:save-filter")
	p := a.page.GetUntracked()
	if p.page != "smart" || a.title(p) != "夜间" || len(a.rowsFor(p)) != 2 {
		t.Fatalf("smart playlist unavailable: %+v", p)
	}
	v.Press("id:freeze-rule")
	snapshot := a.page.GetUntracked()
	if snapshot.page != "list" || len(a.rowsFor(snapshot)) != 2 {
		t.Fatal("incorrect snapshot")
	}
	a.merge([]track{{ID: "l:new", Path: "new.wav", Title: "星月", Artist: "North Lake"}})
	if len(a.rowsFor(snapshot)) != 2 || len(a.rowsFor(p)) != 3 {
		t.Fatal("snapshot or rule failed to update independently")
	}
	v.Press("id:back")
	v.Press("id:edit-rule")
	v.Press("id:liked-only")
	v.Press("id:save-filter")
	if len(a.session.Rules) != 1 || len(a.rowsFor(p)) != 0 || len(a.rowsFor(snapshot)) != 2 {
		t.Fatal("edit created an extra rule or changed the snapshot")
	}
}
