package com.example.vault

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.ProxyFileDescriptorCallback
import android.os.storage.StorageManager
import android.system.ErrnoException
import android.system.OsConstants
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.DataInputStream
import java.io.IOException
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Shows PDFs from the vault, for `lib/src/features/files/pdf_reader.dart`.
 *
 * [PdfService] draws the pages in a process of its own. It reads the PDF
 * through a file descriptor that has no file behind it: Android asks
 * [VaultBytes] for ranges, and the Rust core decrypts just those, in memory.
 * When the vault locks, the next range fails.
 */
internal class VaultPdf(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "vaultberry/pdf")
    private val main = Handler(Looper.getMainLooper())
    private val open = mutableMapOf<Int, OpenPdf>()
    private var last = 0

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        open.values.forEach(OpenPdf::close)
        open.clear()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val document = call.argument<Int>("document")
        when (call.method) {
            "open" -> open(call.argument<String>("id").orEmpty(), result)
            "page" -> {
                val pdf = open[document]
                if (pdf == null) {
                    result.error("unreadable", null, null)
                    return
                }
                val page = call.argument<Int>("page") ?: 0
                val side = call.argument<Int>("side") ?: 0
                pdf.run({ pdf.draw(page, side) }) { picture ->
                    if (picture == null) {
                        result.error("unreadable", null, null)
                    } else {
                        result.success(picture)
                        picture.fill(0) // it was copied into the reply
                    }
                }
            }
            // Closing twice is fine.
            "close" -> {
                open.remove(document)?.close()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun open(id: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.error("unsupported", null, null)
            return
        }
        val document = ++last
        val pdf = OpenPdf(context, main, document)
        open[document] = pdf
        pdf.run({ pdf.open(id) }) { pages ->
            if (pages != null && pages > 0) {
                result.success(mapOf("document" to document, "pages" to pages))
            } else {
                open.remove(document)?.close()
                val code = if (pages == PdfService.NEEDS_PASSWORD) "password" else "unreadable"
                result.error(code, null, null)
            }
        }
    }
}

/** One PDF and the process that draws it. */
private class OpenPdf(
    private val context: Context,
    private val main: Handler,
    private val number: Int,
) : ServiceConnection {
    private val worker = Executors.newSingleThreadExecutor()
    private val connected = ArrayBlockingQueue<IBinder>(1)
    @Volatile private var service: IBinder? = null
    private var isBound = false

    /** Runs [work] in the background, then [then] on the main thread, with null if it failed. */
    fun <T> run(work: () -> T, then: (T?) -> Unit) {
        worker.execute {
            val outcome = runCatching(work).getOrNull()
            main.post { then(outcome) }
        }
    }

    /** Ends the process. Pages that were asked for before still get an answer: that they failed. */
    @Synchronized
    fun close() {
        worker.shutdown()
        if (isBound) context.unbindService(this)
        isBound = false
    }

    /** Returns what [PdfService.OPEN] does. */
    @RequiresApi(Build.VERSION_CODES.O)
    fun open(id: String): Int {
        val size = VaultNative.itemSize(id)
        if (size <= 0 || !bind()) return PdfService.UNREADABLE
        val binder = connected.poll(START_SECONDS, TimeUnit.SECONDS)
            ?: return PdfService.UNREADABLE
        service = binder
        return VaultBytes.open(context, id, size).use { file ->
            val data = Parcel.obtain()
            val reply = Parcel.obtain()
            try {
                file.writeToParcel(data, 0)
                binder.transact(PdfService.OPEN, data, reply, 0)
                reply.readInt()
            } finally {
                data.recycle()
                reply.recycle()
            }
        }
    }

    @Synchronized
    private fun bind(): Boolean {
        if (worker.isShutdown) return false
        val intent = Intent(context, PdfService::class.java)
        // Has to be unbound even if this returns false.
        isBound = true
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // Its own process, not one that is just ending.
            context.bindIsolatedService(
                intent, Context.BIND_AUTO_CREATE, "pdf$number", context.mainExecutor, this,
            )
        } else {
            context.bindService(intent, this, Context.BIND_AUTO_CREATE)
        }
    }

    /** A page as a JPEG. */
    fun draw(page: Int, side: Int): ByteArray {
        val (from, to) = ParcelFileDescriptor.createPipe()
        return ParcelFileDescriptor.AutoCloseInputStream(from).use { stream ->
            to.use {
                val data = Parcel.obtain()
                try {
                    data.writeInt(page)
                    data.writeInt(side)
                    it.writeToParcel(data, 0)
                    // One-way, because the picture doesn't fit into a reply:
                    // it comes through the pipe while it is written.
                    service?.transact(PdfService.DRAW, data, null, IBinder.FLAG_ONEWAY)
                } finally {
                    data.recycle()
                }
            }
            // Ends early if the process does.
            val input = DataInputStream(stream)
            val length = input.readInt()
            if (length !in 1..MAX_PICTURE) throw IOException()
            ByteArray(length).also(input::readFully)
        }
    }

    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
        // Not a second one, which Android starts if the first crashes: it
        // doesn't have the PDF.
        connected.offer(binder)
    }

    override fun onServiceDisconnected(name: ComponentName) = Unit

    private companion object {
        const val START_SECONDS = 30L
        const val MAX_PICTURE = 64 * 1024 * 1024
    }
}

/** An item as a read-only file that is in no storage. */
@RequiresApi(Build.VERSION_CODES.O)
private class VaultBytes(
    private val id: String,
    private val size: Long,
    private val thread: HandlerThread,
) : ProxyFileDescriptorCallback() {
    override fun onGetSize() = size

    override fun onRead(offset: Long, size: Int, data: ByteArray): Int {
        var done = 0
        while (done < size) {
            val n = VaultNative.readAt(id, offset + done, data, done, size - done)
            if (n < 0) throw ErrnoException("read", OsConstants.EIO)
            if (n == 0) break
            done += n
        }
        return done
    }

    /** When nobody has it open any more, also because the process ended. */
    override fun onRelease() {
        thread.quitSafely()
    }

    companion object {
        fun open(context: Context, id: String, size: Long): ParcelFileDescriptor {
            // Not the main thread, which must not wait for decryption.
            val thread = HandlerThread("pdf").apply { start() }
            return try {
                context.getSystemService(StorageManager::class.java).openProxyFileDescriptor(
                    ParcelFileDescriptor.MODE_READ_ONLY,
                    VaultBytes(id, size, thread),
                    Handler(thread.looper),
                )
            } catch (e: IOException) {
                thread.quitSafely()
                throw e
            }
        }
    }
}
