// Package sources reads indexes from explicitly configured personal libraries.
// It never resolves an audio stream, fetches artwork, or plays/downloads media.
package sources

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const maxResponse = 8 << 20
const maxItems = 5000

var ErrLimit = errors.New("source index exceeds its size or item limit")
var ErrRequest = errors.New("source index request failed")
var ErrRedirect = errors.New("source redirect must retain the original origin")

// Password is deliberately excluded from JSON and diagnostic formatting. The
// owner remains responsible for keeping credentials in the OS credential vault.
type Source struct {
	Kind     string `json:"kind"`
	Name     string `json:"name"`
	URL      string `json:"url"`
	Username string `json:"username,omitempty"`
	Password string `json:"-"`
}

func (source Source) String() string   { return "Source(" + source.Kind + ", credentials redacted)" }
func (source Source) GoString() string { return source.String() }

type Item struct {
	ID         string `json:"id"`
	Title      string `json:"title"`
	Artist     string `json:"artist"`
	Album      string `json:"album"`
	URL        string `json:"url"`
	Cover      string `json:"cover"`
	DurationMS int    `json:"durationMS"`
	StreamOnly bool   `json:"streamOnly,omitempty"`
}

// Loader permits an application-owned HTTP transport and mock-only tests. Its
// redirect and response-size restrictions also apply to injected HTTP clients.
type Loader struct{ Client *http.Client }

func Load(ctx context.Context, source Source) ([]Item, error) { return (Loader{}).Load(ctx, source) }

func (loader Loader) Load(ctx context.Context, source Source) ([]Item, error) {
	source.Kind = strings.ToLower(strings.TrimSpace(source.Kind))
	items, err := loader.load(ctx, source)
	if len(items) > 0 {
		remember(source, items)
	}
	return items, err
}

func (loader Loader) load(ctx context.Context, source Source) ([]Item, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	source.Kind = strings.ToLower(strings.TrimSpace(source.Kind))
	if source.Kind != "webdav" && source.Kind != "rss" && source.Kind != "m3u" && source.Kind != "pls" && source.Kind != "subsonic" && source.Kind != "jellyfin" {
		return nil, errors.New("unsupported personal source kind")
	}
	base, err := validURL(strings.TrimSpace(source.URL), true)
	if err != nil {
		return nil, errors.New("source URL requires HTTPS, or unauthenticated HTTP loopback")
	}
	if source.Kind == "jellyfin" {
		if source.Password == "" {
			return nil, errors.New("Jellyfin requires an API token in Password")
		}
	} else if (source.Username == "") != (source.Password == "") || source.Kind == "subsonic" && source.Username == "" {
		return nil, errors.New("source username and password must both be provided")
	}
	if strings.Contains(source.Username, ":") {
		return nil, errors.New("source username must not contain a colon")
	}
	if source.Password != "" && base.Scheme != "https" {
		return nil, errors.New("credentials require same-origin HTTPS")
	}
	if source.Kind == "subsonic" || source.Kind == "jellyfin" {
		if base.RawQuery != "" {
			return nil, errors.New("personal server root must not contain a query")
		}
		return loader.loadPersonal(ctx, source, base)
	}
	if (source.Kind == "m3u" || source.Kind == "pls") && base.Scheme != "https" {
		return nil, errors.New("remote playlists require HTTPS")
	}
	if source.Kind == "webdav" {
		if base.RawQuery != "" {
			return nil, errors.New("WebDAV root must not contain a query")
		}
		if !strings.HasSuffix(base.Path, "/") {
			base.Path += "/"
			base.RawPath = ""
		}
		return loader.loadDAV(ctx, source, base)
	}
	data, err := loader.get(ctx, source, base, base, false)
	if err != nil {
		return nil, err
	}
	if source.Kind == "rss" {
		return parseFeed(data, base, source.Name)
	}
	return ParsePlaylist(data, base.String())
}

func validURL(raw string, allowLoopback bool) (*url.URL, error) {
	if len(raw) > 8192 || strings.ContainsAny(raw, "\\\x00\r\n") {
		return nil, errors.New("invalid URL")
	}
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Hostname() == "" || parsed.User != nil || parsed.Fragment != "" || parsed.Opaque != "" {
		return nil, errors.New("invalid source URL")
	}
	if strings.ContainsAny(parsed.Path, "\\\x00\r\n") {
		return nil, errors.New("invalid URL path")
	}
	parsed.Scheme = strings.ToLower(parsed.Scheme)
	if parsed.Scheme != "https" {
		ip := net.ParseIP(parsed.Hostname())
		if parsed.Scheme != "http" || !allowLoopback || ip == nil || !ip.IsLoopback() {
			return nil, errors.New("HTTPS required")
		}
	}
	return parsed, nil
}
func origin(address *url.URL) string {
	port := address.Port()
	if port == "" {
		if address.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return strings.ToLower(address.Scheme) + "://" + strings.ToLower(address.Hostname()) + ":" + port
}
func resolveMedia(base *url.URL, raw string, loopback bool) (*url.URL, error) {
	if len(raw) > 8192 || strings.ContainsAny(raw, "\\\x00\r\n") {
		return nil, errors.New("invalid media URL")
	}
	reference, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, errors.New("invalid media URL")
	}
	if base != nil {
		reference = base.ResolveReference(reference)
	}
	checked, err := validURL(reference.String(), loopback)
	if err != nil {
		return nil, err
	}
	if checked.Scheme == "http" && (base == nil || origin(checked) != origin(base)) {
		return nil, errors.New("HTTP media must remain on the configured loopback origin")
	}
	return checked, nil
}
func (loader Loader) get(ctx context.Context, source Source, base, target *url.URL, dav bool) ([]byte, error) {
	if origin(base) != origin(target) {
		return nil, ErrRedirect
	}
	client := http.Client{Timeout: 20 * time.Second}
	if loader.Client != nil {
		client = *loader.Client
		if client.Timeout <= 0 || client.Timeout > 20*time.Second {
			client.Timeout = 20 * time.Second
		}
	}
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) > 5 || origin(request.URL) != origin(base) || request.URL.User != nil {
			return ErrRedirect
		}
		return nil
	}
	method := http.MethodGet
	var body io.Reader
	if dav {
		method = "PROPFIND"
		body = strings.NewReader(`<propfind xmlns="DAV:"><prop><displayname/><resourcetype/><getcontenttype/></prop></propfind>`)
	}
	request, err := http.NewRequestWithContext(ctx, method, target.String(), body)
	if err != nil {
		return nil, ErrRequest
	}
	request.Header.Set("Accept", "application/xml, application/rss+xml, application/atom+xml, audio/x-mpegurl, audio/x-scpls, text/plain")
	request.Header.Set("User-Agent", "OmniMusic/1.0")
	if source.Username != "" {
		if target.Scheme != "https" || origin(target) != origin(base) {
			return nil, errors.New("credentials require same-origin HTTPS")
		}
		request.SetBasicAuth(source.Username, source.Password)
	}
	if dav {
		request.Header.Set("Depth", "1")
		request.Header.Set("Content-Type", "application/xml; charset=utf-8")
	}
	response, err := client.Do(request)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if errors.Is(err, ErrRedirect) {
			return nil, ErrRedirect
		}
		return nil, ErrRequest
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK && !(dav && response.StatusCode == http.StatusMultiStatus) {
		return nil, fmt.Errorf("source index returned HTTP %d", response.StatusCode)
	}
	if response.ContentLength > maxResponse {
		return nil, ErrLimit
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxResponse+1))
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, ErrRequest
	}
	if len(data) > maxResponse {
		return nil, ErrLimit
	}
	return data, nil
}
func itemID(kind, scope, value string) string {
	digest := sha256.Sum256([]byte(kind + "\x00" + scope + "\x00" + value))
	return "p:" + kind + ":" + hex.EncodeToString(digest[:])
}
