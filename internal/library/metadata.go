package library

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
)

type audioMetadata struct {
	track   Track
	picture []byte
}

func readAt(file *os.File, offset, size, total int64) ([]byte, error) {
	if offset < 0 || size < 0 || size > maxMetadata || offset > total || size > total-offset {
		return nil, errors.New("invalid or oversized metadata length")
	}
	data := make([]byte, int(size))
	_, err := file.ReadAt(data, offset)
	return data, err
}
func be32(data []byte) uint32 { return binary.BigEndian.Uint32(data) }
func le32(data []byte) uint32 { return binary.LittleEndian.Uint32(data) }

func readMetadata(file *os.File, size int64, ext string) (audioMetadata, error) {
	var out audioMetadata
	head, err := readAt(file, 0, min(size, 12), size)
	if err != nil {
		return out, err
	}
	switch {
	case len(head) >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "WAVE":
		err = readWAV(file, size, &out)
	case len(head) >= 4 && string(head[:4]) == "fLaC":
		err = readFLAC(file, size, &out)
	case len(head) >= 4 && string(head[:4]) == "OggS":
		err = readOgg(file, size, &out)
	case len(head) >= 8 && string(head[4:8]) == "ftyp":
		err = readMP4(file, size, &out)
	case ext == ".mp3" || ext == ".aac":
		err = readMPEG(file, size, ext, &out)
	default:
		err = errors.New("unrecognized audio container")
	}
	return out, err
}

func readWAV(file *os.File, size int64, out *audioMetadata) error {
	var rate uint32
	var audioBytes int64
	for offset, count := int64(12), 0; offset+8 <= size; count++ {
		if count > 65536 {
			return errors.New("too many WAV chunks")
		}
		header, err := readAt(file, offset, 8, size)
		if err != nil {
			return err
		}
		length := int64(le32(header[4:]))
		start := offset + 8
		if length > size-start {
			return errors.New("truncated WAV chunk")
		}
		switch string(header[:4]) {
		case "fmt ":
			if length < 16 {
				return errors.New("invalid WAV format")
			}
			data, err := readAt(file, start, 16, size)
			if err != nil {
				return err
			}
			rate = le32(data[8:12])
		case "data":
			audioBytes += length
		case "LIST":
			if length <= maxMetadata {
				data, err := readAt(file, start, length, size)
				if err != nil {
					return err
				}
				if len(data) >= 4 && string(data[:4]) == "INFO" {
					for data = data[4:]; len(data) >= 8; {
						n := int(le32(data[4:8]))
						if n > len(data)-8 {
							break
						}
						value := decodeText(data[8:8+n], 3)
						switch string(data[:4]) {
						case "INAM":
							out.track.Title = value
						case "IART":
							out.track.Artist = value
						case "IPRD":
							out.track.Album = value
						case "IGNR":
							out.track.Genre = value
						case "ICRD":
							out.track.Year = firstInt(value)
						case "ITRK":
							out.track.Number = firstInt(value)
						}
						next := 8 + n + (n & 1)
						if next > len(data) {
							break
						}
						data = data[next:]
					}
				}
			}
		case "id3 ", "ID3 ":
			data, err := readAt(file, start, length, size)
			if err != nil {
				return err
			}
			if err := parseID3(data, out); err != nil {
				return err
			}
		}
		offset = start + length + (length & 1)
	}
	if rate == 0 || audioBytes == 0 {
		return errors.New("WAV has no playable data")
	}
	out.track.DurationMS = int(audioBytes * 1000 / int64(rate))
	return nil
}

func readFLAC(file *os.File, size int64, out *audioMetadata) error {
	offset := int64(4)
	for count := 0; count < 2048; count++ {
		header, err := readAt(file, offset, 4, size)
		if err != nil {
			return err
		}
		kind := header[0] & 127
		length := int64(header[1])<<16 | int64(header[2])<<8 | int64(header[3])
		offset += 4
		if length > size-offset {
			return errors.New("truncated FLAC metadata")
		}
		if count == 0 && (kind != 0 || length != 34) {
			return errors.New("invalid FLAC stream information")
		}
		if kind == 0 || kind == 4 || kind == 6 {
			data, err := readAt(file, offset, length, size)
			if err != nil {
				return err
			}
			switch kind {
			case 0:
				if len(data) != 34 {
					return errors.New("invalid FLAC stream information")
				}
				packed := binary.BigEndian.Uint64(data[10:18])
				rate := packed >> 44
				samples := packed & 0xfffffffff
				if rate == 0 {
					return errors.New("invalid FLAC sample rate")
				}
				out.track.DurationMS = int(samples * 1000 / rate)
			case 4:
				if err := parseComments(data, out); err != nil {
					return err
				}
			case 6:
				if picture, err := parseFLACPicture(data); err == nil && len(out.picture) == 0 {
					out.picture = picture
				}
			}
		}
		offset += length
		if header[0]&128 != 0 {
			if offset >= size {
				return errors.New("FLAC has no audio frames")
			}
			return nil
		}
	}
	return errors.New("too many FLAC metadata blocks")
}

func parseComments(data []byte, out *audioMetadata) error {
	take := func() ([]byte, error) {
		if len(data) < 4 {
			return nil, io.ErrUnexpectedEOF
		}
		n := uint64(le32(data))
		data = data[4:]
		if n > uint64(len(data)) {
			return nil, io.ErrUnexpectedEOF
		}
		value := data[:int(n)]
		data = data[int(n):]
		return value, nil
	}
	if _, err := take(); err != nil {
		return err
	}
	if len(data) < 4 {
		return io.ErrUnexpectedEOF
	}
	count := le32(data)
	data = data[4:]
	if count > 65536 {
		return errors.New("too many Vorbis comments")
	}
	for range count {
		entry, err := take()
		if err != nil {
			return err
		}
		key, value, ok := strings.Cut(string(entry), "=")
		if !ok {
			continue
		}
		switch strings.ToUpper(key) {
		case "TITLE":
			out.track.Title = value
		case "ARTIST":
			if out.track.Artist == "" {
				out.track.Artist = value
			}
		case "ALBUM":
			out.track.Album = value
		case "ALBUMARTIST", "ALBUM ARTIST":
			out.track.AlbumArtist = value
		case "GENRE":
			out.track.Genre = value
		case "DATE", "YEAR":
			out.track.Year = firstInt(value)
		case "TRACKNUMBER":
			out.track.Number = firstInt(value)
		case "DISCNUMBER":
			out.track.Disc = firstInt(value)
		case "LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS":
			if strings.TrimSpace(out.track.Lyrics) == "" && len(value) <= maxLyrics {
				out.track.Lyrics = value
			}
		case "METADATA_BLOCK_PICTURE":
			if len(out.picture) == 0 && len(value) <= maxMetadata {
				if decoded, err := base64.StdEncoding.DecodeString(value); err == nil {
					out.picture, _ = parseFLACPicture(decoded)
				}
			}
		case "COVERART":
			if len(out.picture) == 0 && len(value) <= maxMetadata {
				out.picture, _ = base64.StdEncoding.DecodeString(value)
			}
		}
	}
	return nil
}

func parseFLACPicture(data []byte) ([]byte, error) {
	if len(data) < 8 {
		return nil, io.ErrUnexpectedEOF
	}
	data = data[4:]
	for range 2 {
		if len(data) < 4 {
			return nil, io.ErrUnexpectedEOF
		}
		n := uint64(be32(data))
		data = data[4:]
		if n > uint64(len(data)) {
			return nil, io.ErrUnexpectedEOF
		}
		data = data[int(n):]
	}
	if len(data) < 20 {
		return nil, io.ErrUnexpectedEOF
	}
	width, height := be32(data), be32(data[4:])
	if width > 16384 || height > 16384 || uint64(width)*uint64(height) > 16*1024*1024 {
		return nil, errors.New("oversized FLAC picture")
	}
	n := uint64(be32(data[16:20]))
	data = data[20:]
	if n > uint64(len(data)) || n > maxMetadata {
		return nil, io.ErrUnexpectedEOF
	}
	return bytes.Clone(data[:int(n)]), nil
}

func firstInt(text string) int {
	text = strings.TrimSpace(text)
	end := 0
	for end < len(text) && text[end] >= '0' && text[end] <= '9' {
		end++
	}
	n, _ := strconv.Atoi(text[:end])
	return n
}

func syncsafe(data []byte) (int, error) {
	if len(data) < 4 {
		return 0, io.ErrUnexpectedEOF
	}
	n := 0
	for _, value := range data[:4] {
		if value > 127 {
			return 0, errors.New("invalid ID3 syncsafe integer")
		}
		n = n<<7 | int(value)
	}
	return n, nil
}
func unsync(data []byte) []byte {
	out := make([]byte, 0, len(data))
	for i := 0; i < len(data); i++ {
		out = append(out, data[i])
		if data[i] == 255 && i+1 < len(data) && data[i+1] == 0 {
			i++
		}
	}
	return out
}

func parseID3(data []byte, out *audioMetadata) error {
	if len(data) < 10 || string(data[:3]) != "ID3" {
		return errors.New("invalid ID3 header")
	}
	version := data[3]
	if version < 2 || version > 4 {
		return errors.New("unsupported ID3 version")
	}
	length, err := syncsafe(data[6:10])
	if err != nil {
		return err
	}
	if length > maxMetadata || length > len(data)-10 {
		return errors.New("truncated or oversized ID3 tag")
	}
	flags := data[5]
	data = data[10 : 10+length]
	if version < 4 && flags&128 != 0 {
		data = unsync(data)
	}
	if version == 2 && flags&64 != 0 {
		return errors.New("compressed ID3v2.2 is unsupported")
	}
	if version >= 3 && flags&64 != 0 {
		if len(data) < 4 {
			return io.ErrUnexpectedEOF
		}
		n := int(be32(data))
		if version == 4 {
			n, err = syncsafe(data)
			if err != nil {
				return err
			}
		} else {
			n += 4
		}
		if n < 4 || n > len(data) {
			return errors.New("invalid extended ID3 header")
		}
		data = data[n:]
	}
	for frames := 0; len(data) > 0 && data[0] != 0; frames++ {
		if frames > 65536 {
			return errors.New("too many ID3 frames")
		}
		header := 10
		nameSize := 4
		if version == 2 {
			header = 6
			nameSize = 3
		}
		if len(data) < header {
			return io.ErrUnexpectedEOF
		}
		name := string(data[:nameSize])
		n := 0
		if version == 2 {
			n = int(data[3])<<16 | int(data[4])<<8 | int(data[5])
		} else if version == 4 {
			n, err = syncsafe(data[4:8])
			if err != nil {
				return err
			}
		} else {
			n = int(be32(data[4:8]))
		}
		if n < 0 || n > len(data)-header {
			return errors.New("invalid ID3 frame length")
		}
		frame := data[header : header+n]
		frameFlags := byte(0)
		if version >= 3 {
			frameFlags = data[9]
		}
		data = data[header+n:]
		if (version == 3 && frameFlags&0xc0 != 0) || (version == 4 && frameFlags&0x0c != 0) {
			continue
		}
		if version == 4 && (frameFlags&2 != 0 || flags&128 != 0) {
			frame = unsync(frame)
		}
		if (version == 3 && frameFlags&0x20 != 0) || (version == 4 && frameFlags&0x40 != 0) {
			if len(frame) == 0 {
				continue
			}
			frame = frame[1:]
		}
		if version == 4 && frameFlags&1 != 0 {
			if len(frame) < 4 {
				continue
			}
			frame = frame[4:]
		}
		if len(frame) == 0 {
			continue
		}
		text := func() string { return decodeText(frame[1:], frame[0]) }
		switch name {
		case "TIT2", "TT2":
			out.track.Title = text()
		case "TPE1", "TP1":
			out.track.Artist = text()
		case "TPE2", "TP2":
			out.track.AlbumArtist = text()
		case "TALB", "TAL":
			out.track.Album = text()
		case "TCON", "TCO":
			out.track.Genre = text()
		case "TYER", "TYE", "TDRC":
			out.track.Year = firstInt(text())
		case "TRCK", "TRK":
			out.track.Number = firstInt(text())
		case "TPOS", "TPA":
			out.track.Disc = firstInt(text())
		case "USLT", "ULT":
			if len(frame) >= 4 && len(frame) <= maxLyrics {
				_, body := splitTerminated(frame[4:], frame[0])
				if out.track.Lyrics == "" {
					out.track.Lyrics = decodeText(body, frame[0])
				}
			}
		case "SYLT", "SLT":
			if lyric := syncedID3(frame); lyric != "" {
				out.track.Lyrics = lyric
			}
		case "APIC", "PIC":
			encoding := frame[0]
			body := frame[1:]
			if name == "PIC" {
				if len(body) < 4 {
					continue
				}
				body = body[3:]
			} else {
				_, body = splitTerminated(body, 0)
			}
			if len(body) < 1 {
				continue
			}
			kind := body[0]
			_, body = splitTerminated(body[1:], encoding)
			if len(body) > 0 && len(body) <= maxMetadata && (len(out.picture) == 0 || kind == 3) {
				out.picture = bytes.Clone(body)
			}
		}
	}
	return nil
}

func splitTerminated(data []byte, encoding byte) ([]byte, []byte) {
	step := 1
	if encoding == 1 || encoding == 2 {
		step = 2
	}
	for i := 0; i+step <= len(data); i += step {
		if data[i] == 0 && (step == 1 || data[i+1] == 0) {
			return data[:i], data[i+step:]
		}
	}
	return data, nil
}
func syncedID3(data []byte) string {
	if len(data) < 6 || data[4] != 2 || len(data) > maxLyrics {
		return ""
	}
	encoding := data[0]
	_, data = splitTerminated(data[6:], encoding)
	type timedText struct {
		ms    uint32
		value string
	}
	var entries []timedText
	hasBreaks := false
	for len(data) > 0 {
		line, rest := splitTerminated(data, encoding)
		if len(rest) < 4 {
			return ""
		}
		ms := be32(rest)
		if ms > 24*60*60*1000 || len(entries) >= 32768 {
			return ""
		}
		value := decodeText(line, encoding)
		hasBreaks = hasBreaks || strings.ContainsAny(value, "\r\n")
		entries = append(entries, timedText{ms, value})
		data = rest[4:]
	}
	// A SYLT frame may be one entry per line or a stream of syllables.
	// Preserve the explicit line breaks in the latter as enhanced LRC.
	var text strings.Builder
	newLine := true
	var last uint32
	var prior string
	for _, entry := range entries {
		ms, value := entry.ms, entry.value
		if !hasBreaks && !strings.HasSuffix(prior, " ") && !strings.HasPrefix(value, " ") {
			newLine = true
		}
		if ms < last || ms-last > 3000 {
			newLine = true
		}
		last, prior = ms, value
		for i, part := range strings.Split(strings.ReplaceAll(value, "\r", "\n"), "\n") {
			if i > 0 {
				newLine = true
			}
			if part == "" {
				continue
			}
			if newLine {
				if text.Len() > 0 {
					text.WriteByte('\n')
				}
				fmt.Fprintf(&text, "[%02d:%02d.%03d]", ms/60000, (ms/1000)%60, ms%1000)
				newLine = false
			} else {
				fmt.Fprintf(&text, "<%02d:%02d.%03d>", ms/60000, (ms/1000)%60, ms%1000)
			}
			text.WriteString(part)
			if text.Len() >= maxLyrics {
				return ""
			}
		}
	}
	if text.Len() > 0 {
		text.WriteByte('\n')
	}
	return text.String()
}

func readMPEG(file *os.File, size int64, ext string, out *audioMetadata) error {
	offset := int64(0)
	head, err := readAt(file, 0, min(size, 10), size)
	if err != nil {
		return err
	}
	if len(head) >= 10 && string(head[:3]) == "ID3" {
		n, err := syncsafe(head[6:])
		if err != nil {
			return err
		}
		data, err := readAt(file, 0, int64(n)+10, size)
		if err != nil {
			return err
		}
		if err := parseID3(data, out); err != nil {
			return err
		}
		offset = int64(n) + 10
		if head[3] == 4 && head[5]&16 != 0 {
			offset += 10
		}
	}
	if ext == ".mp3" && size >= 128 {
		footer, err := readAt(file, size-128, 128, size)
		if err == nil && string(footer[:3]) == "TAG" {
			if out.track.Title == "" {
				out.track.Title = strings.TrimSpace(decodeText(footer[3:33], 0))
			}
			if out.track.Artist == "" {
				out.track.Artist = strings.TrimSpace(decodeText(footer[33:63], 0))
			}
			if out.track.Album == "" {
				out.track.Album = strings.TrimSpace(decodeText(footer[63:93], 0))
			}
			if out.track.Year == 0 {
				out.track.Year = firstInt(string(footer[93:97]))
			}
			size -= 128
		}
	}
	reader := bufio.NewReaderSize(io.NewSectionReader(file, offset, max(int64(0), size-offset)), 64*1024)
	var micros int64
	frames, skipped := 0, 0
	for {
		header, err := reader.Peek(7)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		length, samples, rate := 0, 0, 0
		if ext == ".aac" && header[0] == 255 && header[1]&0xf6 == 0xf0 {
			rates := [...]int{96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350}
			frequency := int(header[2]>>2) & 15
			if frequency < len(rates) {
				rate = rates[frequency]
				length = int(header[3]&3)<<11 | int(header[4])<<3 | int(header[5]>>5)
				samples = 1024 * (int(header[6]&3) + 1)
			}
		} else if ext == ".mp3" {
			length, samples, rate = mp3Frame(header)
		}
		if length < 7 || rate == 0 {
			if frames > 0 {
				break
			}
			if skipped >= 65536 {
				return errors.New("MPEG audio header not found")
			}
			_, _ = reader.Discard(1)
			skipped++
			continue
		}
		if _, err := io.CopyN(io.Discard, reader, int64(length)); err != nil {
			return errors.New("truncated MPEG audio frame")
		}
		micros += int64(samples) * 1000000 / int64(rate)
		frames++
	}
	if frames == 0 {
		return errors.New("audio contains no valid MPEG frames")
	}
	out.track.DurationMS = int(micros / 1000)
	return nil
}

func mp3Frame(data []byte) (length, samples, rate int) {
	if len(data) < 4 || data[0] != 255 || data[1]&0xe0 != 0xe0 {
		return
	}
	version := (data[1] >> 3) & 3
	layer := (data[1] >> 1) & 3
	frequency := (data[2] >> 2) & 3
	bitrateIndex := int(data[2] >> 4)
	if version == 1 || layer == 0 || frequency == 3 || bitrateIndex == 0 || bitrateIndex == 15 {
		return 0, 0, 0
	}
	rate = [...]int{44100, 48000, 32000}[frequency]
	if version == 2 {
		rate /= 2
	} else if version == 0 {
		rate /= 4
	}
	var bitrates [16]int
	if version == 3 {
		switch layer {
		case 3:
			bitrates = [16]int{0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448}
		case 2:
			bitrates = [16]int{0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384}
		case 1:
			bitrates = [16]int{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320}
		}
	} else if layer == 3 {
		bitrates = [16]int{0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256}
	} else {
		bitrates = [16]int{0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}
	}
	bitrate := bitrates[bitrateIndex] * 1000
	padding := int((data[2] >> 1) & 1)
	samples = 1152
	length = 144*bitrate/rate + padding
	if layer == 3 {
		samples = 384
		length = (12*bitrate/rate + padding) * 4
	} else if layer == 1 && version != 3 {
		samples = 576
		length = 72*bitrate/rate + padding
	}
	return
}

func readMP4(file *os.File, size int64, out *audioMetadata) error {
	atoms := 0
	var walk func(int64, int64, int, bool) error
	walk = func(start, end int64, depth int, inList bool) error {
		if depth > 32 {
			return errors.New("MP4 atom nesting exceeds limit")
		}
		for start < end {
			atoms++
			if atoms > 65536 {
				return errors.New("too many MP4 atoms")
			}
			header, err := readAt(file, start, 8, end)
			if err != nil {
				return err
			}
			length := int64(be32(header))
			kind := string(header[4:])
			headerSize := int64(8)
			if length == 1 {
				extended, err := readAt(file, start+8, 8, end)
				if err != nil {
					return err
				}
				u := binary.BigEndian.Uint64(extended)
				if u > uint64(end-start) {
					return errors.New("invalid extended MP4 atom length")
				}
				length = int64(u)
				headerSize = 16
			} else if length == 0 {
				length = end - start
			}
			if length < headerSize || length > end-start {
				return errors.New("invalid MP4 atom length")
			}
			body := start + headerSize
			limit := start + length
			switch kind {
			case "moov", "trak", "mdia", "minf", "stbl", "udta":
				if err := walk(body, limit, depth+1, false); err != nil {
					return err
				}
			case "meta":
				if limit-body < 4 {
					return io.ErrUnexpectedEOF
				}
				if err := walk(body+4, limit, depth+1, false); err != nil {
					return err
				}
			case "ilst":
				if err := walk(body, limit, depth+1, true); err != nil {
					return err
				}
			case "mvhd", "mdhd":
				n := min(limit-body, int64(32))
				data, err := readAt(file, body, n, size)
				if err != nil {
					return err
				}
				if len(data) < 20 {
					return io.ErrUnexpectedEOF
				}
				var scale uint32
				var duration uint64
				if data[0] == 1 {
					if len(data) < 32 {
						return io.ErrUnexpectedEOF
					}
					scale = be32(data[20:24])
					duration = binary.BigEndian.Uint64(data[24:32])
				} else {
					scale = be32(data[12:16])
					duration = uint64(be32(data[16:20]))
				}
				if scale > 0 && duration < 1<<52 && (kind == "mvhd" || out.track.DurationMS == 0) {
					out.track.DurationMS = int(duration * 1000 / uint64(scale))
				}
			default:
				if inList && limit-body <= maxMetadata {
					for child := body; child+8 <= limit; {
						raw, err := readAt(file, child, 8, limit)
						if err != nil {
							return err
						}
						n := int64(be32(raw))
						if n < 8 || n > limit-child {
							return errors.New("invalid MP4 metadata atom")
						}
						if string(raw[4:]) == "data" && n >= 16 {
							data, err := readAt(file, child+16, n-16, limit)
							if err != nil {
								return err
							}
							value := decodeText(data, 3)
							switch kind {
							case "\xa9nam":
								out.track.Title = value
							case "\xa9ART":
								out.track.Artist = value
							case "aART":
								out.track.AlbumArtist = value
							case "\xa9alb":
								out.track.Album = value
							case "\xa9gen":
								out.track.Genre = value
							case "\xa9day":
								out.track.Year = firstInt(value)
							case "\xa9lyr":
								if len(data) <= maxLyrics {
									out.track.Lyrics = value
								}
							case "trkn":
								if len(data) >= 4 {
									out.track.Number = int(binary.BigEndian.Uint16(data[2:4]))
								}
							case "disk":
								if len(data) >= 4 {
									out.track.Disc = int(binary.BigEndian.Uint16(data[2:4]))
								}
							case "covr":
								if len(out.picture) == 0 {
									out.picture = data
								}
							}
						}
						child += n
					}
				}
			}
			start = limit
		}
		return nil
	}
	return walk(0, size, 0, false)
}

func readOgg(file *os.File, size int64, out *audioMetadata) error {
	offset := int64(0)
	var packet []byte
	sampleRate := uint32(0)
	serial := uint32(0)
	selected := false
	var finalGranule uint64
	var preskip uint16
	for pages := 0; offset < size; pages++ {
		if pages > 1<<20 {
			return errors.New("too many Ogg pages")
		}
		header, err := readAt(file, offset, 27, size)
		if err != nil {
			return err
		}
		if string(header[:4]) != "OggS" || header[4] != 0 {
			return errors.New("invalid Ogg page")
		}
		segments := int64(header[26])
		table, err := readAt(file, offset+27, segments, size)
		if err != nil {
			return err
		}
		var length int64
		for _, n := range table {
			length += int64(n)
		}
		start := offset + 27 + segments
		if length > size-start {
			return errors.New("truncated Ogg page")
		}
		pageSerial := le32(header[14:18])
		if !selected {
			serial = pageSerial
			selected = true
		}
		if pageSerial == serial {
			granule := binary.LittleEndian.Uint64(header[6:14])
			if granule != ^uint64(0) {
				finalGranule = granule
			}
			if offset < maxMetadata && len(packet) <= maxMetadata {
				body, err := readAt(file, start, length, size)
				if err != nil {
					return err
				}
				position := 0
				for _, n := range table {
					if len(packet)+int(n) > maxMetadata {
						return errors.New("Ogg metadata packet exceeds limit")
					}
					packet = append(packet, body[position:position+int(n)]...)
					position += int(n)
					if n < 255 {
						switch {
						case len(packet) >= 30 && bytes.Equal(packet[:7], []byte{1, 'v', 'o', 'r', 'b', 'i', 's'}):
							sampleRate = le32(packet[12:16])
						case len(packet) >= 19 && string(packet[:8]) == "OpusHead":
							sampleRate = 48000
							preskip = binary.LittleEndian.Uint16(packet[10:12])
						case len(packet) >= 7 && bytes.Equal(packet[:7], []byte{3, 'v', 'o', 'r', 'b', 'i', 's'}):
							if err := parseComments(packet[7:], out); err != nil {
								return err
							}
						case len(packet) >= 8 && string(packet[:8]) == "OpusTags":
							if err := parseComments(packet[8:], out); err != nil {
								return err
							}
						}
						packet = packet[:0]
					}
				}
			}
		}
		offset = start + length
	}
	if sampleRate == 0 || finalGranule < uint64(preskip) {
		return errors.New("unrecognized Ogg audio stream")
	}
	out.track.DurationMS = int((finalGranule - uint64(preskip)) * 1000 / uint64(sampleRate))
	return nil
}
