package io.github.daemonx666.omnimusic

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Writes an H.264 and AAC MP4 from RGBA frames and a slice of a local audio
 * file. Every call comes from one worker thread.
 */
class ClipEncoder(
    private val out: String,
    private val width: Int,
    private val height: Int,
    private val fps: Int,
) {
    private class Sample(val data: ByteBuffer, val info: MediaCodec.BufferInfo)

    private val muxer = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    private val video: MediaCodec
    private val info = MediaCodec.BufferInfo()
    private val audio = mutableListOf<Sample>()
    private var audioFormat: MediaFormat? = null
    private var videoTrack = -1
    private var started = false
    private var frames = 0L
    private var closed = false

    init {
        require(width in 16..4096 && height in 16..4096 && width % 2 == 0 && height % 2 == 0) { "Clip size" }
        require(fps in 1..60) { "Clip rate" }
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_BIT_RATE, 6_000_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        val name = MediaCodecList(MediaCodecList.REGULAR_CODECS).findEncoderForFormat(format)
            ?: throw IllegalStateException("No H.264 encoder")
        video = MediaCodec.createByCodecName(name)
        try {
            video.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            video.start()
        } catch (e: Exception) {
            video.release()
            muxer.release()
            throw e
        }
    }

    /** Decodes [startUs, endUs) of [path], fades both ends and encodes AAC. */
    fun audio(path: String, startUs: Long, endUs: Long) {
        require(endUs > startUs) { "Clip length" }
        val pcm = Pcm.read(path, startUs, endUs)
        pcm.fade()
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, pcm.rate, pcm.channels).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, 192_000)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1024 * pcm.channels * 2 * 4)
        }
        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        try {
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()
            val total = pcm.samples.size
            var offset = 0
            var queuedEnd = false
            val done = MediaCodec.BufferInfo()
            while (true) {
                if (!queuedEnd) {
                    val index = encoder.dequeueInputBuffer(10_000)
                    if (index >= 0) {
                        val buffer = encoder.getInputBuffer(index)!!.order(ByteOrder.LITTLE_ENDIAN)
                        buffer.clear()
                        val count = min((total - offset), min(buffer.capacity() / 2, 1024 * pcm.channels))
                        val time = offset.toLong() / pcm.channels * 1_000_000L / pcm.rate
                        if (count <= 0) {
                            encoder.queueInputBuffer(index, 0, 0, time, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            queuedEnd = true
                        } else {
                            buffer.asShortBuffer().put(pcm.samples, offset, count)
                            offset += count
                            encoder.queueInputBuffer(index, 0, count * 2, time, 0)
                        }
                    }
                }
                val index = encoder.dequeueOutputBuffer(done, 10_000)
                if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    audioFormat = encoder.outputFormat
                } else if (index >= 0) {
                    val buffer = encoder.getOutputBuffer(index)!!
                    if (done.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && done.size > 0) {
                        val copy = ByteBuffer.allocateDirect(done.size)
                        buffer.position(done.offset)
                        buffer.limit(done.offset + done.size)
                        copy.put(buffer).flip()
                        audio.add(Sample(copy, MediaCodec.BufferInfo().apply {
                            set(0, done.size, done.presentationTimeUs, done.flags)
                        }))
                    }
                    encoder.releaseOutputBuffer(index, false)
                    if (done.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
        } finally {
            encoder.stop()
            encoder.release()
        }
        if (audioFormat == null) throw IllegalStateException("No audio")
    }

    /** One frame of RGBA pixels, [width] by [height]. */
    fun frame(rgba: ByteArray) {
        check(!closed && audioFormat != null) { "Clip state" }
        require(rgba.size == width * height * 4) { "Frame size" }
        var index: Int
        while (true) {
            index = video.dequeueInputBuffer(10_000)
            if (index >= 0) break
            drain(false)
        }
        val image = video.getInputImage(index) ?: throw IllegalStateException("Encoder input")
        val y = image.planes[0]
        val u = image.planes[1]
        val v = image.planes[2]
        val yb = y.buffer
        val ub = u.buffer
        val vb = v.buffer
        for (row in 0 until height) {
            val line = row * width * 4
            val yRow = row * y.rowStride
            for (col in 0 until width) {
                val at = line + col * 4
                val r = rgba[at].toInt() and 0xff
                val g = rgba[at + 1].toInt() and 0xff
                val b = rgba[at + 2].toInt() and 0xff
                yb.put(yRow + col * y.pixelStride, (((66 * r + 129 * g + 25 * b + 128) shr 8) + 16).toByte())
                if (row and 1 == 0 && col and 1 == 0) {
                    val chroma = (row / 2)
                    val c = col / 2
                    ub.put(chroma * u.rowStride + c * u.pixelStride, (((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128).toByte())
                    vb.put(chroma * v.rowStride + c * v.pixelStride, (((112 * r - 94 * g - 18 * b + 128) shr 8) + 128).toByte())
                }
            }
        }
        video.queueInputBuffer(index, 0, width * height * 3 / 2, frames * 1_000_000L / fps, 0)
        frames++
        drain(false)
    }

    private fun drain(end: Boolean) {
        var idle = 0
        while (true) {
            val index = video.dequeueOutputBuffer(info, if (end) 10_000 else 0)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (!end || ++idle > 500) return
                }
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    videoTrack = muxer.addTrack(video.outputFormat)
                    val track = muxer.addTrack(audioFormat!!)
                    muxer.start()
                    started = true
                    for (sample in audio) muxer.writeSampleData(track, sample.data, sample.info)
                    audio.clear()
                }
                index >= 0 -> {
                    val buffer = video.getOutputBuffer(index)!!
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && info.size > 0) {
                        check(started) { "Muxer not started" }
                        buffer.position(info.offset)
                        buffer.limit(info.offset + info.size)
                        muxer.writeSampleData(videoTrack, buffer, info)
                    }
                    video.releaseOutputBuffer(index, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        }
    }

    fun finish(): String {
        check(!closed && frames > 0) { "Clip state" }
        var index: Int
        while (true) {
            index = video.dequeueInputBuffer(10_000)
            if (index >= 0) break
            drain(false)
        }
        video.queueInputBuffer(index, 0, 0, frames * 1_000_000L / fps, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        drain(true)
        close(false)
        return out
    }

    fun close(delete: Boolean = true) {
        if (closed) return
        closed = true
        try { video.stop() } catch (_: Exception) {}
        video.release()
        try { if (started) muxer.stop() } catch (_: Exception) {}
        muxer.release()
        if (delete) File(out).delete()
    }
}

/** Interleaved 16 bit samples of one slice of a file. */
private class Pcm(val samples: ShortArray, val rate: Int, val channels: Int) {
    fun fade() {
        val frames = samples.size / channels
        val rise = min(frames / 4, rate / 5)
        val fall = min(frames / 4, rate * 3 / 2)
        for (i in 0 until frames) {
            val gain = when {
                i < rise -> i.toFloat() / rise
                i >= frames - fall -> (frames - i).toFloat() / fall
                else -> continue
            }
            for (c in 0 until channels) {
                val at = i * channels + c
                samples[at] = (samples[at] * gain).roundToInt().toShort()
            }
        }
    }

    companion object {
        fun read(path: String, startUs: Long, endUs: Long): Pcm {
            val extractor = MediaExtractor()
            try {
                extractor.setDataSource(path)
                val track = (0 until extractor.trackCount).firstOrNull {
                    extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
                } ?: throw IllegalArgumentException("No audio track")
                val format = extractor.getTrackFormat(track)
                val mime = format.getString(MediaFormat.KEY_MIME)!!
                extractor.selectTrack(track)
                extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
                val slice = Slice(startUs, endUs)
                if (mime == MediaFormat.MIMETYPE_AUDIO_RAW) {
                    slice.format(format)
                    val buffer = ByteBuffer.allocateDirect(1 shl 20)
                    while (!slice.full) {
                        val size = extractor.readSampleData(buffer, 0)
                        if (size < 0) break
                        buffer.limit(size)
                        slice.add(buffer, extractor.sampleTime)
                        buffer.clear()
                        extractor.advance()
                    }
                    return slice.result()
                }
                val decoder = MediaCodec.createDecoderByType(mime)
                try {
                    decoder.configure(format, null, null, 0)
                    decoder.start()
                    slice.format(format)
                    val info = MediaCodec.BufferInfo()
                    var input = true
                    while (!slice.full) {
                        if (input) {
                            val index = decoder.dequeueInputBuffer(10_000)
                            if (index >= 0) {
                                val buffer = decoder.getInputBuffer(index)!!
                                val size = extractor.readSampleData(buffer, 0)
                                if (size < 0 || extractor.sampleTime > endUs + 500_000) {
                                    decoder.queueInputBuffer(index, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                    input = false
                                } else {
                                    decoder.queueInputBuffer(index, 0, size, extractor.sampleTime, 0)
                                    extractor.advance()
                                }
                            }
                        }
                        val index = decoder.dequeueOutputBuffer(info, 10_000)
                        if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                            slice.format(decoder.outputFormat)
                        } else if (index >= 0) {
                            val buffer = decoder.getOutputBuffer(index)!!
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            if (info.size > 0) slice.add(buffer, info.presentationTimeUs)
                            decoder.releaseOutputBuffer(index, false)
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                        }
                    }
                } finally {
                    try { decoder.stop() } catch (_: Exception) {}
                    decoder.release()
                }
                return slice.result()
            } finally {
                extractor.release()
            }
        }
    }

    /** Keeps the decoded samples that fall inside the clip. */
    private class Slice(val startUs: Long, val endUs: Long) {
        var rate = 0
        var channels = 0
        var float = false
        private var data = ShortArray(0)
        private var size = 0
        val full get() = rate > 0 && size >= wanted
        private val wanted get() = ((endUs - startUs) * rate / 1_000_000L).toInt() * channels

        fun format(format: MediaFormat) {
            rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            require(rate in 8000..384000 && channels in 1..8) { "Audio format" }
            float = format.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
            require(!format.containsKey(MediaFormat.KEY_PCM_ENCODING) || float ||
                format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_16BIT) { "Audio format" }
            if (data.size < wanted) data = data.copyOf(wanted)
        }

        fun add(buffer: ByteBuffer, timeUs: Long) {
            val order = buffer.order(ByteOrder.LITTLE_ENDIAN)
            val count = if (float) order.remaining() / 4 else order.remaining() / 2
            val frames = count / channels
            // Skip what comes before the start of the clip.
            val skip = (((startUs - timeUs) * rate) / 1_000_000L).coerceIn(0, frames.toLong()).toInt()
            val floats = if (float) order.asFloatBuffer() else null
            val shorts = if (float) null else order.asShortBuffer()
            for (frame in skip until frames) {
                for (c in 0 until channels) {
                    if (size >= wanted) return
                    val i = frame * channels + c
                    data[size++] = if (floats != null) {
                        (floats.get(i).coerceIn(-1f, 1f) * 32767).roundToInt().toShort()
                    } else shorts!!.get(i)
                }
            }
        }

        fun result(): Pcm {
            require(size > 0) { "No audio" }
            var samples = data.copyOf(size - size % channels)
            var outRate = rate
            // The AAC encoder takes at most 48 kHz.
            val step = ((rate + 47999) / 48000).coerceAtLeast(1)
            if (step > 1) {
                val frames = samples.size / channels / step
                val reduced = ShortArray(frames * channels)
                for (f in 0 until frames) for (c in 0 until channels) {
                    var sum = 0
                    for (k in 0 until step) sum += samples[(f * step + k) * channels + c]
                    reduced[f * channels + c] = (sum / step).toShort()
                }
                samples = reduced
                outRate = rate / step
            }
            // Keep at most two channels.
            if (channels > 2) {
                val frames = samples.size / channels
                val stereo = ShortArray(frames * 2)
                for (f in 0 until frames) {
                    stereo[f * 2] = samples[f * channels]
                    stereo[f * 2 + 1] = samples[f * channels + 1]
                }
                return Pcm(stereo, outRate, 2)
            }
            return Pcm(samples, outRate, channels)
        }
    }
}
