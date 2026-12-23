package com.example.vault

import android.annotation.SuppressLint
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.ParcelFileDescriptor
import androidx.camera.video.internal.muxer.Muxer
import androidx.camera.video.internal.muxer.MuxerException
import java.nio.ByteBuffer
import java.util.Locale

/**
 * Where CameraX's recorder sends a video instead of a file: each encoded
 * frame goes straight to the Rust core, which builds the MP4 and encrypts it
 * as it comes in.
 *
 * CameraX only lets apps record to a file, so this uses the hook its own
 * library group has for replacing the file writer
 * (`Recorder.Builder.setMuxerFactory`). It isn't public API, which is why the
 * CameraX version is pinned: check this class when raising it.
 */
@SuppressLint("RestrictedApi")
internal class VaultMuxer(
    private val vault: Long,
    private val name: String,
    private val createdAt: Long,
    private val album: String?,
) : Muxer {
    private class Track(val audio: Boolean, val format: MediaFormat)

    private val tracks = mutableListOf<Track>()
    private var rotation = 0
    private var location: String? = null
    private var started = false

    /** Reused for every frame, and zeroed at the end. */
    private var frame = ByteArray(0)

    /** What [VaultNative.finishRecording] replied, once stopped. */
    @Volatile var reply: String? = null
        private set

    // The recorder insists on a destination. Nothing is ever opened there.
    override fun setOutput(path: String, format: Int) = Unit

    override fun setOutput(parcelFileDescriptor: ParcelFileDescriptor, format: Int) =
        parcelFileDescriptor.close()

    override fun setOrientationDegrees(degrees: Int) {
        rotation = degrees
    }

    override fun setLocation(latitude: Double, longitude: Double) {
        location = String.format(Locale.ROOT, "%+08.4f%+09.4f/", latitude, longitude)
    }

    override fun setCaptureFps(captureFps: Int) = Unit

    override fun addTrack(format: MediaFormat): Int {
        val audio = when (format.getString(MediaFormat.KEY_MIME)) {
            MediaFormat.MIMETYPE_VIDEO_AVC -> false
            MediaFormat.MIMETYPE_AUDIO_AAC -> true
            else -> throw failure()
        }
        tracks += Track(audio, format)
        return tracks.lastIndex
    }

    override fun start() {
        val video = tracks.find { !it.audio }?.format ?: throw failure()
        val sound = tracks.find { it.audio }?.format
        val status = VaultNative.startRecording(
            vault,
            name,
            createdAt,
            album,
            rotation,
            location,
            video.getInteger(MediaFormat.KEY_WIDTH),
            video.getInteger(MediaFormat.KEY_HEIGHT),
            bytes(video, "csd-0") ?: throw failure(),
            bytes(video, "csd-1") ?: throw failure(),
            sound?.getInteger(MediaFormat.KEY_SAMPLE_RATE) ?: 0,
            sound?.getInteger(MediaFormat.KEY_CHANNEL_COUNT) ?: 0,
            sound?.let { bytes(it, "csd-0") ?: throw failure() },
        )
        if (status != VaultNative.OK) {
            reply = status.toString()
            throw failure()
        }
        started = true
    }

    override fun writeSampleData(
        trackIndex: Int,
        byteBuffer: ByteBuffer,
        bufferInfo: MediaCodec.BufferInfo,
    ) {
        // Codec settings were in the track's format already.
        val settings = bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
        if (settings || bufferInfo.size == 0) return
        if (frame.size < bufferInfo.size) {
            frame.fill(0)
            frame = ByteArray(bufferInfo.size * 2)
        }
        byteBuffer.duplicate().apply {
            position(bufferInfo.offset)
            limit(bufferInfo.offset + bufferInfo.size)
            get(frame, 0, bufferInfo.size)
        }
        val status = VaultNative.recordSample(
            tracks[trackIndex].audio,
            frame,
            bufferInfo.size,
            bufferInfo.presentationTimeUs,
            bufferInfo.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0,
        )
        if (status != VaultNative.OK) throw failure()
    }

    override fun stop() {
        if (!started) return
        started = false
        val reply = VaultNative.finishRecording()
        this.reply = reply
        if (!VaultNative.isId(reply)) throw failure()
    }

    override fun release() {
        if (started) {
            started = false
            VaultNative.cancelRecording()
        }
        frame.fill(0)
    }

    override fun isInterruptionResilient() = false

    private fun bytes(format: MediaFormat, key: String): ByteArray? =
        format.getByteBuffer(key)?.duplicate()?.let { buffer ->
            ByteArray(buffer.remaining()).also(buffer::get)
        }

    private fun failure() = MuxerException("recording failed", null)
}
