package metadata

import "testing"

func TestWordTimingFollowsLineRepeatsAndOffset(t *testing.T) {
	lines := ParseLyrics("[offset:100]\n[00:02.00][00:12.00]<00:02.12>风 <00:02.50>North <00:03>光\n[00:02]自造译文")
	if len(lines) != 2 || lines[0].Translation != "自造译文" {
		t.Fatalf("timed lyrics=%+v", lines)
	}
	for _, l := range lines {
		for dt, want := range map[int]string{-1: "", 119: "", 120: "风 ", 499: "风 ", 500: "风 North ", 1000: "风 North 光"} {
			if got := l.Text[:l.SungBytes(l.MS+dt)]; got != want {
				t.Errorf("line %d + %d = %q, want %q", l.MS, dt, got, want)
			}
		}
	}
}

func TestBadWordTimingFallsBackToWholeLine(t *testing.T) {
	for _, text := range []string{"[00:01]甲<00:03>乙<00:02>丙", "[00:01]甲乙丙[00:02]", "[00:01]甲乙丙"} {
		l := ParseLyrics(text)[0]
		if l.Text != "甲乙丙" || l.SungBytes(1000) != len(l.Text) || l.SungBytes(900) != 0 {
			t.Fatalf("%+v", l)
		}
	}
}
