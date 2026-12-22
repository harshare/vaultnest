package com.example.vault

import android.media.AudioAttributes
import android.media.MediaDataSource
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.IOException
import java.util.concurrent.Executors

/**
 * Plays videos from the vault, for
 * `lib/src/features/media/vault_player.dart`.
 *
 * Android's player asks [VaultSource] for ranges of the video, and the Rust
 * core decrypts just those, in memory. No decrypted file is ever written.
 * When the vault locks, the next range fails and playback stops.
 */
internal class VaultPlayer(
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
) {
    private class Playing(
        val player: MediaPlayer,
        val texture: TextureRegistry.SurfaceProducer,
    ) {
        fun release() {
            player.release()
            texture.release()
        }
    }

    private val channel = MethodChannel(messenger, "vaultnest/video")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val playing = mutableMapOf<Long, Playing>()

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        worker.shutdown()
        playing.values.forEach(Playing::release)
        playing.clear()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "open") {
            open(
                call.argument<String>("id").orEmpty(),
                call.argument<Number>("size")?.toLong() ?: 0,
                result,
            )
            return
        }
        val texture = call.argument<Number>("texture")?.toLong()
        val player = playing[texture]?.player
        when (call.method) {
            // Closing twice is fine; the other calls can arrive just after it.
            "close" -> {
                playing.remove(texture)?.release()
                result.success(null)
            }
            "play" -> {
                player?.start()
                result.success(null)
            }
            "pause" -> {
                if (player?.isPlaying == true) player.pause()
                result.success(null)
            }
            "seek" -> {
                val to = call.argument<Number>("position")?.toLong() ?: 0
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    // Exact. The default goes back to the last keyframe, which
                    // in a screen recording can be the very start.
                    player?.seekTo(to, MediaPlayer.SEEK_CLOSEST)
                } else {
                    player?.seekTo(to.toInt())
                }
                result.success(null)
            }
            "position" -> result.success(player?.currentPosition ?: 0)
            else -> result.notImplemented()
        }
    }

    private fun open(id: String, size: Long, result: MethodChannel.Result) {
        worker.execute {
            // Reads the file, so not on the main thread.
            val rotation = rotation(id, size)
            main.post { start(id, size, rotation, result) }
        }
    }

    private fun start(id: String, size: Long, rotation: Int, result: MethodChannel.Result) {
        val texture = textures.createSurfaceProducer()
        val player = MediaPlayer()
        val textureId = texture.id()
        val current = Playing(player, texture)
        playing[textureId] = current
        var opened = false

        fun fail() {
            if (playing.remove(textureId) != null) current.release()
            if (opened) {
                channel.invokeMethod("failed", textureId)
            } else {
                opened = true
                result.error("failed", null, null)
            }
        }

        texture.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                if (textureId in playing) player.setSurface(texture.surface)
            }

            override fun onSurfaceCleanup() {
                if (textureId in playing) player.setSurface(null)
            }
        })
        player.setOnErrorListener { _, _, _ ->
            fail()
            true
        }
        player.setOnCompletionListener { channel.invokeMethod("completed", textureId) }
        player.setOnPreparedListener {
            val width = player.videoWidth
            val height = player.videoHeight
            // Some Flutter surfaces ignore the rotation a phone records with
            // the video. Then the app has to turn the picture itself.
            val turn = if (texture.handlesCropAndRotation()) 0 else rotation
            if (width > 0 && height > 0) {
                if (turn % 180 == 0) texture.setSize(width, height) else texture.setSize(height, width)
            }
            player.setSurface(texture.surface)
            opened = true
            result.success(
                mapOf(
                    "texture" to textureId,
                    "width" to width,
                    "height" to height,
                    "duration" to player.duration,
                    "quarterTurns" to turn / 90,
                ),
            )
        }
        try {
            player.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build(),
            )
            player.setDataSource(VaultSource(id, size))
            player.prepareAsync()
        } catch (e: Exception) {
            fail()
        }
    }

    private fun rotation(id: String, size: Long): Int {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(VaultSource(id, size))
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                ?.toIntOrNull() ?: 0
        } catch (e: Exception) {
            0
        } finally {
            retriever.release()
        }
    }

    /** A vault item as the byte source of a platform player. */
    private class VaultSource(private val id: String, private val size: Long) : MediaDataSource() {
        override fun getSize() = size

        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (size == 0) return 0
            val n = VaultNative.readAt(id, position, buffer, offset, size)
            return when {
                n > 0 -> n
                n == 0 -> -1 // end of file
                else -> throw IOException()
            }
        }

        override fun close() = Unit
    }
}
