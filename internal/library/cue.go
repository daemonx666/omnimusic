package library

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

const maxCUEBytes = 256 << 10

type cuePart struct {
	number, start int
	title, artist string
}
type cueSheet struct {
	file, album, artist, digest string
	parts                       []cuePart
}

func cueValue(rest string) (string, bool) {
	rest = strings.TrimSpace(rest)
	if strings.HasPrefix(rest, "\"") {
		value, _, ok := strings.Cut(rest[1:], "\"")
		return value, ok
	}
	return rest, rest != ""
}

func parseCUE(data []byte) *cueSheet {
	if len(data) == 0 || len(data) > maxCUEBytes {
		return nil
	}
	text := decodeText(data, 3)
	sheet := &cueSheet{}
	var part cuePart
	active, started, otherFile := false, false, false
	seen := map[int]bool{}
	scanner := bufio.NewScanner(strings.NewReader(text))
	scanner.Buffer(make([]byte, 1024), 65536)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		command := strings.ToUpper(fields[0])
		rest := strings.TrimSpace(strings.TrimPrefix(line, fields[0]))
		if otherFile {
			continue
		}
		switch command {
		case "FILE":
			if sheet.file != "" {
				otherFile = true
				continue
			}
			value, ok := cueValue(rest)
			if !ok {
				return nil
			}
			if !strings.HasPrefix(rest, "\"") {
				value = strings.Fields(value)[0]
			}
			// File references are names, never paths. Do not normalize away traversal.
			if value == "" || value == "." || value == ".." || strings.ContainsAny(value, "/\\:\x00\r\n") {
				return nil
			}
			sheet.file = value
		case "TRACK":
			if sheet.file == "" || len(fields) < 3 {
				return nil
			}
			number, err := strconv.Atoi(fields[1])
			if err != nil || number <= 0 || number > 9999 || seen[number] || !strings.EqualFold(fields[2], "AUDIO") {
				return nil
			}
			seen[number] = true
			part = cuePart{number: number}
			active, started = true, true
		case "TITLE", "PERFORMER":
			value, ok := cueValue(rest)
			if !ok {
				return nil
			}
			if active {
				if command == "TITLE" {
					part.title = value
				} else {
					part.artist = value
				}
			} else if !started {
				if command == "TITLE" {
					sheet.album = value
				} else {
					sheet.artist = value
				}
			}
		case "INDEX":
			if !active || len(fields) < 3 || fields[1] != "01" {
				continue
			}
			clock := strings.Split(fields[2], ":")
			if len(clock) != 3 {
				return nil
			}
			values := [3]int{}
			for i := range values {
				n, err := strconv.Atoi(clock[i])
				if err != nil || n < 0 {
					return nil
				}
				values[i] = n
			}
			if values[0] > 9999 || values[1] >= 60 || values[2] >= 75 {
				return nil
			}
			part.start = values[0]*60000 + values[1]*1000 + (values[2]*1000+37)/75
			if len(sheet.parts) > 0 && part.start <= sheet.parts[len(sheet.parts)-1].start {
				return nil
			}
			sheet.parts = append(sheet.parts, part)
			active = false
		}
	}
	if scanner.Err() != nil || active || sheet.file == "" || len(sheet.parts) < 2 {
		return nil
	}
	sum := sha256.Sum256(data)
	sheet.digest = hex.EncodeToString(sum[:])
	return sheet
}

func expandCUE(all []Track, index directoryIndex) []Track {
	parsed := map[string]*cueSheet{}
	out := make([]Track, 0, len(all))
	for _, whole := range all {
		if whole.DurationMS <= 0 {
			out = append(out, whole)
			continue
		}
		var candidates []string
		for _, name := range index[filepath.Dir(whole.Path)] {
			if strings.EqualFold(filepath.Ext(name), ".cue") {
				candidates = append(candidates, name)
			}
		}
		slices.Sort(candidates)
		var split []Track
		for _, name := range candidates {
			sheet, known := parsed[name]
			if !known {
				if data, err := boundedFile(name, maxCUEBytes); err == nil {
					sheet = parseCUE(data)
				}
				parsed[name] = sheet
			}
			if sheet == nil || !strings.EqualFold(sheet.file, filepath.Base(whole.Path)) {
				continue
			}
			split = sheet.split(whole, name)
			if len(split) >= 2 {
				break
			}
		}
		// Malformed, unreadable, or out-of-range sheets must never hide the audio.
		if len(split) < 2 {
			out = append(out, whole)
		} else {
			out = append(out, split...)
		}
	}
	return out
}

func (sheet *cueSheet) split(whole Track, source string) []Track {
	out := make([]Track, 0, len(sheet.parts))
	for i, part := range sheet.parts {
		end := whole.DurationMS
		if i+1 < len(sheet.parts) {
			end = sheet.parts[i+1].start
		}
		if part.start < 0 || part.start >= whole.DurationMS || end > whole.DurationMS || end <= part.start {
			return nil
		}
		track := whole
		track.CueStartMS, track.CueEndMS, track.CueSheet = part.start, end, source
		track.DurationMS = end - part.start
		track.Number = part.number
		if part.title != "" {
			track.Title = part.title
		} else {
			album := sheet.album
			if album == "" {
				album = whole.Title
			}
			track.Title = fmt.Sprintf("%s %d", album, part.number)
		}
		if part.artist != "" {
			track.Artist = part.artist
		} else if sheet.artist != "" {
			track.Artist = sheet.artist
		}
		if sheet.album != "" {
			track.Album = sheet.album
		}
		if sheet.artist != "" {
			track.AlbumArtist = sheet.artist
		}
		track.ID = TrackID(track.Title, track.Artist, track.Album, track.DurationMS)
		stamp := sha256.Sum256([]byte(fmt.Sprintf("%s:%s:%d:%d", whole.Stamp, sheet.digest, part.start, end)))
		track.Stamp = hex.EncodeToString(stamp[:])
		out = append(out, track)
	}
	return out
}
