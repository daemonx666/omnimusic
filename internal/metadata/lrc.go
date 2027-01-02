package metadata

import (
	"cmp"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// Line is a displayable lyric line; equal timestamps are merged as translations.
type Line struct {
	MS                int
	Text, Translation string
	Words             []Word
}

// A word starts this many milliseconds after its line. EndByte is the first
// byte after its text, so the renderer never slices through a UTF-8 character.
type Word struct {
	AfterMS, EndByte int
}

func (l Line) SungBytes(positionMS int) int {
	if positionMS < l.MS {
		return 0
	}
	if len(l.Words) == 0 {
		return len(l.Text)
	}
	i, _ := slices.BinarySearchFunc(l.Words, positionMS-l.MS+1, func(w Word, at int) int {
		return cmp.Compare(w.AfterMS, at)
	})
	if i == 0 {
		return 0
	}
	return l.Words[i-1].EndByte
}

var (
	lrcTimestamp     = regexp.MustCompile(`\[(\d+):([0-5]?\d)(?:[.:](\d{1,3}))?\]`)
	lrcOffset        = regexp.MustCompile(`(?i)\[offset:\s*([+-]?\d+)\s*\]`)
	lrcMetadata      = regexp.MustCompile(`(?i)^\[(?:ti|ar|al|by|re|ve|length|offset|au|title|artist|album):[^\]]*\]$`)
	lrcWordTimestamp = regexp.MustCompile(`(?:<\d+:[0-5]?\d(?:[.:]\d{1,3})?>|\[\d+:[0-5]?\d(?:[.:]\d{1,3})?\])`)
)

// ParseLyrics handles ordinary LRC, repeated timestamps, offset metadata,
// same-time translations, BOM and untimed text. It performs no network access.
// Excessive inputs are rejected rather than retained in player state.
func ParseLyrics(raw string) []Line {
	if len(raw) > 2*maxLyricsBytes {
		return nil
	}
	raw = strings.TrimPrefix(raw, "\ufeff")
	offset := 0
	if match := lrcOffset.FindStringSubmatch(raw); len(match) == 2 {
		if value, err := strconv.Atoi(match[1]); err == nil && value >= -86400000 && value <= 86400000 {
			offset = value
		}
	}
	byTime := map[int]int{}
	result := []Line{}
	plain := []Line{}
	for text := range strings.SplitSeq(raw, "\n") {
		text = strings.TrimSpace(text)
		if text == "" || lrcMetadata.MatchString(text) {
			continue
		}
		if len(text) > 64<<10 || len(result)+len(plain) >= 32768 {
			return nil
		}
		times, original := splitLRCLine(text)
		if len(times) == 0 {
			plain = append(plain, Line{Text: text})
			continue
		}
		body := strings.TrimSpace(lrcWordTimestamp.ReplaceAllString(original, ""))
		if body == "" {
			continue
		}
		if len(times) > 512 || len(times)+len(result) > 32768 {
			return nil
		}
		words := wordStarts(original, body, times[0])
		for _, at := range times {
			at -= offset
			if index, ok := byTime[at]; ok {
				line := &result[index]
				if line.Text != body && strings.Count(line.Translation, "\n") < 7 && !slices.Contains(strings.Split(line.Translation, "\n"), body) {
					if line.Translation != "" {
						line.Translation += "\n"
					}
					line.Translation += body
				}
				continue
			}
			byTime[at] = len(result)
			result = append(result, Line{MS: at, Text: body, Words: words})
		}
	}
	if len(result) == 0 {
		return plain
	}
	slices.SortFunc(result, func(a, b Line) int { return cmp.Compare(a.MS, b.MS) })
	return result
}

func parseLRCLine(text string) ([]int, string) {
	times, text := splitLRCLine(text)
	return times, strings.TrimSpace(lrcWordTimestamp.ReplaceAllString(text, ""))
}

func splitLRCLine(text string) ([]int, string) {
	times := []int{}
	for {
		if len(text) == 0 || text[0] != '[' {
			break
		}
		match := lrcTimestamp.FindStringSubmatchIndex(text)
		if len(match) == 0 || match[0] != 0 {
			break
		}
		minutes, err := strconv.Atoi(text[match[2]:match[3]])
		if err != nil || minutes > 1440 {
			break
		}
		seconds, _ := strconv.Atoi(text[match[4]:match[5]])
		fraction := ""
		if match[6] >= 0 {
			fraction = text[match[6]:match[7]]
		}
		fraction += strings.Repeat("0", 3-len(fraction))
		millis, _ := strconv.Atoi(fraction)
		times = append(times, minutes*60000+seconds*1000+millis)
		text = strings.TrimSpace(text[match[1]:])
	}
	return times, text
}

func wordStarts(raw, body string, base int) []Word {
	if !strings.ContainsAny(raw, "<[") {
		return nil
	}
	marks := lrcWordTimestamp.FindAllStringIndex(raw, 513)
	if len(marks) == 0 || len(marks) > 512 {
		return nil
	}
	words := make([]Word, 0, len(marks))
	cursor, at, offset := 0, 0, 0
	add := func(part string) {
		if offset == 0 {
			part = strings.TrimLeft(part, " \t\r\n\u3000")
		}
		end := min(len(body), offset+len(part))
		if end <= offset {
			return
		}
		if part[:end-offset] != body[offset:end] {
			offset = -1
			return
		}
		offset = end
		if len(words) > 0 && words[len(words)-1].AfterMS == at {
			words[len(words)-1].EndByte = offset
		} else {
			words = append(words, Word{at, offset})
		}
	}
	for _, mark := range marks {
		add(raw[cursor:mark[0]])
		if offset < 0 {
			return nil
		}
		stamp := raw[mark[0]+1 : mark[1]-1]
		times, _ := splitLRCLine("[" + stamp + "]")
		if len(times) != 1 || times[0]-base < at {
			return nil
		}
		at, cursor = times[0]-base, mark[1]
	}
	add(raw[cursor:])
	if len(words) < 2 || offset != len(body) {
		return nil
	}
	return words
}

func hasTimedText(raw string) bool {
	for text := range strings.SplitSeq(strings.TrimPrefix(raw, "\ufeff"), "\n") {
		if times, body := parseLRCLine(strings.TrimSpace(text)); len(times) > 0 && body != "" {
			return true
		}
	}
	return false
}

func hasLyricText(raw string) bool {
	for text := range strings.SplitSeq(raw, "\n") {
		text = strings.TrimSpace(text)
		if text == "" || lrcMetadata.MatchString(text) {
			continue
		}
		_, body := parseLRCLine(text)
		if body != "" {
			return true
		}
	}
	return false
}
