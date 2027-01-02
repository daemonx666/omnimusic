// Command omnimusic is the native entry point for macOS, Windows, Android and iOS.
package main

import (
	"embed"
	"github.com/daemonx666/omnimusic/internal/app"
	"github.com/nsgo-dev/nsgo"
	"github.com/nsgo-dev/nsgo/core"
)

//go:embed assets/studio/*.mp3
var studio embed.FS

func Root(cx *core.Scope) core.Node { return app.Root(cx, studio) }

func main() {
	nsgo.Run(Root,
		nsgo.WindowSize(1280, 840),
		nsgo.WindowConstraints(core.WindowConstraints{MinWidth: 360, MinHeight: 480}),
		nsgo.Appearance(core.AppearanceDark),
	)
}
