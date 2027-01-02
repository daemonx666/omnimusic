package metadata

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

func TestArchiveShardsAndThumb500(t *testing.T) {
	release := "mbid-956fbc58-362d-43b8-b880-3779e0508559"
	image := testCoverImage(t, "jpeg", 50, 50)
	for _, swap := range []bool{false, true} {
		client := CoverClient{Transport: lyricTransport(func(r *http.Request) (*http.Response, error) {
			filename := "index.json"
			if r.Header.Get("Accept") != "application/json" {
				filename = release + "-34025419985_thumb500.jpg"
			}
			redirect := func(to string) *http.Response {
				return &http.Response{StatusCode: 302, Header: http.Header{"Location": {to}}, Body: io.NopCloser(strings.NewReader(""))}
			}
			switch r.URL.Host {
			case "coverartarchive.org":
				return redirect("https://archive.org/download/" + release + "/" + filename), nil
			case "archive.org":
				if swap && filename != "index.json" {
					filename = release + "-1_thumb500.jpg"
				}
				return redirect("https://dn710607.ca.archive.org/0/items/" + release + "/" + filename), nil
			case "dn710607.ca.archive.org":
				if filename == "index.json" {
					return coverJSON(t, coverFront(true)), nil
				}
				return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"image/jpeg"}}, Body: io.NopCloser(bytes.NewReader(image))}, nil
			default:
				t.Fatalf("unexpected host %s", r.URL.Host)
				return nil, nil
			}
		})}
		has, approved, err := client.hasFront(t.Context(), "release-group", coverID)
		if err != nil || !has || !approved {
			t.Fatalf("index redirect: %v %v %v", has, approved, err)
		}
		data, err := client.Download(t.Context(), CoverCandidate{URL: coverURL})
		if swap {
			if !errors.Is(err, ErrCoverUnsafeURL) {
				t.Fatalf("accepted a different archive object: %v", err)
			}
		} else if err != nil || !bytes.Equal(data, image) {
			t.Fatalf("thumbnail redirect: %d %v", len(data), err)
		}
	}
}

func TestArchiveRoutesRejectOtherHostsAndFiles(t *testing.T) {
	item := "mbid-" + coverID
	root := "https://dn710607.ca.archive.org/0/items/" + item + "/"
	for _, raw := range []string{
		root + "index.json?out=1", root + "secret/other/index.json", root + "anything-500.jpg", root + item + "-111_thumb1200.jpg",
		root + item + "-22_thumb500.jpg.mp3", root + "mbid-00000000-0000-0000-0000-000000000000-1_thumb500.jpg",
		strings.Replace(root, "archive.org", "archive.org.invalid", 1) + "index.json",
		strings.Replace(root, "/0/", "/unexpected/", 1) + "index.json",
	} {
		u, err := url.Parse(raw)
		if err != nil {
			t.Fatal(err)
		}
		if _, ok := archiveArtworkObject(u); ok {
			t.Errorf("unexpected route accepted: %s", raw)
		}
	}
}
