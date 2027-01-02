package catalog

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const inventedTreeToken = "content://com.android.externalstorage.documents/tree/primary%3AInventedMusic"

func treeDigest(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:])
}
func treeStamp(token, document string) string {
	return "42:1000:0:m3:0:invented-label|" + treeDigest(token) + ":" + treeDigest(document)
}
func treeFixture(t *testing.T, dir, definition string) *sql.DB {
	t.Helper()
	db, err := connect(filepath.Join(dir, "music.sqlite"), "mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(definition); err != nil {
		t.Fatal(err)
	}
	return db
}
func treeInsert(t *testing.T, db *sql.DB, root, track, stamp string) {
	t.Helper()
	if _, err := db.Exec("INSERT INTO files(root,track,stamp) VALUES(?,?,?)", root, track, stamp); err != nil {
		t.Fatal(err)
	}
}

func TestLegacyTreeDocumentsUsesExactPersistedDigestsAndRoot(t *testing.T) {
	dir := t.TempDir()
	db := treeFixture(t, dir, "CREATE TABLE files(root TEXT,track TEXT,stamp TEXT)")
	root := "@tree:" + inventedTreeToken
	document := "primary:InventedMusic/Original invented title.flac"
	treeInsert(t, db, root, "l:original-stable-key", treeStamp(inventedTreeToken, document))
	treeInsert(t, db, root, "l:original-stable-key", treeStamp(inventedTreeToken, document))
	otherToken := "content://com.android.externalstorage.documents/tree/primary%3AOtherOwnedFolder"
	treeInsert(t, db, "@tree:"+otherToken, "l:other-root", treeStamp(inventedTreeToken, "primary:OtherOwnedFolder/song.flac"))
	treeInsert(t, db, root, "l:wrong-tree-digest", treeStamp(otherToken, "primary:InventedMusic/wrong.flac"))
	treeInsert(t, db, root, "l:no-document", "42:1000:m3")
	before, err := os.ReadFile(filepath.Join(dir, "music.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := LegacyTreeDocuments(t.Context(), dir, inventedTreeToken)
	if err != nil {
		t.Fatal(err)
	}
	if len(found) != 1 || found[treeDigest(document)] != "l:original-stable-key" {
		t.Fatal("exact document association lost or guessed", found)
	}
	for key := range found {
		if !lowerSHA256(key) {
			t.Fatal("mapping key is not the exact document digest")
		}
	}
	after, err := os.ReadFile(filepath.Join(dir, "music.sqlite"))
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("read-only mapping changed the source database", err)
	}
}

func TestLegacyTreeDocumentsRejectsAmbiguityAndInvalidHashes(t *testing.T) {
	dir := t.TempDir()
	db := treeFixture(t, dir, "CREATE TABLE files(root,track,stamp)")
	root := "@tree:" + inventedTreeToken
	ambiguous := "primary:InventedMusic/ambiguous.wav"
	treeInsert(t, db, root, "l:first", treeStamp(inventedTreeToken, ambiguous))
	treeInsert(t, db, root, "l:second", treeStamp(inventedTreeToken, ambiguous))
	treeInsert(t, db, root, "l:first", treeStamp(inventedTreeToken, ambiguous))
	invalidTrack := "primary:InventedMusic/invalid-track.wav"
	treeInsert(t, db, root, "l:valid", treeStamp(inventedTreeToken, invalidTrack))
	treeInsert(t, db, root, "not-a-track-id", treeStamp(inventedTreeToken, invalidTrack))
	upper := strings.ToUpper(treeDigest("primary:InventedMusic/upper.wav"))
	treeInsert(t, db, root, "l:upper", "metadata|"+treeDigest(inventedTreeToken)+":"+upper)
	treeInsert(t, db, root, "l:extra-suffix", treeStamp(inventedTreeToken, "primary:InventedMusic/extra.wav")+":untrusted")
	found, err := LegacyTreeDocuments(t.Context(), dir, inventedTreeToken)
	if err != nil {
		t.Fatal(err)
	}
	if len(found) != 0 {
		t.Fatal("ambiguous or malformed document mapping was guessed", found)
	}
}

func TestLegacyTreeDocumentsMissingDatabaseOrStampIsSafe(t *testing.T) {
	empty := t.TempDir()
	if found, err := LegacyTreeDocuments(t.Context(), empty, inventedTreeToken); err != nil || len(found) != 0 {
		t.Fatal("missing database should yield no associations", found, err)
	}
	noStamp := t.TempDir()
	treeFixture(t, noStamp, "CREATE TABLE files(root,track)")
	if found, err := LegacyTreeDocuments(t.Context(), noStamp, inventedTreeToken); err != nil || len(found) != 0 {
		t.Fatal("old schema without stamp should be safe", found, err)
	}
	noFiles := t.TempDir()
	treeFixture(t, noFiles, "CREATE TABLE unrelated(id)")
	if found, err := LegacyTreeDocuments(t.Context(), noFiles, inventedTreeToken); err != nil || len(found) != 0 {
		t.Fatal("missing files table should be safe", found, err)
	}
	for _, dir := range []string{empty, noStamp, noFiles} {
		entries, err := os.ReadDir(dir)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), "omnimusic-ng") {
				t.Fatal("association lookup created a new application catalog")
			}
		}
	}
}

func TestLegacyTreeDocumentsRejectsLinksAndNonSystemTokens(t *testing.T) {
	for _, token := range []string{"@tree:" + inventedTreeToken, "content://invented.provider/tree/primary%3AMusic", "https://com.android.externalstorage.documents/tree/primary%3AMusic", inventedTreeToken + "?token=secret", inventedTreeToken + "/document/primary%3ASong", "content://com.android.externalstorage.documents/tree/no-volume"} {
		if _, err := LegacyTreeDocuments(t.Context(), t.TempDir(), token); !errors.Is(err, ErrLegacyLocation) {
			t.Fatal("invalid system tree token accepted", token, err)
		}
	}
	dir := t.TempDir()
	outside := t.TempDir()
	treeFixture(t, outside, "CREATE TABLE files(root,track,stamp)")
	if err := os.Symlink(filepath.Join(outside, "music.sqlite"), filepath.Join(dir, "music.sqlite")); err == nil {
		if _, err := LegacyTreeDocuments(t.Context(), dir, inventedTreeToken); !errors.Is(err, ErrLegacyLocation) {
			t.Fatal("database symlink was followed", err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := LegacyTreeDocuments(ctx, t.TempDir(), inventedTreeToken); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation not honored", err)
	}
}

func TestLegacyTreeDocumentsReturnsNoPartialMappingPastRowLimit(t *testing.T) {
	dir := t.TempDir()
	db := treeFixture(t, dir, "CREATE TABLE files(root,track,stamp)")
	_, err := db.Exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?) INSERT INTO files SELECT ?,?,? FROM n", maxLegacyTreeRows+1, "@tree:"+inventedTreeToken, "l:owned", treeStamp(inventedTreeToken, "primary:InventedMusic/owned.wav"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := LegacyTreeDocuments(t.Context(), dir, inventedTreeToken)
	if !errors.Is(err, ErrLegacyTreeLimit) || len(found) != 0 {
		t.Fatal("truncated associations must not hide possible later ambiguities", found, err)
	}
}
