package sources

import (
	"bufio"
	"bytes"
	"errors"
	"math"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

func decodeUnicode(data []byte) (string, error) {
	if len(data) > maxResponse {
		return "", ErrLimit
	}
	if len(data) >= 2 && (bytes.Equal(data[:2], []byte{255, 254}) || bytes.Equal(data[:2], []byte{254, 255})) {
		little := data[0] == 255
		data = data[2:]
		if len(data)&1 != 0 {
			return "", errors.New("truncated UTF-16 source")
		}
		units := make([]uint16, len(data)/2)
		for i := range units {
			if little {
				units[i] = uint16(data[i*2]) | uint16(data[i*2+1])<<8
			} else {
				units[i] = uint16(data[i*2])<<8 | uint16(data[i*2+1])
			}
		}
		return string(utf16.Decode(units)), nil
	}
	data = bytes.TrimPrefix(data, []byte{239, 187, 191})
	if !utf8.Valid(data) {
		return "", errors.New("source index must be UTF-8 or BOM-marked UTF-16")
	}
	return string(data), nil
}
func titleFromURL(address *url.URL) string {
	name := path.Base(address.Path)
	if name == "/" || name == "." || name == "" {
		return address.Hostname()
	}
	name = strings.TrimSuffix(name, path.Ext(name))
	return name
}
func duration(value string) int {
	parts := strings.Split(strings.TrimSpace(value), ":")
	seconds := 0.0
	for _, part := range parts {
		n, err := strconv.ParseFloat(part, 64)
		if err != nil || n < 0 || math.IsNaN(n) || math.IsInf(n, 0) {
			return 0
		}
		seconds = seconds*60 + n
	}
	return int(math.Min(seconds, 86400) * 1000)
}

// ParsePlaylist parses inert M3U/M3U8/PLS text. HTTPS media on other hosts is
// permitted, but no URI is requested and no credential is propagated. Relative
// URLs require an HTTPS base. HLS segments remain one original playlist item.
func ParsePlaylist(data []byte, baseURL string) ([]Item, error) {
	text, err := decodeUnicode(data)
	if err != nil {
		return nil, err
	}
	text = strings.TrimSpace(text)
	if text == "" {
		return nil, errors.New("playlist is empty")
	}
	var base *url.URL
	if strings.TrimSpace(baseURL) != "" {
		base, err = validURL(baseURL, false)
		if err != nil {
			return nil, errors.New("playlist base must be HTTPS without credentials")
		}
	}
	var items []Item
	seen := map[string]bool{}
	add := func(raw, title, artist, album string, milliseconds int) error {
		if strings.TrimSpace(raw) == "" {
			return nil
		}
		address, err := resolveMedia(base, raw, false)
		if err != nil {
			return nil
		}
		if seen[address.String()] {
			return nil
		}
		if len(items) >= maxItems {
			return ErrLimit
		}
		if len(title) > 2048 || len(artist) > 2048 || len(album) > 2048 {
			return nil
		}
		if strings.TrimSpace(title) == "" {
			title = titleFromURL(address)
		}
		if artist == "" {
			artist = address.Hostname()
		}
		seen[address.String()] = true
		items = append(items, Item{ID: itemID("playlist", "", address.String()), Title: strings.TrimSpace(title), Artist: artist, Album: album, URL: address.String(), DurationMS: milliseconds, StreamOnly: strings.EqualFold(path.Ext(address.Path), ".m3u8") || strings.EqualFold(path.Ext(address.Path), ".m3u")})
		return nil
	}
	scanner := func() *bufio.Scanner {
		value := bufio.NewScanner(strings.NewReader(text))
		value.Buffer(make([]byte, 4096), 65536)
		return value
	}
	if strings.HasPrefix(strings.ToLower(text), "[playlist]") {
		fields := map[int]map[string]string{}
		lines := scanner()
		for lines.Scan() {
			key, value, ok := strings.Cut(lines.Text(), "=")
			if !ok {
				continue
			}
			key = strings.ToLower(strings.TrimSpace(key))
			prefix := ""
			for _, candidate := range []string{"file", "title", "length"} {
				if strings.HasPrefix(key, candidate) {
					prefix = candidate
					break
				}
			}
			if prefix == "" {
				continue
			}
			number, err := strconv.Atoi(strings.TrimPrefix(key, prefix))
			if err != nil || number <= 0 {
				continue
			}
			if len(fields) >= maxItems && fields[number] == nil {
				return nil, ErrLimit
			}
			if fields[number] == nil {
				fields[number] = map[string]string{}
			}
			fields[number][prefix] = strings.TrimSpace(value)
		}
		if err := lines.Err(); err != nil {
			return nil, errors.New("playlist line exceeds limit")
		}
		numbers := make([]int, 0, len(fields))
		for number := range fields {
			numbers = append(numbers, number)
		}
		slices.Sort(numbers)
		for _, number := range numbers {
			row := fields[number]
			if err := add(row["file"], row["title"], "", "", duration(row["length"])); err != nil {
				return nil, err
			}
		}
	} else if strings.Contains(text, "#EXT-X-") {
		if base == nil {
			return nil, errors.New("HLS requires its original HTTPS URL")
		}
		if err := add(base.String(), "", "", "", 0); err != nil {
			return nil, err
		}
	} else {
		lines := scanner()
		title, artist, album := "", "", ""
		milliseconds := 0
		for lines.Scan() {
			line := strings.TrimSpace(lines.Text())
			if line == "" {
				continue
			}
			if value, ok := strings.CutPrefix(line, "#EXTINF:"); ok {
				info, label, ok := strings.Cut(value, ",")
				if ok {
					head := strings.Fields(info)
					if len(head) > 0 {
						milliseconds = duration(head[0])
					}
					title = strings.TrimSpace(label)
					artist = ""
					if left, right, ok := strings.Cut(title, " - "); ok {
						artist, title = strings.TrimSpace(left), strings.TrimSpace(right)
					}
				}
				continue
			}
			if value, ok := strings.CutPrefix(line, "#EXTALB:"); ok {
				album = strings.TrimSpace(value)
				continue
			}
			if value, ok := strings.CutPrefix(line, "#EXTART:"); ok {
				artist = strings.TrimSpace(value)
				continue
			}
			if strings.HasPrefix(line, "#") {
				continue
			}
			if err := add(line, title, artist, album, milliseconds); err != nil {
				return nil, err
			}
			title, artist, album, milliseconds = "", "", "", 0
		}
		if err := lines.Err(); err != nil {
			return nil, errors.New("playlist line exceeds limit")
		}
	}
	if len(items) == 0 {
		return nil, errors.New("playlist has no usable HTTPS audio URLs")
	}
	return items, nil
}
