package catalog

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/daemonx666/omnimusic/internal/library"
)

func TestLegacySnapshotAndRollback(t *testing.T) {
	dir := t.TempDir()
	old := filepath.Join(dir, "music.sqlite")
	db, err := connect(old, "mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	for _, q := range []string{
		"PRAGMA user_version=2",
		"CREATE TABLE tracks(key,title,artist,album,duration,added,meta)",
		"CREATE TABLE files(track,path,cover,lyrics)",
		"CREATE TABLE history(track,played,plays)",
		"CREATE TABLE records(bucket,id,body)",
		"CREATE TABLE sync_ops(clock,device,id,payload)",
		`INSERT INTO tracks VALUES('l:1','北岸','群山','晨钟',8000,300,'{"year":2026,"genres":["Jazz"]}')`,
		`INSERT INTO history VALUES('l:1',400,9)`,
		`INSERT INTO records VALUES('app','playback','{"queueRecord":true,"index":2,"position":6800,"volume":0,"mode":3}'),('app','playbackQueue','{"queue":["l:1","missing","l:1"]}'),('lyricBinding','l:1','{"lrc":"[00:01]第一行"}'),('lyricTiming','l:1','{"ms":130}')`,
		`INSERT INTO sync_ops VALUES(1,'a','1','{"type":"create","list":"daily","name":"test"}'),(2,'a','2','{"type":"add","list":"daily","item":"x","song":{"key":"l:1"}}'),(3,'a','3','{"type":"like","list":"","song":{"key":"l:1"}}')`,
	} {
		if _, err = db.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	if _, err = db.Exec("INSERT INTO files VALUES('l:1',?,NULL,'embedded')", filepath.Join(dir, "one.wav")); err != nil {
		t.Fatal(err)
	}
	if err = db.Close(); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(old)
	if err != nil {
		t.Fatal(err)
	}
	store, data, err := Bootstrap(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(data.Tracks) != 1 || data.Tracks[0].Genre != "Jazz" || data.Bindings["l:1"].OffsetMS != 130 || data.Bindings["l:1"].Lyrics != "[00:01]第一行" {
		t.Fatalf("missing metadata %#v", data)
	}
	s := data.Session
	if s.Plays["l:1"] != 9 || s.Volume != 0 || s.Mode != "shuffle" || !s.Likes["l:1"] || len(s.Lists) != 1 || !slices.Equal(s.Lists[0].Tracks, []string{"l:1"}) {
		t.Fatalf("session %#v", s)
	}
	q, index, pos := s.Resolve(func(id string) (library.Track, bool) { return data.Tracks[0], id == "l:1" })
	if len(q) != 2 || index != 1 || pos != 6800 {
		t.Fatalf("queue=%d index=%d position=%d", len(q), index, pos)
	}
	invalid := s.Clone()
	invalid.Mode = "repeat"
	if err = store.Save(t.Context(), Change{Session: &invalid, Tracks: []library.Track{{ID: "", Title: "invalid"}}}); err == nil {
		t.Fatal("saved invalid track")
	}
	if err = store.Close(); err != nil {
		t.Fatal(err)
	}
	store, second, err := Bootstrap(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if second.Session.Mode != "shuffle" || len(second.Tracks) != 1 || second.Bindings["l:1"].Lyrics == "" {
		t.Fatal("incomplete transaction or lost checkpoint")
	}
	after, err := os.ReadFile(old)
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("legacy library changed")
	}
}
