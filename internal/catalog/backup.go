package catalog

import (
	"archive/zip"
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	BackupFormat      = "omnimusic.backup.v1"
	MaxBackupBytes    = 64 << 20
	maxBackupDocument = 32 << 20
	maxBackupLyrics   = 2 << 20
	maxBackupTracks   = 100000
	maxBackupItems    = 250000
)

var (
	ErrInvalidBackup     = errors.New("invalid or unsupported library backup")
	ErrBackupNoMatches   = errors.New("backup contains no tracks already known to this library")
	backupTrackPattern   = regexp.MustCompile(`^(?:l:[A-Za-z0-9_.:-]{1,160}|p:[a-z0-9_.-]{1,80}:[A-Za-z0-9_.:-]{1,160})$`)
	backupPicturePattern = regexp.MustCompile(`^backdrop/[0-9a-f]{64}\.(jpg|png)$`)
)

type backupTrack struct {
	Key      string `json:"key"`
	Title    string `json:"title"`
	Artist   string `json:"artist"`
	Album    string `json:"album"`
	Duration int    `json:"duration"`
}
type backupList struct {
	ID      string      `json:"id"`
	Name    string      `json:"name"`
	Entries [][2]string `json:"entries"`
}
type backupHistory struct {
	Track  string `json:"track"`
	Played int64  `json:"played"`
	Plays  int    `json:"plays"`
}
type backupAlias struct {
	Key string `json:"key"`
}
type backupTiming struct {
	MS int `json:"ms"`
}
type backupLyric struct {
	LRC         string `json:"lrc,omitempty"`
	Translation string `json:"translation,omitempty"`
	Lines       []struct {
		Start       int    `json:"start"`
		Text        string `json:"text"`
		Translation string `json:"translation"`
		Words       []struct {
			Text string `json:"text"`
		} `json:"words"`
	} `json:"lines,omitempty"`
}
type backupPlayback struct {
	Queue      []string `json:"queue"`
	Index      int      `json:"index"`
	PositionMS int      `json:"positionMS"`
	Rate       float64  `json:"rate"`
	Volume     float64  `json:"volume"`
	Mode       string   `json:"mode"`
}
type backupDocument struct {
	Format    string                    `json:"format"`
	Created   int64                     `json:"created"`
	Tracks    []backupTrack             `json:"tracks"`
	Playlists []backupList              `json:"playlists"`
	Likes     []string                  `json:"likes"`
	History   []backupHistory           `json:"history"`
	Rules     map[string]jsontext.Value `json:"rules"`
	Reduced   []string                  `json:"reduced"`
	Presets   map[string]jsontext.Value `json:"presets"`
	Aliases   map[string]backupAlias    `json:"aliases"`
	Lyrics    map[string]backupLyric    `json:"lyricBinding"`
	Timing    map[string]backupTiming   `json:"lyricTiming"`
	Gain      map[string]jsontext.Value `json:"gain"`
	Settings  map[string]jsontext.Value `json:"settings"`
	// An additive top-level extension keeps the original Flutter v1 document
	// valid while carrying the new player's portable playback preferences.
	Playback *backupPlayback `json:"playback,omitempty"`
}

// Backup returns a portable ZIP entirely in memory. It excludes local file
// paths, directory access tokens, network connections, artwork/audio bytes and
// automatic network preferences. Track records carry identity and labels only.
func Backup(data Library) ([]byte, error) {
	created := time.Now().UnixMilli()
	doc := backupDocument{
		Format: BackupFormat, Created: created, Tracks: []backupTrack{}, Playlists: []backupList{}, Likes: []string{}, History: []backupHistory{},
		Rules: map[string]jsontext.Value{}, Reduced: []string{}, Presets: map[string]jsontext.Value{}, Aliases: map[string]backupAlias{},
		Lyrics: map[string]backupLyric{}, Timing: map[string]backupTiming{}, Gain: map[string]jsontext.Value{}, Settings: map[string]jsontext.Value{},
	}
	if len(data.Tracks) > maxBackupTracks || len(data.Session.Lists) > 10000 {
		return nil, ErrInvalidBackup
	}
	known := map[string]bool{}
	for _, track := range data.Tracks {
		if !portableTrackID(track.ID) || known[track.ID] {
			return nil, ErrInvalidBackup
		}
		known[track.ID] = true
		doc.Tracks = append(doc.Tracks, backupTrack{Key: track.ID, Title: cmp.Or(portableLabel(track.Title), "未命名"), Artist: portableLabel(track.Artist), Album: portableLabel(track.Album), Duration: max(0, track.DurationMS)})
	}
	items := 0
	lists := map[string]bool{}
	for _, list := range data.Session.Lists {
		if !portableListID(list.ID) || lists[list.ID] {
			return nil, ErrInvalidBackup
		}
		lists[list.ID] = true
		saved := backupList{ID: list.ID, Name: cmp.Or(portableLabel(list.Name), "未命名歌单"), Entries: [][2]string{}}
		for _, id := range list.Tracks {
			if known[id] {
				saved.Entries = append(saved.Entries, [2]string{"e" + strconv.Itoa(len(saved.Entries)), id})
				items++
			}
		}
		if items > maxBackupItems {
			return nil, ErrInvalidBackup
		}
		doc.Playlists = append(doc.Playlists, saved)
	}
	if err := appendBackupSmartRules(&doc, data, known, created, &items); err != nil {
		return nil, err
	}
	for id, liked := range data.Session.Likes {
		if liked && known[id] {
			doc.Likes = append(doc.Likes, id)
		}
	}
	slices.Sort(doc.Likes)
	seenHistory := map[string]bool{}
	addHistory := func(id string) {
		if !known[id] || seenHistory[id] {
			return
		}
		seenHistory[id] = true
		doc.History = append(doc.History, backupHistory{Track: id, Played: created - int64(len(doc.History)), Plays: max(1, data.Session.Plays[id])})
	}
	for _, id := range data.Session.History {
		addHistory(id)
	}
	additional := []string{}
	for id, count := range data.Session.Plays {
		if count > 0 && known[id] && !seenHistory[id] {
			additional = append(additional, id)
		}
	}
	slices.Sort(additional)
	for _, id := range additional {
		addHistory(id)
	}
	lyricBytes := 0
	for id, binding := range data.Bindings {
		if !known[id] {
			continue
		}
		if binding.OffsetMS < -60000 || binding.OffsetMS > 60000 {
			return nil, ErrInvalidBackup
		}
		if binding.Lyrics != "" {
			if !validBackupLyrics(binding.Lyrics) {
				return nil, ErrInvalidBackup
			}
			lyricBytes += len(binding.Lyrics)
			if lyricBytes > 16<<20 {
				return nil, ErrInvalidBackup
			}
			doc.Lyrics[id] = backupLyric{LRC: binding.Lyrics}
		}
		if binding.OffsetMS != 0 || binding.Lyrics != "" {
			doc.Timing[id] = backupTiming{MS: binding.OffsetMS}
		}
	}
	for key, value := range map[string]string{"language": data.Session.Language, "theme": data.Session.Appearance} {
		if value = portableLabel(value); value != "" && len(value) <= 64 {
			raw, _ := json.Marshal(value)
			doc.Settings[key] = raw
		}
	}
	playback := backupPlayback{Queue: []string{}, Rate: data.Session.Rate, Volume: data.Session.Volume, Mode: cmp.Or(data.Session.Mode, "normal")}
	if playback.Rate == 0 {
		playback.Rate = 1
	}
	for index, id := range data.Session.Queue {
		if known[id] {
			if index == data.Session.Index {
				playback.Index = len(playback.Queue)
				playback.PositionMS = max(0, data.Session.PositionMS)
			}
			playback.Queue = append(playback.Queue, id)
		}
	}
	doc.Playback = &playback
	if err := validateBackupDocument(&doc); err != nil {
		return nil, err
	}
	raw, err := json.Marshal(doc)
	if err != nil || len(raw) > maxBackupDocument {
		return nil, ErrInvalidBackup
	}
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	writer, err := archive.Create("backup.json")
	if err != nil {
		return nil, ErrInvalidBackup
	}
	if _, err = writer.Write(raw); err != nil {
		return nil, ErrInvalidBackup
	}
	if err = archive.Close(); err != nil || buffer.Len() > MaxBackupBytes {
		return nil, ErrInvalidBackup
	}
	return buffer.Bytes(), nil
}

// RestoreBackup validates before producing a detached snapshot. It replaces
// playlists, likes and history; imported lyric text/timing updates matching
// bindings while preserving other local bindings. Paths, covers, folders,
// tokens and network preferences always come from current. No file is read or
// written, and no missing track is introduced. A no-match restore fails safely.
func RestoreBackup(data []byte, current Library) (Library, error) {
	doc, err := readBackup(data)
	if err != nil {
		return Library{}, err
	}
	known := map[string]bool{}
	for _, track := range current.Tracks {
		known[track.ID] = true
	}
	mapping := map[string]string{}
	for _, track := range doc.Tracks {
		id := track.Key
		visited := map[string]bool{}
		for steps := 0; steps < 64; steps++ {
			if known[id] {
				mapping[track.Key] = id
				break
			}
			if visited[id] {
				break
			}
			visited[id] = true
			alias, ok := doc.Aliases[id]
			if !ok {
				break
			}
			id = alias.Key
		}
	}
	if len(mapping) == 0 {
		return Library{}, ErrBackupNoMatches
	}
	out := Library{Session: current.Session.Clone(), Tracks: slices.Clone(current.Tracks), Bindings: maps.Clone(current.Bindings)}
	if out.Bindings == nil {
		out.Bindings = map[string]Binding{}
	}
	out.Session.Lists = []Playlist{}
	for _, list := range doc.Playlists {
		next := Playlist{ID: list.ID, Name: list.Name, Tracks: []string{}}
		for _, entry := range list.Entries {
			if id := mapping[entry[1]]; id != "" {
				next.Tracks = append(next.Tracks, id)
			}
		}
		out.Session.Lists = append(out.Session.Lists, next)
	}
	rules, err := backupSmartRules(&doc)
	if err != nil {
		return Library{}, err
	}
	out.Session.Rules = rules
	out.Session.Likes = map[string]bool{}
	for _, id := range doc.Likes {
		if known := mapping[id]; known != "" {
			out.Session.Likes[known] = true
		}
	}
	out.Session.History = []string{}
	out.Session.Plays = map[string]int{}
	slices.SortStableFunc(doc.History, func(a, b backupHistory) int { return cmp.Compare(b.Played, a.Played) })
	seenHistory := map[string]bool{}
	for _, row := range doc.History {
		if id := mapping[row.Track]; id != "" {
			if !seenHistory[id] {
				out.Session.History = append(out.Session.History, id)
				seenHistory[id] = true
			}
			out.Session.Plays[id] = max(out.Session.Plays[id], row.Plays)
		}
	}
	for _, old := range slices.Sorted(maps.Keys(doc.Lyrics)) {
		value := doc.Lyrics[old]
		if id := mapping[old]; id != "" {
			if _, exact := doc.Lyrics[id]; old != id && exact {
				continue
			}
			lrc, err := backupLyricText(value)
			if err != nil {
				return Library{}, err
			}
			binding := out.Bindings[id]
			binding.Lyrics = lrc
			binding.LyricSource = "OmniMusic backup"
			out.Bindings[id] = binding
		}
	}
	for _, old := range slices.Sorted(maps.Keys(doc.Timing)) {
		value := doc.Timing[old]
		if id := mapping[old]; id != "" {
			if _, exact := doc.Timing[id]; old != id && exact {
				continue
			}
			binding := out.Bindings[id]
			binding.OffsetMS = value.MS
			out.Bindings[id] = binding
		}
	}
	for key, raw := range doc.Settings {
		var value string
		if key != "language" && key != "theme" {
			continue
		}
		if json.Unmarshal(raw, &value) != nil {
			continue
		}
		if value = portableLabel(value); value != "" && len(value) <= 64 {
			if key == "language" {
				out.Session.Language = value
			} else {
				out.Session.Appearance = value
			}
		}
	}
	if playback := doc.Playback; playback != nil {
		out.Session.Rate, out.Session.Volume, out.Session.Mode = playback.Rate, playback.Volume, playback.Mode
		out.Session.Queue = []string{}
		out.Session.Index, out.Session.PositionMS = 0, 0
		for index, old := range playback.Queue {
			if id := mapping[old]; id != "" {
				if index == playback.Index {
					out.Session.Index = len(out.Session.Queue)
					out.Session.PositionMS = playback.PositionMS
				}
				out.Session.Queue = append(out.Session.Queue, id)
			}
		}
	}
	return out, nil
}

func readBackup(data []byte) (backupDocument, error) {
	var doc backupDocument
	if len(data) == 0 || len(data) > MaxBackupBytes || !preflightBackupZIP(data) {
		return doc, ErrInvalidBackup
	}
	archive, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil || len(archive.File) > 4 {
		return doc, ErrInvalidBackup
	}
	seen := map[string]bool{}
	total := uint64(0)
	var document []byte
	pictures := 0
	for _, file := range archive.File {
		name := file.Name
		if seen[name] || strings.ContainsAny(name, "\\\x00") || path.Clean(name) != strings.TrimSuffix(name, "/") || strings.HasPrefix(name, "/") || file.Flags&1 != 0 || (file.Method != zip.Store && file.Method != zip.Deflate) {
			return doc, ErrInvalidBackup
		}
		seen[name] = true
		if file.FileInfo().IsDir() {
			if name != "backdrop/" || file.UncompressedSize64 != 0 {
				return doc, ErrInvalidBackup
			}
			continue
		}
		if !file.Mode().IsRegular() {
			return doc, ErrInvalidBackup
		}
		limit := uint64(maxBackupDocument)
		switch {
		case name == "backup.json":
		case backupPicturePattern.MatchString(name):
			pictures++
			if pictures > 1 {
				return doc, ErrInvalidBackup
			}
			limit = 16 << 20
		default:
			return doc, ErrInvalidBackup
		}
		if file.UncompressedSize64 > limit || file.UncompressedSize64 > MaxBackupBytes-total {
			return doc, ErrInvalidBackup
		}
		total += file.UncompressedSize64
		reader, err := file.Open()
		if err != nil {
			return doc, ErrInvalidBackup
		}
		content, readErr := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
		closeErr := reader.Close()
		if readErr != nil || closeErr != nil || uint64(len(content)) != file.UncompressedSize64 || uint64(len(content)) > limit {
			return doc, ErrInvalidBackup
		}
		if name == "backup.json" {
			document = content
		} else {
			sum := sha256.Sum256(content)
			if strings.TrimSuffix(path.Base(name), path.Ext(name)) != hex.EncodeToString(sum[:]) {
				return doc, ErrInvalidBackup
			}
		}
	}
	if document == nil || json.Unmarshal(document, &doc) != nil {
		return doc, ErrInvalidBackup
	}
	if err := validateBackupDocument(&doc); err != nil {
		return doc, err
	}
	return doc, nil
}

// Bound central-directory work before archive/zip allocates a File per entry.
// v1 exports are ordinary, single-disk ZIPs well below ZIP64 size thresholds.
func preflightBackupZIP(data []byte) bool {
	if len(data) < 22 {
		return false
	}
	for end := len(data) - 22; end >= max(0, len(data)-22-65535); end-- {
		if binary.LittleEndian.Uint32(data[end:end+4]) != 0x06054b50 {
			continue
		}
		if end+22+int(binary.LittleEndian.Uint16(data[end+20:end+22])) != len(data) {
			continue
		}
		count := int(binary.LittleEndian.Uint16(data[end+10 : end+12]))
		if count < 1 || count > 4 || binary.LittleEndian.Uint16(data[end+4:end+6]) != 0 || binary.LittleEndian.Uint16(data[end+6:end+8]) != 0 || int(binary.LittleEndian.Uint16(data[end+8:end+10])) != count {
			return false
		}
		size := uint64(binary.LittleEndian.Uint32(data[end+12 : end+16]))
		start := uint64(binary.LittleEndian.Uint32(data[end+16 : end+20]))
		if start+size != uint64(end) || start > uint64(len(data)) {
			return false
		}
		at := int(start)
		for range count {
			if at > end-46 || binary.LittleEndian.Uint32(data[at:at+4]) != 0x02014b50 {
				return false
			}
			names := int(binary.LittleEndian.Uint16(data[at+28 : at+30]))
			extra := int(binary.LittleEndian.Uint16(data[at+30 : at+32]))
			comment := int(binary.LittleEndian.Uint16(data[at+32 : at+34]))
			at += 46 + names + extra + comment
			if at > end {
				return false
			}
		}
		return at == end
	}
	return false
}

func validateBackupDocument(doc *backupDocument) error {
	if doc.Format != BackupFormat || doc.Created < 0 || doc.Tracks == nil || doc.Playlists == nil || doc.Likes == nil || doc.History == nil || doc.Settings == nil || doc.Rules == nil || doc.Reduced == nil || doc.Presets == nil || doc.Aliases == nil || doc.Lyrics == nil || doc.Timing == nil || doc.Gain == nil || len(doc.Tracks) > maxBackupTracks || len(doc.Playlists) > 10000 || len(doc.Likes) > maxBackupTracks || len(doc.History) > maxBackupTracks {
		return ErrInvalidBackup
	}
	known := map[string]bool{}
	for _, track := range doc.Tracks {
		if !portableTrackID(track.Key) || known[track.Key] || !validBackupLabel(track.Title, 4096) || !validBackupLabel(track.Artist, 4096) || !validBackupLabel(track.Album, 4096) || track.Duration < 0 || track.Duration > 7*86400000 {
			return ErrInvalidBackup
		}
		known[track.Key] = true
	}
	lists := map[string]bool{}
	items := 0
	for _, list := range doc.Playlists {
		if !portableListID(list.ID) || lists[list.ID] || !validBackupLabel(list.Name, 4096) || strings.TrimSpace(list.Name) == "" || list.Entries == nil {
			return ErrInvalidBackup
		}
		lists[list.ID] = true
		entries := map[string]bool{}
		for _, entry := range list.Entries {
			if !portableListID(entry[0]) || entries[entry[0]] || !known[entry[1]] {
				return ErrInvalidBackup
			}
			entries[entry[0]] = true
			items++
		}
		if items > maxBackupItems {
			return ErrInvalidBackup
		}
	}
	for _, id := range doc.Likes {
		if !known[id] {
			return ErrInvalidBackup
		}
	}
	for _, row := range doc.History {
		if !known[row.Track] || row.Played < 0 || row.Plays < 1 || row.Plays > 1<<30 {
			return ErrInvalidBackup
		}
	}
	if len(doc.Aliases) > maxBackupTracks || len(doc.Lyrics) > maxBackupTracks || len(doc.Timing) > maxBackupTracks {
		return ErrInvalidBackup
	}
	for id, alias := range doc.Aliases {
		if !strings.HasPrefix(id, "l:") || !strings.HasPrefix(alias.Key, "l:") || !portableTrackID(id) || !portableTrackID(alias.Key) {
			return ErrInvalidBackup
		}
	}
	lyricBytes := 0
	for id, value := range doc.Lyrics {
		if !portableTrackID(id) {
			return ErrInvalidBackup
		}
		text, err := backupLyricText(value)
		if err != nil {
			return err
		}
		lyricBytes += len(text)
		if lyricBytes > 16<<20 {
			return ErrInvalidBackup
		}
	}
	for id, value := range doc.Timing {
		if !portableTrackID(id) || value.MS < -60000 || value.MS > 60000 {
			return ErrInvalidBackup
		}
	}
	if playback := doc.Playback; playback != nil {
		if len(playback.Queue) > maxBackupItems || playback.Index < 0 || playback.Index >= max(1, len(playback.Queue)) || playback.PositionMS < 0 || playback.PositionMS > 7*86400000 || math.IsNaN(playback.Rate) || math.IsInf(playback.Rate, 0) || playback.Rate < .25 || playback.Rate > 4 || math.IsNaN(playback.Volume) || math.IsInf(playback.Volume, 0) || playback.Volume < 0 || playback.Volume > 1 {
			return ErrInvalidBackup
		}
		switch playback.Mode {
		case "normal", "repeat", "one", "shuffle":
		default:
			return ErrInvalidBackup
		}
		for _, id := range playback.Queue {
			if !known[id] {
				return ErrInvalidBackup
			}
		}
	}
	if _, err := backupSmartRules(doc); err != nil {
		return err
	}
	return validateBackupSettings(doc.Settings)
}

func validateBackupSettings(settings map[string]jsontext.Value) error {
	for key, raw := range settings {
		switch key {
		case "language", "theme", "quality", "template", "miniPreset":
			var text string
			if json.Unmarshal(raw, &text) != nil || !validBackupLabel(text, 4096) {
				return ErrInvalidBackup
			}
		case "cacheMB", "parallel", "fadeSeconds", "crossfade":
			var value int
			if json.Unmarshal(raw, &value) != nil {
				return ErrInvalidBackup
			}
			maximum := map[string]int{"cacheMB": 1 << 20, "parallel": 16, "fadeSeconds": 600, "crossfade": 12}[key]
			if value < 0 || value > maximum || (key == "parallel" && value == 0) {
				return ErrInvalidBackup
			}
		case "listOrder":
			var list []string
			if json.Unmarshal(raw, &list) != nil || len(list) > 10000 {
				return ErrInvalidBackup
			}
			for _, item := range list {
				if !validBackupLabel(item, 4096) {
					return ErrInvalidBackup
				}
			}
		case "backdrop":
			var backdrop struct {
				File string `json:"file"`
			}
			if json.Unmarshal(raw, &backdrop) != nil || (backdrop.File != "" && !backupPicturePattern.MatchString("backdrop/"+backdrop.File)) {
				return ErrInvalidBackup
			}
		case "equalizer", "playerStyle":
			var value map[string]jsontext.Value
			if json.Unmarshal(raw, &value) != nil || value == nil {
				return ErrInvalidBackup
			}
		case "aggregate", "personalized", "translation", "appUpdates", "miniLyrics", "miniSpectrum", "spectrum":
			var value bool
			if json.Unmarshal(raw, &value) != nil {
				return ErrInvalidBackup
			}
		default:
			return ErrInvalidBackup
		}
	}
	return nil
}

func backupLyricText(value backupLyric) (string, error) {
	var out strings.Builder
	if len(value.Lines) > 100000 {
		return "", ErrInvalidBackup
	}
	for _, line := range value.Lines {
		if line.Start < 0 || line.Start > 7*86400000 {
			return "", ErrInvalidBackup
		}
		text := line.Text
		if text == "" {
			var words strings.Builder
			for _, word := range line.Words {
				if words.Len()+len(word.Text) > maxBackupLyrics {
					return "", ErrInvalidBackup
				}
				words.WriteString(word.Text)
			}
			text = words.String()
		}
		for _, body := range []string{text, line.Translation} {
			if body != "" {
				fmt.Fprintf(&out, "[%02d:%02d.%03d]%s\n", line.Start/60000, (line.Start/1000)%60, line.Start%1000, body)
			}
		}
		if out.Len() > maxBackupLyrics {
			return "", ErrInvalidBackup
		}
	}
	text := out.String()
	if text == "" {
		text = legacyLyrics(value.LRC)
		if value.Translation != "" {
			text += "\n" + value.Translation
		}
	}
	text = strings.TrimSpace(text)
	if !validBackupLyrics(text) {
		return "", ErrInvalidBackup
	}
	return text, nil
}

func validBackupLyrics(text string) bool {
	return text != "" && len(text) <= maxBackupLyrics && utf8.ValidString(text) && !strings.ContainsRune(text, 0) && !privateBackupPath(strings.TrimSpace(text))
}
func portableTrackID(id string) bool {
	if !backupTrackPattern.MatchString(id) {
		return false
	}
	if strings.HasPrefix(id, "p:") {
		parts := strings.SplitN(id, ":", 3)
		value := strings.ToLower(parts[2])
		for _, prefix := range []string{"http", "file", "data", "bearer", "token", "authorization", "sk_", "sk-", "github_pat_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "eyj", "secret", "api_key", "api-key"} {
			if strings.HasPrefix(value, prefix) {
				return false
			}
		}
		if len(value) > 24 && !strings.HasPrefix(value, "opaque.") {
			if len(value) != 32 && len(value) != 40 && len(value) != 64 {
				return false
			}
			if _, err := hex.DecodeString(value); err != nil {
				return false
			}
		}
		if strings.HasPrefix(value, "opaque.") {
			raw := strings.TrimPrefix(value, "opaque.")
			if len(raw) != 64 {
				return false
			}
			if _, err := hex.DecodeString(raw); err != nil {
				return false
			}
		}
	}
	return true
}
func portableListID(id string) bool {
	return id != "" && len(id) <= 128 && validBackupLabel(id, 128) && !strings.ContainsAny(id, "/\\") && !privateBackupPath(id)
}
func validBackupLabel(value string, limit int) bool {
	if !utf8.ValidString(value) || len(value) > limit {
		return false
	}
	for _, r := range value {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}
func portableLabel(value string) string {
	if !validBackupLabel(value, 4096) || privateBackupPath(strings.TrimSpace(value)) || strings.Contains(value, "://") {
		return ""
	}
	return value
}
func privateBackupPath(value string) bool {
	if strings.HasPrefix(value, "/") || strings.HasPrefix(value, "~") || strings.HasPrefix(value, "\\") || strings.HasPrefix(strings.ToLower(value), "file:") {
		return true
	}
	return len(value) >= 2 && value[1] == ':' && ((value[0] >= 'a' && value[0] <= 'z') || (value[0] >= 'A' && value[0] <= 'Z'))
}
