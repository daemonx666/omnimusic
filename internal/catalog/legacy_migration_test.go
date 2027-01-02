package catalog

import (
	"bytes"
	"encoding/json/v2"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/daemonx666/omnimusic/internal/library"
)

func legacyFixture(t *testing.T, file string, fill func(*testing.T, *Store)) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
		t.Fatal(err)
	}
	db, err := connect(file, "mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, query := range []string{"PRAGMA user_version=2", "CREATE TABLE tracks(key,title,artist,album,duration,added,meta)", "CREATE TABLE files(track,path,cover,lyrics)", "CREATE TABLE history(track,played,plays)", "CREATE TABLE records(bucket,id,body)", "CREATE TABLE sync_ops(clock,device,id,payload)"} {
		if _, err := db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	fill(t, &Store{db: db})
}
func oldExec(t *testing.T, store *Store, query string, arguments ...any) {
	t.Helper()
	if _, err := store.db.Exec(query, arguments...); err != nil {
		t.Fatal(err)
	}
}
func encodedLegacy(t *testing.T, value any) string {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestLegacyRecoversCUEAndPreservesUnresolvedReferences(t *testing.T) {
	home := t.TempDir()
	file := filepath.Join(home, "Library", "Application Support", legacyAppID, "music.sqlite")
	audio := filepath.Join(home, "Music", "album.flac")
	cue := filepath.Join(home, "Music", "album.cue")
	other := filepath.Join(home, "Music", "unrelated.flac")
	roots := []string{"@tree:content://invented.provider/tree/owned", "@media", filepath.Join(home, "Music")}
	legacyFixture(t, file, func(t *testing.T, db *Store) {
		tracks := []struct {
			id, title string
			duration  int
			meta      map[string]any
		}{{"l:whole", "Whole invented album", 120000, map[string]any{}}, {"l:part1", "Invented first part", 60000, map[string]any{"cue": cue, "cueStart": 0, "cueEnd": 60000, "track": 1}}, {"l:part2", "Invented second part", 60000, map[string]any{"cue": cue, "cueStart": 60000, "track": 2}}, {"l:other", "Other whole", 180000, map[string]any{}}, {"p:owned:orphan", "Unavailable owned source", 10000, map[string]any{}}}
		for _, track := range tracks {
			oldExec(t, db, "INSERT INTO tracks VALUES(?,?,?,?,?,?,?)", track.id, track.title, "Invented performer", "Invented album", track.duration, 100, encodedLegacy(t, track.meta))
		}
		oldExec(t, db, "INSERT INTO files VALUES(?,?,?,?)", "l:whole", audio, filepath.Join(home, "covers", "owned-image"), "[00:01]Self-authored lyric")
		oldExec(t, db, "INSERT INTO files VALUES(?,?,NULL,'')", "l:other", other)
		sheets := map[string]any{audio: map[string]any{"name": "album.flac", "cues": []string{cue}}}
		oldExec(t, db, "INSERT INTO records VALUES('cueSheets','@tree:invented',?)", encodedLegacy(t, sheets))
		oldExec(t, db, "INSERT INTO records VALUES('app','settings',?)", encodedLegacy(t, map[string]any{"roots": roots, "language": "zh"}))
		queue := []string{"l:part1", "p:owned:orphan", "l:part1", "l:queue-missing"}
		oldExec(t, db, "INSERT INTO records VALUES('app','playback',?)", encodedLegacy(t, map[string]any{"queue": queue, "index": 1, "position": 3200, "volume": 0, "mode": 2}))
		oldExec(t, db, "INSERT INTO history VALUES('l:part2',300,7),('l:history-missing',200,3)")
		operations := []map[string]any{{"type": "like", "song": map[string]any{"key": "l:part2"}}, {"type": "like", "song": map[string]any{"key": "p:owned:orphan"}}, {"type": "create", "list": "owned-list", "name": "Invented list"}, {"type": "add", "list": "owned-list", "item": "first", "song": map[string]any{"key": "l:part2"}}, {"type": "add", "list": "owned-list", "item": "second", "song": map[string]any{"key": "l:list-missing", "title": "Invented missing recording", "artist": "Owner", "duration": 2000}}}
		for index, operation := range operations {
			oldExec(t, db, "INSERT INTO sync_ops VALUES(?,?,?,?)", index, "device", index, encodedLegacy(t, operation))
		}
	})
	before, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	data, err := ReadLegacy(t.Context(), file)
	if err != nil {
		t.Fatal(err)
	}
	lookup := map[string]library.Track{}
	for _, track := range data.Tracks {
		lookup[track.ID] = track
	}
	for _, id := range []string{"l:part1", "l:part2"} {
		part := lookup[id]
		if part.Path != audio || part.CueSheet != cue || part.DurationMS != 60000 || part.Cover == "" || part.Lyrics == "" {
			t.Fatalf("CUE recovery lost fields: %+v", part)
		}
	}
	if lookup["l:part1"].CueStartMS != 0 || lookup["l:part1"].CueEndMS != 60000 || lookup["l:part2"].CueStartMS != 60000 || lookup["l:part2"].CueEndMS != 120000 {
		t.Fatal("CUE boundaries changed")
	}
	if !data.Session.Likes["l:part2"] || !data.Session.Likes["p:owned:orphan"] || data.Session.Plays["l:history-missing"] != 3 {
		t.Fatal("likes or history were discarded")
	}
	if !slices.Equal(data.Session.Queue, []string{"l:part1", "p:owned:orphan", "l:part1", "l:queue-missing"}) {
		t.Fatal("queue entries/order/duplicates lost")
	}
	if len(data.Session.Lists) != 1 || !slices.Equal(data.Session.Lists[0].Tracks, []string{"l:part2", "l:list-missing"}) {
		t.Fatal("unresolved playlist entry was discarded")
	}
	for _, id := range []string{"p:owned:orphan", "l:queue-missing", "l:history-missing", "l:list-missing"} {
		if !LegacyTrackNeedsRelink(lookup[id]) {
			t.Fatal("unavailable recording was not retained as a safe placeholder", id)
		}
	}
	if lookup["l:list-missing"].Title != "Invented missing recording" {
		t.Fatal("sync metadata not retained")
	}
	if len(data.Session.Folders) != len(roots) {
		t.Fatal("legacy directory roots were dropped")
	}
	for index, folder := range data.Session.Folders {
		if index < 2 && (!LegacyAuthorizationRequired(folder) || LegacyOriginalRoot(folder) != roots[index]) {
			t.Fatal("old scoped access root not preserved", folder)
		}
	}
	after, err := os.ReadFile(file)
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("read-only migration changed its source", err)
	}
}

func TestLegacyAmbiguousCUENeverGuessesAnotherAudioFile(t *testing.T) {
	root := t.TempDir()
	file := filepath.Join(root, "music.sqlite")
	cue := filepath.Join(root, "album.cue")
	legacyFixture(t, file, func(t *testing.T, db *Store) {
		for _, id := range []string{"one", "two"} {
			oldExec(t, db, "INSERT INTO tracks VALUES(?,?, 'Owner','Same album',120000,1,'{}')", "l:"+id, id)
			oldExec(t, db, "INSERT INTO files VALUES(?,?,NULL,'')", "l:"+id, filepath.Join(root, id+".flac"))
		}
		oldExec(t, db, "INSERT INTO tracks VALUES('l:part','Invented part','Owner','Same album',60000,1,?)", encodedLegacy(t, map[string]any{"cue": cue, "cueStart": 60000}))
	})
	data, err := ReadLegacy(t.Context(), file)
	if err != nil {
		t.Fatal(err)
	}
	for _, track := range data.Tracks {
		if track.ID == "l:part" && !LegacyTrackNeedsRelink(track) {
			t.Fatal("ambiguous CUE was attached to an arbitrary file")
		}
	}
}

func TestExplicitLegacyBootstrapRetriesAfterAnEmptyCheckpoint(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	old := filepath.Join(home, "Library", "Containers", legacyAppID, "Data", "Library", "Application Support", legacyAppID, "music.sqlite")
	store, data, err := Bootstrap(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Save(t.Context(), Change{Session: &data.Session}); err != nil {
		t.Fatal(err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	legacyFixture(t, old, func(t *testing.T, db *Store) {
		oldExec(t, db, "INSERT INTO tracks VALUES('l:owned','Invented title','Owner','Test album',1000,1,'{}')")
		oldExec(t, db, "INSERT INTO files VALUES('l:owned',?,NULL,'')", filepath.Join(home, "Music", "invented.wav"))
	})
	paths := LegacyLocations(LegacyLocationOptions{Platform: "darwin", Home: home, DataDir: dir})
	store, data, err = BootstrapWithLegacy(t.Context(), dir, paths)
	if err != nil {
		t.Fatal(err)
	}
	if len(data.Tracks) != 1 || data.Tracks[0].ID != "l:owned" {
		t.Fatal("empty checkpoint blocked explicit migration")
	}
	var marker string
	if err := store.db.QueryRow("SELECT id FROM state WHERE id=?", legacyMigrationState).Scan(&marker); err != nil {
		t.Fatal("migration marker missing", err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	store, data, err = BootstrapWithLegacy(t.Context(), dir, []string{filepath.Dir(old)})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if len(data.Tracks) != 1 {
		t.Fatal("migration repeated or lost tracks")
	}
}

func TestLegacyPrivatePathRebasingIsPureAndOwnAppOnly(t *testing.T) {
	oldHome := "/var/mobile/Containers/Data/Application/11111111-1111-1111-1111-111111111111"
	newHome := "/var/mobile/Containers/Data/Application/22222222-2222-2222-2222-222222222222"
	db := newHome + "/Library/Application Support/music.sqlite"
	if got := remapLegacyPrivatePath(oldHome+"/Documents/owned.wav", db); got != filepath.FromSlash(newHome+"/Documents/owned.wav") {
		t.Fatal("iOS private path was not rebased", got)
	}
	external := "/private/var/mobile/Library/Mobile Documents/owned.wav"
	if got := remapLegacyPrivatePath(external, db); got != external {
		t.Fatal("external authorization path was rewritten")
	}
	oldAndroid := "/data/data/" + legacyAppID + "/no_backup/music_tree/owned.wav"
	newDB := "/data/user/10/" + legacyAppID + "/files/music.sqlite"
	if got := remapLegacyPrivatePath(oldAndroid, newDB); got != filepath.FromSlash("/data/user/10/"+legacyAppID+"/no_backup/music_tree/owned.wav") {
		t.Fatal("Android same-app private path was not rebased", got)
	}
	foreign := "/data/data/different.app/files/foreign.wav"
	if got := remapLegacyPrivatePath(foreign, newDB); got != foreign {
		t.Fatal("cross-app path was rewritten")
	}
}

func TestBootstrapRejectsCrossAppCandidatesBeforeCreatingData(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	_, _, err := BootstrapWithLegacy(t.Context(), dir, []string{filepath.Join(home, "Library", "Application Support", "other.app", "music.sqlite")})
	if !errors.Is(err, ErrLegacyLocation) {
		t.Fatal("cross-app candidate accepted", err)
	}
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("invalid candidate triggered filesystem mutation", err)
	}
}
