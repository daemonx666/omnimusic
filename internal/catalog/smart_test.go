package catalog

import (
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/daemonx666/omnimusic/internal/library"
)

func TestSmartRulesPersistInSessionAndCloneIndependently(t *testing.T) {
	db, err := Open(t.Context(), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	session := DefaultSession()
	session.Rules = []SmartRule{{ID: "smart-owned", Name: "Invented smart playlist", Filter: library.Filter{Artist: "Owner", Album: "Owned album", Genre: "Jazz", Folder: "/PRIVATE/OWNED", Days: 14, MinPlays: 3, MinYear: 2020, MaxYear: 2026, LikedOnly: true}}}
	copy := session.Clone()
	copy.Rules[0].Name = "Changed copy"
	copy.Rules[0].Filter.Folder = "/OTHER"
	if session.Rules[0].Name != "Invented smart playlist" || session.Rules[0].Filter.Folder != "/PRIVATE/OWNED" {
		t.Fatal("session clone shares smart rules")
	}
	if err := db.Save(t.Context(), Change{Session: &session}); err != nil {
		t.Fatal(err)
	}
	loaded, err := db.Load(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(loaded.Session.Rules, session.Rules) {
		t.Fatal("JSON session lost smart rules", loaded.Session.Rules)
	}
	invalid := session.Clone()
	invalid.Rules[0].Filter.Days = -1
	if err := db.Save(t.Context(), Change{Session: &invalid}); err == nil {
		t.Fatal("invalid smart rule saved")
	}
	again, err := db.Load(t.Context())
	if err != nil || again.Session.Rules[0].Filter.Days != 14 {
		t.Fatal("invalid checkpoint changed persisted rules", err)
	}
}

func TestLegacySmartBucketPreservesEveryRestriction(t *testing.T) {
	file := filepath.Join(t.TempDir(), "music.sqlite")
	folder := "/INVENTED/OWNED/FOLDER"
	legacyFixture(t, file, func(t *testing.T, db *Store) {
		oldExec(t, db, "INSERT INTO records VALUES('smart','old-smart',?)", `{"name":"Invented old rule","artist":"Owner","genre":"Jazz","folder":"`+folder+`","liked":true,"days":30,"minPlays":5,"yearFrom":2010,"yearTo":2026}`)
	})
	data, err := ReadLegacy(t.Context(), file)
	if err != nil {
		t.Fatal(err)
	}
	if len(data.Session.Rules) != 1 {
		t.Fatal("smart bucket dropped")
	}
	rule := data.Session.Rules[0]
	want := library.Filter{Artist: "Owner", Genre: "Jazz", Folder: folder, LikedOnly: true, Days: 30, MinPlays: 5, MinYear: 2010, MaxYear: 2026}
	if rule.ID != "old-smart" || rule.Name != "Invented old rule" || rule.Filter != want {
		t.Fatalf("old restriction lost: %+v", rule)
	}
}

func TestBackupSmartRulesStayDartCompatibleAndFolderRulesBecomeSnapshots(t *testing.T) {
	data := backupFixture()
	data.Tracks[0].Path = "/PRIVATE/ONE/a.mp3"
	data.Tracks[1].Path = "/PRIVATE/TWO/b.mp3"
	data.Session.Rules = []SmartRule{
		{ID: "portable-smart", Name: "Owned favorites", Filter: library.Filter{Artist: "测试作者", Genre: "Jazz", LikedOnly: true, Days: 14, MinPlays: 2, MinYear: 2020, MaxYear: 2026}},
		{ID: "private-smart", Name: "Folder /PRIVATE/ONE", Filter: library.Filter{Folder: "/PRIVATE/ONE"}},
	}
	before := data.Session.Clone()
	encoded, err := Backup(data)
	if err != nil {
		t.Fatal(err)
	}
	doc, err := readBackup(encoded)
	if err != nil {
		t.Fatal(err)
	}
	if len(doc.Rules) != 1 || doc.Rules["portable-smart"] == nil {
		t.Fatal("portable rule missing or private rule leaked")
	}
	var old map[string]jsontext.Value
	if err := json.Unmarshal(doc.Rules["portable-smart"], &old); err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{"name", "artist", "genre", "liked", "days", "minPlays", "yearFrom", "yearTo"} {
		if _, ok := old[field]; !ok {
			t.Fatal("old Dart field missing", field)
		}
	}
	if _, ok := old["filter"]; ok {
		t.Fatal("export uses a Go-only nested filter")
	}
	snapshots := 0
	for _, list := range doc.Playlists {
		if strings.HasPrefix(list.ID, "smart-snapshot-") {
			snapshots++
			if len(list.Entries) != 1 || list.Entries[0][1] != "l:a" {
				t.Fatal("folder restriction expanded", list)
			}
		}
	}
	if snapshots != 1 {
		t.Fatal("folder rule snapshot missing")
	}
	raw, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "/PRIVATE/") || strings.Contains(string(raw), `"folder":`) {
		t.Fatal("backup disclosed a local folder", string(raw))
	}
	if !reflect.DeepEqual(data.Session, before) {
		t.Fatal("export modified local-only rules")
	}
	restored, err := RestoreBackup(encoded, currentFixture())
	if err != nil {
		t.Fatal(err)
	}
	if len(restored.Session.Rules) != 1 || restored.Session.Rules[0].ID != "portable-smart" || restored.Session.Rules[0].Filter != data.Session.Rules[0].Filter {
		t.Fatal("portable rule did not roundtrip", restored.Session.Rules)
	}
}

func TestRestoreOldFolderRuleRetainsItsExactLocalRestriction(t *testing.T) {
	doc := fixtureDocument(t)
	doc.Rules = map[string]jsontext.Value{"old-folder": jsontext.Value(`{"name":"Old owned folder","artist":"Owner","folder":"/PRIVATE/OLD-SCOPE","liked":true,"days":7,"minPlays":4}`)}
	restored, err := RestoreBackup(packBackup(t, doc), currentFixture())
	if err != nil {
		t.Fatal(err)
	}
	if len(restored.Session.Rules) != 1 {
		t.Fatal("old folder rule missing")
	}
	rule := restored.Session.Rules[0]
	if rule.Filter.Folder != "/PRIVATE/OLD-SCOPE" || !rule.Filter.LikedOnly || rule.Filter.Days != 7 || rule.Filter.MinPlays != 4 {
		t.Fatal("restoring a folder rule broadened its scope", rule)
	}
	if got := rule.Filter.Apply(restored.Tracks, restored.Session.Likes, restored.Session.Plays); len(got) != 0 {
		t.Fatal("unavailable source folder matched unrelated tracks")
	}
	exported, err := Backup(restored)
	if err != nil {
		t.Fatal(err)
	}
	safe, err := readBackup(exported)
	if err != nil {
		t.Fatal(err)
	}
	if len(safe.Rules) != 0 {
		t.Fatal("private folder rule exported dynamically")
	}
	for _, list := range safe.Playlists {
		if strings.HasPrefix(list.ID, "smart-snapshot-") && len(list.Entries) != 0 {
			t.Fatal("empty old folder rule expanded during export")
		}
	}
}

func TestAlbumSmartRestrictionExportsAsSnapshotForOlderDart(t *testing.T) {
	data := backupFixture()
	data.Tracks[0].Album = "Owned A"
	data.Tracks[1].Album = "Owned B"
	data.Session.Rules = []SmartRule{{ID: "album-rule", Name: "Owned album", Filter: library.Filter{Album: "Owned A"}}}
	encoded, err := Backup(data)
	if err != nil {
		t.Fatal(err)
	}
	doc, err := readBackup(encoded)
	if err != nil {
		t.Fatal(err)
	}
	if len(doc.Rules) != 0 {
		t.Fatal("old Dart would ignore a dynamic album restriction")
	}
	for _, list := range doc.Playlists {
		if strings.HasPrefix(list.ID, "smart-snapshot-") && (len(list.Entries) != 1 || list.Entries[0][1] != "l:a") {
			t.Fatal("album snapshot broadened")
		}
	}
}

func TestBackupRejectsUnknownOrConflictingSmartRestrictions(t *testing.T) {
	for _, raw := range []string{`{"name":"Unknown scope","futureRestriction":"owned-only"}`, `{"name":"Bad days","days":-1}`, `{"name":"Bad years","yearFrom":2026,"yearTo":2020}`, `{"name":"Conflict","yearFrom":2020,"minYear":2021}`, `{"name":"Conflict","liked":true,"likedOnly":false}`} {
		doc := fixtureDocument(t)
		doc.Rules = map[string]jsontext.Value{"bad-rule": jsontext.Value(raw)}
		if _, err := RestoreBackup(packBackup(t, doc), currentFixture()); !errors.Is(err, ErrInvalidBackup) {
			t.Fatal("unsafe smart rule accepted", raw, err)
		}
	}
}
