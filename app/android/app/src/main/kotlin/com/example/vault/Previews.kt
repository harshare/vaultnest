package com.example.vault

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import android.os.Build
import android.util.Size
import java.io.ByteArrayOutputStream

/**
 * JPEGs that Android decodes for the core: small ones for thumbnails, and
 * pages of documents. Made in memory; whoever asked for one zeroes it. Null
 * if Android can't decode the source.
 */
internal object Previews {
    private const val SIDE = 512

    /** Longest side of a page. The core makes photos no larger than this either. */
    private const val PAGE_SIDE = 3000

    /** A page rendered from a PDF has no noise, so it stays readable when smaller. */
    private const val PDF_PAGE_SIDE = 2200

    /** [source] is only called on Android 9 and newer; before that there is no preview. */
    fun ofPhoto(source: () -> ImageDecoder.Source): ByteArray? = jpeg { decode(source, SIDE) }

    /**
     * A photo of a document, for the core to find the page in. Without
     * metadata such as the place. Null before Android 9 too; the core can
     * decode a JPEG or PNG itself.
     */
    fun ofDocument(source: () -> ImageDecoder.Source): ByteArray? =
        jpeg(quality = 95) { decode(source, PAGE_SIDE) }

    /** A page of a PDF, as it would be printed. */
    fun ofPdfPage(page: PdfRenderer.Page, side: Int = PDF_PAGE_SIDE): ByteArray? = jpeg(quality = 90) {
        val scale = side.toFloat() / maxOf(page.width, page.height, 1)
        val bitmap = Bitmap.createBitmap(
            maxOf(1, (page.width * scale).toInt()),
            maxOf(1, (page.height * scale).toInt()),
            Bitmap.Config.ARGB_8888,
        )
        // PDFs don't paint the paper.
        bitmap.eraseColor(Color.WHITE)
        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_PRINT)
        bitmap
    }

    private fun decode(source: () -> ImageDecoder.Source, side: Int): Bitmap? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null
        return ImageDecoder.decodeBitmap(source()) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val fit = fit(info.size, side)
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

    private fun jpeg(quality: Int = 85, decode: () -> Bitmap?): ByteArray? {
        val bitmap = try {
            decode()
        } catch (e: Exception) {
            null
        } ?: return null
        val out = WipeableOutput()
        bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)
        bitmap.recycle()
        return out.toByteArray().also { out.wipe() }
    }

    private fun fit(size: Size, side: Int): Size {
        val scale = minOf(1f, side.toFloat() / maxOf(size.width, size.height))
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
