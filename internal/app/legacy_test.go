package app

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestPreviousCatalogIsolatedAndOptional(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "music.sqlite")
	bad := "invalid legacy database"
	if locations := legacyCandidates(dir); !slices.Equal(locations, []string{path}) {
		t.Fatalf("test container leaked into a different profile: %v", locations)
	}
	if err := os.WriteFile(path, []byte(bad), 0600); err != nil {
		t.Fatal(err)
	}
	if store, _, err := openClientLibrary(t.Context(), dir, true); err == nil {
		store.Close()
		t.Fatal("a corrupt prior library must be reported")
	}
	store, data, err := openClientLibrary(t.Context(), dir, false)
	if err != nil {
		t.Fatal(err)
	}
	store.Close()
	original, err := os.ReadFile(path)
	if len(data.Tracks) > 0 || err != nil || string(original) != bad {
		t.Fatal("skip did not preserve the previous database")
	}
}

func TestBadDocumentProviderCopyIsReleased(t *testing.T) {
	dir := t.TempDir()
	f := core.File{Name: "music.sqlite", Size: -1, Opener: func() (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader("invalid database")), nil
	}}
	if _, err := readLegacyFile(t.Context(), f, dir); err == nil {
		t.Fatal("invalid copy was accepted")
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 {
		t.Fatal("temporary import data remained")
	}
}

func TestManualLegacyImportMapsReferencesToExistingFiles(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("uses a simulated file picker")
	}
	data, dir := sample(t, false)
	_, a := render(t, data, dir, 1150, 740, core.OSMacOS)
	tr := data.Tracks[0]
	currentID := tr.ID
	a.bind(currentID, catalog.Binding{Lyrics: "[00:01]新选歌词", LyricSource: "manual"})
	tr.ID = "previous"
	s := catalog.DefaultSession()
	s.Likes[tr.ID], s.Plays[tr.ID] = true, 9
	s.Lists = []catalog.Playlist{{ID: "listId", Name: "Sheet", Tracks: []string{tr.ID}}}
	s.History, s.Queue, s.Index, s.PositionMS = []string{tr.ID}, []string{tr.ID, tr.ID}, 1, 4500
	a.importPrevious(catalog.Library{
		Session: s, Tracks: []track{tr}, Bindings: map[string]catalog.Binding{tr.ID: {Lyrics: "旧版歌词"}},
	})
	saved := a.snapshot()
	got := saved.Session
	if len(saved.Tracks) != len(data.Tracks) || got.History[0] != currentID || got.Lists[0].Tracks[0] != currentID ||
		!got.Likes[currentID] || got.Plays[currentID] != 9 || got.Index != 1 || got.PositionMS != 4500 ||
		!slices.Equal(got.Queue, []string{currentID, currentID}) || saved.Bindings[currentID].LyricSource != "manual" {
		t.Fatalf("import lost the existing file's identity or overrides: %+v", got)
	}
}

func TestRestoredCoverCannotReplaceANewerSelection(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("in-memory test library")
	}
	data, dir := sample(t, true)
	for i := range 3 {
		data.Tracks[i].Cover = ""
	}
	_, a := render(t, data, dir, 390, 844, core.OSAndroid)
	selected, other := data.Tracks[4].Cover, data.Tracks[5].Cover
	first, second, third := data.Tracks[0], data.Tracks[1], data.Tracks[2]
	a.bind(second.ID, catalog.Binding{Cover: selected})
	a.mergeRecoveredArtwork(map[string]string{first.ID: first.Path, second.ID: second.Path, third.ID: "moved.wav"},
		map[string]string{first.ID: other, second.ID: other, third.ID: other})
	restored, _ := a.current()
	if restored.Cover != other || restored.Lyrics != first.Lyrics || a.state.Queue[1].Cover != selected || a.state.Queue[2].Cover != "" {
		t.Fatal("old artwork crossed a new binding or a file replacement")
	}
}
