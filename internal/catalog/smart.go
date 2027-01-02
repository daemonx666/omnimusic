package catalog

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/daemonx666/omnimusic/internal/library"
)

// SmartRule is stored in the existing JSON session. Folder is a device-local
// restriction; portable backups export such rules as fixed membership snapshots.
type SmartRule struct {
	ID     string         `json:"id"`
	Name   string         `json:"name"`
	Filter library.Filter `json:"filter"`
}

func validateSmartRules(rules []SmartRule) error {
	if len(rules) > 1000 {
		return errors.New("too many smart playlists")
	}
	seen := map[string]bool{}
	for _, rule := range rules {
		if !portableListID(rule.ID) || seen[rule.ID] || strings.TrimSpace(rule.Name) == "" || !validBackupLabel(rule.Name, 1024) {
			return errors.New("invalid smart playlist identity")
		}
		seen[rule.ID] = true
		filter := rule.Filter
		for _, text := range []string{filter.Artist, filter.Album, filter.Genre} {
			if !validBackupLabel(text, 1024) {
				return errors.New("invalid smart playlist text")
			}
		}
		if !validBackupLabel(filter.Folder, 32768) || filter.Days < 0 || filter.Days > 9999 || filter.MinPlays < 0 || filter.MinPlays > 1<<30 {
			return errors.New("invalid smart playlist filter")
		}
		validYear := func(value int) bool { return value == 0 || value >= 1000 && value <= 9999 }
		if !validYear(filter.MinYear) || !validYear(filter.MaxYear) || filter.MinYear > 0 && filter.MaxYear > 0 && filter.MinYear > filter.MaxYear {
			return errors.New("invalid smart playlist year range")
		}
	}
	return nil
}

type oldSmartRule struct {
	Name, Artist, Album, Genre, Folder string
	Liked                              *bool
	LikedOnly                          *bool
	Days, MinPlays                     int
	YearFrom, YearTo, MinYear, MaxYear *int
}

func decodeSmartRule(id string, raw []byte) (SmartRule, error) {
	rule := SmartRule{ID: id}
	if len(raw) > 64<<10 {
		return rule, errors.New("smart playlist exceeds size limit")
	}
	var fields map[string]jsontext.Value
	if err := json.Unmarshal(raw, &fields); err != nil || fields == nil {
		return rule, errors.New("invalid smart playlist")
	}
	for name := range fields {
		switch strings.ToLower(name) {
		case "name", "artist", "album", "genre", "folder", "liked", "likedonly", "days", "minplays", "yearfrom", "yearto", "minyear", "maxyear":
		default:
			return rule, errors.New("unsupported smart playlist restriction")
		}
	}
	var old oldSmartRule
	if err := json.Unmarshal(raw, &old, json.MatchCaseInsensitiveNames(true)); err != nil {
		return rule, errors.New("invalid smart playlist fields")
	}
	year := func(old, current *int) (int, error) {
		if old != nil && current != nil && *old != *current {
			return 0, errors.New("conflicting smart playlist year restrictions")
		}
		if current != nil {
			return *current, nil
		}
		if old != nil {
			return *old, nil
		}
		return 0, nil
	}
	minimum, err := year(old.YearFrom, old.MinYear)
	if err != nil {
		return rule, err
	}
	maximum, err := year(old.YearTo, old.MaxYear)
	if err != nil {
		return rule, err
	}
	liked := false
	if old.Liked != nil {
		liked = *old.Liked
	}
	if old.LikedOnly != nil {
		if old.Liked != nil && *old.Liked != *old.LikedOnly {
			return rule, errors.New("conflicting smart playlist favorite restrictions")
		}
		liked = *old.LikedOnly
	}
	rule.Name = old.Name
	rule.Filter = library.Filter{Artist: old.Artist, Album: old.Album, Genre: old.Genre, Folder: old.Folder, Days: old.Days, MinPlays: old.MinPlays, MinYear: minimum, MaxYear: maximum, LikedOnly: liked}
	if err := validateSmartRules([]SmartRule{rule}); err != nil {
		return rule, err
	}
	return rule, nil
}
func readLegacySmartRules(ctx context.Context, tx *sql.Tx, dbFile string) ([]SmartRule, error) {
	rows, err := tx.QueryContext(ctx, "SELECT id,body FROM records WHERE bucket='smart' ORDER BY rowid")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []SmartRule
	for rows.Next() {
		var id string
		var raw []byte
		if err := rows.Scan(&id, &raw); err != nil {
			return nil, err
		}
		rule, err := decodeSmartRule(id, raw)
		if err != nil {
			return nil, fmt.Errorf("read previous smart playlist: %w", err)
		}
		rule.Filter.Folder = remapLegacyPrivatePath(rule.Filter.Folder, dbFile)
		out = append(out, rule)
		if len(out) > 1000 {
			return nil, errors.New("too many previous smart playlists")
		}
	}
	if err := errors.Join(rows.Err(), validateSmartRules(out)); err != nil {
		return nil, err
	}
	return out, nil
}
func encodeSmartRule(rule SmartRule) (jsontext.Value, error) {
	// Dart SmartRule.parse understands this original flat field vocabulary.
	fields := map[string]any{"name": smartBackupName(rule.Name, "智能歌单"), "artist": rule.Filter.Artist, "liked": rule.Filter.LikedOnly, "days": rule.Filter.Days, "minPlays": rule.Filter.MinPlays}
	if rule.Filter.Genre != "" {
		fields["genre"] = rule.Filter.Genre
	}
	if rule.Filter.MinYear > 0 {
		fields["yearFrom"] = rule.Filter.MinYear
	}
	if rule.Filter.MaxYear > 0 {
		fields["yearTo"] = rule.Filter.MaxYear
	}
	return json.Marshal(fields)
}
func smartPortableText(text string) bool {
	if portableLabel(text) != text {
		return false
	}
	for _, part := range strings.Fields(text) {
		part = strings.Trim(part, "\"'()[]{}，,;")
		if len(part) > 1 && privateBackupPath(part) {
			return false
		}
	}
	return true
}
func smartBackupName(name, fallback string) string {
	if strings.TrimSpace(name) != "" && smartPortableText(name) {
		return name
	}
	return fallback
}

func smartRulePortable(rule SmartRule) bool {
	if rule.Filter.Folder != "" || rule.Filter.Album != "" {
		return false
	}
	for _, text := range []string{rule.Filter.Artist, rule.Filter.Genre} {
		if !smartPortableText(text) {
			return false
		}
	}
	return true
}
func appendBackupSmartRules(doc *backupDocument, data Library, known map[string]bool, created int64, items *int) error {
	if err := validateSmartRules(data.Session.Rules); err != nil {
		return ErrInvalidBackup
	}
	used := map[string]bool{}
	for _, list := range doc.Playlists {
		used[list.ID] = true
	}
	for _, rule := range data.Session.Rules {
		if smartRulePortable(rule) {
			raw, err := encodeSmartRule(rule)
			if err != nil {
				return err
			}
			doc.Rules[rule.ID] = raw
			continue
		}
		sum := sha256.Sum256([]byte(rule.ID))
		prefix := "smart-snapshot-" + hex.EncodeToString(sum[:8])
		id := prefix
		for number := 1; used[id]; number++ {
			id = prefix + "-" + strconv.Itoa(number)
		}
		used[id] = true
		snapshot := backupList{ID: id, Name: smartBackupName(rule.Name, "智能歌单快照"), Entries: [][2]string{}}
		for _, track := range rule.Filter.ApplyAt(data.Tracks, data.Session.Likes, data.Session.Plays, time.UnixMilli(created)) {
			if known[track.ID] {
				snapshot.Entries = append(snapshot.Entries, [2]string{"e" + strconv.Itoa(len(snapshot.Entries)), track.ID})
				*items += 1
				if *items > maxBackupItems {
					return ErrInvalidBackup
				}
			}
		}
		doc.Playlists = append(doc.Playlists, snapshot)
	}
	return nil
}
func backupSmartRules(doc *backupDocument) ([]SmartRule, error) {
	if len(doc.Rules) > 1000 {
		return nil, ErrInvalidBackup
	}
	out := make([]SmartRule, 0, len(doc.Rules))
	for _, id := range slices.Sorted(maps.Keys(doc.Rules)) {
		rule, err := decodeSmartRule(id, doc.Rules[id])
		if err != nil {
			return nil, ErrInvalidBackup
		}
		out = append(out, rule)
	}
	return out, nil
}
