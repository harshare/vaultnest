package com.example.vault

import android.app.Activity
import android.content.ClipData
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.ProxyFileDescriptorCallback
import android.os.SystemClock
import android.os.storage.StorageManager
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.OsConstants
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
import java.security.SecureRandom
import java.util.concurrent.Executors

/**
 * Shares the copy of a document that `lib/src/features/safe_copy/` made,
 * through Android's share sheet.
 *
 * The copy is never written to a file. Rust holds it in memory, and the app
 * that the user chooses reads it from there through [SafeCopyProvider].
 */
internal class SafeCopy(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "vaultberry/share")
    private val worker = Executors.newSingleThreadExecutor()

    init {
        channel.setMethodCallHandler { call, result ->
            val copy = call.argument<Int>("copy")
            if (call.method != "share" || copy == null) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val pdf = call.argument<Boolean>("pdf") ?: true
            worker.execute {
                val offer = SharedCopy.offer(copy, pdf)
                activity.runOnUiThread {
                    val shared = offer != null && runCatching { open(offer) }.isSuccess
                    if (shared) result.success(null) else result.error("failed", null, null)
                }
            }
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private fun open(offer: SharedCopy) {
        val uri = offer.uri(activity)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = offer.mime
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newUri(activity.contentResolver, null, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        activity.startActivity(Intent.createChooser(send, null))
    }
}

/**
 * The file that was shared last. It outlives the lock that comes with leaving
 * the app, or the other app couldn't read it. It is wiped [LIFETIME_MS] after
 * it was last read, when another one is shared, or with the process.
 */
internal class SharedCopy private constructor(
    private val token: Long,
    val size: Long,
    pdf: Boolean,
) {
    val mime = if (pdf) "application/pdf" else "image/jpeg"

    /** Says nothing about the document. */
    val name = if (pdf) "Document.pdf" else "Document.jpg"

    @Volatile private var usedAt = SystemClock.elapsedRealtime()

    fun uri(context: Context): Uri = Uri.Builder()
        .scheme("content")
        .authority("${context.packageName}.copies")
        .appendPath(java.lang.Long.toHexString(token))
        .appendPath(name)
        .build()

    /** Fills [buffer] as far as there is something. Returns how far. */
    fun read(position: Long, buffer: ByteArray, size: Int): Int {
        usedAt = SystemClock.elapsedRealtime()
        var done = 0
        while (done < size) {
            val n = VaultNative.readShared(token, position + done, buffer, done, size - done)
            if (n < 0) throw IOException()
            if (n == 0) break
            done += n
        }
        return done
    }

    private fun remaining() = usedAt + LIFETIME_MS - SystemClock.elapsedRealtime()

    private fun withdrawLater() {
        main.postDelayed({
            if (remaining() > 0) withdrawLater() else withdraw()
        }, remaining().coerceAtLeast(1))
    }

    private fun withdraw() {
        VaultNative.withdrawCopy(token)
        synchronized(Companion) { if (current === this) current = null }
    }

    companion object {
        private const val LIFETIME_MS = 10 * 60 * 1000L

        private val main = Handler(Looper.getMainLooper())
        private var current: SharedCopy? = null

        /** Makes [copy] the shared file, or returns null if it is gone. */
        fun offer(copy: Int, pdf: Boolean): SharedCopy? {
            val token = SecureRandom().nextLong()
            val size = VaultNative.shareCopy(copy, token, pdf)
            if (size <= 0) return null
            val offer = SharedCopy(token, size, pdf)
            synchronized(this) { current = offer }
            offer.withdrawLater()
            return offer
        }

        /** The file at [uri], if it is still there. */
        fun at(uri: Uri): SharedCopy? {
            val offer = synchronized(this) { current } ?: return null
            // Android may have stopped the clock for the timer above.
            if (offer.remaining() <= 0) {
                offer.withdraw()
                return null
            }
            val token = java.lang.Long.toHexString(offer.token)
            return offer.takeIf { uri.pathSegments == listOf(token, offer.name) }
        }
    }
}

/**
 * Lets the app that the user shared a copy with read it, and nothing else. It
 * isn't exported, so that takes the permission that comes with sharing.
 */
class SafeCopyProvider : ContentProvider() {
    override fun onCreate() = true

    override fun getType(uri: Uri): String? = SharedCopy.at(uri)?.mime

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val copy = SharedCopy.at(uri) ?: return null
        val known = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val columns = projection?.filter { it in known }?.toTypedArray() ?: known
        return MatrixCursor(columns, 1).apply {
            addRow(columns.map { if (it == OpenableColumns.SIZE) copy.size else copy.name })
        }
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException()
        val copy = SharedCopy.at(uri) ?: throw FileNotFoundException()
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            open(copy)
        } else {
            openPipeHelper(uri, copy.mime, null, copy) { pipe, _, _, _, source ->
                write(source ?: return@openPipeHelper, pipe)
            }
        }
    }

    /** A file in all but storage: apps can also jump around in it. */
    @RequiresApi(Build.VERSION_CODES.O)
    private fun open(copy: SharedCopy): ParcelFileDescriptor {
        val storage = context?.getSystemService(StorageManager::class.java)
            ?: throw FileNotFoundException()
        val callback = object : ProxyFileDescriptorCallback() {
            override fun onGetSize() = copy.size

            override fun onRead(offset: Long, size: Int, data: ByteArray): Int = try {
                copy.read(offset, data, size)
            } catch (e: IOException) {
                throw ErrnoException("read", OsConstants.EIO)
            }

            override fun onRelease() = Unit
        }
        return try {
            storage.openProxyFileDescriptor(
                ParcelFileDescriptor.MODE_READ_ONLY, callback, reader,
            )
        } catch (e: IOException) {
            throw FileNotFoundException()
        }
    }

    private fun write(copy: SharedCopy, pipe: ParcelFileDescriptor) {
        val buffer = ByteArray(PIPE_BUFFER)
        try {
            FileOutputStream(pipe.fileDescriptor).use {
                var position = 0L
                while (position < copy.size) {
                    val n = copy.read(position, buffer, buffer.size)
                    if (n == 0) break
                    it.write(buffer, 0, n)
                    position += n
                }
            }
        } catch (e: IOException) {
            // Withdrawn, or the other app stopped reading.
        } finally {
            buffer.fill(0)
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? =
        throw UnsupportedOperationException()

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = throw UnsupportedOperationException()

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()

    private companion object {
        const val PIPE_BUFFER = 64 * 1024

        /** Where the reads of other apps are answered; not on the main thread. */
        val reader by lazy {
            Handler(HandlerThread("copies").apply { start() }.looper)
        }
    }
}
