package com.example.vault

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.media.MediaMetadataRetriever
import android.os.Build
import android.util.Size
import java.io.ByteArrayOutputStream

/**
 * Small JPEGs that the core turns into thumbnails. Made in memory; whoever
 * asked for one zeroes it. Null if Android can't decode the source.
 */
internal object Previews {
    private const val SIDE = 512

    /** [source] is only called on Android 9 and newer; before that there is no preview. */
    fun ofPhoto(source: () -> ImageDecoder.Source): ByteArray? = jpeg {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return@jpeg null
        ImageDecoder.decodeBitmap(source()) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val fit = fit(info.size)
            decoder.setTargetSize(fit.width, fit.height)
        }
    }

    /** [open] gives the retriever its data source. */
    fun ofVideo(open: (MediaMetadataRetriever) -> Unit): ByteArray? = jpeg {
        val retriever = MediaMetadataRetriever()
        try {
            open(retriever)
            val sync = MediaMetadataRetriever.OPTION_CLOSEST_SYNC
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                retriever.getScaledFrameAtTime(-1, sync, SIDE, SIDE)
            } else {
                retriever.getFrameAtTime(-1, sync)
            }
        } finally {
            retriever.release()
        }
    }

    private fun jpeg(decode: () -> Bitmap?): ByteArray? {
        val bitmap = try {
            decode()
        } catch (e: Exception) {
            null
        } ?: return null
        val out = WipeableOutput()
        bitmap.compress(Bitmap.CompressFormat.JPEG, 85, out)
        bitmap.recycle()
        return out.toByteArray().also { out.wipe() }
    }

    private fun fit(size: Size): Size {
        val scale = minOf(1f, SIDE.toFloat() / maxOf(size.width, size.height))
        return Size(
            maxOf(1, (size.width * scale).toInt()),
            maxOf(1, (size.height * scale).toInt()),
        )
    }

    /** Lets us zero the stream's internal buffer once copied out. */
    private class WipeableOutput : ByteArrayOutputStream() {
        fun wipe() = buf.fill(0)
    }
}
