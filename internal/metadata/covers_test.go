package metadata

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

const coverID = "11111111-1111-4111-8111-111111111111"
const coverReleaseID = "22222222-2222-4222-8222-222222222222"
const coverURL = "https://coverartarchive.org/release/" + coverID + "/front-500"

func coverJSON(t *testing.T, value any) *http.Response {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json"}}, Body: io.NopCloser(bytes.NewReader(data))}
}
func coverFront(approved bool) any {
	return map[string]any{"images": []any{map[string]any{"front": true, "approved": approved, "thumbnails": map[string]string{"500": "https://untrusted.invalid/ignored.jpg"}}}}
}
func coverGroups(artist string) any {
	return map[string]any{"release-groups": []any{map[string]any{"id": coverID, "title": "纸上旅行", "artist-credit": []any{map[string]any{"name": artist}}}}}
}
func coverRecording() any {
	return map[string]any{"recordings": []any{map[string]any{"title": "纸船与晨星", "length": 180000, "artist-credit": []any{map[string]any{"name": "测试歌手甲"}}, "releases": []any{map[string]any{"id": coverReleaseID, "title": "纸上旅行"}}}}}
}
func testCoverImage(t *testing.T, format string, width, height int) []byte {
	t.Helper()
	picture := image.NewNRGBA(image.Rect(0, 0, width, height))
	picture.Set(0, 0, color.NRGBA{R: 23, G: 119, B: 201, A: 255})
	var buffer bytes.Buffer
	var err error
	if format == "jpeg" {
		err = jpeg.Encode(&buffer, picture, nil)
	} else {
		err = png.Encode(&buffer, picture)
	}
	if err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func TestCoverAlbumMetadataSearch(t *testing.T) {
	for _, approved := range []bool{true, false} {
		t.Run(map[bool]string{true: "approved", false: "unapproved"}[approved], func(t *testing.T) {
			calls := 0
			client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
				calls++
				if r.URL.Scheme != "https" || r.Header.Get("User-Agent") == "" || r.Header.Get("Authorization") != "" {
					t.Fatal("unsafe request")
				}
				if r.URL.Host == "musicbrainz.org" {
					if r.URL.Path != "/ws/2/release-group" || !strings.Contains(r.URL.Query().Get("query"), `releasegroup:"纸上旅行"`) {
						t.Fatalf("wrong query %v", r.URL)
					}
					return coverJSON(t, coverGroups("测试歌手甲")), nil
				}
				if r.URL.Host != "coverartarchive.org" || !strings.HasSuffix(r.URL.Path, "/") || r.Header.Get("Accept") != "application/json" {
					t.Fatal("Search attempted image download")
				}
				return coverJSON(t, coverFront(approved)), nil
			})}
			if calls != 0 {
				t.Fatal("implicit lookup")
			}
			got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行", 180000)
			if err != nil || len(got) != 1 || got[0].Confident != approved || got[0].URL != "https://coverartarchive.org/release-group/"+coverID+"/front-500" || calls != 2 {
				t.Fatalf("got %+v, %v calls %d", got, err, calls)
			}
		})
	}
}

func TestCoverRecordingFallbackIsManualWithoutMatchingAlbum(t *testing.T) {
	for _, album := range []string{"", "错误专辑"} {
		client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
			switch {
			case strings.HasSuffix(r.URL.Path, "release-group"):
				return coverJSON(t, map[string]any{"release-groups": []any{}}), nil
			case r.URL.Host == "musicbrainz.org":
				return coverJSON(t, coverRecording()), nil
			default:
				return coverJSON(t, coverFront(true)), nil
			}
		})}
		got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", album, 180000)
		if err != nil || len(got) != 1 || got[0].Confident || got[0].Album != "纸上旅行" {
			t.Fatalf("got %+v %v", got, err)
		}
	}
}

func TestCoverArtlessAlbumFallsBackToRecording(t *testing.T) {
	for _, missing := range []string{"not found", "back only"} {
		t.Run(missing, func(t *testing.T) {
			calls := []string{}
			client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
				calls = append(calls, r.URL.Path)
				switch r.URL.Path {
				case "/ws/2/release-group":
					return coverJSON(t, coverGroups("测试歌手甲")), nil
				case "/ws/2/recording":
					return coverJSON(t, coverRecording()), nil
				case "/release-group/" + coverID + "/":
					response := coverJSON(t, map[string]any{"images": []any{map[string]any{"front": false, "approved": true}}})
					if missing == "not found" {
						response.StatusCode = http.StatusNotFound
					}
					return response, nil
				case "/release/" + coverReleaseID + "/":
					return coverJSON(t, coverFront(true)), nil
				default:
					t.Fatalf("unexpected cover query %s", r.URL.Path)
					return nil, nil
				}
			})}
			got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行", 180000)
			if err != nil || len(got) != 1 || !got[0].Confident || got[0].URL != "https://coverartarchive.org/release/"+coverReleaseID+"/front-500" {
				t.Fatalf("got %+v %v", got, err)
			}
			if len(calls) != 4 {
				t.Fatalf("expected group and release metadata only, got %v", calls)
			}
		})
	}
}

func TestCoverArtlessAlbumFallbackKeepsOtherEditionManual(t *testing.T) {
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/ws/2/release-group":
			return coverJSON(t, coverGroups("测试歌手甲")), nil
		case "/release-group/" + coverID + "/":
			return coverJSON(t, map[string]any{"images": []any{}}), nil
		case "/ws/2/recording":
			recording := coverRecording().(map[string]any)
			recording["recordings"].([]any)[0].(map[string]any)["releases"].([]any)[0].(map[string]any)["title"] = "纸上旅行 (Live)"
			return coverJSON(t, recording), nil
		default:
			return coverJSON(t, coverFront(true)), nil
		}
	})}
	got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲", "纸上旅行", 180000)
	if err != nil || len(got) != 1 || got[0].Confident || got[0].Album != "纸上旅行 (Live)" {
		t.Fatalf("other edition accepted automatically: %+v %v", got, err)
	}
}

func TestCoverIdentityRejectsOtherAlbumAndPartialArtist(t *testing.T) {
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "musicbrainz.org" {
			return coverJSON(t, coverGroups("测试歌手甲")), nil
		}
		return coverJSON(t, coverFront(true)), nil
	})}
	got, err := client.Search(t.Context(), "纸船与晨星", "测试歌手甲、测试歌手乙", "纸上旅行", 180000)
	if err != nil || len(got) != 1 || got[0].Confident {
		t.Fatalf("got %+v %v", got, err)
	}
}

func TestCoverPrivateTagsAndUnknownTitle(t *testing.T) {
	calls := 0
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		return coverJSON(t, map[string]any{"recordings": []any{}}), nil
	})}
	for _, title := range []string{"", "未知标题", "/private/music.mp3", `C:\private\music.mp3`, "https://private/song"} {
		got, err := client.Search(t.Context(), title, "/private/artist", "/private/album", 0)
		if err != nil || len(got) != 0 {
			t.Fatalf("got %+v %v", got, err)
		}
	}
	if calls != 0 {
		t.Fatal("private metadata was sent")
	}
	client.Transport = lyricTransport(func(r *http.Request) (*http.Response, error) {
		query := r.URL.Query().Get("query")
		if strings.Contains(query, "private") || strings.Contains(query, "artist:") {
			t.Fatal("private metadata query")
		}
		return coverJSON(t, map[string]any{"recordings": []any{}}), nil
	})
	if _, err := client.Search(t.Context(), "纸船与晨星", "/private/artist", "/private/album", 0); err != nil {
		t.Fatal(err)
	}
}

func TestCoverFront404AndBackOnly(t *testing.T) {
	for _, status := range []int{200, 404} {
		client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
			if r.URL.Host == "musicbrainz.org" {
				return coverJSON(t, coverGroups("测试歌手甲")), nil
			}
			resp := coverJSON(t, map[string]any{"images": []any{map[string]any{"front": false, "approved": true, "thumbnails": map[string]string{"500": "ignored"}}}})
			resp.StatusCode = status
			return resp, nil
		})}
		got, err := client.Search(t.Context(), "", "测试歌手甲", "纸上旅行", 0)
		if err != nil || len(got) != 0 {
			t.Fatalf("got %+v %v", got, err)
		}
	}
}

func TestCoverDownloadArchiveRedirectsAndHTTPSUpgrade(t *testing.T) {
	data := testCoverImage(t, "png", 32, 32)
	calls := 0
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.Scheme != "https" || r.Header.Get("Referer") != "" || r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" {
			t.Fatal("unsafe redirect")
		}
		switch r.URL.Host {
		case "coverartarchive.org":
			return &http.Response{StatusCode: 307, Header: http.Header{"Location": {"http://archive.org/download/mbid-" + coverID + "/mbid-" + coverID + "-42-500.jpg"}}, Body: io.NopCloser(strings.NewReader(""))}, nil
		case "archive.org":
			return &http.Response{StatusCode: 302, Header: http.Header{"Location": {"https://ia123456.us.archive.org/items/mbid-" + coverID + "/mbid-" + coverID + "-42-500.jpg"}}, Body: io.NopCloser(strings.NewReader(""))}, nil
		default:
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"image/png"}}, Body: io.NopCloser(bytes.NewReader(data))}, nil
		}
	})}
	got, err := client.Download(t.Context(), CoverCandidate{URL: coverURL})
	if err != nil || !bytes.Equal(got, data) || calls != 3 {
		t.Fatalf("got %d bytes %v calls %d", len(got), err, calls)
	}
}

func TestCoverDownloadRejectsUntrustedURLsAndRedirects(t *testing.T) {
	for _, raw := range []string{"https://evil.invalid/image.jpg", "http://coverartarchive.org/release/" + coverID + "/front-500", "https://coverartarchive.org.evil.invalid/", "https://user:secret@coverartarchive.org/release/" + coverID + "/front-500", coverURL + "?secret=1", strings.Replace(coverURL, "front-500", "front", 1)} {
		client := CoverClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) { t.Fatal("unsafe initial URL fetched"); return nil, nil })}
		if _, err := client.Download(t.Context(), CoverCandidate{URL: raw}); !errors.Is(err, ErrCoverUnsafeURL) {
			t.Fatalf("unsafe initial URL got %v", err)
		}
	}
	for _, redirect := range []string{"https://evil.invalid/image.jpg", "https://archive.org.evil.invalid/download/mbid-" + coverID + "/x-1-500.jpg", "https://archive.org/download/arbitrary/x-1-500.jpg", "https://archive.org/download/mbid-" + coverID + "/music.mp3", "https://archive.org:8443/download/mbid-" + coverID + "/x-1-500.jpg", "https://archive.org/download/mbid-" + coverID + "/../private.jpg"} {
		calls := 0
		client := CoverClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) {
			calls++
			return &http.Response{StatusCode: 307, Header: http.Header{"Location": {redirect}}, Body: io.NopCloser(strings.NewReader(""))}, nil
		})}
		if _, err := client.Download(t.Context(), CoverCandidate{URL: coverURL}); !errors.Is(err, ErrCoverUnsafeURL) || calls != 1 {
			t.Fatalf("unsafe redirect %q got %v calls %d", redirect, err, calls)
		}
	}
}

func TestCoverJSONArchiveRedirect(t *testing.T) {
	client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "coverartarchive.org" {
			return &http.Response{StatusCode: 307, Header: http.Header{"Location": {"http://archive.org/download/mbid-" + coverID + "/index.json"}}, Body: io.NopCloser(strings.NewReader(""))}, nil
		}
		if r.URL.Scheme != "https" {
			t.Fatal("plaintext archive request")
		}
		return coverJSON(t, coverFront(true)), nil
	})}
	front, approved, err := client.hasFront(t.Context(), "release", coverID)
	if err != nil || !front || !approved {
		t.Fatalf("got %t %t %v", front, approved, err)
	}
}

func TestCoverInvalidImagesAndBoundedDownloads(t *testing.T) {
	valid := testCoverImage(t, "jpeg", 32, 32)
	for _, tt := range []struct {
		data []byte
		kind string
	}{
		{[]byte("not an image"), "image/jpeg"}, {valid[:len(valid)/2], "image/jpeg"}, {valid, "text/html"}, {testCoverImage(t, "png", 9000, 16), "image/png"}, {make([]byte, maxCoverBytes+1), "image/png"},
	} {
		client := CoverClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {tt.kind}}, Body: io.NopCloser(bytes.NewReader(tt.data))}, nil
		})}
		if _, err := client.Download(t.Context(), CoverCandidate{URL: coverURL}); err == nil {
			t.Fatal("invalid image accepted")
		}
	}
}

func TestCoverNetworkPrivacyDeadlineAndCooldown(t *testing.T) {
	client := CoverClient{Transport: lyricTransport(func(*http.Request) (*http.Response, error) { return nil, errors.New("private URL and metadata") })}
	if _, err := client.Download(t.Context(), CoverCandidate{URL: coverURL}); !errors.Is(err, ErrCoverUnavailable) || strings.Contains(err.Error(), "private") {
		t.Fatalf("got %v", err)
	}
	client.Timeout = 5 * time.Millisecond
	client.Transport = lyricTransport(func(r *http.Request) (*http.Response, error) { <-r.Context().Done(); return nil, r.Context().Err() })
	if _, err := client.Download(t.Context(), CoverCandidate{URL: coverURL}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("got %v", err)
	}
	calls := 0
	client.Timeout = 0
	client.Transport = lyricTransport(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 503, Header: http.Header{"Retry-After": {"120"}}, Body: io.NopCloser(strings.NewReader("private body"))}, nil
	})
	for range 2 {
		if _, err := client.Download(t.Context(), CoverCandidate{URL: coverURL}); err == nil {
			t.Fatal("service failure accepted")
		}
	}
	if calls != 1 {
		t.Fatal("ignored cooldown")
	}
}

func TestMusicBrainzRateLimitSharedAcrossClients(t *testing.T) {
	times := []time.Time{}
	transport := lyricTransport(func(*http.Request) (*http.Response, error) {
		times = append(times, time.Now())
		return coverJSON(t, map[string]any{"recordings": []any{}}), nil
	})
	first, second := CoverClient{Transport: transport}, CoverClient{Transport: transport}
	if _, err := first.Search(t.Context(), "纸船与晨星", "", "", 0); err != nil {
		t.Fatal(err)
	}
	if _, err := second.Search(t.Context(), "纸船与晨星", "", "", 0); err != nil {
		t.Fatal(err)
	}
	if len(times) != 2 || times[1].Sub(times[0]) < time.Second {
		t.Fatal("MusicBrainz exceeded one request per second")
	}
}

func TestSaveCoverContentAddressedAndAtomic(t *testing.T) {
	for _, format := range []string{"jpeg", "png"} {
		t.Run(format, func(t *testing.T) {
			data := testCoverImage(t, format, 32, 32)
			dir := filepath.Join(t.TempDir(), "covers")
			path, err := SaveCover(dir, data)
			if err != nil {
				t.Fatal(err)
			}
			digest := sha256.Sum256(data)
			ext := ".png"
			if format == "jpeg" {
				ext = ".jpg"
			}
			if filepath.Base(path) != hex.EncodeToString(digest[:])+ext {
				t.Fatal("filename is not content addressed")
			}
			got, err := os.ReadFile(path)
			if err != nil || !bytes.Equal(got, data) {
				t.Fatalf("invalid saved data %v", err)
			}
			again, err := SaveCover(dir, data)
			if err != nil || again != path {
				t.Fatal("identical cover was not reused")
			}
			entries, err := os.ReadDir(dir)
			if err != nil || len(entries) != 1 {
				t.Fatal("temporary files retained")
			}
		})
	}
}

func TestSaveCoverPreservesExistingFilesAndRejectsBadInput(t *testing.T) {
	data := testCoverImage(t, "png", 32, 32)
	dir := t.TempDir()
	digest := sha256.Sum256(data)
	path := filepath.Join(dir, hex.EncodeToString(digest[:])+".png")
	if err := os.WriteFile(path, []byte("existing private file"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := SaveCover(dir, data); err == nil {
		t.Fatal("conflicting file replaced")
	}
	if content, err := os.ReadFile(path); err != nil || string(content) != "existing private file" {
		t.Fatal("conflicting file was changed")
	}
	for _, bad := range [][]byte{nil, []byte("invalid"), data[:len(data)/2]} {
		if _, err := SaveCover(dir, bad); !errors.Is(err, ErrCoverInvalidImage) {
			t.Fatalf("invalid input got %v", err)
		}
	}
}

func TestSaveCoverConcurrentIdenticalContent(t *testing.T) {
	data := testCoverImage(t, "png", 32, 32)
	dir := t.TempDir()
	failures := make(chan error, 8)
	var workers sync.WaitGroup
	for range 8 {
		workers.Go(func() { _, err := SaveCover(dir, data); failures <- err })
	}
	workers.Wait()
	close(failures)
	for err := range failures {
		if err != nil {
			t.Fatal(err)
		}
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("incomplete save: %v entries %d", err, len(entries))
	}
}
