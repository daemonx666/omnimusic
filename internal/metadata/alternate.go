package metadata

import (
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// These legacy endpoints are explicit manual alternatives. Neither method
// stores a result, changes a binding, nor invokes another provider implicitly.
var alternateLimiter = struct {
	gate      chan struct{}
	nextAt    time.Time
	cooldowns map[string]time.Time
}{gate: make(chan struct{}, 1), cooldowns: make(map[string]time.Time)}

var (
	alternateArtworkHost = regexp.MustCompile(`^is[1-9]-ssl\.mzstatic\.com$`)
	alternateArtworkPath = regexp.MustCompile(`^/image/thumb/Music[0-9]*/v[0-9]+/[A-Za-z0-9_./-]+/[0-9]{2,4}x[0-9]{2,4}bb(?:-[0-9]+)?\.(?:jpg|png)$`)
	alternateHTML        = regexp.MustCompile(`(?i)<\s*/?\s*[a-z!][a-z0-9!:-]*(?:\s[^<>]*)?>`)
	alternateTags        = regexp.MustCompile(`(?i)\[(ti|title|ar|artist|al|album):([^\]\r\n]{0,240})\]`)
	errAlternateUnsafe   = errors.New("unsafe alternate service response")
	errAlternateResponse = errors.New("invalid alternate service response")
)

type alternateReply struct {
	data           []byte
	kind, finalURL string
	status         int
	retryAfter     time.Duration
}

// Preview retrieves a manually reviewable image from the legacy LrcAPI cover
// endpoint. Its provider does not supply independently verifiable artwork
// identity, so Confident is always false. Confirm with the user before passing
// the returned bytes to SaveCover. A 404 returns a zero candidate and no error.
// Download does not accept this candidate URL; use the already validated bytes.
func (c *CoverClient) Preview(ctx context.Context, title, artist, album string) (CoverCandidate, []byte, error) {
	if err := ctx.Err(); err != nil {
		return CoverCandidate{}, nil, err
	}
	title, artist, album = alternateQueryTags(title, artist, album)
	if unknownTag(title) && unknownTag(album) {
		return CoverCandidate{}, nil, nil
	}
	query := url.Values{}
	if title != "" {
		query.Set("title", title)
	}
	if artist != "" {
		query.Set("artist", artist)
	}
	if album != "" {
		query.Set("album", album)
	}
	uri := url.URL{Scheme: "https", Host: "api.lrc.cx", Path: "/cover", RawQuery: query.Encode()}
	reply, err := fetchAlternative(ctx, c.Transport, c.Timeout, uri, maxCoverBytes, true)
	if err != nil {
		switch {
		case errors.Is(err, errAlternateUnsafe):
			return CoverCandidate{}, nil, ErrCoverUnsafeURL
		case errors.Is(err, errAlternateResponse):
			return CoverCandidate{}, nil, ErrCoverInvalidResponse
		case errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded):
			return CoverCandidate{}, nil, err
		default:
			return CoverCandidate{}, nil, ErrCoverUnavailable
		}
	}
	if reply.status == http.StatusNotFound {
		return CoverCandidate{}, nil, nil
	}
	if reply.status != http.StatusOK {
		return CoverCandidate{}, nil, &CoverHTTPError{StatusCode: reply.status, RetryAfter: reply.retryAfter}
	}
	if reply.kind != "image/jpeg" && reply.kind != "image/jpg" && reply.kind != "image/png" && reply.kind != "application/octet-stream" {
		return CoverCandidate{}, nil, ErrCoverInvalidImage
	}
	if err := ctx.Err(); err != nil {
		return CoverCandidate{}, nil, err
	}
	if _, err := validateCover(reply.data); err != nil {
		return CoverCandidate{}, nil, err
	}
	if err := ctx.Err(); err != nil {
		return CoverCandidate{}, nil, err
	}
	return CoverCandidate{Title: title, Artist: artist, Album: album, URL: reply.finalURL, Confident: false}, reply.data, nil
}

// Alternatives explicitly asks the legacy /jsonapi endpoint for manual lyric
// choices. The documented response is an array of title/artist/album/lyrics
// objects. Some upstream adapters echo the request title rather than the actual
// recording title. Independent lyric title tags or an explicit track/metadata
// identity object must therefore corroborate the result. A top-level echoed
// title, opaque ID or request parameters alone never establish identity.
func (c *LyricsClient) Alternatives(ctx context.Context, title, artist, album string, durationMS int) ([]LyricCandidate, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	title, artist, album = alternateQueryTags(title, artist, album)
	if unknownTag(title) || unknownTag(artist) {
		return []LyricCandidate{}, nil
	}
	if parts := artistTitleSeparator.Split(title, -1); len(parts) == 2 {
		if normalized(parts[0]) == normalized(artist) {
			title = parts[1]
		} else if normalized(parts[1]) == normalized(artist) {
			title = parts[0]
		}
	}
	wanted := identify(title, artist)
	if wanted.title == "" || wanted.artists == "" {
		return []LyricCandidate{}, nil
	}
	query := url.Values{"title": {title}, "artist": {artist}}
	if album != "" {
		query.Set("album", album)
	}
	uri := url.URL{Scheme: "https", Host: "api.lrc.cx", Path: "/jsonapi", RawQuery: query.Encode()}
	reply, err := fetchAlternative(ctx, c.Transport, c.Timeout, uri, maxLyricsBytes, false)
	if err != nil {
		switch {
		case errors.Is(err, errAlternateResponse) || errors.Is(err, errAlternateUnsafe):
			return nil, ErrLyricsInvalidResponse
		case errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded):
			return nil, err
		default:
			return nil, ErrLyricsUnavailable
		}
	}
	if reply.status == http.StatusNotFound {
		return []LyricCandidate{}, nil
	}
	if reply.status != http.StatusOK {
		return nil, &LyricsHTTPError{StatusCode: reply.status, RetryAfter: reply.retryAfter}
	}
	if reply.kind != "application/json" && !strings.HasSuffix(reply.kind, "+json") {
		return nil, ErrLyricsInvalidResponse
	}
	var records []jsontext.Value
	if err := json.Unmarshal(reply.data, &records); err != nil || records == nil {
		return nil, ErrLyricsInvalidResponse
	}
	result := []LyricCandidate{}
	seen := map[string]bool{}
	for _, raw := range records[:min(40, len(records))] {
		candidate, ok := alternateLyric(raw, wanted, durationMS)
		if !ok || seen[candidate.LRC] {
			continue
		}
		seen[candidate.LRC] = true
		result = append(result, candidate)
		if len(result) == 20 {
			break
		}
	}
	return result, nil
}

func alternateQueryTags(title, artist, album string) (string, string, string) {
	title, artist, album = safeTag(title), safeTag(artist), safeTag(album)
	if unknownTag(title) {
		title = ""
	}
	if unknownTag(artist) {
		artist = ""
	}
	if unknownTag(album) {
		album = ""
	}
	return title, artist, album
}

// An optional track/metadata object explicitly describes the matched recording,
// independently of the legacy top-level query title. Both actual title and
// artist are required; absent extensions retain the embedded-title requirement.
// These optional extensions are not assumed to exist in deployed /jsonapi.
type alternateRecording struct {
	Title  string `json:"title"`
	Artist string `json:"artist"`
	Album  string `json:"album"`
}

func alternateLyric(raw jsontext.Value, wanted trackIdentity, durationMS int) (LyricCandidate, bool) {
	var record struct {
		Title    string              `json:"title"`
		Artist   string              `json:"artist"`
		Album    string              `json:"album"`
		Lyrics   string              `json:"lyrics"`
		Track    *alternateRecording `json:"track"`
		Metadata *alternateRecording `json:"metadata"`
	}
	if json.Unmarshal(raw, &record) != nil {
		return LyricCandidate{}, false
	}
	independent := false
	for _, actual := range []*alternateRecording{record.Track, record.Metadata} {
		if actual == nil {
			continue
		}
		if unknownTag(actual.Title) || unknownTag(actual.Artist) {
			continue
		}
		if !sameAlternateRecording(actual.Title, actual.Artist, wanted) {
			return LyricCandidate{}, false
		}
		// Fill missing fields only from returned independent metadata, never from
		// the request. Conflicting provider identities remain a rejection.
		if unknownTag(record.Title) {
			record.Title = actual.Title
		}
		if unknownTag(record.Artist) {
			record.Artist = actual.Artist
		}
		if record.Album == "" {
			record.Album = actual.Album
		}
		if actual.Album != "" && record.Album != "" && normalized(actual.Album) != normalized(record.Album) {
			return LyricCandidate{}, false
		}
		independent = true
	}
	title, artist := strings.TrimSpace(record.Title), strings.TrimSpace(record.Artist)
	if unknownTag(title) || unknownTag(artist) || !sameAlternateRecording(title, artist, wanted) {
		return LyricCandidate{}, false
	}
	lrc := strings.TrimSpace(strings.TrimPrefix(record.Lyrics, "\ufeff"))
	if lrc == "" || len(lrc) > maxLyricsBytes || !utf8.ValidString(lrc) || strings.ContainsRune(lrc, 0) || alternateHTML.MatchString(html.UnescapeString(lrc)) {
		return LyricCandidate{}, false
	}
	tags := map[string]string{}
	for _, match := range alternateTags.FindAllStringSubmatch(lrc, -1) {
		key, value := strings.ToLower(match[1]), strings.TrimSpace(match[2])
		switch key {
		case "title":
			key = "ti"
		case "artist":
			key = "ar"
		case "album":
			key = "al"
		}
		if old, exists := tags[key]; exists && normalized(old) != normalized(value) {
			return LyricCandidate{}, false
		}
		tags[key] = value
	}
	if value := tags["ti"]; value != "" {
		if !sameAlternateRecording(value, artist, wanted) {
			return LyricCandidate{}, false
		}
		independent = true
	}
	if !independent {
		return LyricCandidate{}, false
	}
	if value := tags["ar"]; value != "" && !sameAlternateRecording(title, value, wanted) {
		return LyricCandidate{}, false
	}
	if value := tags["al"]; value != "" && record.Album != "" && normalized(value) != normalized(record.Album) {
		return LyricCandidate{}, false
	}
	lines := ParseLyrics(alternateTags.ReplaceAllString(lrc, ""))
	if len(lines) == 0 {
		return LyricCandidate{}, false
	}
	var body strings.Builder
	for _, line := range lines {
		if durationMS > 0 && float64(line.MS) > float64(durationMS)+5000 {
			return LyricCandidate{}, false
		}
		body.WriteString(line.Text)
		body.WriteString("\n")
	}
	if alternateErrorText(body.String()) {
		return LyricCandidate{}, false
	}
	return LyricCandidate{Title: title, Artist: artist, Album: strings.TrimSpace(record.Album), LRC: lrc, Source: "LrcAPI", Synced: hasTimedText(lrc), Confident: false}, true
}

func sameAlternateRecording(title, artist string, wanted trackIdentity) bool {
	identity := identify(title, artist)
	return identity.title == wanted.title && identity.version == wanted.version && identity.artists == wanted.artists
}

func alternateErrorText(value string) bool {
	value = normalized(value)
	if value == "" {
		return true
	}
	for _, marker := range []string{"lyricsnotfound", "lyricnotfound", "nolyrics", "notfound", "accessdenied", "forbidden", "internalservererror", "badgateway", "serviceunavailable", "未找到歌词", "暂无歌词", "没有找到歌词", "歌词不存在", "请求失败", "接口错误", "服务错误", "纯音乐请欣赏"} {
		if strings.Contains(value, marker) {
			return true
		}
	}
	return value == "error" || value == "404" || value == "500" || value == "null" || value == "false"
}

func fetchAlternative(ctx context.Context, transport http.RoundTripper, timeout time.Duration, uri url.URL, limit int64, cover bool) (alternateReply, error) {
	if err := ctx.Err(); err != nil {
		return alternateReply{}, err
	}
	if uri.Scheme != "https" || uri.Host != "api.lrc.cx" || uri.User != nil || uri.Fragment != "" || (uri.Path != "/cover" && uri.Path != "/jsonapi") {
		return alternateReply{}, errAlternateUnsafe
	}
	if timeout <= 0 || timeout > 8*time.Second {
		timeout = 8 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	select {
	case alternateLimiter.gate <- struct{}{}:
	case <-ctx.Done():
		return alternateReply{}, ctx.Err()
	}
	requested := false
	defer func() {
		if requested {
			alternateLimiter.nextAt = time.Now().Add(250 * time.Millisecond)
		}
		<-alternateLimiter.gate
	}()
	if wait := time.Until(alternateLimiter.cooldowns[uri.Path]); wait > 0 {
		return alternateReply{status: http.StatusTooManyRequests, retryAfter: wait}, nil
	}
	if delay := time.Until(alternateLimiter.nextAt); delay > 0 {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return alternateReply{}, ctx.Err()
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, uri.String(), nil)
	if err != nil {
		return alternateReply{}, errAlternateUnsafe
	}
	req.Header.Set("User-Agent", providerUserAgent)
	if cover {
		req.Header.Set("Accept", "image/jpeg, image/png")
	} else {
		req.Header.Set("Accept", "application/json")
	}
	client := http.Client{Transport: transport, Timeout: timeout, CheckRedirect: func(next *http.Request, via []*http.Request) error {
		if !cover || len(via) > 3 || !validAlternateArtwork(next.URL) {
			return errAlternateUnsafe
		}
		next.Header.Del("Authorization")
		next.Header.Del("Authentication")
		next.Header.Del("Proxy-Authorization")
		next.Header.Del("Cookie")
		next.Header.Del("Referer")
		return nil
	}}
	requested = true
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return alternateReply{}, ctx.Err()
		}
		if errors.Is(err, errAlternateUnsafe) {
			return alternateReply{}, errAlternateUnsafe
		}
		return alternateReply{}, errors.New("alternate service unavailable")
	}
	defer resp.Body.Close()
	reply := alternateReply{status: resp.StatusCode, kind: strings.ToLower(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0])), finalURL: uri.String()}
	if resp.Request != nil && resp.Request.URL != nil {
		reply.finalURL = resp.Request.URL.String()
	}
	if reply.status == http.StatusTooManyRequests || reply.status == http.StatusServiceUnavailable {
		retry := 30 * time.Second
		if seconds, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && seconds > 0 {
			retry = max(retry, time.Duration(min(seconds, 31536000))*time.Second)
		} else if date, err := http.ParseTime(resp.Header.Get("Retry-After")); err == nil {
			retry = max(retry, time.Until(date))
		}
		alternateLimiter.cooldowns[uri.Path] = time.Now().Add(retry)
		reply.retryAfter = retry
	}
	if reply.status != http.StatusOK {
		return reply, nil
	}
	if resp.ContentLength > limit {
		return alternateReply{}, errAlternateResponse
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		if ctx.Err() != nil {
			return alternateReply{}, ctx.Err()
		}
		return alternateReply{}, errors.New("alternate service response interrupted")
	}
	if int64(len(data)) > limit {
		return alternateReply{}, errAlternateResponse
	}
	if err := ctx.Err(); err != nil {
		return alternateReply{}, err
	}
	reply.data = data
	return reply, nil
}

func validAlternateArtwork(uri *url.URL) bool {
	return uri != nil && uri.Scheme == "https" && uri.Port() == "" && uri.User == nil && uri.RawQuery == "" && uri.Fragment == "" && uri.RawPath == "" && alternateArtworkHost.MatchString(uri.Host) && alternateArtworkPath.MatchString(uri.Path) && !strings.Contains(uri.Path, "..")
}
