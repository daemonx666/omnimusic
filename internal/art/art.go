// Package art provides original editorial photography and substitute sleeves.
// None of the substitutes is stored as a track's actual album cover.
package art

import (
	"bytes"
	_ "embed"
	"hash/fnv"
	"image"
	"image/draw"
	_ "image/png"
	"sync"
)

//go:embed hero.png
var Hero []byte

//go:embed sleeves.png
var sheet []byte

// Decode once, off the UI thread. Each cell has a compact, zero-origin RGBA
// buffer so native renderers need neither a crop nor a second copy of the atlas.
var Load = sync.OnceValue(func() [9]*image.RGBA {
	var covers [9]*image.RGBA
	src, _, err := image.Decode(bytes.NewReader(sheet))
	if err != nil {
		return covers
	}
	w, h := src.Bounds().Dx()/3, src.Bounds().Dy()/3
	for i := range covers {
		cell := image.NewRGBA(image.Rect(0, 0, w-4, h-4))
		draw.Draw(cell, cell.Bounds(), src, image.Pt((i%3)*w+2, (i/3)*h+2), draw.Src)
		covers[i] = cell
	}
	return covers
})

func Sleeve(key string) *image.RGBA {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(key))
	return Load()[hash.Sum32()%9]
}
