package app

import (
	"cmp"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

var playMark = sync.OnceValue(func() *core.SVG {
	return core.MustParseSVG([]byte(`<svg viewBox="0 0 24 24" fill="currentColor"><path d="M6 4.6Q6 2.6 8 3.8L21 11Q22.8 12 21 13L8 20.2Q6 21.4 6 19.4Z"/></svg>`))
})
var pauseMark = sync.OnceValue(func() *core.SVG {
	return core.MustParseSVG([]byte(`<svg viewBox="0 0 24 24" fill="currentColor"><rect x="5" y="4" width="5" height="16" rx="1.4"/><rect x="14" y="4" width="5" height="16" rx="1.4"/></svg>`))
})

func (a *client) modeButton() node {
	name, i, c := a.t("顺序播放", "In order"), lucide.ListOrdered, muted
	switch a.state.Mode {
	case "one":
		name, i, c = a.t("单曲循环", "Repeat one"), lucide.Repeat1, accent
	case "repeat":
		name, i, c = a.t("列表循环", "Repeat queue"), lucide.Repeat, accent
	case "shuffle":
		name, i, c = a.t("随机播放", "Shuffle"), lucide.Shuffle, accent
	}
	return round("mode", name, i, 18, 40, c, func() {
		a.player.CycleMode()
		names := map[string]string{"normal": a.t("顺序播放", "In order"), "one": a.t("单曲循环", "Repeat one"), "repeat": a.t("列表循环", "Repeat queue"), "shuffle": a.t("随机播放", "Shuffle")}
		a.toast(names[a.state.Mode])
	})
}
func (a *client) queueButton() node {
	return round("queue", a.t("播放队列", "Play queue"), lucide.ListMusic, 20, 40, muted, func() {
		if a.page.GetUntracked().page == "queue" {
			a.back()
		} else {
			a.goTo("queue", "")
		}
	})
}
func (a *client) playButton(size pt) node {
	name, i := a.t("播放", "Play"), playMark
	if a.state.Playing {
		name, i = a.t("暂停", "Pause"), pauseMark
	} else if a.state.Error != "" {
		name, i = a.t("重试播放", "Retry playback"), lucide.RotateCw
	}
	s := square(size)
	s.Background = accent
	s.CornerRadius = size / 2
	s.AlignItems = core.AlignCenter
	s.JustifyContent = core.JustifyCenter
	s.Hover = &style{Background: core.ColorAccentHover}
	s.Active = &style{Background: core.ColorAccentPressed}
	return button("play", name, s, func() {
		if a.state.Index >= 0 && a.state.Error != "" {
			a.player.Play()
		} else if a.state.Index >= 0 {
			a.player.Toggle()
		} else if len(a.tracks) > 0 {
			a.player.Replace(a.tracks, 0)
		} else {
			a.pickFiles()
		}
	}, glyph(i, size*.48, onAccent))
}
func (a *client) controls(large bool) node {
	size, space := pt(38), pt(7)
	if large {
		size = 56
		space = 15
	}
	return core.HStack(style{Gap: space, JustifyContent: core.JustifyCenter},
		a.modeButton(), round("prev", a.t("上一首", "Previous"), lucide.SkipBack, 21, 40, text, a.player.Previous),
		a.playButton(size), round("next", a.t("下一首", "Next"), lucide.SkipForward, 21, 40, text, a.player.Next), a.queueButton())
}
func (a *client) timeline() node {
	t, _ := a.current()
	duration := cmp.Or(a.state.DurationMS, t.DurationMS)
	current := label("", 11, normal, muted)
	current.TestID = "elapsed"
	current.ContentFunc = func() string { return clock(a.position.Get()) }
	current.Style.Width = core.Pt(42)
	current.Style.TextAlign = core.TextAlignEnd
	end := label(clock(duration), 11, normal, muted)
	end.Style.Width = core.Pt(42)
	slider := ui.Slider{TestID: "progress", Label: a.t("播放进度", "Seek"), Style: grow(), Max: float64(max(1, duration)), Disabled: func() bool { return duration <= 0 },
		Value: func() float64 { return float64(a.position.Get()) }, OnChange: func(v float64) { a.player.Seek(int(v)) }, ValueText: func(v float64) string { return clock(int(v)) }}
	return row(9, current, slider, end)
}
func (a *client) volumeBar() node {
	mute := dynamic(func() node {
		v := a.volume.Get()
		name, i := a.t("静音", "Mute"), lucide.Volume2
		if v <= 0 {
			name, i = a.t("取消静音", "Unmute"), lucide.VolumeX
		}
		return round("mute", name, i, 18, 34, muted, func() {
			if v > 0 {
				a.lastVolume = v
				a.player.SetVolume(0)
			} else {
				a.player.SetVolume(cmp.Or(a.lastVolume, .8))
			}
		})
	})
	return row(4, mute, ui.Slider{TestID: "volume", Label: a.t("音量", "Volume"), Max: 1, Value: a.volume.Get, OnChange: a.player.SetVolume, Style: style{Width: core.Pt(90)}})
}
func (a *client) playerBar(l layout) node {
	t, ok := a.current()
	title, artist := a.t("尚未播放", "Not playing"), a.t("选择一首歌", "Choose a song")
	if ok {
		title, artist = t.Title, a.artist(t)
	}
	if a.state.Loading && !a.state.Playing {
		artist = a.t("正在加载…", "Loading…")
	}
	if a.state.Error != "" {
		artist = a.t("无法播放，按播放键重试", "Press play to retry")
	}
	open := func() {
		if !ok {
			a.goTo("library", "")
			return
		}
		if a.page.GetUntracked().page == "now" {
			a.back()
		} else {
			a.goTo("now", "")
		}
	}
	s := grow()
	s.Direction = core.Row
	s.AlignItems = core.AlignCenter
	s.Gap = 12
	s.CornerRadius = 10
	s.Padding = core.All(4)
	side := pt(54)
	if l.compact {
		side = 44
	}
	var image node
	if ok {
		image = a.cover(t, side)
	} else {
		art := square(side)
		art.Background = hover
		art.AlignItems = core.AlignCenter
		art.JustifyContent = core.JustifyCenter
		art.CornerRadius = 9
		image = core.VStack(art, glyph(lucide.Disc3, 26, muted))
	}
	info := button("now", a.t("打开正在播放", "Open now playing"), s, open, image, stretch(label(title, 14, semi, text), gap(4), label(artist, 12, normal, muted)))
	bar := style{Height: core.Pt(94), Gap: 16, Padding: core.Symmetric(0, 22), Background: surface, Borders: core.Edges{Top: 1}, BorderColor: edge, FlexShrink: core.NoShrink}
	if l.compact {
		bar.Height = core.Pt(66)
		bar.Padding = core.Symmetric(0, 12)
		bar.Gap = 6
		children := []node{info}
		if l.width > 380 && ok {
			children = append(children, a.heart(t, "bar-like"))
		}
		children = append(children, a.playButton(37), a.queueButton())
		return core.HStack(bar, children...)
	}
	left := grow()
	left.Gap = 6
	leading := []node{info}
	if ok && l.width > 910 {
		leading = append(leading, a.heart(t, "bar-like"))
	}
	mid := style{Width: core.Pt(min(600, l.width*.43)), JustifyContent: core.JustifyCenter, Gap: 4}
	right := grow()
	right.JustifyContent = core.JustifyEnd
	right.Gap = 4
	trailing := []node{}
	if ok {
		if l.width > 1060 {
			trailing = append(trailing, round("bar-art", a.t("匹配专辑封面", "Find artwork"), lucide.ImagePlus, 18, 36, muted, func() { a.openMatch(t, "cover") }))
		}
		trailing = append(trailing, round("bar-lyrics", a.t("歌词", "Lyrics"), lucide.MicVocal, 18, 36, muted, func() { a.goTo("now", "") }))
	}
	if l.width >= 810 {
		trailing = append(trailing, a.volumeBar())
	}
	if ok {
		trailing = append(trailing, round("mini", a.t("迷你播放器", "Mini player"), lucide.PanelRight, 18, 36, muted, a.toggleMini))
	}
	return core.HStack(bar, core.HStack(left, leading...), core.VStack(mid, a.controls(false), a.timeline()), core.HStack(right, trailing...))
}

func (a *client) toggleMini() {
	if a.mini.GetUntracked() {
		a.mini.Set(false)
		a.cx.SetWindowFrame(a.previousFrame)
	} else {
		a.previousFrame = a.cx.Env().WindowFrame()
		a.mini.Set(true)
		a.cx.SetWindowFrame(core.WindowFrame{Width: 380, Height: 554})
	}
}

func (a *client) miniPlayer(l layout) node {
	return dynamic(func() node {
		a.transport.Get()
		song, ok := a.current()
		if !ok {
			return centered(pill("exit-mini", a.t("返回", "Back"), lucide.Maximize2, true, a.toggleMini))
		}
		side := max(90, min(l.width-48, l.height-225, 360))
		line := core.Text{MaxLines: 1, Style: style{FontSize: 14, Color: muted, TextAlign: core.TextAlignCenter}, ContentFunc: func() string {
			if i := a.active.Get(); i >= 0 && i < len(a.lines) {
				return a.lines[i].Text
			}
			return a.artist(song)
		}}
		return core.VStack(style{FlexGrow: 1, Background: bg, Padding: core.All(16), JustifyContent: core.JustifyCenter, Gap: 10},
			row(8, a.heart(song, "mini-like"), core.Spacer(), round("exit-mini", a.t("还原窗口", "Restore window"), lucide.Maximize2, 18, 34, muted, a.toggleMini)),
			core.HStack(style{JustifyContent: core.JustifyCenter}, a.cover(song, side)), core.HStack(style{JustifyContent: core.JustifyCenter}, label(song.Title, 17, semi, text)), line, a.timeline(), a.controls(false))
	})
}

func (a *client) nowPlaying(l layout) node {
	return dynamic(func() node {
		a.transport.Get()
		t, ok := a.current()
		if !ok {
			if len(a.tracks) == 0 {
				return a.emptyMusic()
			}
			return centered(glyph(lucide.Headphones, 38, accent), pill("start-listening", a.t("开始播放", "Start listening"), lucide.Play, true, func() { a.player.Replace(a.tracks, 0) }))
		}
		width := l.usable
		if l.compact {
			return a.portrait(l, t)
		}
		artSide := max(148, min(width*.415, l.height-392, 436))
		title := playerTitle(t.Title, 24)
		meta := stretch(title, gap(6), label(a.artist(t), 15, medium, muted))
		art := square(artSide)
		art.CornerRadius = 12
		art.ShadowColor = core.RGBA(0x080a11, .22)
		art.ShadowRadius = 24
		art.ShadowOffset = core.Point{Y: 10}
		sleeve := button("change-cover", a.t("匹配专辑封面", "Find album artwork"), art, func() { a.openMatch(t, "cover") }, a.cover(t, artSide))
		stack := []node{sleeve, gap(19), row(8, meta, a.heart(t, "player-like")), gap(13),
			button("album-page", a.album(t), style{Direction: core.Row, Gap: 6, CornerRadius: 6, AlignItems: core.AlignCenter, AlignSelf: core.AlignStart}, func() { a.goTo("album", t.ID) }, glyph(lucide.Disc3, 15, muted), label(a.album(t), 13, normal, muted))}
		if artSide >= 268 {
			stack = append(stack, gap(18), row(6, pill("cover-picker", a.t("封面", "Artwork"), lucide.ImagePlus, false, func() { a.openMatch(t, "cover") }), pill("lyrics-picker", a.t("歌词", "Lyrics"), lucide.MicVocal, false, func() { a.openMatch(t, "lyrics") })))
		}
		return core.HStack(style{FlexGrow: 1, AlignItems: core.AlignStretch, Gap: max(24, width*.06), Padding: core.Edges{Left: l.pad + 10, Right: l.pad + 10, Bottom: 25}},
			core.VStack(style{Width: core.Pt(artSide), JustifyContent: core.JustifyCenter}, stack...), a.lyricsPane(t, false))
	})
}

func (a *client) portrait(l layout, t track) node {
	lyrics := a.showLines
	artSide := max(82, min(l.width-2*l.pad-12, l.height-356, 440))
	headline := stretch(playerTitle(t.Title, 21), gap(5), label(a.artist(t), 15, medium, muted))
	switcher := dynamic(func() node {
		if lyrics.Get() {
			return a.lyricsPane(t, true)
		}
		art := square(artSide)
		art.ShadowColor = core.RGBA(0x080a11, .25)
		art.ShadowRadius = 22
		art.ShadowOffset = core.Point{Y: 10}
		art.CornerRadius = 12
		group := []node{button("portrait-cover", a.t("显示歌词", "Show lyrics"), art, func() { lyrics.Set(true) }, a.cover(t, artSide))}
		if l.height-artSide > 391 {
			group = append(group, gap(20), dynamic(func() node {
				if i := a.active.Get(); i >= 0 && i < len(a.lines) {
					return button("open-line", a.t("显示歌词", "Show lyrics"), style{CornerRadius: 8, Padding: core.Symmetric(6, 8)}, func() { lyrics.Set(true) }, label(a.lines[i].Text, 15, medium, text))
				}
				if len(a.lines) == 0 {
					return button("missing-lyrics", a.t("匹配歌词", "Find lyrics"), style{Direction: core.Row, Gap: 7, AlignItems: core.AlignCenter, Padding: core.Symmetric(7, 13), CornerRadius: 15}, func() { a.openMatch(t, "lyrics") }, glyph(lucide.Search, 15, muted), label(a.t("匹配歌词", "Find lyrics"), 13, medium, muted))
				}
				return label(a.album(t), 14, medium, muted)
			}))
		}
		return core.VStack(style{FlexGrow: 1, FlexBasis: core.Pt(0), AlignItems: core.AlignCenter, JustifyContent: core.JustifyCenter}, group...)
	})
	main := style{FlexGrow: 1, Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 18}, Gap: 9}
	return core.VStack(main, switcher, row(8, headline, a.heart(t, "player-like"), round("track-actions", a.t("歌曲选项", "Track options"), lucide.Ellipsis, 20, 38, muted, func() { a.goTo("actions", t.ID) })),
		a.timeline(), a.controls(true), core.HStack(style{JustifyContent: core.JustifyCenter, Gap: 10},
			dynamic(func() node {
				if lyrics.Get() {
					return pill("lyrics-picker", a.t("找歌词", "Match"), lucide.Search, false, func() { a.openMatch(t, "lyrics") })
				}
				return pill("cover-picker", a.t("换封面", "Artwork"), lucide.ImagePlus, false, func() { a.openMatch(t, "cover") })
			}),
			dynamic(func() node {
				name, i := a.t("歌词", "Lyrics"), lucide.MicVocal
				if lyrics.Get() {
					name, i = a.t("看封面", "Cover"), lucide.Disc3
				}
				return pill("show-lyrics", name, i, false, func() { lyrics.Set(!lyrics.GetUntracked()) })
			}),
			pill("rate", fmt.Sprintf("%g×", a.state.Rate), nil, false, a.cycleRate)))
}

func (a *client) playerBackground() node {
	return dynamic(func() node {
		a.transport.Get()
		song, ok := a.current()
		if !ok {
			return gap(0)
		}
		image, fallback := coverSources(song)
		box := fill()
		box.Width = core.Pct(100)
		box.Height = core.Pct(100)
		shade := fill()
		shade.Gradients = []core.Gradient{core.LinearGradient(166, bg.Faded(.59), bg.Faded(.84), bg.Faded(.97))}
		return core.View{Style: fill(), PointerEvents: core.PointerEventsNone, Children: []node{
			core.Image{Source: image, Placeholder: fallback, Style: box, ResizeMode: core.Cover, BlurRadius: 60, MaxPixels: 120, ElementsHidden: true, Still: true},
			core.View{Style: shade},
		}}
	})
}

func (a *client) lyricsPane(t track, compact bool) node {
	if len(a.lines) == 0 {
		return centered(glyph(lucide.MicVocal, 35, muted), label(a.t("这首歌还没有歌词", "No lyrics yet"), 17, semi, text),
			pill("find-lyrics", a.t("匹配歌词", "Find lyrics"), lucide.Search, true, func() { a.openMatch(t, "lyrics") }))
	}
	lines := a.lines
	return core.Dynamic(func(cx *core.Scope) node {
		ref := &core.Ref{}
		following := core.NewSignal(cx, true)
		if a.synced {
			cx.Effect(func() {
				index := a.active.Get()
				reduce := cx.Env().ReduceMotion()
				if following.Get() && index >= 0 {
					cx.AfterFunc(time.Millisecond, func() {
						if following.GetUntracked() {
							ref.ScrollToIndexAt(index, .46, 0, !reduce)
						}
					})
				}
			})
		}
		list := core.List{Ref: ref, TestID: "lyric-lines", Style: grow(), EstimatedSize: 64, HideIndicator: true, MaxCells: 14,
			Count: func() int { return len(lines) }, InitialScrollIndex: max(0, a.active.GetUntracked()-2),
			OnScrollDragStart: func(core.ScrollEvent) {
				if a.synced {
					following.Set(false)
				}
			},
			Row: func(cx *core.Scope, r core.ListRow) node {
				return dynamic(func() node {
					i := r.Index()
					if i < 0 || i >= len(lines) {
						return gap(0)
					}
					line := lines[i]
					size := pt(24)
					if compact {
						size = 19
					}
					words := core.Text{Content: line.Text, Style: style{FontSize: size, FontWeight: semi, LineHeight: size * 1.43, Color: muted}}
					if len(line.Words) > 0 {
						words.Content = ""
						words.SpansFunc = func() []core.Span {
							if i != a.active.Get() {
								return []core.Span{{Content: line.Text}}
							}
							split := line.SungBytes(a.position.Get() - a.bindings[t.ID].OffsetMS)
							if split == len(line.Text) {
								return []core.Span{{Content: line.Text}}
							}
							rest := core.Span{Content: line.Text[split:], Style: style{Color: text.Faded(.64)}}
							if split == 0 {
								return []core.Span{rest}
							}
							return []core.Span{{Content: line.Text[:split], Style: style{Color: accent}}, rest}
						}
					}
					words.StyleFunc = func() style {
						if !a.synced {
							return style{Color: text, FontWeight: medium}
						}
						if i == a.active.Get() {
							return style{Color: accent, FontWeight: bold}
						}
						return style{Color: muted, FontWeight: medium}
					}
					content := []node{words}
					if line.Translation != "" {
						content = append(content, paragraph(line.Translation, size*.68, muted))
					}
					s := style{CornerRadius: 10, Padding: core.Symmetric(12, 10), Gap: 4}
					if !a.synced {
						return core.VStack(s, content...)
					}
					return button(fmt.Sprintf("lyric-%d", i), line.Text, s, func() {
						following.Set(true)
						a.player.Seek(max(0, line.MS+a.bindings[t.ID].OffsetMS))
					}, content...)
				})
			}}
		controls := []node{}
		if !compact {
			controls = append(controls, round("rematch", a.t("重新匹配", "Rematch"), lucide.Search, 16, 34, muted, func() { a.openMatch(t, "lyrics") }))
		} else if a.synced {
			controls = append(controls, core.Spacer())
		}
		if a.synced {
			controls = append(controls, dynamic(func() node {
				if following.Get() {
					return gap(0)
				}
				return button("follow-lyrics", a.t("回到当前句", "Follow current line"),
					style{Direction: core.Row, AlignItems: core.AlignCenter, Gap: 5, Padding: core.Symmetric(8, 10), CornerRadius: 16, Background: accent.Faded(.12)},
					func() { following.Set(true) }, glyph(lucide.LocateFixed, 14, accent), label(a.t("跟随", "Follow"), 12, semi, accent))
			}))
			for _, step := range []int{-250, 250} {
				id, name, i := "early", a.t("提前 0.25 秒", "Earlier by 0.25s"), lucide.Minus
				if step > 0 {
					id, name, i = "late", a.t("延后 0.25 秒", "Later by 0.25s"), lucide.Plus
				}
				controls = append(controls, round(id, name, i, 16, 33, muted, func() { b := a.bindings[t.ID]; b.OffsetMS = min(60000, max(-60000, b.OffsetMS+step)); a.bind(t.ID, b) }))
				if step < 0 {
					controls = append(controls, button("reset-timing", a.t("重置歌词时间", "Reset lyric timing"),
						style{Padding: core.Symmetric(7, 8), CornerRadius: 8}, func() {
							b := a.bindings[t.ID]
							b.OffsetMS = 0
							a.bind(t.ID, b)
						}, label(fmt.Sprintf("%+.2fs", float64(a.bindings[t.ID].OffsetMS)/1000), 12, medium, muted)))
				}
			}
			if compact {
				controls = append(controls, core.Spacer())
			}
		}
		if !compact {
			source := cmp.Or(a.bindings[t.ID].LyricSource, a.t("本地歌词", "Local lyrics"))
			controls = append(controls, core.Spacer(), label(strings.TrimSpace(source), 11, normal, muted))
		}
		return stretch(list, gap(7), row(4, controls...))
	})
}

// Keep the complete title readable before controls in the same row.
func playerTitle(title string, size pt) core.Text {
	name := label(title, size, bold, text)
	name.TestID = "player-title"
	name.MaxLines = 2
	name.Style.LineHeight = size * 1.24
	return name
}
