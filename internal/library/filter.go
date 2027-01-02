package library

import (
	"cmp"
	"path"
	"slices"
	"strings"
	"time"
)

// Filter combines all nonempty criteria. Folder includes descendants with a
// directory boundary, while missing years never satisfy a requested year range.
type Filter struct {
	Artist    string `json:"artist,omitempty"`
	Album     string `json:"album,omitempty"`
	Genre     string `json:"genre,omitempty"`
	Folder    string `json:"folder,omitempty"`
	MinYear   int    `json:"minYear,omitempty"`
	MaxYear   int    `json:"maxYear,omitempty"`
	MinPlays  int    `json:"minPlays,omitempty"`
	Days      int    `json:"days,omitempty"`
	LikedOnly bool   `json:"likedOnly,omitempty"`
}

// Apply leaves all inputs unchanged. With MinPlays it orders matches by play
// count descending; otherwise it retains library order, including stable ties.
func (filter Filter) Apply(all []Track, likes map[string]bool, plays map[string]int) []Track {
	return filter.ApplyAt(all, likes, plays, time.Now())
}

// ApplyAt uses the same rolling 24-hour periods as the previous client.
// Supplying the clock keeps the preview and saved rule consistent.
func (filter Filter) ApplyAt(all []Track, likes map[string]bool, plays map[string]int, now time.Time) []Track {
	out := make([]Track, 0)
	if filter.Days < 0 || filter.Days > 9999 {
		return out
	}
	earliest := now.Add(-time.Duration(filter.Days) * 24 * time.Hour).UnixMilli()
	minimum, maximum := max(0, filter.MinYear), max(0, filter.MaxYear)
	if minimum > 0 && maximum > 0 && minimum > maximum {
		return out
	}
	artist, album, genre := normalized(filter.Artist), normalized(filter.Album), normalized(filter.Genre)
	folder := strings.TrimSpace(filter.Folder)
	if folder != "" {
		folder = path.Clean(strings.ReplaceAll(folder, "\\", "/"))
	}
	for _, track := range all {
		if filter.Days > 0 && track.Added < earliest || filter.LikedOnly && !likes[track.ID] || plays[track.ID] < max(0, filter.MinPlays) {
			continue
		}
		if artist != "" && !strings.Contains(normalized(track.Artist), artist) {
			continue
		}
		if album != "" && normalized(track.Album) != album {
			continue
		}
		if genre != "" {
			matches := false
			for _, value := range strings.FieldsFunc(track.Genre, func(character rune) bool { return strings.ContainsRune(";/,|、", character) }) {
				if normalized(value) == genre {
					matches = true
					break
				}
			}
			if !matches {
				continue
			}
		}
		if (minimum > 0 || maximum > 0) && (track.Year <= 0 || track.Year < minimum || maximum > 0 && track.Year > maximum) {
			continue
		}
		if folder != "" {
			if track.Path == "" || strings.HasPrefix(track.Path, "content:") {
				continue
			}
			parent := path.Dir(strings.ReplaceAll(track.Path, "\\", "/"))
			if folder == "/" {
				if !strings.HasPrefix(parent, "/") {
					continue
				}
			} else if parent != folder && !strings.HasPrefix(parent, strings.TrimSuffix(folder, "/")+"/") {
				continue
			}
		}
		out = append(out, track)
	}
	if filter.MinPlays > 0 {
		slices.SortStableFunc(out, func(a, b Track) int { return cmp.Compare(plays[b.ID], plays[a.ID]) })
	}
	return out
}
