// Package catalog owns the NSGo library. The original Flutter database is
// opened read-only and never reused for writes, even after a partial import.
package catalog

import (
	"context"
	"database/sql"
	"encoding/json/v2"
	"errors"
	"fmt"
	"maps"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/daemonx666/omnimusic/internal/library"
	_ "github.com/ncruces/go-sqlite3/driver"
)

type Playlist struct {
	ID, Name string
	Tracks   []string
}

type Folder struct {
	Name, Path, Token string
}

type Session struct {
	Queue                  []string
	Index, PositionMS      int
	Rate, Volume           float64
	Mode                   string
	Likes                  map[string]bool
	History                []string
	Plays                  map[string]int
	Lists                  []Playlist
	Rules                  []SmartRule
	Folders                []Folder
	AutoLyrics, AutoCovers bool
	Appearance, Language   string
}

func DefaultSession() Session {
	return Session{Volume: .85, Rate: 1, Mode: "normal", Likes: make(map[string]bool), Plays: make(map[string]int)}
}

// Clone detaches the engine's mutable state before it crosses to the writer.
func (s Session) Clone() Session {
	s.Queue = slices.Clone(s.Queue)
	s.Likes = maps.Clone(s.Likes)
	s.Plays = maps.Clone(s.Plays)
	s.History = slices.Clone(s.History)
	s.Folders = slices.Clone(s.Folders)
	s.Lists = slices.Clone(s.Lists)
	s.Rules = slices.Clone(s.Rules)
	for i := range s.Lists {
		s.Lists[i].Tracks = slices.Clone(s.Lists[i].Tracks)
	}
	return s
}

type Binding struct {
	Cover, Lyrics, CoverSource, LyricSource string
	OffsetMS                                int
}

func (b Binding) Apply(t library.Track) library.Track {
	if b.Cover != "" {
		t.Cover = b.Cover
	}
	if b.Lyrics != "" {
		t.Lyrics = b.Lyrics
	}
	return t
}

type Library struct {
	Session  Session
	Tracks   []library.Track
	Bindings map[string]Binding
}

// Resolve retains duplicate queue entries and only restores position when
// the selected recording still exists.
func (s Session) Resolve(lookup func(string) (library.Track, bool)) ([]library.Track, int, int) {
	queue := make([]library.Track, 0, len(s.Queue))
	index, position := -1, 0
	for i, id := range s.Queue {
		tr, ok := lookup(id)
		if !ok {
			continue
		}
		if index < 0 && i >= s.Index {
			index = len(queue)
			if i == s.Index {
				position = max(0, s.PositionMS)
			}
		}
		queue = append(queue, tr)
	}
	if index < 0 {
		index = max(0, len(queue)-1)
	}
	return queue, index, position
}

type Store struct{ db *sql.DB }

func connect(path, options string) (*sql.DB, error) {
	escaped := (&url.URL{Path: filepath.ToSlash(path)}).EscapedPath()
	db, err := sql.Open("sqlite3", "file:"+escaped+"?"+options)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

func Open(ctx context.Context, dir string) (*Store, error) {
	if dir == "" || !filepath.IsAbs(dir) {
		return nil, errors.New("missing application data directory")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	db, err := connect(filepath.Join(dir, "omnimusic-ng.sqlite"), "_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(1)")
	if err != nil {
		return nil, err
	}
	var version int
	if err = db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil || version > 1 {
		db.Close()
		if err == nil {
			err = fmt.Errorf("unsupported library version %d", version)
		}
		return nil, err
	}
	if version == 0 {
		tx, e := db.BeginTx(ctx, nil)
		if e != nil {
			db.Close()
			return nil, e
		}
		for _, q := range []string{
			"CREATE TABLE IF NOT EXISTS tracks (id TEXT PRIMARY KEY, data TEXT NOT NULL)",
			"CREATE TABLE IF NOT EXISTS bindings (id TEXT PRIMARY KEY, data TEXT NOT NULL)",
			"CREATE TABLE IF NOT EXISTS state (id TEXT PRIMARY KEY, data TEXT NOT NULL)",
			"PRAGMA user_version=1",
		} {
			if _, e = tx.ExecContext(ctx, q); e != nil {
				_ = tx.Rollback()
				db.Close()
				return nil, e
			}
		}
		if e = tx.Commit(); e != nil {
			db.Close()
			return nil, e
		}
	}
	return &Store{db}, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) Load(ctx context.Context) (Library, error) {
	data := Library{Session: DefaultSession(), Bindings: make(map[string]Binding)}
	for _, table := range []string{"state", "tracks", "bindings"} {
		rows, err := s.db.QueryContext(ctx, "SELECT id,data FROM "+table+" ORDER BY rowid")
		if err != nil {
			return data, err
		}
		for rows.Next() {
			var id string
			var raw []byte
			if err = rows.Scan(&id, &raw); err != nil {
				break
			}
			switch table {
			case "state":
				if id == "session" {
					err = json.Unmarshal(raw, &data.Session)
				}
			case "tracks":
				var t library.Track
				err = json.Unmarshal(raw, &t)
				if err == nil && (t.ID != id || t.Path == "" || id == "") {
					err = errors.New("invalid local track")
				}
				data.Tracks = append(data.Tracks, t)
			case "bindings":
				var b Binding
				err = json.Unmarshal(raw, &b)
				data.Bindings[id] = b
			}
			if err != nil {
				break
			}
		}
		if err = errors.Join(err, rows.Err(), rows.Close()); err != nil {
			return data, err
		}
	}
	if data.Session.Likes == nil {
		data.Session.Likes = make(map[string]bool)
	}
	if data.Session.Plays == nil {
		data.Session.Plays = make(map[string]int)
	}
	if err := validateSmartRules(data.Session.Rules); err != nil {
		return data, err
	}
	return data, nil
}

// Change is an atomic write. A session-only checkpoint never rewrites
// the library's covers or lyrics.
type Change struct {
	Session  *Session
	Tracks   []library.Track
	Bindings map[string]Binding
}

func (s *Store) Save(ctx context.Context, ch Change) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	put := func(table, id string, v any) error {
		if strings.TrimSpace(id) == "" {
			return errors.New("missing record id")
		}
		b, e := json.Marshal(v)
		if e != nil {
			return e
		}
		_, e = tx.ExecContext(ctx, "INSERT INTO "+table+"(id,data) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", id, string(b))
		return e
	}
	if ch.Session != nil {
		if err := validateSmartRules(ch.Session.Rules); err != nil {
			return err
		}
		if err = put("state", "session", ch.Session); err != nil {
			return err
		}
	}
	for _, t := range ch.Tracks {
		if t.Path == "" || t.DurationMS < 0 || strings.TrimSpace(t.Title) == "" {
			return errors.New("invalid track")
		}
		if err = put("tracks", t.ID, t); err != nil {
			return err
		}
	}
	for id, b := range ch.Bindings {
		if b.OffsetMS < -60000 || b.OffsetMS > 60000 {
			return errors.New("invalid lyric offset")
		}
		if err = put("bindings", id, b); err != nil {
			return err
		}
	}
	return tx.Commit()
}
