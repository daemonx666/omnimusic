package sources

import (
	"bytes"
	"crypto/md5"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func silentFixture() []byte {
	data := make([]byte, 8044)
	copy(data, "RIFF")
	binary.LittleEndian.PutUint32(data[4:], 8036)
	copy(data[8:], "WAVEfmt ")
	binary.LittleEndian.PutUint32(data[16:], 16)
	binary.LittleEndian.PutUint16(data[20:], 1)
	binary.LittleEndian.PutUint16(data[22:], 1)
	binary.LittleEndian.PutUint32(data[24:], 8000)
	binary.LittleEndian.PutUint32(data[28:], 8000)
	binary.LittleEndian.PutUint16(data[32:], 1)
	binary.LittleEndian.PutUint16(data[34:], 8)
	copy(data[36:], "data")
	binary.LittleEndian.PutUint32(data[40:], 8000)
	copy(data[44:], bytes.Repeat([]byte{128}, 8000))
	return data
}
func audioResponse() *http.Response {
	data := silentFixture()
	res := response(200, string(data))
	res.Header.Set("Content-Type", "audio/wav")
	return res
}

func TestSubsonicAuthenticationAndAuthorizedImport(t *testing.T) {
	requests, downloads := 0, 0
	source := Source{Kind: "subsonic", Name: "Personal", URL: "https://personal.test/music", Username: "listener", Password: "private-password"}
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		requests++
		if request.Method != "POST" || request.URL.RawQuery != "" || request.URL.User != nil || request.Header.Get("Authorization") != "" {
			t.Fatal("Subsonic authentication escaped the form body")
		}
		if err := request.ParseForm(); err != nil {
			t.Fatal(err)
		}
		salt := request.Form.Get("s")
		expected := md5.Sum([]byte(source.Password + salt))
		if salt == "" || request.Form.Get("u") != source.Username || request.Form.Get("t") != hex.EncodeToString(expected[:]) || request.Form.Get("p") != "" {
			t.Fatal("invalid salted Subsonic form")
		}
		switch request.URL.Path {
		case "/music/rest/getUser.view":
			return response(200, `{"subsonic-response":{"status":"ok","user":{"downloadRole":true}}}`), nil
		case "/music/rest/search3.view":
			return response(200, `{"subsonic-response":{"status":"ok","searchResult3":{"song":[{"id":"owned-one","title":"Invented private silence","artist":"Test owner","album":"Owned album","duration":1}]}}}`), nil
		case "/music/rest/download.view":
			downloads++
			if request.Form.Get("id") != "owned-one" {
				t.Fatal("download id changed")
			}
			return audioResponse(), nil
		default:
			t.Fatal("unexpected endpoint", request.URL.Path)
		}
		return nil, errors.New("unexpected mock request")
	})
	items, err := loader.Load(t.Context(), source)
	if err != nil || len(items) != 1 {
		t.Fatal("Subsonic load", items, err)
	}
	item := items[0]
	if strings.Contains(item.URL, "listener") || strings.Contains(item.URL, "password") || item.StreamOnly {
		t.Fatal("item URL leaks account data or download role incorrect")
	}
	root := t.TempDir()
	track, err := loader.Import(t.Context(), source, item, root)
	if err != nil {
		t.Fatal(err)
	}
	if track.ID != item.ID || track.Title != item.Title || track.Artist != item.Artist || track.DurationMS != 1000 || downloads != 1 {
		t.Fatalf("wrong imported identity: %+v", track)
	}
	data, err := os.ReadFile(track.Path)
	if err != nil || !bytes.Equal(data, silentFixture()) {
		t.Fatal("imported bytes differ from owned silent fixture", err)
	}
	again, err := loader.Import(t.Context(), source, item, root)
	if err != nil || again.Path != track.Path || downloads != 1 {
		t.Fatal("cached import redownloaded or changed", err)
	}
	if requests != 3 {
		t.Fatal("unexpected media/index requests", requests)
	}
	altered := item
	altered.URL = "https://evil.test/unlisted.wav"
	if _, err := loader.Import(t.Context(), source, altered, root); !errors.Is(err, ErrUnknownItem) {
		t.Fatal("modified index item accepted", err)
	}
}

func TestJellyfinTokenAndExplicitDownloadProhibition(t *testing.T) {
	source := Source{Kind: "jellyfin", URL: "https://jelly.test/base", Username: "user123", Password: "private-api-token"}
	requests := 0
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		requests++
		if request.Header.Get("X-Emby-Token") != source.Password || request.URL.Path != "/base/Users/user123/Items" || strings.Contains(request.URL.String(), source.Password) || request.Header.Get("Authorization") != "" {
			t.Fatal("Jellyfin token transport invalid")
		}
		return response(200, `{"Items":[{"Id":"one","Name":"Invented Jellyfin item","Artists":["Owner"],"Album":"Private collection","RunTimeTicks":10000000,"CanDownload":false}],"TotalRecordCount":1}`), nil
	})
	items, err := loader.Load(t.Context(), source)
	if err != nil || len(items) != 1 || !items[0].StreamOnly || items[0].DurationMS != 1000 {
		t.Fatal("Jellyfin load", items, err)
	}
	if _, err := loader.Import(t.Context(), source, items[0], t.TempDir()); !errors.Is(err, ErrStreamOnly) {
		t.Fatal("explicit download prohibition was ignored", err)
	}
	if requests != 1 {
		t.Fatal("stream-only item made a download request")
	}
}

func TestExternalFeedImportNeverPropagatesCredentialsOrCookies(t *testing.T) {
	source := Source{Kind: "rss", URL: "https://feed-owner.test/feed", Username: "feed-user", Password: "feed-secret"}
	requests := 0
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		requests++
		switch request.URL.Host {
		case "feed-owner.test":
			if _, _, ok := request.BasicAuth(); !ok {
				t.Fatal("feed credentials missing")
			}
			return response(200, `<rss><channel><item><title>Owned invented silence</title><guid>owned-external-1</guid><enclosure url="https://cdn-owner.test/audio.wav" type="audio/wav"/></item></channel></rss>`), nil
		case "cdn-owner.test":
			if request.Header.Get("Authorization") != "" || request.Header.Get("Cookie") != "" || request.Header.Get("X-Emby-Token") != "" {
				t.Fatal("source or ambient authentication leaked to external host")
			}
			return audioResponse(), nil
		default:
			t.Fatal("unexpected host")
		}
		return nil, errors.New("unexpected mock request")
	})
	jar, err := cookiejar.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	address, _ := url.Parse("https://cdn-owner.test")
	jar.SetCookies(address, []*http.Cookie{{Name: "ambient-private-cookie", Value: "do-not-forward"}})
	loader.Client.Jar = jar
	items, err := loader.Load(t.Context(), source)
	if err != nil || len(items) != 1 {
		t.Fatal(err)
	}
	if host := ExternalHost(source, items[0]); host != "cdn-owner.test" {
		t.Fatal("external host confirmation target missing", host)
	}
	// Calling Import here represents the user's explicit host approval in the UI.
	if _, err := loader.Import(t.Context(), source, items[0], t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if requests != 2 {
		t.Fatal("extra media request")
	}
}

func TestImportBlocksRedirectOversizeAndUnlistedItems(t *testing.T) {
	source := Source{Kind: "m3u", URL: "https://list-owner.test/owned.m3u"}
	downloads := 0
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path == "/owned.m3u" {
			return response(200, "https://list-owner.test/owned.wav"), nil
		}
		downloads++
		res := response(302, "")
		res.Header.Set("Location", "https://evil.test/stolen.wav")
		return res, nil
	})
	items, err := loader.Load(t.Context(), source)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import(t.Context(), source, items[0], t.TempDir()); !errors.Is(err, ErrRedirect) || downloads != 1 {
		t.Fatal("cross-host media redirect allowed", err, downloads)
	}
	loader = mockLoader(func(request *http.Request) (*http.Response, error) {
		res := audioResponse()
		res.ContentLength = maxImportBytes + 1
		return res, nil
	})
	if _, err := loader.Import(t.Context(), source, items[0], t.TempDir()); !errors.Is(err, ErrLimit) {
		t.Fatal("download size cap missing", err)
	}
	parsed, err := ParsePlaylist([]byte("https://list-owner.test/not-loaded.wav"), "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import(t.Context(), source, parsed[0], t.TempDir()); !errors.Is(err, ErrUnknownItem) {
		t.Fatal("unregistered parsed item was downloaded", err)
	}
}

func TestImportMalformedMediaLeavesNoNewFiles(t *testing.T) {
	source := Source{Kind: "m3u", URL: "https://owned.test/list.m3u"}
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path == "/list.m3u" {
			return response(200, "https://owned.test/broken.wav"), nil
		}
		data := silentFixture()[:64]
		res := response(200, string(data))
		res.Header.Set("Content-Type", "audio/wav")
		return res, nil
	})
	items, err := loader.Load(t.Context(), source)
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	cache := filepath.Join(root, "personal-imports")
	if err := os.Mkdir(cache, 0700); err != nil {
		t.Fatal(err)
	}
	history := filepath.Join(cache, "historical-user-file.bin")
	if err := os.WriteFile(history, []byte("preserve historical bytes"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import(t.Context(), source, items[0], root); err == nil {
		t.Fatal("broken audio imported")
	}
	entries, err := os.ReadDir(cache)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if !entry.IsDir() && entry.Name() != "historical-user-file.bin" {
			t.Fatal("failed import left a new file", entry.Name())
		}
	}
	original, err := os.ReadFile(history)
	if err != nil || string(original) != "preserve historical bytes" {
		t.Fatal("historical cache file changed", err)
	}
}

func TestHTMLCannotMasqueradeAsAudio(t *testing.T) {
	source := Source{Kind: "m3u", URL: "https://html-owner.test/list.m3u"}
	for _, mediaType := range []string{"audio/wav", "text/html", "application/octet-stream"} {
		t.Run(mediaType, func(t *testing.T) {
			loader := mockLoader(func(request *http.Request) (*http.Response, error) {
				if request.URL.Path == "/list.m3u" {
					return response(200, "https://html-owner.test/error.wav"), nil
				}
				res := response(200, "<!doctype html><html><body>This is an error page, not audio.</body></html>")
				res.Header.Set("Content-Type", mediaType)
				return res, nil
			})
			items, err := loader.Load(t.Context(), source)
			if err != nil {
				t.Fatal(err)
			}
			root := t.TempDir()
			if _, err := loader.Import(t.Context(), source, items[0], root); err == nil {
				t.Fatal("HTML error page imported as audio")
			}
			entries, err := os.ReadDir(filepath.Join(root, "personal-imports"))
			if err != nil {
				t.Fatal(err)
			}
			for _, entry := range entries {
				if !entry.IsDir() {
					t.Fatal("HTML import left a file")
				}
			}
		})
	}
}

func TestSubsonicDownloadRoleAndJellyfinTokenOnlyLogin(t *testing.T) {
	loader := mockLoader(func(request *http.Request) (*http.Response, error) {
		if strings.Contains(request.URL.Path, "getUser") {
			return response(200, `{"subsonic-response":{"status":"ok","user":{"downloadRole":false}}}`), nil
		}
		if strings.Contains(request.URL.Path, "search3") {
			return response(200, `{"subsonic-response":{"status":"ok","searchResult3":{"song":[{"id":"locked","title":"Server stream only"}]}}}`), nil
		}
		if request.URL.Path == "/Items" && request.Header.Get("X-Emby-Token") == "self-provided-token" {
			return response(200, `{"Items":[],"TotalRecordCount":0}`), nil
		}
		body, _ := io.ReadAll(request.Body)
		t.Fatal("unexpected mock request", request.Method, len(body))
		return nil, ErrRequest
	})
	source := Source{Kind: "subsonic", URL: "https://private.test", Username: "owner", Password: "secret"}
	items, err := loader.Load(t.Context(), source)
	if err != nil || len(items) != 1 || !items[0].StreamOnly {
		t.Fatal("download role not respected", items, err)
	}
	if _, err := loader.Load(t.Context(), Source{Kind: "jellyfin", URL: "https://jelly.test", Password: "self-provided-token"}); err != nil {
		t.Fatal("Jellyfin token-only login rejected", err)
	}
}
