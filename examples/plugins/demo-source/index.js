// Remote test fixture. Availability depends on Internet Archive.
const track = { id: "test", name: "Test recording", artists: [{ name: "Internet Archive" }], album: { name: "Audio test" } };
export function home() { return { sections: [{ title: "Demo", tracks: [track] }] }; }
export function search({ query, offset }) {
  return { tracks: !offset && JSON.stringify(track).toLowerCase().includes(query.toLowerCase()) ? [track] : [], more: false };
}
export function suggest() { return [track.name]; }
export function stream({ id }) {
  if (id !== track.id) throw Error("unavailable");
  return { url: "https://archive.org/download/testmp3testfile/mpthreetest.mp3", type: "mp3" };
}
export function download(args) { return { ...stream(args), ext: "mp3", fileName: "Test.mp3", headers: {} }; }
