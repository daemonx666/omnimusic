package metadata

import (
	"context"
	"errors"
	"time"
)

// ManualQuery prepares editable fields without changing the library or the
// evidence used by automatic matching. Only split an unambiguous filename.
func ManualQuery(title, artist, album string) (string, string, string) {
	title, artist, album = alternateQueryTags(title, artist, album)
	if parts := artistTitleSeparator.Split(title, -1); len(parts) == 2 {
		left, right := parts[0], parts[1]
		if !unknownTag(left) && !unknownTag(right) && safeTag(left) != "" && safeTag(right) != "" {
			switch {
			case artist == "":
				title, artist = right, left
			case normalized(artist) == normalized(left):
				title = right
			case normalized(artist) == normalized(right):
				title = left
			}
		}
	}
	return title, artist, album
}

// Artwork is a bounded, validated preview. The client chooses what to keep.
type Artwork struct {
	Candidate CoverCandidate
	Data      []byte
	Source    string
}

// FindArtwork runs only in response to an explicit search. A busy or
// incomplete catalog must not hide the manual alternative.
func (c *CoverClient) FindArtwork(ctx context.Context, title, artist, album string, durationMS int, show func(Artwork)) error {
	primary, stop := context.WithTimeout(ctx, 11*time.Second)
	defer stop()
	hits, err := c.Search(primary, title, artist, album, durationMS)
	n := 0
	for _, hit := range hits {
		if primary.Err() != nil {
			break
		}
		data, e := c.Download(primary, hit)
		if e != nil {
			err = e
			continue
		}
		show(Artwork{hit, data, "Cover Art Archive"})
		n++
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if n > 0 {
		return nil
	}
	stop()
	alternate, data, e := c.Preview(ctx, title, artist, album)
	if e != nil {
		return errors.Join(err, e)
	}
	if len(data) == 0 {
		return err
	}
	show(Artwork{alternate, data, "LrcAPI"})
	return nil
}

// FindLyrics consults the manual alternative whenever the primary source has
// no confident recording match. Independently identified manual alternatives
// precede uncertain primary hits; no primary result is discarded. Source on
// each candidate is authoritative; the string result summarizes all sources
// for older callers. Automatic matching continues to use Search alone.
func (c *LyricsClient) FindLyrics(ctx context.Context, title, artist, album string, durationMS int) ([]LyricCandidate, string, error) {
	primary, stop := context.WithTimeout(ctx, 11*time.Second)
	hits, primaryErr := c.Search(primary, title, artist, album, durationMS)
	stop()
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	confident := false
	for index := range hits {
		hits[index].Source = "LRCLIB"
		confident = confident || hits[index].Confident
	}
	if confident {
		return hits, "LRCLIB", nil
	}
	more, alternateErr := c.Alternatives(ctx, title, artist, album, durationMS)
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	result := make([]LyricCandidate, 0, len(more)+len(hits))
	for _, candidate := range more {
		candidate.Source = "LrcAPI"
		candidate.Confident = false
		result = append(result, candidate)
	}
	result = append(result, hits...)
	if len(result) > 0 {
		source := "LRCLIB"
		if len(more) > 0 {
			source = "LrcAPI"
			if len(hits) > 0 {
				source += " · LRCLIB"
			}
		}
		return result, source, nil
	}
	return nil, "", errors.Join(primaryErr, alternateErr)
}
