package metadata

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const maxCoverBytes = 8 * 1024 * 1024

var (
	ErrCoverUnavailable     = errors.New("cover service unavailable")
	ErrCoverInvalidImage    = errors.New("invalid cover image")
	ErrCoverInvalidResponse = errors.New("invalid cover service response")
	ErrCoverUnsafeURL       = errors.New("unsafe cover service URL")
)

type CoverHTTPError struct {
	StatusCode int
	RetryAfter time.Duration
}

func (e *CoverHTTPError) Error() string { return fmt.Sprintf("cover service HTTP %d", e.StatusCode) }
func (e *CoverHTTPError) Unwrap() error { return ErrCoverUnavailable }

type CoverCandidate struct {
	Title, Artist, Album, URL string
	Confident                 bool
}

// CoverClient is ready to use at its zero value. Search reads only public
// metadata; Download explicitly retrieves an image. Configure optional fields
// before first use. All instances share the MusicBrainz request limiter.
type CoverClient struct {
	Transport http.RoundTripper
	// Timeout can shorten the default eight-second per-request timeout.
	Timeout time.Duration
	mu      sync.Mutex
	retryAt map[string]time.Time
}

// Requests sharing our application identity are serialized across instances.
// A canceled waiter does not reserve a future request slot.
var musicBrainzLimiter = struct {
	gate     chan struct{}
	nextAt   time.Time
	cooldown time.Time
}{gate: make(chan struct{}, 1)}

type mbCredit struct {
	Name   string `json:"name"`
	Join   string `json:"joinphrase"`
	Artist struct {
		Name string `json:"name"`
	} `json:"artist"`
}

type mbRelease struct {
	ID      string     `json:"id"`
	Title   string     `json:"title"`
	Artists []mbCredit `json:"artist-credit"`
	Group   struct {
		ID    string `json:"id"`
		Title string `json:"title"`
	} `json:"release-group"`
}

type coverMatch struct {
	candidate  CoverCandidate
	entity, id string
	score      int
}

// Search returns artwork that has a front image in Cover Art Archive. Matching
// album and all credited artists is required for automatic acceptance. Without
// a reliable album tag, recording-based results are manual choices only.
func (c *CoverClient) Search(ctx context.Context, title, artist, album string, durationMS int) ([]CoverCandidate, error) {
	ctx, cancel := context.WithTimeout(ctx, 38*time.Second)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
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
	if album == "" && title == "" {
		return []CoverCandidate{}, nil
	}
	var lastErr error
	result := []CoverCandidate{}
	seen := map[string]bool{}
	if album != "" {
		groups, err := c.searchGroups(ctx, title, artist, album, knownArtist)
		if err != nil {
			lastErr = err
		} else {
			result, lastErr = c.resolveCovers(ctx, groups, seen)
		}
	}
	// A release group can exist without artwork while one of the recording's
	// individual releases has a front image. Fall back after checking the
	// artwork, rather than treating metadata alone as a successful lookup.
	if len(result) == 0 && title != "" && lastErr == nil {
		recordings, err := c.searchRecordings(ctx, title, artist, album, durationMS, knownArtist)
		if err != nil {
			lastErr = err
		} else {
			result, lastErr = c.resolveCovers(ctx, recordings, seen)
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(result) == 0 && lastErr != nil {
		return nil, lastErr
	}
	return result, nil
}

func (c *CoverClient) resolveCovers(ctx context.Context, matches []coverMatch, seen map[string]bool) ([]CoverCandidate, error) {
	slices.SortStableFunc(matches, func(a, b coverMatch) int { return cmp.Compare(b.score, a.score) })
	result := []CoverCandidate{}
	var lastErr error
	checked := 0
	for _, match := range matches {
		key := match.entity + "/" + match.id
		if seen[key] {
			continue
		}
		if checked == 4 || ctx.Err() != nil {
			break
		}
		seen[key] = true
		checked++
		front, approved, err := c.hasFront(ctx, match.entity, match.id)
		if err != nil {
			lastErr = err
			continue
		}
		if !front {
			continue
		}
		candidate := match.candidate
		candidate.URL = "https://coverartarchive.org/" + key + "/front-500"
		candidate.Confident = candidate.Confident && approved
		result = append(result, candidate)
		// Leave enough of a manual search's time budget to fetch the image.
		// Lower-ranked editions need not delay an approved, exact album.
		if candidate.Confident {
			break
		}
	}
	return result, lastErr
}

func (c *CoverClient) searchGroups(ctx context.Context, title, artist, album string, knownArtist bool) ([]coverMatch, error) {
	query := `releasegroup:"` + escapeMB(album) + `"`
	if artist != "" {
		query += musicBrainzArtistQuery(artist)
	}
	var response struct {
		Groups []mbRelease `json:"release-groups"`
	}
	if err := c.musicBrainzJSON(ctx, "release-group", query, &response); err != nil {
		return nil, err
	}
	if response.Groups == nil {
		return nil, ErrCoverInvalidResponse
	}
	if len(response.Groups) == 0 && artist != "" {
		if err := c.musicBrainzJSON(ctx, "release-group", `releasegroup:"`+escapeMB(album)+`"`, &response); err != nil {
			return nil, err
		}
		if response.Groups == nil {
			return nil, ErrCoverInvalidResponse
		}
	}
	wanted := identify(album, artist)
	matches := []coverMatch{}
	for _, group := range response.Groups[:min(12, len(response.Groups))] {
		if !mbidPattern.MatchString(group.ID) {
			continue
		}
		name := creditName(group.Artists)
		identity := identify(group.Title, name)
		exactAlbum := identity.title == wanted.title && identity.version == wanted.version
		if !exactAlbum && !relatedTitle(identity.title, wanted.title) {
			continue
		}
		exactArtist := wanted.artists != "" && wanted.artists == identity.artists
		confident := knownArtist && exactAlbum && exactArtist
		score := 0
		if exactAlbum {
			score += 100
		}
		if exactArtist {
			score += 80
		}
		if confident {
			score += 1000
		}
		matches = append(matches, coverMatch{candidate: CoverCandidate{Title: title, Artist: name, Album: group.Title, Confident: confident}, entity: "release-group", id: group.ID, score: score})
	}
	return matches, nil
}

func (c *CoverClient) searchRecordings(ctx context.Context, title, artist, album string, durationMS int, knownArtist bool) ([]coverMatch, error) {
	query := `recording:"` + escapeMB(title) + `"`
	if artist != "" {
		query += musicBrainzArtistQuery(artist)
	}
	var response struct {
		Recordings []struct {
			Title    string      `json:"title"`
			Length   int         `json:"length"`
			Artists  []mbCredit  `json:"artist-credit"`
			Releases []mbRelease `json:"releases"`
		} `json:"recordings"`
	}
	if err := c.musicBrainzJSON(ctx, "recording", query, &response); err != nil {
		return nil, err
	}
	if response.Recordings == nil {
		return nil, ErrCoverInvalidResponse
	}
	if len(response.Recordings) == 0 && artist != "" {
		if err := c.musicBrainzJSON(ctx, "recording", `recording:"`+escapeMB(title)+`"`, &response); err != nil {
			return nil, err
		}
		if response.Recordings == nil {
			return nil, ErrCoverInvalidResponse
		}
	}
	wanted := identify(title, artist)
	matches := []coverMatch{}
	for _, recording := range response.Recordings[:min(12, len(response.Recordings))] {
		name := creditName(recording.Artists)
		identity := identify(recording.Title, name)
		exactTitle := identity.title == wanted.title && identity.version == wanted.version
		if !exactTitle && !relatedTitle(identity.title, wanted.title) {
			continue
		}
		exactArtist := wanted.artists != "" && wanted.artists == identity.artists
		durationOK := durationMS <= 0 || (recording.Length > 0 && absIntDifference(recording.Length, durationMS) <= 2000)
		for _, release := range recording.Releases[:min(10, len(recording.Releases))] {
			if !mbidPattern.MatchString(release.ID) {
				continue
			}
			exactAlbum := album != "" && normalized(album) == normalized(release.Title)
			confident := knownArtist && exactTitle && exactArtist && exactAlbum && durationOK
			score := 0
			if exactTitle {
				score += 100
			}
			if exactArtist {
				score += 80
			}
			if exactAlbum {
				score += 60
			}
			if durationOK {
				score += 10
			}
			if confident {
				score += 1000
			}
			matches = append(matches, coverMatch{candidate: CoverCandidate{Title: recording.Title, Artist: name, Album: release.Title, Confident: confident}, entity: "release", id: release.ID, score: score})
		}
	}
	return matches, nil
}

func absIntDifference(a, b int) float64 {
	value := float64(a) - float64(b)
	if value < 0 {
		return -value
	}
	return value
}

func creditName(credits []mbCredit) string {
	// Join names explicitly with a standard separator for reliable identity
	// comparison, rather than interpreting arbitrary server join phrases.
	names := make([]string, 0, len(credits))
	for _, credit := range credits {
		if name := strings.TrimSpace(cmp.Or(credit.Name, credit.Artist.Name)); name != "" {
			names = append(names, name)
		}
	}
	return strings.Join(names, " / ")
}

func musicBrainzArtistQuery(artist string) string {
	var query strings.Builder
	for _, name := range artistSeparator.Split(artist, -1) {
		if name = strings.TrimSpace(name); name != "" {
			query.WriteString(` AND artist:"` + escapeMB(name) + `"`)
		}
	}
	return query.String()
}

func escapeMB(value string) string {
	return strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(value)
}

func (c *CoverClient) musicBrainzJSON(ctx context.Context, entity, query string, dest any) error {
	select {
	case musicBrainzLimiter.gate <- struct{}{}:
	case <-ctx.Done():
		return ctx.Err()
	}
	requested := false
	defer func() {
		if requested {
			musicBrainzLimiter.nextAt = time.Now().Add(time.Second)
		}
		<-musicBrainzLimiter.gate
	}()
	if delay := time.Until(musicBrainzLimiter.cooldown); delay > 0 {
		return &CoverHTTPError{StatusCode: 429, RetryAfter: delay}
	}
	if delay := time.Until(musicBrainzLimiter.nextAt); delay > 0 {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	uri := url.URL{Scheme: "https", Host: "musicbrainz.org", Path: "/ws/2/" + entity, RawQuery: url.Values{"query": {query}, "fmt": {"json"}, "limit": {"12"}}.Encode()}
	requested = true
	data, _, err := c.get(ctx, uri.String(), maxLyricsBytes, "application/json", false)
	if err != nil {
		if failure, ok := errors.AsType[*CoverHTTPError](err); ok && failure.RetryAfter > 0 {
			musicBrainzLimiter.cooldown = time.Now().Add(failure.RetryAfter)
		}
		return err
	}
	if err := json.Unmarshal(data, dest); err != nil {
		return ErrCoverInvalidResponse
	}
	return nil
}

func (c *CoverClient) hasFront(ctx context.Context, entity, id string) (bool, bool, error) {
	data, _, err := c.get(ctx, "https://coverartarchive.org/"+entity+"/"+id+"/", maxLyricsBytes, "application/json", true)
	if err != nil {
		if status, ok := errors.AsType[*CoverHTTPError](err); ok && status.StatusCode == http.StatusNotFound {
			return false, false, nil
		}
		return false, false, err
	}
	var listing struct {
		Images []struct {
			Front    bool `json:"front"`
			Approved bool `json:"approved"`
		} `json:"images"`
	}
	if err := json.Unmarshal(data, &listing); err != nil || listing.Images == nil {
		return false, false, ErrCoverInvalidResponse
	}
	for _, entry := range listing.Images {
		// The canonical front-500 route can work even when the metadata
		// omits the optional thumbnail map. Never follow URLs from the body.
		if entry.Front {
			return true, entry.Approved, nil
		}
	}
	return false, false, nil
}

// Download fetches only canonical CAA front thumbnails generated by Search.
// Redirects can reach the restricted Internet Archive artwork storage paths.
func (c *CoverClient) Download(ctx context.Context, candidate CoverCandidate) ([]byte, error) {
	uri, err := url.Parse(candidate.URL)
	if err != nil || !validCAAURL(uri, true) {
		return nil, ErrCoverUnsafeURL
	}
	data, kind, err := c.get(ctx, candidate.URL, maxCoverBytes, "image/jpeg, image/png", true)
	if err != nil {
		return nil, err
	}
	if kind != "image/jpeg" && kind != "image/jpg" && kind != "image/png" && kind != "application/octet-stream" {
		return nil, ErrCoverInvalidImage
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if _, err := validateCover(data); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return data, nil
}

func (c *CoverClient) get(ctx context.Context, rawURL string, limit int64, accept string, archiveRedirects bool) ([]byte, string, error) {
	uri, err := url.Parse(rawURL)
	if err != nil || uri.Scheme != "https" || uri.User != nil || uri.Fragment != "" || uri.Port() != "" {
		return nil, "", ErrCoverUnsafeURL
	}
	if uri.Hostname() != "musicbrainz.org" && !validCAAURL(uri, false) {
		return nil, "", ErrCoverUnsafeURL
	}
	if uri.Hostname() == "musicbrainz.org" && (!strings.HasPrefix(uri.Path, "/ws/2/") || archiveRedirects) {
		return nil, "", ErrCoverUnsafeURL
	}
	c.mu.Lock()
	until := c.retryAt[uri.Hostname()]
	c.mu.Unlock()
	if delay := time.Until(until); delay > 0 {
		return nil, "", &CoverHTTPError{StatusCode: 429, RetryAfter: delay}
	}
	timeout := c.Timeout
	if timeout <= 0 || timeout > 8*time.Second {
		timeout = 8 * time.Second
	}
	requestCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(requestCtx, http.MethodGet, uri.String(), nil)
	if err != nil {
		return nil, "", ErrCoverUnsafeURL
	}
	req.Header.Set("Accept", accept)
	req.Header.Set("User-Agent", providerUserAgent)
	var archiveObject string
	client := http.Client{Transport: c.Transport, Timeout: timeout, CheckRedirect: func(next *http.Request, via []*http.Request) error {
		if !archiveRedirects || len(via) > 4 {
			return ErrCoverUnsafeURL
		}
		if next.URL.Scheme == "http" && (validArchiveHost(next.URL.Hostname()) || next.URL.Hostname() == "coverartarchive.org") {
			next.URL.Scheme = "https"
		}
		if object, ok := archiveArtworkObject(next.URL); ok {
			if (accept == "application/json") != strings.HasSuffix(object, "/index.json") {
				return ErrCoverUnsafeURL
			}
			// The release-group ID can resolve to a particular release, but
			// an archive mirror must keep that same release and file.
			if archiveObject != "" && archiveObject != object {
				return ErrCoverUnsafeURL
			}
			archiveObject = object
		} else if archiveObject != "" || !validCAAURL(next.URL, accept != "application/json") {
			return ErrCoverUnsafeURL
		}
		// Never forward provider metadata or implicit credentials to a redirect.
		next.Header.Del("Referer")
		next.Header.Del("Authorization")
		next.Header.Del("Cookie")
		return nil
	}}
	resp, err := client.Do(req)
	if err != nil {
		if requestCtx.Err() != nil {
			return nil, "", requestCtx.Err()
		}
		if errors.Is(err, ErrCoverUnsafeURL) {
			return nil, "", ErrCoverUnsafeURL
		}
		return nil, "", ErrCoverUnavailable
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		retry := time.Duration(0)
		if resp.StatusCode == 429 || resp.StatusCode == 503 {
			retry = 30 * time.Second
			if seconds, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && seconds > 0 {
				retry = max(retry, time.Duration(min(seconds, 31536000))*time.Second)
			} else if date, err := http.ParseTime(resp.Header.Get("Retry-After")); err == nil {
				retry = max(retry, time.Until(date))
			}
			c.mu.Lock()
			if c.retryAt == nil {
				c.retryAt = map[string]time.Time{}
			}
			c.retryAt[uri.Hostname()] = time.Now().Add(retry)
			c.mu.Unlock()
		}
		return nil, "", &CoverHTTPError{StatusCode: resp.StatusCode, RetryAfter: retry}
	}
	kind := strings.ToLower(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]))
	if accept == "application/json" && kind != "application/json" && !strings.HasSuffix(kind, "+json") {
		return nil, "", ErrCoverInvalidResponse
	}
	if resp.ContentLength > limit {
		return nil, "", ErrCoverInvalidResponse
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		if requestCtx.Err() != nil {
			return nil, "", requestCtx.Err()
		}
		return nil, "", ErrCoverUnavailable
	}
	if int64(len(data)) > limit {
		return nil, "", ErrCoverInvalidResponse
	}
	return data, kind, nil
}

var (
	mbidPattern             = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	caaPathPattern          = regexp.MustCompile(`^/(release|release-group)/([0-9a-f-]{36})/(front-500)?$`)
	archiveHostPattern      = regexp.MustCompile(`^(ia[0-9]{3,9}\.(us|eu|ca)|dn[0-9]{3,9}\.ca)\.archive\.org$`)
	archiveThumbnailPattern = regexp.MustCompile(`^[0-9]{1,24}(-500|_thumb500)\.(jpg|png)$`)
	archiveItemPattern      = regexp.MustCompile(`^/(?:download/|(?:[0-9]{1,3}/)?items/)?(mbid-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/([^/]+)$`)
)

func validCAAURL(uri *url.URL, imageOnly bool) bool {
	if uri == nil || uri.Scheme != "https" || uri.Host != "coverartarchive.org" || uri.User != nil || uri.RawQuery != "" || uri.Fragment != "" || uri.RawPath != "" {
		return false
	}
	parts := caaPathPattern.FindStringSubmatch(uri.Path)
	return len(parts) == 4 && mbidPattern.MatchString(parts[2]) && (!imageOnly || parts[3] == "front-500")
}
func validArchiveHost(host string) bool {
	return host == "archive.org" || host == "s3.us.archive.org" || archiveHostPattern.MatchString(host)
}
func archiveArtworkObject(uri *url.URL) (string, bool) {
	if uri == nil || uri.Scheme != "https" || !validArchiveHost(uri.Host) || uri.User != nil || uri.RawQuery != "" || uri.ForceQuery || uri.Fragment != "" || uri.RawPath != "" {
		return "", false
	}
	match := archiveItemPattern.FindStringSubmatch(uri.Path)
	if match == nil {
		return "", false
	}
	item, file := match[1], match[2]
	if file != "index.json" {
		suffix, ok := strings.CutPrefix(file, item+"-")
		if !ok || !archiveThumbnailPattern.MatchString(suffix) {
			return "", false
		}
	}
	return item + "/" + file, true
}

func validateCover(data []byte) (string, error) {
	if len(data) == 0 || len(data) > maxCoverBytes {
		return "", ErrCoverInvalidImage
	}
	config, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || (format != "jpeg" && format != "png") || config.Width < 16 || config.Height < 16 || config.Width > 8192 || config.Height > 8192 || int64(config.Width)*int64(config.Height) > 16000000 {
		return "", ErrCoverInvalidImage
	}
	decoded, format, err := image.Decode(bytes.NewReader(data))
	if err != nil || decoded.Bounds().Dx() != config.Width || decoded.Bounds().Dy() != config.Height {
		return "", ErrCoverInvalidImage
	}
	if format == "jpeg" {
		return ".jpg", nil
	}
	return ".png", nil
}

// SaveCover validates user-selected and downloaded JPG/PNG data, then saves it
// under its full content digest. Existing different files are never replaced.
// Publish a synced temporary file atomically without replacing a prior cover.
func SaveCover(dir string, data []byte) (string, error) {
	ext, err := validateCover(data)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(dir) == "" {
		return "", errors.New("cover directory is required")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", fmt.Errorf("create cover directory: %w", err)
	}
	if info, err := os.Lstat(dir); err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return "", errors.New("cover directory must be a real directory")
	}
	sum := sha256.Sum256(data)
	path := filepath.Join(dir, hex.EncodeToString(sum[:])+ext)
	if info, err := os.Lstat(path); err == nil {
		if !info.Mode().IsRegular() || info.Size() != int64(len(data)) {
			return "", errors.New("existing cover file does not match digest")
		}
		existing, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("read existing cover: %w", err)
		}
		if !bytes.Equal(existing, data) {
			return "", errors.New("existing cover file does not match digest")
		}
		return path, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("inspect cover file: %w", err)
	}
	temp, err := os.CreateTemp(dir, ".cover-")
	if err != nil {
		return "", fmt.Errorf("create cover file: %w", err)
	}
	tempPath := temp.Name()
	defer os.Remove(tempPath)
	if _, err = temp.Write(data); err != nil {
		temp.Close()
		return "", fmt.Errorf("write cover file: %w", err)
	}
	if err = temp.Sync(); err != nil {
		temp.Close()
		return "", fmt.Errorf("sync cover file: %w", err)
	}
	if err = temp.Close(); err != nil {
		return "", fmt.Errorf("close cover file: %w", err)
	}
	if err = commitCover(tempPath, path); err != nil {
		// Another caller may have committed the same digest in the meantime.
		if info, statErr := os.Lstat(path); statErr == nil && info.Mode().IsRegular() && info.Size() == int64(len(data)) {
			if existing, readErr := os.ReadFile(path); readErr == nil && bytes.Equal(existing, data) {
				return path, nil
			}
		}
		return "", fmt.Errorf("commit cover file: %w", err)
	}
	return path, nil
}
