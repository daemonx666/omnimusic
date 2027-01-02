package catalog

import (
	"cmp"
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/daemonx666/omnimusic/internal/library"
)

type legacyTrackMeta struct {
	Genre, AlbumArtist, Format, Cue string
	Genres                          []string
	Year, Track, Disc               int
	CueStart, CueEnd                *int
}
type legacyTrackRow struct {
	track library.Track
	meta  legacyTrackMeta
}
type legacyReferenceSong struct {
	Key, Title, Artist, Album string
	Duration                  int
}

func validateExplicitLegacyFile(file string) error {
	if !filepath.IsAbs(file) {
		return ErrLegacyLocation
	}
	info, err := os.Lstat(file)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return ErrLegacyLocation
	}
	return nil
}
func legacyAbsolute(value string) bool {
	if value == "" || len(value) > 32768 || strings.ContainsAny(value, "\x00\r\n") {
		return false
	}
	if filepath.IsAbs(value) {
		return true
	}
	if len(value) >= 3 && ((value[0] >= 'A' && value[0] <= 'Z') || (value[0] >= 'a' && value[0] <= 'z')) && value[1] == ':' && (value[2] == '\\' || value[2] == '/') {
		return true
	}
	return strings.HasPrefix(value, `\\`) && len(value) > 3
}
func legacyDir(value string) string  { return path.Dir(strings.ReplaceAll(value, "\\", "/")) }
func legacyBase(value string) string { return path.Base(strings.ReplaceAll(value, "\\", "/")) }
func legacyPathEqual(a, b string) bool {
	a, b = strings.ReplaceAll(a, "\\", "/"), strings.ReplaceAll(b, "\\", "/")
	if len(a) > 1 && a[1] == ':' || len(b) > 1 && b[1] == ':' {
		return strings.EqualFold(a, b)
	}
	return a == b
}
func legacyUnavailable(id string) string {
	return legacyMissingPrefix + base64.RawURLEncoding.EncodeToString([]byte(id))
}

// These transformations only change paths stored in the imported database.
// Neither the original path nor its replacement is probed or opened here.
func remapLegacyPrivatePath(value, dbFile string) string {
	if !legacyAbsolute(value) {
		return value
	}
	currentHome, currentSuffix, currentIOS := legacyIOSContainer(dbFile)
	oldHome, oldSuffix, oldIOS := legacyIOSContainer(value)
	safeSuffix := func(value string) bool {
		for _, segment := range strings.Split(value, "/") {
			if segment == "." || segment == ".." {
				return false
			}
		}
		return true
	}
	if currentIOS && oldIOS && currentSuffix != "" && oldHome != currentHome && safeSuffix(oldSuffix) {
		first, _, _ := strings.Cut(strings.TrimPrefix(oldSuffix, "/"), "/")
		if first == "Documents" || first == "Library" || first == "tmp" {
			return filepath.FromSlash(currentHome + oldSuffix)
		}
	}
	currentAndroid, currentRest, currentOK := legacyAndroidContainer(dbFile)
	_, oldRest, oldOK := legacyAndroidContainer(value)
	if currentOK && oldOK && strings.HasPrefix(currentRest, "/files/") && safeSuffix(oldRest) {
		return filepath.FromSlash(currentAndroid + oldRest)
	}
	return value
}
func legacyIOSContainer(value string) (string, string, bool) {
	value = strings.ReplaceAll(value, "\\", "/")
	marker := "/Containers/Data/Application/"
	before, after, ok := strings.Cut(value, marker)
	if !ok {
		return "", "", false
	}
	id, rest, ok := strings.Cut(after, "/")
	if !ok || len(id) != 36 {
		return "", "", false
	}
	for _, character := range id {
		if !strings.ContainsRune("0123456789abcdefABCDEF-", character) {
			return "", "", false
		}
	}
	return before + marker + id, "/" + rest, true
}
func legacyAndroidContainer(value string) (string, string, bool) {
	value = strings.ReplaceAll(value, "\\", "/")
	if rest, ok := strings.CutPrefix(value, "/data/data/"+legacyAppID+"/"); ok {
		return "/data/data/" + legacyAppID, "/" + rest, true
	}
	if rest, ok := strings.CutPrefix(value, "/data/user/"); ok {
		user, rest, ok := strings.Cut(rest, "/")
		if !ok || user == "" {
			return "", "", false
		}
		for _, character := range user {
			if character < '0' || character > '9' {
				return "", "", false
			}
		}
		if rest, ok := strings.CutPrefix(rest, legacyAppID+"/"); ok {
			return "/data/user/" + user + "/" + legacyAppID, "/" + rest, true
		}
	}
	return "", "", false
}
func restoreLegacyFolder(root, dbFile string) Folder {
	mapped := remapLegacyPrivatePath(root, dbFile)
	folder := Folder{Name: legacyBase(root), Path: mapped}
	needs := !legacyAbsolute(root)
	if strings.HasPrefix(root, "@tree:") {
		folder.Name = "旧版授权音乐目录"
	} else if root == "@media" {
		folder.Name = "设备音乐库"
	}
	if !legacyAbsolute(root) {
		folder.Path = ""
	}
	if (runtime.GOOS == "darwin" || runtime.GOOS == "ios") && legacyAbsolute(mapped) {
		private := false
		if rel, err := filepath.Rel(filepath.Dir(dbFile), mapped); err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			private = true
		}
		if home, _, ok := legacyIOSContainer(dbFile); ok && strings.HasPrefix(strings.ReplaceAll(mapped, "\\", "/"), home+"/") {
			private = true
		}
		needs = !private
	}
	if needs {
		folder.Token = legacyAuthorizationPrefix + base64.RawURLEncoding.EncodeToString([]byte(root))
	}
	return folder
}
func validLegacyReference(id string) bool {
	if len(id) > 512 || strings.ContainsAny(id, "\x00\r\n") {
		return false
	}
	for _, prefix := range []string{"l:", "p:", "lan:"} {
		if strings.HasPrefix(id, prefix) && len(id) > len(prefix) {
			return true
		}
	}
	return false
}
func legacyPathKey(value string) string {
	value = strings.ReplaceAll(value, "\\", "/")
	if len(value) > 1 && value[1] == ':' || strings.HasPrefix(value, "//") {
		return strings.ToLower(value)
	}
	return value
}

func ensureLegacyReference(dst *Library, known map[string]bool, positions map[string]int, song legacyReferenceSong) {
	if song.Key == "" {
		return
	}
	if !known[song.Key] && !validLegacyReference(song.Key) {
		return
	}
	if !known[song.Key] {
		positions[song.Key] = len(dst.Tracks)
		known[song.Key] = true
		dst.Tracks = append(dst.Tracks, library.Track{ID: song.Key, Title: cmp.Or(strings.TrimSpace(song.Title), "待恢复的旧版曲目"), Artist: song.Artist, Album: song.Album, DurationMS: max(0, song.Duration), Path: legacyUnavailable(song.Key)})
	} else if at, ok := positions[song.Key]; ok && LegacyTrackNeedsRelink(dst.Tracks[at]) {
		track := &dst.Tracks[at]
		if song.Title != "" {
			track.Title = song.Title
		}
		if song.Artist != "" {
			track.Artist = song.Artist
		}
		if song.Album != "" {
			track.Album = song.Album
		}
		if track.DurationMS == 0 {
			track.DurationMS = max(0, song.Duration)
		}
	}
}

func readLegacyTracks(ctx context.Context, tx *sql.Tx, dbFile string) ([]library.Track, error) {
	rows, err := tx.QueryContext(ctx, "SELECT t.key,t.title,t.artist,t.album,t.duration,t.added,t.meta,coalesce(f.path,''),coalesce(f.cover,''),coalesce(f.lyrics,'') FROM tracks t LEFT JOIN files f ON t.key=f.track ORDER BY t.added DESC,f.rowid")
	if err != nil {
		return nil, err
	}
	var records []legacyTrackRow
	seen := map[string]bool{}
	for rows.Next() {
		var record legacyTrackRow
		var raw []byte
		track := &record.track
		if err := rows.Scan(&track.ID, &track.Title, &track.Artist, &track.Album, &track.DurationMS, &track.Added, &raw, &track.Path, &track.Cover, &track.Lyrics); err != nil {
			rows.Close()
			return nil, err
		}
		if seen[track.ID] || track.ID == "" {
			continue
		}
		if len(records) >= 100000 || len(raw) > 4<<20 {
			rows.Close()
			return nil, errors.New("previous catalog exceeds migration limits")
		}
		seen[track.ID] = true
		if err := json.Unmarshal(raw, &record.meta, json.MatchCaseInsensitiveNames(true)); err != nil {
			rows.Close()
			return nil, errors.New("invalid previous track metadata")
		}
		meta := record.meta
		track.Title = cmp.Or(strings.TrimSpace(track.Title), legacyBase(track.Path), "待恢复的旧版曲目")
		if track.Title == "." {
			track.Title = "待恢复的旧版曲目"
		}
		track.DurationMS = max(0, track.DurationMS)
		if !legacyAbsolute(track.Path) {
			track.Path = legacyUnavailable(track.ID)
		} else {
			track.Path = remapLegacyPrivatePath(track.Path, dbFile)
		}
		if !legacyAbsolute(track.Cover) {
			track.Cover = ""
		} else {
			track.Cover = remapLegacyPrivatePath(track.Cover, dbFile)
		}
		track.Genre = cmp.Or(meta.Genre, strings.Join(meta.Genres, ", "))
		track.AlbumArtist, track.Year, track.Number, track.Disc = meta.AlbumArtist, meta.Year, meta.Track, meta.Disc
		track.Format = cmp.Or(meta.Format, strings.ToLower(strings.TrimPrefix(filepath.Ext(track.Path), ".")))
		track.Lyrics = legacyLyrics(track.Lyrics)
		if meta.Cue != "" {
			track.CueSheet = remapLegacyPrivatePath(meta.Cue, dbFile)
			if meta.CueStart != nil && *meta.CueStart >= 0 {
				track.CueStartMS = *meta.CueStart
			}
			if meta.CueEnd != nil && *meta.CueEnd > track.CueStartMS {
				track.CueEndMS = *meta.CueEnd
			} else if track.DurationMS > 0 && track.CueStartMS <= int(^uint(0)>>1)-track.DurationMS {
				track.CueEndMS = track.CueStartMS + track.DurationMS
			}
		}
		records = append(records, record)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	cueOwners := map[string][]string{}
	sheets, err := tx.QueryContext(ctx, "SELECT body FROM records WHERE bucket='cueSheets'")
	if err != nil {
		return nil, err
	}
	for sheets.Next() {
		var raw []byte
		if err := sheets.Scan(&raw); err != nil {
			sheets.Close()
			return nil, err
		}
		if len(raw) > 4<<20 {
			sheets.Close()
			return nil, errors.New("previous CUE catalog exceeds migration limits")
		}
		var entries map[string]struct {
			Name string
			Cues []string
		}
		if json.Unmarshal(raw, &entries, json.MatchCaseInsensitiveNames(true)) != nil {
			sheets.Close()
			return nil, errors.New("invalid previous CUE metadata")
		}
		for audio, entry := range entries {
			audio = remapLegacyPrivatePath(audio, dbFile)
			for _, cue := range entry.Cues {
				cue = remapLegacyPrivatePath(cue, dbFile)
				cueOwners[cue] = append(cueOwners[cue], audio)
			}
		}
	}
	if err := errors.Join(sheets.Err(), sheets.Close()); err != nil {
		return nil, err
	}
	whole := map[string]library.Track{}
	byDirectory := map[string][]library.Track{}
	maximumEnds := map[string]int{}
	for _, record := range records {
		track := record.track
		if record.meta.Cue == "" && !LegacyTrackNeedsRelink(track) {
			key := legacyPathKey(track.Path)
			if _, exists := whole[key]; !exists {
				whole[key] = track
				folder := legacyPathKey(legacyDir(track.Path))
				byDirectory[folder] = append(byDirectory[folder], track)
			}
		}
		if track.CueSheet != "" {
			key := legacyPathKey(track.CueSheet)
			maximumEnds[key] = max(maximumEnds[key], track.CueEndMS)
		}
	}
	for index := range records {
		record := &records[index]
		track := &record.track
		if record.meta.Cue == "" || !LegacyTrackNeedsRelink(*track) {
			continue
		}
		var candidates []library.Track
		maximum := maximumEnds[legacyPathKey(track.CueSheet)]
		pool := byDirectory[legacyPathKey(legacyDir(track.CueSheet))]
		if owners := cueOwners[track.CueSheet]; len(owners) > 0 {
			pool = nil
			added := map[string]bool{}
			for _, owner := range owners {
				key := legacyPathKey(owner)
				if candidate, ok := whole[key]; ok && !added[key] {
					pool = append(pool, candidate)
					added[key] = true
				}
			}
		}
		for _, candidate := range pool {
			if candidate.DurationMS >= maximum && maximum > track.CueStartMS {
				candidates = append(candidates, candidate)
			}
		}
		if len(candidates) > 1 && track.Album != "" {
			var albums []library.Track
			for _, candidate := range candidates {
				if strings.EqualFold(candidate.Album, track.Album) {
					albums = append(albums, candidate)
				}
			}
			if len(albums) > 0 {
				candidates = albums
			}
		}
		if len(candidates) == 1 {
			owner := candidates[0]
			track.Path = owner.Path
			track.Cover = cmp.Or(track.Cover, owner.Cover)
			track.Lyrics = cmp.Or(track.Lyrics, owner.Lyrics)
			track.Format = cmp.Or(record.meta.Format, owner.Format)
		}
	}
	out := make([]library.Track, 0, len(records))
	for _, record := range records {
		out = append(out, record.track)
	}
	return out, nil
}
