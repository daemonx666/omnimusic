package app

import (
	"testing"

	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestAlbumArtworkStaysWithItsArtist(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("checks in-memory album identity")
	}
	data, dir := sample(t, true)
	// A compilation, a second artist with a record of the same name,
	// and a recording that already has its own sleeve.
	for i := range 4 {
		data.Tracks[i].Album = "Horizon"
		data.Tracks[i].AlbumArtist = "Studio A"
		if i != 3 {
			data.Tracks[i].Cover = ""
		}
	}
	data.Tracks[1].Album = " horizon "
	data.Tracks[2].AlbumArtist = "Studio B"
	data.Session.Queue = append(data.Session.Queue, data.Tracks[1].ID)
	v, a := render(t, data, dir, 1120, 780, core.OSMacOS)
	v.Press("id:now")
	v.Press("id:album-page")
	p := a.page.GetUntracked()
	if a.title(p) != "Horizon" || len(a.rowsFor(p)) != 3 || len(a.groups("albums")) != len(data.Tracks)-2 {
		t.Fatal("album lost a guest performer or mixed artists")
	}
	v.Press("id:album-artwork")
	if !v.Exists("id:fill-album") || !a.match.fillAlbum.GetUntracked() || a.match.artist.GetUntracked() != "Studio A" {
		t.Fatal("album picker should offer other missing covers and use the album artist")
	}
	v.Press("id:back")
	image := data.Tracks[4].Cover
	a.bindArtwork(data.Tracks[0], image, "test", true)
	queue := a.player.Snapshot().Queue
	if queue[0].Cover != image || queue[1].Cover != image || queue[len(queue)-1].Cover != image ||
		queue[2].Cover != "" || queue[3].Cover != data.Tracks[3].Cover || queue[0].Lyrics != data.Tracks[0].Lyrics {
		t.Fatal("unexpected cover propagation in the queue")
	}
}
