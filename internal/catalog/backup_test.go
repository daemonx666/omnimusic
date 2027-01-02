package catalog

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"io"
	"io/fs"
	"reflect"
	"strings"
	"testing"

	"github.com/daemonx666/omnimusic/internal/library"
)

func backupFixture() Library {
	state := DefaultSession()
	state.Lists = []Playlist{{ID: "travel-id", Name: "自造旅行歌单", Tracks: []string{"l:a", "l:b", "l:a"}}}
	state.Likes = map[string]bool{"l:b": true}
	state.History = []string{"l:b", "l:a"}
	state.Plays = map[string]int{"l:a": 7, "l:b": 2}
	state.Queue = []string{"l:a", "l:b", "l:a"}
	state.Index = 2
	state.PositionMS = 400
	state.Rate = 1.25
	state.Volume = .4
	state.Mode = "shuffle"
	state.Language = "zh"
	state.Appearance = "dark"
	state.Folders = []Folder{{Name: "private", Path: "/PRIVATE/source", Token: "SECRET-TOKEN"}}
	state.AutoLyrics, state.AutoCovers = true, true
	return Library{Session: state, Tracks: []library.Track{
		{ID: "l:a", Path: "/PRIVATE/a.mp3", Title: "自造纸船", Artist: "测试作者", Album: "自造旅程", DurationMS: 180000, Cover: "/PRIVATE/cover.jpg", Lyrics: "PRIVATE-EMBEDDED-LYRICS", CueSheet: "/PRIVATE/album.cue"},
		{ID: "l:b", Path: "/PRIVATE/b.mp3", Title: "自造晨星", Artist: "测试作者", Album: "自造旅程", DurationMS: 120000},
	}, Bindings: map[string]Binding{"l:a": {Cover: "/PRIVATE/bound-cover.jpg", CoverSource: "SECRET-COVER-SOURCE", Lyrics: "[00:01.00]自造备份歌词\n[00:01.00]自造备份译文", LyricSource: "SECRET-LYRIC-SOURCE", OffsetMS: -300}}}
}
func packBackup(t *testing.T, doc backupDocument) []byte {
	t.Helper()
	data, err := json.Marshal(doc, json.FormatNilSliceAsNull(true))
	if err != nil {
		t.Fatal(err)
	}
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	entry, err := writer.Create("backup.json")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = entry.Write(data); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}
func fixtureDocument(t *testing.T) backupDocument {
	t.Helper()
	data, err := Backup(backupFixture())
	if err != nil {
		t.Fatal(err)
	}
	doc, err := readBackup(data)
	if err != nil {
		t.Fatal(err)
	}
	return doc
}
func currentFixture() Library {
	current := backupFixture()
	current.Session = DefaultSession()
	current.Tracks = append(current.Tracks, library.Track{ID: "l:c", Path: "/LOCAL/current.mp3", Title: "当前自造歌曲"})
	current.Session.Lists = []Playlist{{ID: "current-list", Name: "本机歌单", Tracks: []string{"l:c"}}}
	current.Session.Likes = map[string]bool{"l:c": true}
	current.Session.History = []string{"l:c"}
	current.Session.Plays = map[string]int{"l:c": 3}
	current.Session.Folders = []Folder{{Name: "local", Path: "/LOCAL/source", Token: "CURRENT-TOKEN"}}
	current.Session.AutoLyrics, current.Session.AutoCovers = true, false
	current.Session.Language, current.Session.Appearance = "en", "light"
	current.Bindings = map[string]Binding{
		"l:a": {Cover: "/LOCAL/a.jpg", CoverSource: "local", Lyrics: "当前自造旧歌词", LyricSource: "manual", OffsetMS: 100},
		"l:c": {Cover: "/LOCAL/c.png", Lyrics: "保留的本机歌词", OffsetMS: 200},
	}
	return current
}

func TestBackupPortableV1Document(t *testing.T) {
	encoded, err := Backup(backupFixture())
	if err != nil {
		t.Fatal(err)
	}
	archive, err := zip.NewReader(bytes.NewReader(encoded), int64(len(encoded)))
	if err != nil {
		t.Fatal(err)
	}
	if len(archive.File) != 1 || archive.File[0].Name != "backup.json" {
		t.Fatal("unexpected backup members")
	}
	reader, err := archive.File[0].Open()
	if err != nil {
		t.Fatal(err)
	}
	raw, err := io.ReadAll(reader)
	reader.Close()
	if err != nil {
		t.Fatal(err)
	}
	for _, private := range []string{"PRIVATE", "SECRET", "TOKEN", "autoLyrics", "autoCovers", "folders", "path", "cover", "CueSheet", "network", "connections"} {
		if strings.Contains(string(raw), private) {
			t.Fatalf("private field escaped: %s", private)
		}
	}
	var doc map[string]jsontext.Value
	if err = json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	for _, required := range []string{"format", "created", "tracks", "playlists", "likes", "history", "rules", "reduced", "presets", "aliases", "lyricBinding", "lyricTiming", "gain", "settings"} {
		if _, ok := doc[required]; !ok {
			t.Fatalf("missing Flutter v1 field %s", required)
		}
	}
	var format string
	if json.Unmarshal(doc["format"], &format) != nil || format != BackupFormat {
		t.Fatal("wrong version")
	}
	if _, ok := doc["playback"]; !ok {
		t.Fatal("portable playback extension missing")
	}
}

func TestBackupRestoreReplacesPortableCollectionsAndKeepsLocalState(t *testing.T) {
	encoded, err := Backup(backupFixture())
	if err != nil {
		t.Fatal(err)
	}
	current := currentFixture()
	before := current.Session.Clone()
	beforeTracks := append([]library.Track{}, current.Tracks...)
	restored, err := RestoreBackup(encoded, current)
	if err != nil {
		t.Fatal(err)
	}
	if len(restored.Session.Lists) != 1 || restored.Session.Lists[0].ID != "travel-id" || !reflect.DeepEqual(restored.Session.Lists[0].Tracks, []string{"l:a", "l:b", "l:a"}) {
		t.Fatalf("wrong playlists %+v", restored.Session.Lists)
	}
	if !reflect.DeepEqual(restored.Session.Likes, map[string]bool{"l:b": true}) || !reflect.DeepEqual(restored.Session.History, []string{"l:b", "l:a"}) || restored.Session.Plays["l:a"] != 7 {
		t.Fatalf("wrong listening state %+v", restored.Session)
	}
	if !reflect.DeepEqual(restored.Tracks, current.Tracks) || !reflect.DeepEqual(restored.Session.Folders, current.Session.Folders) || restored.Session.AutoLyrics != current.Session.AutoLyrics || restored.Session.AutoCovers != current.Session.AutoCovers {
		t.Fatal("local-only state changed")
	}
	if restored.Bindings["l:a"].Lyrics != "[00:01.00]自造备份歌词\n[00:01.00]自造备份译文" || restored.Bindings["l:a"].OffsetMS != -300 || restored.Bindings["l:a"].Cover != "/LOCAL/a.jpg" || restored.Bindings["l:c"] != current.Bindings["l:c"] {
		t.Fatalf("wrong bindings %+v", restored.Bindings)
	}
	if restored.Session.Rate != 1.25 || restored.Session.Volume != .4 || restored.Session.Mode != "shuffle" || restored.Session.Index != 2 || restored.Session.PositionMS != 400 || restored.Session.Language != "zh" || restored.Session.Appearance != "dark" {
		t.Fatal("preferences not restored")
	}
	if !reflect.DeepEqual(current.Session, before) || !reflect.DeepEqual(current.Tracks, beforeTracks) {
		t.Fatal("input snapshot mutated")
	}
	restored.Session.Lists[0].Tracks[0] = "mutated"
	restored.Session.Folders[0].Path = "mutated"
	restored.Tracks[0].Path = "mutated"
	restored.Session.Likes["l:c"] = true
	restored.Session.Plays["l:c"] = 20
	restored.Bindings["l:c"] = Binding{}
	if !reflect.DeepEqual(current.Session, before) || !reflect.DeepEqual(current.Tracks, beforeTracks) || current.Bindings["l:c"].Lyrics == "" {
		t.Fatal("returned snapshot shares mutable input")
	}
}

func TestBackupRestoreSkipsUnavailableTracksAndPreservesDuplicateEntries(t *testing.T) {
	encoded, err := Backup(backupFixture())
	if err != nil {
		t.Fatal(err)
	}
	current := currentFixture()
	current.Tracks = current.Tracks[:1]
	restored, err := RestoreBackup(encoded, current)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(restored.Session.Lists[0].Tracks, []string{"l:a", "l:a"}) || len(restored.Session.Likes) != 0 || !reflect.DeepEqual(restored.Session.Queue, []string{"l:a", "l:a"}) || restored.Session.Index != 1 || restored.Session.PositionMS != 400 {
		t.Fatalf("unmapped track restored: %+v", restored.Session)
	}
	if len(restored.Tracks) != 1 {
		t.Fatal("backup introduced unavailable files")
	}
}

func TestBackupNoMatchesFailsWithoutMutation(t *testing.T) {
	encoded, err := Backup(backupFixture())
	if err != nil {
		t.Fatal(err)
	}
	current := currentFixture()
	current.Tracks = current.Tracks[2:]
	before := current.Session.Clone()
	if _, err = RestoreBackup(encoded, current); !errors.Is(err, ErrBackupNoMatches) {
		t.Fatalf("got %v", err)
	}
	if !reflect.DeepEqual(current.Session, before) {
		t.Fatal("failed restore mutated state")
	}
}

func TestBackupOriginalFlutterLyricsAndNoPlaybackExtension(t *testing.T) {
	doc := fixtureDocument(t)
	doc.Playback = nil
	var binding backupLyric
	if err := json.Unmarshal([]byte(`{"lines":[{"start":1000,"text":"自造原文","translation":"自造译文"},{"start":2000,"words":[{"text":"自造"},{"text":"逐字"}]}]}`), &binding); err != nil {
		t.Fatal(err)
	}
	doc.Lyrics["l:a"] = binding
	doc.Lyrics["l:b"] = backupLyric{LRC: "[00:03.00]另一自造原文", Translation: "[00:03.00]另一自造译文"}
	current := currentFixture()
	current.Session.Rate = 1.5
	current.Session.Queue = []string{"l:c"}
	restored, err := RestoreBackup(packBackup(t, doc), current)
	if err != nil {
		t.Fatal(err)
	}
	for _, text := range []string{"[00:01.000]自造原文", "[00:01.000]自造译文", "[00:02.000]自造逐字"} {
		if !strings.Contains(restored.Bindings["l:a"].Lyrics, text) {
			t.Fatalf("missing %q", text)
		}
	}
	if !strings.Contains(restored.Bindings["l:b"].Lyrics, "另一自造译文") || restored.Session.Rate != 1.5 || !reflect.DeepEqual(restored.Session.Queue, []string{"l:c"}) {
		t.Fatal("legacy translation or current playback was lost")
	}
}

func TestBackupSafeAliasResolvesOnlyToKnownTrack(t *testing.T) {
	doc := fixtureDocument(t)
	for i := range doc.Tracks {
		if doc.Tracks[i].Key == "l:a" {
			doc.Tracks[i].Key = "l:new"
		}
	}
	for i := range doc.Playlists {
		for j := range doc.Playlists[i].Entries {
			if doc.Playlists[i].Entries[j][1] == "l:a" {
				doc.Playlists[i].Entries[j][1] = "l:new"
			}
		}
	}
	for i := range doc.History {
		if doc.History[i].Track == "l:a" {
			doc.History[i].Track = "l:new"
		}
	}
	for i := range doc.Playback.Queue {
		if doc.Playback.Queue[i] == "l:a" {
			doc.Playback.Queue[i] = "l:new"
		}
	}
	doc.Lyrics["l:new"] = doc.Lyrics["l:a"]
	delete(doc.Lyrics, "l:a")
	doc.Timing["l:new"] = doc.Timing["l:a"]
	delete(doc.Timing, "l:a")
	doc.Aliases["l:new"] = backupAlias{Key: "l:a"}
	restored, err := RestoreBackup(packBackup(t, doc), currentFixture())
	if err != nil {
		t.Fatal(err)
	}
	if restored.Session.Lists[0].Tracks[0] != "l:a" || restored.Bindings["l:a"].OffsetMS != -300 {
		t.Fatal("validated alias not resolved")
	}
}

func TestBackupRejectsInvalidDocuments(t *testing.T) {
	cases := []struct {
		name   string
		change func(*backupDocument)
	}{
		{"future version", func(d *backupDocument) { d.Format = "omnimusic.backup.v9" }},
		{"missing playlists", func(d *backupDocument) { d.Playlists = nil }},
		{"unknown like", func(d *backupDocument) { d.Likes = []string{"l:unknown"} }},
		{"unknown playlist entry", func(d *backupDocument) { d.Playlists[0].Entries[0][1] = "l:unknown" }},
		{"duplicate playlist", func(d *backupDocument) { d.Playlists = append(d.Playlists, d.Playlists[0]) }},
		{"duplicate item", func(d *backupDocument) { d.Playlists[0].Entries[1][0] = d.Playlists[0].Entries[0][0] }},
		{"unsafe key", func(d *backupDocument) { d.Tracks[0].Key = "l:/private/path" }},
		{"invalid history", func(d *backupDocument) { d.History[0].Plays = 0 }},
		{"oversized lyric offset", func(d *backupDocument) { d.Timing["l:a"] = backupTiming{MS: 60001} }},
		{"unsafe lyric path", func(d *backupDocument) { d.Lyrics["l:a"] = backupLyric{LRC: "/private/lyrics.lrc"} }},
		{"source alias", func(d *backupDocument) { d.Aliases["l:new"] = backupAlias{Key: "p:source:1"} }},
		{"network settings", func(d *backupDocument) { d.Settings["autoLyrics"] = jsontext.Value("true") }},
		{"path settings", func(d *backupDocument) { d.Settings["backdrop"] = jsontext.Value(`{"file":"../../private"}`) }},
		{"setting type", func(d *backupDocument) { d.Settings["parallel"] = jsontext.Value(`"many"`) }},
		{"bad playback", func(d *backupDocument) { d.Playback.Rate = 20 }},
		{"bad queue", func(d *backupDocument) { d.Playback.Queue = []string{"l:unknown"} }},
	}
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			doc := fixtureDocument(t)
			tt.change(&doc)
			if _, err := RestoreBackup(packBackup(t, doc), currentFixture()); !errors.Is(err, ErrInvalidBackup) {
				t.Fatalf("got %v", err)
			}
		})
	}
}

type backupZIPEntry struct {
	name string
	body []byte
	mode fs.FileMode
}

func customBackupZIP(t *testing.T, entries ...backupZIPEntry) []byte {
	t.Helper()
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	for _, entry := range entries {
		header := &zip.FileHeader{Name: entry.name, Method: zip.Store}
		if entry.mode != 0 {
			header.SetMode(entry.mode)
		}
		file, err := writer.CreateHeader(header)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = file.Write(entry.body); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}
func TestBackupRejectsDangerousZIP(t *testing.T) {
	doc := fixtureDocument(t)
	raw, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name    string
		entries []backupZIPEntry
	}{
		{"traversal", []backupZIPEntry{{name: "backup.json", body: raw}, {name: "../secret", body: []byte("x")}}},
		{"absolute", []backupZIPEntry{{name: "/backup.json", body: raw}}},
		{"windows traversal", []backupZIPEntry{{name: `..\backup.json`, body: raw}}},
		{"duplicate", []backupZIPEntry{{name: "backup.json", body: raw}, {name: "backup.json", body: raw}}},
		{"symlink", []backupZIPEntry{{name: "backup.json", body: raw, mode: fs.ModeSymlink | 0600}}},
		{"unknown payload", []backupZIPEntry{{name: "backup.json", body: raw}, {name: "audio.mp3", body: []byte("invented fixture")}}},
		{"missing document", []backupZIPEntry{}},
		{"unverified picture", []backupZIPEntry{{name: "backup.json", body: raw}, {name: "backdrop/" + strings.Repeat("0", 64) + ".png", body: []byte("invented picture fixture")}}},
	}
	for _, tt := range cases {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := RestoreBackup(customBackupZIP(t, tt.entries...), currentFixture()); !errors.Is(err, ErrInvalidBackup) {
				t.Fatalf("got %v", err)
			}
		})
	}
	if _, err := RestoreBackup([]byte("not a ZIP"), currentFixture()); !errors.Is(err, ErrInvalidBackup) {
		t.Fatal("non-ZIP accepted")
	}
}

func TestBackupRejectsExcessiveExpansionAndCorruption(t *testing.T) {
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	file, err := writer.CreateRaw(&zip.FileHeader{Name: "backup.json", Method: zip.Store, CompressedSize64: 1, UncompressedSize64: maxBackupDocument + 1})
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.Write([]byte{0}); err != nil {
		t.Fatal(err)
	}
	if err = writer.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err = RestoreBackup(buffer.Bytes(), currentFixture()); !errors.Is(err, ErrInvalidBackup) {
		t.Fatal("excessive ZIP expansion accepted")
	}
	raw, err := json.Marshal(fixtureDocument(t))
	if err != nil {
		t.Fatal(err)
	}
	encoded := customBackupZIP(t, backupZIPEntry{name: "backup.json", body: raw})
	at := bytes.Index(encoded, raw)
	if at < 0 {
		t.Fatal("fixture body missing")
	}
	encoded[at+len(raw)/2] ^= 1
	if _, err = RestoreBackup(encoded, currentFixture()); !errors.Is(err, ErrInvalidBackup) {
		t.Fatal("corrupt CRC accepted")
	}
}

func TestBackupAcceptsButDoesNotRestoreVerifiedLegacyBackdrop(t *testing.T) {
	raw, err := json.Marshal(fixtureDocument(t))
	if err != nil {
		t.Fatal(err)
	}
	picture := []byte("invented legacy picture payload that is never interpreted")
	sum := sha256.Sum256(picture)
	name := "backdrop/" + hex.EncodeToString(sum[:]) + ".png"
	encoded := customBackupZIP(t, backupZIPEntry{name: "backup.json", body: raw}, backupZIPEntry{name: name, body: picture})
	current := currentFixture()
	restored, err := RestoreBackup(encoded, current)
	if err != nil {
		t.Fatal(err)
	}
	if restored.Bindings["l:a"].Cover != current.Bindings["l:a"].Cover {
		t.Fatal("backup path/image altered local cover")
	}
}

func TestBackupPreflightsCentralDirectoryCount(t *testing.T) {
	raw, err := json.Marshal(fixtureDocument(t))
	if err != nil {
		t.Fatal(err)
	}
	encoded := customBackupZIP(t, backupZIPEntry{name: "backup.json", body: raw})
	end := bytes.LastIndex(encoded, []byte{'P', 'K', 5, 6})
	if end < 0 {
		t.Fatal("missing footer")
	}
	binary.LittleEndian.PutUint16(encoded[end+8:end+10], 60000)
	binary.LittleEndian.PutUint16(encoded[end+10:end+12], 60000)
	if _, err := RestoreBackup(encoded, currentFixture()); !errors.Is(err, ErrInvalidBackup) {
		t.Fatal("large directory count accepted")
	}
}
