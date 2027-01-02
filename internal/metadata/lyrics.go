// Package metadata provides bounded track metadata and lyrics operations.
package metadata

import (
	"cmp"
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

const maxLyricsBytes = 1024 * 1024
const providerUserAgent = "OmniMusic/1.1.0 (https://github.com/daemonx666/omnimusic)"

var (
	ErrLyricsUnavailable     = errors.New("lyrics service unavailable")
	ErrLyricsInvalidResponse = errors.New("invalid lyrics service response")
	ErrLyricsRateLimited     = errors.New("lyrics service rate limited")
)

// LyricsHTTPError intentionally excludes the request URI and remote body.
// StatusCode and RetryAfter support a useful UI message without exposing metadata.
type LyricsHTTPError struct {
	StatusCode int
	RetryAfter time.Duration
}

func (e *LyricsHTTPError) Error() string {
	return fmt.Sprintf("lyrics service HTTP %d", e.StatusCode)
}

func (e *LyricsHTTPError) Unwrap() error {
	if e.StatusCode == http.StatusTooManyRequests {
		return ErrLyricsRateLimited
	}
	return ErrLyricsUnavailable
}

type LyricCandidate struct {
	Title, Artist, Album, LRC string
	// Source identifies this individual result, including in mixed manual searches.
	Source            string
	DurationMS        int
	Synced, Confident bool
}

// LyricsClient is ready to use at its zero value. Only Search starts network
// requests; no background lookup or telemetry is performed. Reuse one instance
// to honor server cooldowns. Set optional fields before its first use.
type LyricsClient struct {
	// Transport is an optional trusted test/application transport. The default
	// uses normal HTTPS certificate verification, with redirects disabled.
	Transport http.RoundTripper
	// Timeout can shorten the default eight-second per-request deadline.
	Timeout time.Duration

	mu              sync.Mutex
	gate            chan struct{}
	nextAt, retryAt time.Time
}

// Search returns at most 20 matches, best first. Confident requires matching
// title, all credited artists and recording version, corroborated by duration
// (within two seconds), or by album when no duration evidence is available.
// Inferred filename artists and partial artist matches require manual selection.
func (c *LyricsClient) Search(ctx context.Context, title, artist, album string, durationMS int) ([]LyricCandidate, error) {
	ctx, cancel := context.WithTimeout(ctx, 26*time.Second)
	defer cancel()
	c.mu.Lock()
	if c.gate == nil {
		c.gate = make(chan struct{}, 1)
	}
	gate := c.gate
	c.mu.Unlock()
	select {
	case gate <- struct{}{}:
		defer func() { <-gate }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	title, artist, album = safeTag(title), safeTag(artist), safeTag(album)
	if unknownTag(title) {
		return []LyricCandidate{}, nil
	}
	if unknownTag(artist) {
		artist = ""
	}
	if unknownTag(album) {
		album = ""
	}
	knownArtist := artist != ""
	if parts := artistTitleSeparator.Split(title, -1); len(parts) == 2 {
		switch {
		case artist == "":
			artist, title = parts[0], parts[1]
		case normalized(parts[0]) == normalized(artist):
			title = parts[1]
		case normalized(parts[1]) == normalized(artist):
			title = parts[0]
		}
	}
	if strings.TrimSpace(title) == "" {
		return []LyricCandidate{}, nil
	}
	wanted := identify(title, artist)
	if wanted.title == "" {
		return []LyricCandidate{}, nil
	}
	queries := []url.Values{{"track_name": {title}}}
	if artist != "" {
		queries[0].Set("artist_name", artist)
	}
	base := baseTitle(title)
	if normalized(base) != normalized(title) {
		query := url.Values{"track_name": {base}}
		if artist != "" {
			query.Set("artist_name", artist)
		}
		queries = append(queries, query)
	}
	if artist != "" {
		queries = append(queries, url.Values{"track_name": {base}})
	}

	seenQueries := map[string]bool{}
	found := map[string]lyricMatch{}
	var lastErr error
	for _, query := range queries {
		if seenQueries[query.Encode()] {
			continue
		}
		seenQueries[query.Encode()] = true
		records, err := c.lookup(ctx, query)
		if err != nil {
			lastErr = err
			break
		}
		confident := false
		for _, record := range records[:min(40, len(records))] {
			match, ok := matchLyric(record, wanted, album, durationMS, knownArtist)
			if !ok {
				continue
			}
			v := match.value
			key := strings.Join([]string{v.Title, v.Artist, v.Album, strconv.Itoa(v.DurationMS), v.LRC}, "\x00")
			found[key] = match
			confident = confident || v.Confident
		}
		if confident {
			break
		}
	}
	// Cancellation must remain cancellation even when earlier queries found
	// partial results. Ordinary fallback failures may preserve useful matches.
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(found) == 0 && lastErr != nil {
		return nil, lastErr
	}
	matches := make([]lyricMatch, 0, len(found))
	for _, match := range found {
		matches = append(matches, match)
	}
	slices.SortFunc(matches, func(a, b lyricMatch) int {
		if order := cmp.Compare(b.score, a.score); order != 0 {
			return order
		}
		if order := strings.Compare(a.value.Title, b.value.Title); order != 0 {
			return order
		}
		if order := strings.Compare(a.value.Artist, b.value.Artist); order != 0 {
			return order
		}
		return strings.Compare(a.value.Album, b.value.Album)
	})
	result := make([]LyricCandidate, 0, min(20, len(matches)))
	for _, match := range matches[:min(20, len(matches))] {
		result = append(result, match.value)
	}
	return result, nil
}

func (c *LyricsClient) lookup(ctx context.Context, query url.Values) ([]jsontext.Value, error) {
	if time.Now().Before(c.retryAt) {
		return nil, &LyricsHTTPError{StatusCode: http.StatusTooManyRequests, RetryAfter: time.Until(c.retryAt)}
	}
	if wait := time.Until(c.nextAt); wait > 0 {
		timer := time.NewTimer(wait)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	timeout := c.Timeout
	if timeout <= 0 || timeout > 8*time.Second {
		timeout = 8 * time.Second
	}
	requestCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	uri := url.URL{Scheme: "https", Host: "lrclib.net", Path: "/api/search", RawQuery: query.Encode()}
	req, err := http.NewRequestWithContext(requestCtx, http.MethodGet, uri.String(), nil)
	if err != nil {
		return nil, ErrLyricsUnavailable
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", providerUserAgent)
	client := http.Client{Transport: c.Transport, Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	resp, err := client.Do(req)
	c.nextAt = time.Now().Add(250 * time.Millisecond)
	if err != nil {
		if requestCtx.Err() != nil {
			return nil, requestCtx.Err()
		}
		return nil, ErrLyricsUnavailable
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusServiceUnavailable {
		retry := 30 * time.Second
		if seconds, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && seconds > 0 {
			// Bound overflow while retaining even very long server cooldowns.
			retry = max(retry, time.Duration(min(seconds, 31536000))*time.Second)
		} else if until, err := http.ParseTime(resp.Header.Get("Retry-After")); err == nil {
			retry = max(retry, time.Until(until))
		}
		c.retryAt = time.Now().Add(retry)
		return nil, &LyricsHTTPError{StatusCode: resp.StatusCode, RetryAfter: retry}
	}
	if resp.StatusCode == http.StatusNotFound {
		return nil, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &LyricsHTTPError{StatusCode: resp.StatusCode}
	}
	kind := strings.ToLower(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]))
	if kind != "application/json" && !strings.HasSuffix(kind, "+json") {
		return nil, ErrLyricsInvalidResponse
	}
	if resp.ContentLength > maxLyricsBytes {
		return nil, ErrLyricsInvalidResponse
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxLyricsBytes+1))
	if err != nil {
		if requestCtx.Err() != nil {
			return nil, requestCtx.Err()
		}
		return nil, ErrLyricsUnavailable
	}
	if len(data) > maxLyricsBytes || !utf8.Valid(data) {
		return nil, ErrLyricsInvalidResponse
	}
	var records []jsontext.Value
	if err := json.Unmarshal(data, &records); err != nil || records == nil {
		return nil, ErrLyricsInvalidResponse
	}
	return records, nil
}

type lyricRecord struct {
	Title        string  `json:"trackName"`
	Name         string  `json:"name"`
	Artist       string  `json:"artistName"`
	Album        string  `json:"albumName"`
	Duration     float64 `json:"duration"`
	Instrumental bool    `json:"instrumental"`
	Synced       string  `json:"syncedLyrics"`
	Plain        string  `json:"plainLyrics"`
}

type lyricMatch struct {
	value LyricCandidate
	score int
}
type trackIdentity struct {
	title, version, artists string
	artistSet               map[string]bool
}

func matchLyric(raw jsontext.Value, wanted trackIdentity, album string, durationMS int, knownArtist bool) (lyricMatch, bool) {
	var record lyricRecord
	if err := json.Unmarshal(raw, &record); err != nil || record.Instrumental {
		return lyricMatch{}, false
	}
	title := strings.TrimSpace(cmp.Or(record.Title, record.Name))
	if title == "" {
		return lyricMatch{}, false
	}
	identity := identify(title, record.Artist)
	exactTitle := identity.title == wanted.title
	if !exactTitle && !relatedTitle(identity.title, wanted.title) {
		return lyricMatch{}, false
	}
	exactArtist := wanted.artists != "" && identity.artists == wanted.artists
	partialArtist := false
	for artist := range identity.artistSet {
		partialArtist = partialArtist || wanted.artistSet[artist]
	}
	exactVersion := identity.version == wanted.version
	albumMatch := album != "" && normalized(album) == normalized(record.Album)
	candidateDuration := 0
	if record.Duration > 0 && record.Duration <= 86400 && !math.IsNaN(record.Duration) && !math.IsInf(record.Duration, 0) {
		candidateDuration = int(math.Round(record.Duration * 1000))
	}
	timed := durationMS > 0 && candidateDuration > 0
	delta := math.Abs(float64(durationMS) - float64(candidateDuration))
	lrc := strings.TrimSpace(record.Synced)
	synced := hasTimedText(lrc)
	if !synced {
		lrc = strings.TrimSpace(cmp.Or(record.Plain, record.Synced))
	}
	if lrc == "" || !hasLyricText(lrc) {
		return lyricMatch{}, false
	}
	confident := knownArtist && exactTitle && exactArtist && exactVersion && ((durationMS > 0 && timed && delta <= 2000) || (durationMS <= 0 && albumMatch))
	score := 0
	if confident {
		score += 1000
	}
	if exactTitle {
		score += 120
	} else {
		score += 30
	}
	if exactArtist {
		score += 70
	} else if partialArtist {
		score += 30
	}
	if exactVersion {
		score += 25
	} else {
		score -= 40
	}
	if albumMatch {
		score += 12
	}
	if timed {
		switch {
		case delta <= 2000:
			score += 30
		case delta <= 5000:
			score += 15
		case delta > 10000:
			score -= 30
		}
	}
	if synced {
		score += 5
	}
	return lyricMatch{LyricCandidate{Title: title, Artist: strings.TrimSpace(record.Artist), Album: strings.TrimSpace(record.Album), LRC: lrc, Source: "LRCLIB", DurationMS: candidateDuration, Synced: synced, Confident: confident}, score}, true
}

var (
	artistTitleSeparator = regexp.MustCompile(`\s+[-–—]\s+`)
	featuredArtists      = regexp.MustCompile(`(?i)[（(\[【]\s*(?:feat\.?|featuring|ft\.?)\s+([^）)\]】]+)[）)\]】]`)
	artistSeparator      = regexp.MustCompile(`(?i)\s+(?:feat\.?|featuring|ft\.?|x|and)\s+|[&,;/、，；＋+]`)
	versionParts         = regexp.MustCompile(`[（(\[【]([^）)\]】]*)[）)\]】]|\s+[-–—]\s+(.+)$`)
	versionWords         = regexp.MustCompile(`(?i)\b(?:live|cover|remix|acoustic|instrumental|remaster(?:ed)?|version|radio edit)\b|现场|翻唱|伴奏|重制|演唱会|不插电`)
)

func identify(title, artist string) trackIdentity {
	// Explicit featured credits belong to the recording identity even when
	// one catalog places them in the title and another in the artist field.
	for _, credit := range featuredArtists.FindAllStringSubmatch(title, -1) {
		artist += " & " + credit[1]
	}
	title = featuredArtists.ReplaceAllString(title, "")
	artists := map[string]bool{}
	for _, part := range artistSeparator.Split(strings.ToLower(artist), -1) {
		if name := normalized(part); name != "" {
			artists[name] = true
		}
	}
	names := make([]string, 0, len(artists))
	for name := range artists {
		names = append(names, name)
	}
	slices.Sort(names)
	versions := []string{}
	for _, part := range versionParts.FindAllStringSubmatch(title, -1) {
		text := cmp.Or(part[1], part[2])
		if versionWords.MatchString(text) {
			versions = append(versions, normalized(text))
		}
	}
	slices.Sort(versions)
	return trackIdentity{normalized(baseTitle(title)), strings.Join(versions, "|"), strings.Join(names, "|"), artists}
}

func baseTitle(title string) string {
	title = featuredArtists.ReplaceAllString(title, "")
	return strings.TrimSpace(versionParts.ReplaceAllStringFunc(title, func(part string) string {
		if versionWords.MatchString(part) {
			return ""
		}
		return part
	}))
}

func relatedTitle(a, b string) bool {
	if a == "" || b == "" || (!strings.Contains(a, b) && !strings.Contains(b, a)) {
		return false
	}
	la, lb := utf8.RuneCountInString(a), utf8.RuneCountInString(b)
	return float64(min(la, lb))/float64(max(la, lb)) >= .65
}

func normalized(text string) string {
	text = norm.NFC.String(text)
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) || unicode.IsPunct(r) || unicode.IsSymbol(r) {
			return -1
		}
		return unicode.ToLower(r)
	}, text)
}

func unknownTag(text string) bool {
	switch normalized(text) {
	case "", "unknown", "unknownartist", "unknownalbum", "untitled", "未知", "未知艺术家", "未知歌手", "未知专辑", "未知标题":
		return true
	}
	return false
}

func safeTag(text string) string {
	text = strings.TrimSpace(text)
	if !utf8.ValidString(text) || utf8.RuneCountInString(text) > 240 || strings.HasPrefix(text, "/") || strings.HasPrefix(text, "~") || strings.ContainsAny(text, "\\\x00\n\r\t") || strings.Contains(text, "://") {
		return ""
	}
	if len(text) >= 2 && text[1] == ':' && ((text[0] >= 'A' && text[0] <= 'Z') || (text[0] >= 'a' && text[0] <= 'z')) {
		return ""
	}
	for _, r := range text {
		if unicode.IsControl(r) {
			return ""
		}
	}
	return text
}
