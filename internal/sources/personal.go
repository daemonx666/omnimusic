package sources

import (
	"context"
	"crypto/md5"
	"crypto/rand"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"io"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"time"
)

func endpoint(base *url.URL, relative string, query url.Values) *url.URL {
	copy := *base
	copy.Path = strings.TrimSuffix(base.Path, "/") + "/" + relative
	copy.RawPath = ""
	copy.RawQuery = query.Encode()
	return &copy
}

// Subsonic authentication uses its standard salted token in a POST body. An
// account name, password, API token, or signed token is never put in item URLs.
func subsonicForm(source Source, values url.Values) (url.Values, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return nil, errors.New("unable to generate source authentication salt")
	}
	tokenSalt := hex.EncodeToString(salt)
	token := md5.Sum([]byte(source.Password + tokenSalt))
	form := url.Values{}
	for key, entries := range values {
		form[key] = append([]string(nil), entries...)
	}
	form.Set("u", source.Username)
	form.Set("t", hex.EncodeToString(token[:]))
	form.Set("s", tokenSalt)
	form.Set("v", "1.16.1")
	form.Set("c", "OmniMusic")
	form.Set("f", "json")
	return form, nil
}

func (loader Loader) request(ctx context.Context, source Source, base, target *url.URL, timeout time.Duration) (*http.Response, error) {
	sourceOrigin := origin(base)
	targetOrigin := origin(target)
	if target.Scheme != "https" || target.User != nil {
		return nil, errors.New("personal media requires HTTPS without URL credentials")
	}
	client := http.Client{Timeout: timeout}
	if loader.Client != nil {
		client = *loader.Client
		if client.Timeout <= 0 || client.Timeout > timeout {
			client.Timeout = timeout
		}
	}
	// Never inherit ambient cookies from a client shared with another source.
	client.Jar = nil
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) > 5 || origin(request.URL) != targetOrigin || request.URL.User != nil {
			return ErrRedirect
		}
		return nil
	}
	method := http.MethodGet
	address := *target
	var body io.Reader
	if source.Kind == "subsonic" && sourceOrigin == targetOrigin {
		values, err := subsonicForm(source, target.Query())
		if err != nil {
			return nil, err
		}
		method = http.MethodPost
		body = strings.NewReader(values.Encode())
		address.RawQuery = ""
	}
	request, err := http.NewRequestWithContext(ctx, method, address.String(), body)
	if err != nil {
		return nil, ErrRequest
	}
	request.Header.Set("User-Agent", "OmniMusic/1.0")
	if source.Kind == "subsonic" && sourceOrigin == targetOrigin {
		request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	if sourceOrigin == targetOrigin {
		if source.Kind == "jellyfin" {
			request.Header.Set("X-Emby-Token", source.Password)
		} else if source.Kind != "subsonic" && source.Username != "" {
			request.SetBasicAuth(source.Username, source.Password)
		}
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
	return response, nil
}
func (loader Loader) personalJSON(ctx context.Context, source Source, base, target *url.URL, value any) error {
	response, err := loader.request(ctx, source, base, target, 20*time.Second)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return errors.New("personal server index request was rejected")
	}
	if response.ContentLength > maxResponse {
		return ErrLimit
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxResponse+1))
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return ErrRequest
	}
	if len(data) > maxResponse {
		return ErrLimit
	}
	if err := json.Unmarshal(data, value); err != nil {
		return errors.New("invalid personal server JSON")
	}
	return nil
}

type subsonicSong struct {
	ID           string  `json:"id"`
	Title        string  `json:"title"`
	Artist       string  `json:"artist"`
	Album        string  `json:"album"`
	Duration     float64 `json:"duration"`
	CoverArt     string  `json:"coverArt"`
	IsVideo      bool    `json:"isVideo"`
	Downloadable *bool   `json:"downloadable"`
	CanDownload  *bool   `json:"canDownload"`
}
type subsonicEnvelope struct {
	Response struct {
		Status string `json:"status"`
		Search struct {
			Songs []subsonicSong `json:"song"`
		} `json:"searchResult3"`
		User struct {
			DownloadRole *bool `json:"downloadRole"`
		} `json:"user"`
	} `json:"subsonic-response"`
}
type jellyfinItem struct {
	ID           string            `json:"Id"`
	Name         string            `json:"Name"`
	Artists      []string          `json:"Artists"`
	Album        string            `json:"Album"`
	RunTimeTicks int64             `json:"RunTimeTicks"`
	CanDownload  *bool             `json:"CanDownload"`
	ImageTags    map[string]string `json:"ImageTags"`
}
type jellyfinEnvelope struct {
	Items []jellyfinItem `json:"Items"`
	Total int            `json:"TotalRecordCount"`
}

func (loader Loader) loadPersonal(ctx context.Context, source Source, base *url.URL) ([]Item, error) {
	if base.Scheme != "https" {
		return nil, errors.New("personal account credentials require HTTPS")
	}
	var out []Item
	seen := map[string]bool{}
	const pageSize = 200
	var userDownload *bool
	if source.Kind == "subsonic" {
		var user subsonicEnvelope
		if err := loader.personalJSON(ctx, source, base, endpoint(base, "rest/getUser.view", url.Values{"username": {source.Username}}), &user); err == nil && user.Response.Status == "ok" {
			userDownload = user.Response.User.DownloadRole
		}
	}
	for offset := 0; offset < maxItems; offset += pageSize {
		if err := ctx.Err(); err != nil {
			return out, err
		}
		if source.Kind == "subsonic" {
			var result subsonicEnvelope
			target := endpoint(base, "rest/search3.view", url.Values{"query": {""}, "songCount": {strconv.Itoa(pageSize)}, "songOffset": {strconv.Itoa(offset)}, "albumCount": {"0"}, "artistCount": {"0"}})
			if err := loader.personalJSON(ctx, source, base, target, &result); err != nil {
				return out, err
			}
			if result.Response.Status != "ok" {
				return out, errors.New("Subsonic rejected the authenticated library request")
			}
			rows := result.Response.Search.Songs
			if len(rows) > pageSize {
				return out, ErrLimit
			}
			for _, row := range rows {
				if row.ID == "" || row.IsVideo || seen[row.ID] {
					continue
				}
				seen[row.ID] = true
				target := endpoint(base, "rest/download.view", url.Values{"id": {row.ID}})
				title := row.Title
				if title == "" {
					title = row.ID
				}
				milliseconds := 0
				if row.Duration > 0 && row.Duration <= 86400 {
					milliseconds = int(row.Duration * 1000)
				}
				streamOnly := userDownload != nil && !*userDownload || row.Downloadable != nil && !*row.Downloadable || row.CanDownload != nil && !*row.CanDownload
				out = append(out, Item{ID: itemID("subsonic", base.String(), row.ID), Title: title, Artist: row.Artist, Album: row.Album, URL: target.String(), DurationMS: milliseconds, StreamOnly: streamOnly})
			}
			if len(rows) < pageSize {
				return out, nil
			}
		} else {
			var result jellyfinEnvelope
			relative := "Items"
			if source.Username != "" {
				if strings.ContainsAny(source.Username, "/\\?&#\x00") {
					return nil, errors.New("Jellyfin user ID is invalid")
				}
				relative = "Users/" + url.PathEscape(source.Username) + "/Items"
			}
			target := endpoint(base, relative, url.Values{"Recursive": {"true"}, "IncludeItemTypes": {"Audio"}, "Fields": {"CanDownload,MediaSources"}, "StartIndex": {strconv.Itoa(offset)}, "Limit": {strconv.Itoa(pageSize)}})
			if err := loader.personalJSON(ctx, source, base, target, &result); err != nil {
				return out, err
			}
			if len(result.Items) > pageSize {
				return out, ErrLimit
			}
			for _, row := range result.Items {
				if row.ID == "" || strings.ContainsAny(row.ID, "/\\?&#\x00") || seen[row.ID] {
					continue
				}
				seen[row.ID] = true
				download := endpoint(base, path.Join("Items", row.ID, "Download"), nil)
				milliseconds := 0
				if row.RunTimeTicks > 0 && row.RunTimeTicks <= 86400*10000000 {
					milliseconds = int(row.RunTimeTicks / 10000)
				}
				out = append(out, Item{ID: itemID("jellyfin", base.String(), row.ID), Title: row.Name, Artist: strings.Join(row.Artists, " / "), Album: row.Album, URL: download.String(), DurationMS: milliseconds, StreamOnly: row.CanDownload != nil && !*row.CanDownload})
			}
			if len(result.Items) < pageSize || offset+len(result.Items) >= result.Total && result.Total > 0 {
				return out, nil
			}
		}
	}
	return out, ErrLimit
}
