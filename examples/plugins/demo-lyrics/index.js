export function searchLyrics({ title }) {
  if (title !== "Test recording") return { lines: [] };
  return { lines: [
    { start: 0, end: 3600, translation: "测试录音", words: [
      { start: 0, end: 900, text: "Test " },
      { start: 900, end: 3600, text: "recording" }
    ] },
    { start: 3600, end: 6000, text: "OmniMusic", translation: "音乐播放器" }
  ] };
}
