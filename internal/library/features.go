package library

import (
	"bufio"
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"math"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

func normalized(value string) string {
	return strings.Join(strings.Fields(strings.ToLower(value)), " ")
}

// Matches requires every whitespace-separated keyword to match title, artist,
// album, or contextual Chinese initials, preserving the previous search model.
func Matches(track Track, query string) bool {
	words := strings.Fields(strings.ToLower(query))
	if len(words) == 0 {
		return true
	}
	text := normalized(track.Title + " " + track.Artist + " " + track.Album)
	for _, word := range words {
		if !strings.Contains(text, word) {
			text += " " + normalized(Initials(track.Title)+" "+Initials(track.Artist)+" "+Initials(track.Album))
			break
		}
	}
	for _, word := range words {
		if !strings.Contains(text, word) {
			return false
		}
	}
	return true
}

// Daily is deterministic for a local calendar day and independent of input
// order. Preference has bounded influence; repeated artists/albums are penalized
// as the list grows, while unknown tracks retain an exploration opportunity.
func Daily(tracks []Track, likes map[string]bool, plays map[string]int, day time.Time, limit int) []Track {
	if limit <= 0 {
		return []Track{}
	}
	canonical := slices.Clone(tracks)
	slices.SortFunc(canonical, func(a, b Track) int {
		if order := cmp.Compare(a.ID, b.ID); order != 0 {
			return order
		}
		return cmp.Compare(a.Path, b.Path)
	})
	seenID, seenRecording := map[string]bool{}, map[string]bool{}
	pool := make([]Track, 0, len(tracks))
	artistPreference, genrePreference := map[string]float64{}, map[string]float64{}
	for _, track := range canonical {
		if track.ID == "" {
			continue
		}
		recording := normalized(track.Title) + "\x00" + normalized(track.Artist) + "\x00" + strconv.Itoa((track.DurationMS+500)/1000)
		if strings.TrimSpace(track.Title) == "" {
			recording = track.ID
		}
		if seenID[track.ID] || seenRecording[recording] {
			continue
		}
		seenID[track.ID] = true
		seenRecording[recording] = true
		pool = append(pool, track)
		preference := math.Min(math.Log1p(float64(max(0, plays[track.ID])))/20, 0.2)
		if likes[track.ID] {
			preference += 0.5
		}
		artistPreference[normalized(track.Artist)] += preference
		genrePreference[normalized(track.Genre)] += preference
	}
	out := make([]Track, 0, min(limit, len(pool)))
	artists, albums, genres := map[string]int{}, map[string]int{}, map[string]int{}
	for len(out) < limit && len(pool) > 0 {
		best, bestScore := -1, math.Inf(-1)
		for index, track := range pool {
			seed := sha256.Sum256([]byte(day.Format("2006-01-02") + "\x00" + track.ID))
			score := float64(binary.BigEndian.Uint64(seed[:8])>>11) / float64(uint64(1)<<53)
			if likes[track.ID] {
				score += 0.18
			}
			count := max(0, plays[track.ID])
			score += math.Min(math.Log1p(float64(count))/30, 0.12)
			if count == 0 {
				score += 0.08
			}
			artist, album, genre := normalized(track.Artist), normalized(track.Album), normalized(track.Genre)
			if artist != "" {
				score += math.Min(artistPreference[artist], 1)*0.10 - float64(artists[artist])*0.40
			}
			if album != "" {
				score -= float64(albums[artist+"\x00"+album]) * 0.20
			}
			if genre != "" {
				score += math.Min(genrePreference[genre], 1)*0.06 - float64(genres[genre])*0.05
			}
			if score > bestScore {
				best, bestScore = index, score
			}
		}
		track := pool[best]
		out = append(out, track)
		artist, album, genre := normalized(track.Artist), normalized(track.Album), normalized(track.Genre)
		artists[artist]++
		albums[artist+"\x00"+album]++
		genres[genre]++
		pool = append(pool[:best], pool[best+1:]...)
	}
	return out
}

const playlistLimit = 8 << 20
const playlistTrackLimit = 5000

type listedTrack struct {
	title, artist, album, path, id string
	duration                       int
	swappable                      bool
}

// ImportPlaylist performs pure matching against tracks. Imported paths and URLs
// are labels only: this function never opens a path or makes a network request.
// Ambiguous titles count as unmatched instead of silently selecting a recording.
func ImportPlaylist(data []byte, tracks []Track) (ids []string, unmatched int, err error) {
	if len(data) > playlistLimit {
		return nil, 0, errors.New("playlist exceeds 8 MiB")
	}
	utf16BOM := len(data) >= 2 && (bytes.Equal(data[:2], []byte{255, 254}) || bytes.Equal(data[:2], []byte{254, 255}))
	if !utf16BOM && !utf8.Valid(data) {
		return nil, 0, errors.New("playlist must be UTF-8 or BOM-marked UTF-16")
	}
	text := strings.TrimSpace(decodeText(data, 3))
	if text == "" {
		return nil, 0, errors.New("playlist is empty")
	}
	var listed []listedTrack
	if strings.HasPrefix(text, "#EXTM3U") || strings.Contains(text, "#EXTINF:") {
		listed, err = parseM3U(text)
	} else {
		var recognized bool
		listed, recognized, err = parseCSV(text)
		if !recognized && err == nil {
			listed, err = parseLines(text)
		}
	}
	if err != nil {
		return nil, 0, err
	}
	if len(listed) == 0 {
		return nil, 0, errors.New("playlist contains no tracks")
	}
	if len(listed) > playlistTrackLimit {
		return nil, 0, errors.New("playlist exceeds 5000 tracks")
	}
	byID := map[string]Track{}
	byTitle := map[string][]Track{}
	byFile := map[string][]Track{}
	for _, track := range tracks {
		if track.ID == "" {
			continue
		}
		byID[track.ID] = track
		byTitle[normalized(track.Title)] = append(byTitle[normalized(track.Title)], track)
		if track.Path != "" {
			key := fileName(track.Path)
			byFile[key] = append(byFile[key], track)
		}
	}
	seen := map[string]bool{}
	ids = []string{}
	for _, entry := range listed {
		id := ""
		if _, ok := byID[entry.id]; ok {
			id = entry.id
		}
		if id == "" && entry.path != "" {
			var candidates []Track
			for _, track := range byFile[fileName(entry.path)] {
				if pathTail(entry.path, track.Path) {
					candidates = append(candidates, track)
				}
			}
			id = uniqueID(candidates)
		}
		if id == "" {
			id = matchTitle(entry, byTitle)
		}
		if id == "" && entry.swappable {
			entry.title, entry.artist = entry.artist, entry.title
			id = matchTitle(entry, byTitle)
		}
		if id == "" {
			unmatched++
			continue
		}
		if !seen[id] {
			ids = append(ids, id)
			seen[id] = true
		}
	}
	return ids, unmatched, nil
}
func fileName(value string) string {
	return strings.ToLower(path.Base(strings.ReplaceAll(value, "\\", "/")))
}
func pathTail(left, right string) bool {
	left = strings.ReplaceAll(left, "\\", "/")
	right = strings.ReplaceAll(right, "\\", "/")
	if parsed, err := url.Parse(left); err == nil && parsed.Scheme == "file" {
		left = parsed.Path
	}
	a, b := strings.Split(strings.ToLower(left), "/"), strings.Split(strings.ToLower(right), "/")
	if a[len(a)-1] != b[len(b)-1] {
		return false
	}
	return len(a) == 1 || len(a) > 1 && len(b) > 1 && a[len(a)-2] == b[len(b)-2]
}
func uniqueID(tracks []Track) string {
	id := ""
	for _, track := range tracks {
		if id != "" && id != track.ID {
			return ""
		}
		id = track.ID
	}
	return id
}
func matchTitle(entry listedTrack, index map[string][]Track) string {
	var candidates []Track
	for _, track := range index[normalized(entry.title)] {
		if entry.artist != "" && normalized(entry.artist) != normalized(track.Artist) && normalized(entry.artist) != normalized(track.AlbumArtist) {
			continue
		}
		if entry.album != "" && normalized(entry.album) != normalized(track.Album) {
			continue
		}
		if entry.duration > 0 && track.DurationMS > 0 && math.Abs(float64(entry.duration-track.DurationMS)) > 10000 {
			continue
		}
		candidates = append(candidates, track)
	}
	return uniqueID(candidates)
}
func pair(line string, artistFirst bool) listedTrack {
	entry := listedTrack{title: strings.TrimSpace(line)}
	for _, separator := range []string{" - ", " – ", " — ", "\t"} {
		if left, right, ok := strings.Cut(line, separator); ok {
			entry.title, entry.artist, entry.swappable = strings.TrimSpace(left), strings.TrimSpace(right), true
			if artistFirst {
				entry.title, entry.artist = entry.artist, entry.title
			}
			break
		}
	}
	return entry
}
func parseLines(text string) ([]listedTrack, error) {
	var out []listedTrack
	scanner := bufio.NewScanner(strings.NewReader(text))
	scanner.Buffer(make([]byte, 4096), 65536)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		entry := pair(line, false)
		if extensions[strings.ToLower(path.Ext(strings.ReplaceAll(line, "\\", "/")))] {
			entry.path = line
			entry.title = strings.TrimSuffix(fileName(line), path.Ext(line))
		}
		out = append(out, entry)
		if len(out) > playlistTrackLimit {
			return nil, errors.New("playlist exceeds 5000 tracks")
		}
	}
	return out, scanner.Err()
}
func parseM3U(text string) ([]listedTrack, error) {
	var out []listedTrack
	var label, id string
	duration := 0
	scanner := bufio.NewScanner(strings.NewReader(text))
	scanner.Buffer(make([]byte, 4096), 65536)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		if value, ok := strings.CutPrefix(line, "#EXTINF:"); ok {
			seconds, title, ok := strings.Cut(value, ",")
			if ok {
				fields := strings.Fields(seconds)
				n := 0.0
				if len(fields) > 0 {
					n, _ = strconv.ParseFloat(fields[0], 64)
				}
				if !math.IsNaN(n) && !math.IsInf(n, 0) && n > 0 && n < 1e9 {
					duration = int(n * 1000)
				}
				label = title
			}
			continue
		}
		if value, ok := strings.CutPrefix(line, "#OMNIMUSIC-ID:"); ok {
			decoded, err := base64.RawURLEncoding.DecodeString(value)
			if err == nil {
				id = string(decoded)
			}
			continue
		}
		if strings.HasPrefix(line, "#") {
			continue
		}
		entry := pair(label, true)
		entry.path = line
		if parsed, err := url.Parse(line); err == nil && parsed.Scheme == "file" {
			entry.path = parsed.Path
		}
		if entry.title == "" {
			entry.title = strings.TrimSuffix(fileName(entry.path), path.Ext(entry.path))
		}
		entry.id = id
		entry.duration = duration
		out = append(out, entry)
		label, id, duration = "", "", 0
		if len(out) > playlistTrackLimit {
			return nil, errors.New("playlist exceeds 5000 tracks")
		}
	}
	return out, scanner.Err()
}
func columnName(value string) string {
	return strings.Map(func(character rune) rune {
		if unicode.IsSpace(character) || strings.ContainsRune("_-.()（）", character) {
			return -1
		}
		return unicode.ToLower(character)
	}, strings.TrimPrefix(value, "\ufeff"))
}
func parseCSV(text string) ([]listedTrack, bool, error) {
	first, _, _ := strings.Cut(text, "\n")
	delimiter := ','
	for _, candidate := range []rune{';', '\t'} {
		if strings.Count(first, string(candidate)) > strings.Count(first, string(delimiter)) {
			delimiter = candidate
		}
	}
	reader := csv.NewReader(strings.NewReader(text))
	reader.Comma = delimiter
	reader.FieldsPerRecord = -1
	reader.TrimLeadingSpace = true
	header, err := reader.Read()
	if err != nil {
		return nil, false, nil
	}
	columns := map[string]int{}
	for index, name := range header {
		switch columnName(name) {
		case "title", "track", "trackname", "song", "songname", "name", "歌名", "歌曲", "歌曲名", "歌曲名称", "标题", "曲名":
			columns["title"] = index
		case "artist", "artists", "singer", "artistname", "歌手", "歌手名", "艺人", "艺术家", "演唱者":
			columns["artist"] = index
		case "album", "albumname", "专辑", "专辑名", "专辑名称":
			columns["album"] = index
		case "duration", "length", "time", "时长":
			columns["duration"] = index
		case "durationms", "trackdurationms":
			columns["durationms"] = index
		}
	}
	if _, ok := columns["title"]; !ok {
		return nil, false, nil
	}
	var out []listedTrack
	for {
		row, err := reader.Read()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, true, err
		}
		cell := func(key string) string {
			index, ok := columns[key]
			if !ok || index >= len(row) {
				return ""
			}
			return strings.TrimSpace(row[index])
		}
		entry := listedTrack{title: cell("title"), artist: cell("artist"), album: cell("album")}
		if value := cell("durationms"); value != "" {
			entry.duration = firstInt(value)
		} else if value := cell("duration"); value != "" {
			parts := strings.Split(value, ":")
			seconds := 0.0
			for _, part := range parts {
				n, err := strconv.ParseFloat(part, 64)
				if err != nil || n < 0 || math.IsNaN(n) || math.IsInf(n, 0) {
					seconds = 0
					break
				}
				seconds = seconds*60 + n
			}
			if seconds < 1e9 {
				entry.duration = int(seconds * 1000)
			}
		}
		out = append(out, entry)
		if len(out) > playlistTrackLimit {
			return nil, true, errors.New("playlist exceeds 5000 tracks")
		}
	}
	return out, true, nil
}

// ExportPlaylist emits UTF-8 M3U with an optional OmniMusic identity comment.
// File URLs safely encode filenames containing newlines, #, spaces, or commas.
func ExportPlaylist(tracks []Track) []byte {
	var out strings.Builder
	out.WriteString("#EXTM3U\n")
	sanitize := func(value string) string { return strings.NewReplacer("\r", " ", "\n", " ").Replace(value) }
	for _, track := range tracks {
		if track.ID == "" {
			continue
		}
		label := track.Title
		if track.Artist != "" {
			label = track.Artist + " - " + label
		}
		seconds := -1
		if track.DurationMS > 0 {
			seconds = (track.DurationMS + 500) / 1000
		}
		fmt.Fprintf(&out, "#EXTINF:%d,%s\n#OMNIMUSIC-ID:%s\n", seconds, sanitize(label), base64.RawURLEncoding.EncodeToString([]byte(track.ID)))
		if track.Path == "" {
			out.WriteString("omnimusic:" + base64.RawURLEncoding.EncodeToString([]byte(track.ID)))
		} else {
			value := strings.ReplaceAll(track.Path, "\\", "/")
			if !strings.HasPrefix(value, "/") {
				value = "/" + value
			}
			location := url.URL{Scheme: "file", Path: value}
			out.WriteString(location.String())
		}
		out.WriteByte('\n')
	}
	return []byte(out.String())
}
