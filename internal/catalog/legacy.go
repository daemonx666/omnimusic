package catalog

import (
	"context"
	"database/sql"
	"encoding/json/v2"
	"fmt"
	"math"
	"slices"
	"strings"
)

// ReadLegacy reads one consistent snapshot. The schema owned by the former
// client stays untouched so a user can still launch the old client.
func ReadLegacy(ctx context.Context, path string) (Library, error) {
	dst := Library{Session: DefaultSession(), Bindings: make(map[string]Binding)}
	if err := validateExplicitLegacyFile(path); err != nil {
		return dst, err
	}
	db, err := connect(path, "mode=ro&_pragma=query_only(1)&_pragma=trusted_schema(0)&_pragma=busy_timeout(2500)")
	if err != nil {
		return dst, err
	}
	defer db.Close()
	tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return dst, err
	}
	defer tx.Rollback()
	var version int
	if err = tx.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return dst, err
	}
	if version < 1 || version > 2 {
		return dst, fmt.Errorf("unknown legacy version %d", version)
	}
	read := func(q string, accept func(*sql.Rows) error) error {
		rows, e := tx.QueryContext(ctx, q)
		if e != nil {
			return e
		}
		defer rows.Close()
		for rows.Next() {
			if e := accept(rows); e != nil {
				return e
			}
		}
		return rows.Err()
	}
	tracks, err := readLegacyTracks(ctx, tx, path)
	if err != nil {
		return dst, err
	}
	dst.Tracks = tracks
	known := make(map[string]bool, len(tracks))
	positions := make(map[string]int, len(tracks))
	for index, track := range tracks {
		known[track.ID] = true
		positions[track.ID] = index
	}
	ensure := func(song legacyReferenceSong) { ensureLegacyReference(&dst, known, positions, song) }
	s := &dst.Session
	plays := "plays"
	if version == 1 {
		plays = "1"
	}
	err = read("SELECT track,"+plays+" FROM history ORDER BY played DESC", func(rows *sql.Rows) error {
		var id string
		var n int
		if e := rows.Scan(&id, &n); e != nil {
			return e
		}
		if id != "" {
			ensure(legacyReferenceSong{Key: id})
			s.History = append(s.History, id)
			s.Plays[id] = max(1, n)
		}
		return nil
	})
	if err != nil {
		return dst, err
	}
	var playback struct {
		Queue                 []string
		Index, Position, Mode int
		Volume                *float64
		Rate                  float64
		QueueRecord           bool
	}
	var stored struct{ Queue []string }
	err = read("SELECT bucket,id,body FROM records WHERE bucket IN ('lyricTiming','lyricBinding','lyrics') OR (bucket='app' AND id IN ('playback','playbackQueue','settings')) ORDER BY CASE WHEN bucket='lyricBinding' THEN 1 ELSE 0 END", func(r *sql.Rows) error {
		var bucket, id string
		var raw []byte
		if e := r.Scan(&bucket, &id, &raw); e != nil {
			return e
		}
		if len(raw) > 4<<20 {
			return fmt.Errorf("previous %s record exceeds migration limits", bucket)
		}
		if bucket == "app" {
			switch id {
			case "playback":
				if err := json.Unmarshal(raw, &playback, json.MatchCaseInsensitiveNames(true)); err != nil {
					return fmt.Errorf("invalid previous playback state")
				}
			case "playbackQueue":
				if err := json.Unmarshal(raw, &stored, json.MatchCaseInsensitiveNames(true)); err != nil {
					return fmt.Errorf("invalid previous playback queue")
				}
			case "settings":
				var config struct {
					Roots    []string
					Language string
				}
				if err := json.Unmarshal(raw, &config, json.MatchCaseInsensitiveNames(true)); err != nil {
					return fmt.Errorf("invalid previous directory settings")
				}
				s.Language = config.Language
				for _, root := range config.Roots {
					if root != "" {
						s.Folders = append(s.Folders, restoreLegacyFolder(root, path))
					}
				}
			}
			return nil
		}
		if id == "" {
			return nil
		}
		ensure(legacyReferenceSong{Key: id})
		b := dst.Bindings[id]
		if bucket == "lyricTiming" {
			var v struct{ MS int }
			if json.Unmarshal(raw, &v, json.MatchCaseInsensitiveNames(true)) == nil {
				b.OffsetMS = min(60000, max(-60000, v.MS))
			}
		} else if text := decodeLyrics(raw); text != "" {
			// Embedded text wins over an old automatic match, never over a binding.
			if bucket == "lyrics" {
				for _, t := range dst.Tracks {
					if t.ID == id && t.Lyrics != "" {
						return nil
					}
				}
			}
			b.Lyrics = text
			b.LyricSource = "OmniMusic 1.0"
		}
		if b != (Binding{}) {
			dst.Bindings[id] = b
		}
		return nil
	})
	if err != nil {
		return dst, err
	}
	if playback.QueueRecord {
		playback.Queue = stored.Queue
	}
	s.Queue = playback.Queue
	for _, id := range s.Queue {
		if id != "" {
			ensure(legacyReferenceSong{Key: id})
		}
	}
	s.Index = playback.Index
	s.PositionMS = max(0, playback.Position)
	if playback.Volume != nil {
		s.Volume = math.Max(0, math.Min(1, *playback.Volume/100))
	}
	if playback.Rate > 0 {
		s.Rate = math.Max(.5, math.Min(2, playback.Rate))
	}
	modes := []string{"normal", "repeat", "one", "shuffle"}
	if playback.Mode >= 0 && playback.Mode < len(modes) {
		s.Mode = modes[playback.Mode]
	}
	mixes := make(map[string]*legacyMix)
	var order []string
	deleted := make(map[string]bool)
	err = read("SELECT payload FROM sync_ops ORDER BY clock,device,id", func(r *sql.Rows) error {
		var raw []byte
		if e := r.Scan(&raw); e != nil {
			return e
		}
		var op struct {
			Type, List, Name, Item, Before string
			Song                           legacyReferenceSong
		}
		if json.Unmarshal(raw, &op, json.MatchCaseInsensitiveNames(true)) != nil || deleted[op.List] {
			return nil
		}
		m := mixes[op.List]
		switch op.Type {
		case "like":
			if op.Song.Key != "" {
				ensure(op.Song)
				if known[op.Song.Key] {
					s.Likes[op.Song.Key] = true
				}
			}
		case "unlike":
			delete(s.Likes, op.Song.Key)
		case "create":
			if m == nil && op.List != "" {
				order = append(order, op.List)
				mixes[op.List] = &legacyMix{name: op.Name, keys: make(map[string]string)}
			}
		case "rename":
			if m != nil {
				m.name = op.Name
			}
		case "delete":
			deleted[op.List] = true
		case "add", "move", "remove":
			if m != nil {
				if _, ok := m.keys[op.Item]; ok {
					if i := slices.Index(m.items, op.Item); i >= 0 {
						m.items = slices.Delete(m.items, i, i+1)
					}
					delete(m.keys, op.Item)
				}
				if op.Type != "remove" && op.Song.Key != "" {
					ensure(op.Song)
					at := len(m.items)
					if op.Before != "" {
						if i := slices.Index(m.items, op.Before); i >= 0 {
							at = i
						}
					}
					m.items = slices.Insert(m.items, at, op.Item)
					m.keys[op.Item] = op.Song.Key
				}
			}
		}
		return nil
	})
	if err != nil {
		return dst, err
	}
	for _, id := range order {
		if deleted[id] {
			continue
		}
		m := mixes[id]
		list := Playlist{ID: id, Name: m.name}
		for _, item := range m.items {
			list.Tracks = append(list.Tracks, m.keys[item])
		}
		s.Lists = append(s.Lists, list)
	}
	rules, err := readLegacySmartRules(ctx, tx, path)
	if err != nil {
		return dst, err
	}
	dst.Session.Rules = rules
	return dst, tx.Commit()
}

type legacyMix struct {
	name  string
	items []string
	keys  map[string]string
}

func legacyLyrics(raw string) string {
	if body, ok := strings.CutPrefix(raw, "omnimusic:sylt:1\n"); ok {
		return decodeLyrics([]byte(body))
	}
	return raw
}

func decodeLyrics(raw []byte) string {
	var data struct {
		LRC   string
		Lines []struct {
			Start             int
			Text, Translation string
			Words             []struct{ Text string }
		}
	}
	if len(raw) > 4<<20 || json.Unmarshal(raw, &data, json.MatchCaseInsensitiveNames(true)) != nil {
		return ""
	}
	if data.LRC != "" {
		return data.LRC
	}
	var out strings.Builder
	for _, l := range data.Lines {
		if l.Text == "" {
			for _, word := range l.Words {
				l.Text += word.Text
			}
		}
		if l.Start < 0 || l.Text == "" {
			continue
		}
		for _, text := range []string{l.Text, l.Translation} {
			if text != "" {
				fmt.Fprintf(&out, "[%02d:%02d.%03d]%s\n", l.Start/60000, (l.Start/1000)%60, l.Start%1000, text)
			}
		}
	}
	return out.String()
}
