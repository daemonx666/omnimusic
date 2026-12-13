"""Render three original instrumental sketches. Requires Python 3 and ffmpeg."""
from array import array
from math import exp, pi, sin, tanh
from pathlib import Path
from random import Random
import subprocess

RATE = 32000
OUT = Path(__file__).resolve().parents[1] / 'assets' / 'studio'
OUT.mkdir(parents=True, exist_ok=True)
PIECES = [
    ('dawn', '雾中来信', 80, [(38, 57, 60, 64, 65), (34, 53, 57, 60, 62),
                       (41, 57, 60, 64, 67), (36, 55, 60, 62, 64)],
     [69, 72, 76, 74, 69, 65, 67, 64, 65, 69, 72, 67, 64, 62, 60, 62]),
    ('tram', '蓝线末班车', 100, [(40, 55, 59, 62, 66), (45, 55, 59, 61, 64),
                        (38, 54, 57, 61, 64), (35, 54, 57, 59, 62)],
     [71, 67, 62, 64, 69, 73, 71, 64, 66, 69, 73, 76, 74, 69, 66, 62]),
    ('tide', '月落潮生', 64, [(33, 52, 57, 60, 64), (41, 52, 57, 60, 67),
                     (36, 55, 60, 64, 67), (43, 55, 59, 62, 69)],
     [72, 76, 79, 76, 72, 69, 67, 69, 64, 67, 72, 76, 74, 71, 67, 64]),
]


def render(key, title, bpm, chords, melody):
    beat = 60 / bpm
    size = int(RATE * (32 * beat + 3))
    left, right = (array('f', [0]) * size for _ in range(2))
    rng = Random(key)

    def voice(at, note, gain, length, pan, kind='bell'):
        start = int(beat * at * RATE)
        omega = 2 * pi * 440 * 2 ** ((note - 69) / 12)
        count = min(int(length * RATE), size - start)
        for i in range(count):
            t = i / RATE
            phase = omega * t
            if kind == 'bell':
                tone = sin(phase + .45 * sin(phase * 2.01) * exp(-5*t)) + .18 * sin(phase * 2.003)
            elif kind == 'bass':
                tone = sin(phase) + .12 * sin(phase * 2)
            elif kind == 'hat':
                tone = rng.uniform(-1, 1)
            elif kind == 'kick':
                tone = sin(2*pi*(49*t + 3*(1-exp(-33*t))))
            else:
                tone = .5 * (sin(phase) + sin(phase*1.003))
            env = min(1, t / (.28 if kind == 'pad' else .004)) * exp(-3.8*t/length)
            value = tone * gain * env * min(1, (count-i)/300)
            left[start+i] += value * (1-pan)
            right[start+i] += value * (1+pan)

    for bar in range(8):
        chord = chords[bar % 4]
        at = bar * 4
        voice(at, chord[0], .24, 4 * beat, 0, 'bass')
        for j, note in enumerate(chord[1:]):
            voice(at + j * .045, note, .09, 5 * beat, (-1)**j * .28, 'pad')
        for j, offset in enumerate([0, .75, 1.5, 3] if key == 'tram' else [0, 1.5, 2, 2.75]):
            if j == 1 and bar % 2 == 0:
                continue
            voice(at + offset, melody[4*(bar%4)+j], .19, 2, .16 if j % 2 else -.14)
        if bar >= 2:
            for step in [0, 1, 3, 5, 6]:
                voice(at + step/2, chord[1+step%4] + 12, .07, .92, .42, 'bell')
        if key != 'tide' and 0 < bar < 7:
            for j in range(4):
                voice(at+j+.52, 60, .024, .08, -.24, 'hat')
            for j in [0, 2.5]:
                voice(at+j, 36, .19, .37, 0, 'kick')
    stereo = array('h')
    delay = int(.75 * beat * RATE)
    for i in range(size):
        if i >= delay:
            left[i] += .22 * right[i-delay]
            right[i] += .22 * left[i-delay]
        gain = min(1, (size-i)/(RATE*2))*29700
        stereo.extend(int(gain*tanh(1.45*v)) for v in (left[i], right[i]))
    path = OUT / f'{key}.mp3'
    subprocess.run(['ffmpeg', '-nostdin', '-n', '-loglevel', 'error', '-f', 's16le',
                    '-ar', str(RATE), '-ac', '2', '-i', '-', '-b:a', '112k',
                    '-metadata', f'title={title}', '-metadata', 'artist=OmniMusic',
                    '-metadata', 'album=Studio Sessions', str(path)], input=stereo.tobytes(), check=True)


if __name__ == '__main__':
    for piece in PIECES:
        render(*piece)
