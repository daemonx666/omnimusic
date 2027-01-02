package main

import (
	"testing"
	"time"

	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestMain(m *testing.M) { nsgotest.Main(m) }

// Start the shipping root, including the embedded MP3s and native decoder.
// Muting the app before the first selection leaves system volume untouched.
func TestInstalledStudio(t *testing.T) {
	if target := nsgotest.Target(); target != "macos" && target != "windows" {
		t.Skip("requires a desktop decoder and volume controls")
	}
	v := nsgotest.Start(t, Root, nsgotest.Size(1280, 810))
	v.WaitFor("id:studio-0", 18*time.Second)
	v.Screenshot("first-run")
	v.Press("id:mute")
	v.Press("id:studio-0")
	v.WaitForGone("id:studio-0", 20*time.Second)
	v.WaitFor("id:now", 8*time.Second)
	v.Press("id:now")
	v.WaitFor("id:elapsed", 8*time.Second)
	v.WaitUntil(12*time.Second, func() bool {
		elapsed := v.Find("id:elapsed").Text
		return elapsed != "" && elapsed != "0:00"
	})
	v.Press("id:next")
	v.WaitUntil(12*time.Second, func() bool { return v.Exists("text:蓝线末班车") })
	v.Press("id:play")
	v.Press("id:queue")
	v.WaitFor("id:song-2", 5*time.Second)
}
