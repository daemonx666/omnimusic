// Package library reads local audio metadata without decoding or playing audio.
package library

import (
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf16"
	"unicode/utf8"
)

const maxMetadata = 16 << 20
const maxLyrics = 2 << 20

// Track keeps the former library's stable local identity and unmodified lyrics.
type Track struct {
	ID          string `json:"id"`
	Path        string `json:"path"`
	Title       string `json:"title"`
	Artist      string `json:"artist"`
	Album       string `json:"album"`
	Cover       string `json:"cover"`
	Lyrics      string `json:"lyrics"`
	Genre       string `json:"genre"`
	DurationMS  int    `json:"durationMS"`
	Year        int    `json:"year"`
	Number      int    `json:"number"`
	Added       int64  `json:"added"`
	AlbumArtist string `json:"albumArtist,omitempty"`
	Disc        int    `json:"disc,omitempty"`
	Size        int64  `json:"size"`
	Format      string `json:"format"`
	// Stamp changes when audio or a companion changes. Persist it with the track.
	Stamp      string `json:"stamp"`
	CueStartMS int    `json:"cueStartMS,omitempty"`
	CueEndMS   int    `json:"cueEndMS,omitempty"`
	CueSheet   string `json:"cueSheet,omitempty"`
}

var extensions = map[string]bool{".mp3": true, ".m4a": true, ".aac": true, ".flac": true, ".ogg": true, ".opus": true, ".wav": true, ".alac": true, ".mp4": true}

// TrackID reproduces Dart's trackKey, including its nearest-second rounding.
func TrackID(title, artist, album string, durationMS int) string {
	normalize := func(s string) string { return strings.Join(strings.Fields(strings.ToLower(strings.TrimSpace(s))), " ") }
	var data bytes.Buffer
	data.WriteByte('[')
	for index, value := range []string{normalize(title), normalize(artist), normalize(album)} {
		if index > 0 {
			data.WriteByte(',')
		}
		data.WriteByte('"')
		for _, character := range value {
			switch character {
			case '"', '\\':
				data.WriteByte('\\')
				data.WriteRune(character)
			case '\b':
				data.WriteString(`\b`)
			case '\f':
				data.WriteString(`\f`)
			case '\n':
				data.WriteString(`\n`)
			case '\r':
				data.WriteString(`\r`)
			case '\t':
				data.WriteString(`\t`)
			default:
				if character < 32 {
					fmt.Fprintf(&data, `\u%04x`, character)
				} else {
					data.WriteRune(character)
				}
			}
		}
		data.WriteByte('"')
	}
	data.WriteByte(',')
	data.WriteString(strconv.Itoa(int(math.Floor(float64(durationMS)/1000 + 0.5))))
	data.WriteByte(']')
	encoded := data.Bytes()
	sum := sha1.Sum(encoded)
	return "l:" + hex.EncodeToString(sum[:])
}

type directoryIndex map[string][]string

// Scan returns successfully read tracks and an aggregated error for partial
// failures. WalkDir never follows directory links. Callers must retain old
// records when err != nil; an interrupted scan is not a deletion instruction.
func Scan(ctx context.Context, root, cacheDir string) ([]Track, error) {
	root, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	info, err := os.Lstat(root)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("music root must be a directory without a symbolic link: %s", root)
	}
	index := directoryIndex{}
	var paths []string
	var failures []error
	failed := 0
	record := func(err error) {
		failed++
		if len(failures) < 16 {
			failures = append(failures, err)
		}
	}
	err = filepath.WalkDir(root, func(path string, entry fs.DirEntry, walkErr error) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if walkErr != nil {
			record(walkErr)
			if entry != nil && entry.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if entry.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if entry.IsDir() {
			return nil
		}
		if !entry.Type().IsRegular() {
			return nil
		}
		ext := strings.ToLower(filepath.Ext(path))
		if extensions[ext] {
			paths = append(paths, path)
		}
		if ext == ".lrc" || ext == ".jpg" || ext == ".jpeg" || ext == ".png" || ext == ".cue" {
			index[filepath.Dir(path)] = append(index[filepath.Dir(path)], path)
		}
		return nil
	})
	tracks := make([]Track, 0, len(paths))
	if err != nil {
		return tracks, errors.Join(err, errors.Join(failures...))
	}
	reader := localReader{cacheDir: cacheDir, index: index, covers: map[string]string{}}
	for _, path := range paths {
		if err := ctx.Err(); err != nil {
			return tracks, errors.Join(err, errors.Join(failures...))
		}
		track, err := reader.read(path)
		if err != nil {
			record(fmt.Errorf("%s: %w", path, err))
			continue
		}
		tracks = append(tracks, track)
	}
	if failed > len(failures) {
		failures = append(failures, fmt.Errorf("%d additional audio files could not be read", failed-len(failures)))
	}
	return expandCUE(tracks, index), errors.Join(failures...)
}

// Read reads one explicitly authorized file and siblings in the same directory.
// It does not search parent directories or follow sibling links.
func Read(path, cacheDir string) (Track, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return Track{}, err
	}
	parent := filepath.Dir(path)
	info, err := os.Lstat(parent)
	if err != nil {
		return Track{}, err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return Track{}, errors.New("audio parent must not be a symbolic link")
	}
	entries, err := os.ReadDir(parent)
	if err != nil {
		return Track{}, err
	}
	index := directoryIndex{parent: {}}
	for _, entry := range entries {
		if entry.Type().IsRegular() {
			index[parent] = append(index[parent], filepath.Join(parent, entry.Name()))
		}
	}
	return (&localReader{cacheDir: cacheDir, index: index, covers: map[string]string{}}).read(path)
}

type localReader struct {
	cacheDir string
	index    directoryIndex
	covers   map[string]string
}

func (reader *localReader) read(path string) (Track, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return Track{}, err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 {
		return Track{}, errors.New("expected nonempty regular audio file")
	}
	ext := strings.ToLower(filepath.Ext(path))
	if !extensions[ext] {
		return Track{}, fmt.Errorf("unsupported audio extension %s", ext)
	}
	audio, err := os.Open(path)
	if err != nil {
		return Track{}, err
	}
	defer audio.Close()
	metadata, err := readMetadata(audio, info.Size(), ext)
	if err != nil {
		return Track{}, err
	}
	track := metadata.track
	track.Path = path
	track.Size = info.Size()
	track.Format = strings.TrimPrefix(ext, ".")
	track.Added = time.Now().UnixMilli()
	if strings.TrimSpace(track.Title) == "" {
		track.Title = strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
	}
	stamp := fmt.Sprintf("go-m1:%d:%d", info.Size(), info.ModTime().UnixNano())
	siblings := reader.index[filepath.Dir(path)]
	lyrics := lyricCandidates(path, siblings)
	pictures := CoverCandidates(path, siblings)
	for _, candidate := range append(slices.Clone(lyrics), pictures...) {
		stat, err := os.Lstat(candidate)
		if err == nil && stat.Mode().IsRegular() {
			stamp += fmt.Sprintf(":%s:%d:%d", filepath.Base(candidate), stat.Size(), stat.ModTime().UnixNano())
		}
	}
	digest := sha256.Sum256([]byte(stamp))
	track.Stamp = hex.EncodeToString(digest[:])
	if strings.TrimSpace(track.Lyrics) == "" {
		for _, candidate := range lyrics {
			if data, err := boundedFile(candidate, maxLyrics); err == nil {
				if text := DecodeLyricFile(data); strings.TrimSpace(text) != "" {
					track.Lyrics = text
					break
				}
			}
		}
	}
	if len(metadata.picture) > 0 {
		track.Cover, _ = cachePicture(metadata.picture, reader.cacheDir)
	}
	if track.Cover == "" {
		for _, candidate := range pictures {
			if cached, ok := reader.covers[candidate]; ok {
				if cached != "" {
					track.Cover = cached
					break
				}
				continue
			}
			var cover string
			if data, err := boundedFile(candidate, maxMetadata); err == nil {
				cover, _ = cachePicture(data, reader.cacheDir)
			}
			reader.covers[candidate] = cover
			if cover != "" {
				track.Cover = cover
				break
			}
		}
	}
	identity := track.Artist
	if ext == ".mp3" && track.AlbumArtist != "" {
		identity = track.AlbumArtist
	}
	track.ID = TrackID(track.Title, identity, track.Album, track.DurationMS)
	return track, nil
}

func lyricCandidates(audio string, files []string) []string {
	base := strings.TrimSuffix(filepath.Base(audio), filepath.Ext(audio))
	var out []string
	for _, path := range files {
		if strings.EqualFold(filepath.Ext(path), ".lrc") && strings.EqualFold(strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)), base) {
			out = append(out, path)
		}
	}
	slices.Sort(out)
	exact := filepath.Join(filepath.Dir(audio), base+".lrc")
	slices.SortStableFunc(out, func(a, b string) int {
		if a == exact {
			return -1
		}
		if b == exact {
			return 1
		}
		return 0
	})
	return out
}

// CoverCandidates orders already listed siblings by specific filename
// before common album artwork. It never opens the source directory.
func CoverCandidates(audio string, files []string) []string {
	base := strings.TrimSuffix(filepath.Base(audio), filepath.Ext(audio))
	names := []string{strings.ToLower(base), "cover", "folder", "front", "album"}
	var out []string
	for _, name := range names {
		for _, ext := range []string{".jpg", ".jpeg", ".png"} {
			var group []string
			for _, path := range files {
				if strings.EqualFold(filepath.Ext(path), ext) && strings.EqualFold(strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)), name) && !slices.Contains(out, path) {
					group = append(group, path)
				}
			}
			slices.Sort(group)
			out = append(out, group...)
		}
	}
	return out
}

func boundedFile(path string, limit int64) ([]byte, error) {
	stat, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !stat.Mode().IsRegular() || stat.Size() == 0 || stat.Size() > limit {
		return nil, errors.New("companion exceeds size limit or is not a regular file")
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, errors.New("companion grew past size limit")
	}
	return data, nil
}

func cachePicture(data []byte, dir string) (string, error) {
	if len(data) == 0 || len(data) > maxMetadata || dir == "" {
		return "", errors.New("cover cache unavailable or image exceeds size limit")
	}
	config, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return "", err
	}
	if config.Width <= 0 || config.Height <= 0 || config.Width > 16384 || config.Height > 16384 || int64(config.Width)*int64(config.Height) > 16*1024*1024 {
		return "", errors.New("cover dimensions exceed limit")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	stat, err := os.Lstat(dir)
	if err != nil {
		return "", err
	}
	if !stat.IsDir() || stat.Mode()&os.ModeSymlink != 0 {
		return "", errors.New("cover cache must not be a symbolic link")
	}
	sum := sha256.Sum256(data)
	path := filepath.Join(dir, hex.EncodeToString(sum[:]))
	if stat, err := os.Lstat(path); err == nil {
		if !stat.Mode().IsRegular() {
			return "", errors.New("cover cache entry must be a regular file")
		}
		if stat.Size() == int64(len(data)) {
			return path, nil
		}
	}
	// Exclusive creation never overwrites an existing or linked cache entry.
	output, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return "", err
	}
	_, writeErr := output.Write(data)
	closeErr := output.Close()
	if err := errors.Join(writeErr, closeErr); err != nil {
		return "", err
	}
	return path, nil
}

// encoding is an ID3 text encoding: Latin-1, UTF-16 with BOM, UTF-16BE, UTF-8.
func decodeText(data []byte, encoding byte) string {
	if len(data) >= 3 && bytes.Equal(data[:3], []byte{0xef, 0xbb, 0xbf}) {
		data = data[3:]
		encoding = 3
	}
	little := false
	if len(data) >= 2 && (bytes.Equal(data[:2], []byte{0xff, 0xfe}) || bytes.Equal(data[:2], []byte{0xfe, 0xff})) {
		little = data[0] == 0xff
		data = data[2:]
		encoding = 1
	}
	var text string
	if encoding == 1 || encoding == 2 {
		units := make([]uint16, 0, len(data)/2)
		for len(data) >= 2 {
			var unit uint16
			if little {
				unit = uint16(data[0]) | uint16(data[1])<<8
			} else {
				unit = uint16(data[0])<<8 | uint16(data[1])
			}
			units = append(units, unit)
			data = data[2:]
		}
		text = string(utf16.Decode(units))
	} else if encoding == 0 {
		runes := make([]rune, len(data))
		for i, value := range data {
			runes[i] = rune(value)
		}
		text = string(runes)
	} else if utf8.Valid(data) {
		text = string(data)
	} else {
		text = strings.ToValidUTF8(string(data), "\ufffd")
	}
	return strings.TrimRight(text, "\x00")
}
