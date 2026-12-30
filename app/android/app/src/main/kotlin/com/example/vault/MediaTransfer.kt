package com.example.vault

import android.content.ContentUris
import android.content.ContentValues
import android.graphics.ImageDecoder
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Process
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.Os
import android.webkit.MimeTypeMap
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.RequiresApi
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executors

/**
 * Moves photos, videos and files between the phone and the vault, for
 * `lib/src/features/media/media_transfer.dart`.
 *
 * Content goes straight between a content URI's stream and the Rust core
 * ([VaultNative]), a chunk at a time. It never enters Dart, and no copy is
 * written anywhere on import. Dart knows picked items only by their position
 * in the pick. PDFs are drawn page by page in memory, by Android's own
 * renderer. No name, URI or exception text is logged or sent in an error.
 */
internal class MediaTransfer(
    private val activity: FragmentActivity,
    messenger: BinaryMessenger,
) {
    private class Picked(val uri: Uri, val kind: Int)

    private class Details(val name: String, val size: Long?, val createdAt: Long)

    private val channel = MethodChannel(messenger, "vaultberry/media")
    private val resolver = activity.contentResolver
    private val worker = Executors.newSingleThreadExecutor()

    private var picked = emptyList<Picked>()
    private var picking = ""
    private var exportTree: Uri? = null

    /** The call waiting for a system screen to close. */
    private var waiting: MethodChannel.Result? = null

    @Volatile private var cancelled = false

    private val pickMedia = activity.registerForActivityResult(
        ActivityResultContracts.PickMultipleVisualMedia(maxPicks()),
        ::onPicked,
    )
    private val pickFiles = activity.registerForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments(),
        ::onPicked,
    )
    private val pickPdf = activity.registerForActivityResult(
        ActivityResultContracts.OpenDocument(),
    ) { onPicked(listOfNotNull(it)) }
    private val confirmDelete = activity.registerForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult(),
    ) { answer(it.resultCode == android.app.Activity.RESULT_OK) }
    private val pickExportFolder = activity.registerForActivityResult(
        ActivityResultContracts.OpenDocumentTree(),
    ) {
        exportTree = it
        answer(it != null)
    }

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun close() {
        cancelled = true
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pick" -> waitFor(result) {
                picking = call.arguments as? String ?: ""
                when (picking) {
                    "files" -> pickFiles.launch(arrayOf("*/*"))
                    "pdf" -> pickPdf.launch(arrayOf(PDF))
                    "photos" -> pickMedia.launch(
                        PickVisualMediaRequest(
                            ActivityResultContracts.PickVisualMedia.ImageOnly,
                        ),
                    )
                    else -> pickMedia.launch(
                        PickVisualMediaRequest(
                            ActivityResultContracts.PickVisualMedia.ImageAndVideo,
                        ),
                    )
                }
            }
            "import" -> {
                val album = call.argument<String>("albumId")
                withPicked(call, result) { item, vault -> import(item, vault, album) }
            }
            "scan" -> withPicked(call, result, ::scan)
            "importPdf" -> withPicked(call, result, ::importPdf)
            "cancelImport" -> {
                cancelled = true
                result.success(null)
            }
            "deleteOriginals" -> deleteOriginals(call.arguments<List<Int>>().orEmpty(), result)
            "release" -> {
                picked = emptyList()
                result.success(null)
            }
            "prepareExport" -> when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> result.success(true)
                else -> waitFor(result) { pickExportFolder.launch(null) }
            }
            "export" -> {
                val id = call.argument<String>("id").orEmpty()
                val name = call.argument<String>("name").orEmpty()
                val kind = call.argument<Int>("kind") ?: KIND_FILE
                val createdAt = call.argument<Number>("createdAt")?.toLong() ?: 0
                inBackground(result) {
                    export(id, name, kind, createdAt)
                    null // the channel can't encode Unit
                }
            }
            else -> result.notImplemented()
        }
    }

    /**
     * Runs [work] in the background on the picked item that [call] names, for
     * the vault that is open now.
     */
    private fun withPicked(
        call: MethodCall,
        result: MethodChannel.Result,
        work: (Picked, Long) -> Any,
    ) {
        val item = picked.getOrNull(call.argument<Int>("index") ?: -1)
        if (item == null) {
            result.error("unreadable", null, null)
            return
        }
        cancelled = false
        val vault = VaultNative.session()
        inBackground(result) { work(item, vault) }
    }

    /** Runs [launch], which opens a system screen; [answer] replies later. */
    private fun waitFor(result: MethodChannel.Result, launch: () -> Unit) {
        if (waiting != null) {
            result.error("busy", null, null)
            return
        }
        waiting = result
        try {
            launch()
        } catch (e: Exception) {
            // No app on the phone handles it.
            waiting = null
            result.error("unsupported", null, null)
        }
    }

    private fun answer(value: Any?) {
        waiting?.success(value)
        waiting = null
    }

    private fun inBackground(result: MethodChannel.Result, work: () -> Any?) {
        worker.execute {
            val outcome = runCatching(work)
            activity.runOnUiThread {
                outcome.fold(
                    onSuccess = result::success,
                    onFailure = { e ->
                        val code = if (e is TransferException) e.code else "unreadable"
                        result.error(code, null, null)
                    },
                )
            }
        }
    }

    // ---- import ----

    private fun onPicked(uris: List<Uri>) {
        picked = uris.map { uri ->
            val kind = when {
                picking == "files" || picking == "pdf" -> KIND_FILE
                resolver.getType(uri)?.startsWith("video/") == true -> KIND_VIDEO
                else -> KIND_PHOTO
            }
            Picked(uri, kind)
        }
        answer(picked.size)
    }

    /** Returns the new item's id, and whether its original can be deleted. */
    private fun import(item: Picked, vault: Long, album: String?): Map<String, Any> {
        val details = details(item)
        val preview = preview(item)
        val input = resolver.openInputStream(item.uri) ?: throw TransferException("unreadable")
        val stream = CountingInput(input, details.size)
        val reply = try {
            stream.use {
                VaultNative.importStream(
                    vault, it, details.name, item.kind, details.createdAt, album, preview,
                    stripLocation = false, // the photo picker already did
                )
            }
        } finally {
            preview?.fill(0)
        }
        checkImported(reply, stream)
        // If less arrived than the phone says there is, keep the original.
        val complete = details.size == null || stream.count >= details.size
        return mapOf("id" to reply, "deletable" to (complete && original(item) != null))
    }

    private fun checkImported(reply: String, stream: CountingInput) {
        if (VaultNative.isId(reply)) return
        throw TransferException(
            when {
                cancelled -> "cancelled"
                stream.failed -> "unreadable"
                reply == VaultNative.LOCKED.toString() -> "locked"
                else -> "failed"
            },
        )
    }

    /**
     * Adds a photo to the scan. Returns the page's id, and whether the
     * original can be deleted.
     */
    private fun scan(item: Picked, vault: Long): Map<String, Any> {
        val photo = Previews.ofDocument { ImageDecoder.createSource(resolver, item.uri) }
            ?: readAll(item.uri)
        val page = try {
            VaultNative.addScanPage(vault, photo)
        } finally {
            photo.fill(0)
        }
        if (page < 0) {
            throw TransferException(
                when (-page) {
                    VaultNative.LOCKED -> "locked"
                    VaultNative.WRONG_KEY -> "unreadable"
                    else -> "failed"
                },
            )
        }
        return mapOf("page" to page, "deletable" to (original(item) != null))
    }

    /** The core decodes JPEG and PNG itself. Only for Android 8 and older. */
    private fun readAll(uri: Uri): ByteArray {
        val size = resolver.openFileDescriptor(uri, "r")?.use { it.statSize } ?: -1
        if (size !in 1..MAX_PHOTO_BYTES) throw TransferException("unreadable")
        val bytes = ByteArray(size.toInt())
        val input = resolver.openInputStream(uri) ?: throw TransferException("unreadable")
        input.use {
            var n = 0
            while (n < bytes.size) {
                val read = it.read(bytes, n, bytes.size - n)
                if (read < 0) throw TransferException("unreadable")
                n += read
            }
        }
        return bytes
    }

    /** Imports a PDF as a document, with a picture of each page. Replies like [import]. */
    private fun importPdf(item: Picked, vault: Long): Map<String, Any> {
        VaultNative.clearPdf()
        try {
            drawPages(item.uri, vault)
            val details = details(item)
            val input = resolver.openInputStream(item.uri) ?: throw TransferException("unreadable")
            val stream = CountingInput(input, null)
            val reply = stream.use {
                VaultNative.importPdf(vault, it, details.name, details.createdAt)
            }
            checkImported(reply, stream)
            return mapOf("id" to reply, "deletable" to false)
        } finally {
            VaultNative.clearPdf()
        }
    }

    private fun drawPages(uri: Uri, vault: Long) {
        val file = resolver.openFileDescriptor(uri, "r") ?: throw TransferException("unreadable")
        // Fails for a password, and for damaged files.
        val pdf = try {
            PdfRenderer(file)
        } catch (e: Exception) {
            file.close()
            throw TransferException("unreadable")
        }
        pdf.use {
            val count = pdf.pageCount
            if (count == 0) throw TransferException("unreadable")
            if (count > MAX_PDF_PAGES) throw TransferException("tooLong")
            for (i in 0 until count) {
                if (cancelled) throw TransferException("cancelled")
                val picture = pdf.openPage(i).use(Previews::ofPdfPage)
                    ?: throw TransferException("unreadable")
                val status = try {
                    VaultNative.addPdfPage(vault, picture)
                } finally {
                    picture.fill(0)
                }
                if (status != VaultNative.OK) {
                    throw TransferException(
                        if (status == VaultNative.LOCKED) "locked" else "failed",
                    )
                }
                reportProgress((i + 1.0) / count)
            }
        }
    }

    private fun reportProgress(fraction: Double) =
        activity.runOnUiThread { channel.invokeMethod("progress", fraction) }

    private fun details(item: Picked): Details {
        var name: String? = null
        var size: Long? = null
        var millis: Long? = null
        try {
            resolver.query(item.uri, null, null, null, null)?.use { row ->
                if (!row.moveToFirst()) return@use
                fun column(column: String) =
                    row.getColumnIndex(column).takeIf { it >= 0 && !row.isNull(it) }
                name = column(OpenableColumns.DISPLAY_NAME)?.let(row::getString)
                size = column(OpenableColumns.SIZE)?.let(row::getLong)?.takeIf { it > 0 }
                millis = (
                    column(MediaStore.MediaColumns.DATE_TAKEN)
                        ?: column(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                    )?.let(row::getLong)?.takeIf { it > 0 }
            }
        } catch (e: Exception) {
            // Some providers refuse to describe their files. Not needed.
        }
        val fallback = when (item.kind) {
            KIND_PHOTO -> "Photo"
            KIND_VIDEO -> "Video"
            else -> "File"
        }
        return Details(
            name?.takeIf { it.isNotBlank() } ?: fallback,
            size,
            (millis ?: System.currentTimeMillis()) / 1000,
        )
    }

    /**
     * A small JPEG for the thumbnail, or null to let the core try. The system
     * decoders also know HEIC, WebP and video, which the core doesn't.
     */
    private fun preview(item: Picked): ByteArray? = when (item.kind) {
        KIND_PHOTO -> Previews.ofPhoto {
            ImageDecoder.createSource(resolver, item.uri)
        }
        KIND_VIDEO -> Previews.ofVideo { it.setDataSource(activity, item.uri) }
        else -> null
    }

    // ---- delete originals ----

    /**
     * The gallery entry behind a picked item, which is what a delete request
     * needs, or null if there is none we can be sure of (a cloud photo, another
     * profile, a plain file).
     */
    private fun original(item: Picked): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || item.kind == KIND_FILE) return null
        val uri = item.uri
        if (DocumentsContract.isDocumentUri(activity, uri)) {
            // Picked through the file browser, on phones without a photo picker.
            return runCatching { MediaStore.getMediaUri(activity, uri) }.getOrNull()
        }
        // content://media/picker/<user>/<provider>/media/<id>. For the phone's
        // own provider, the id is the gallery's.
        val path = uri.pathSegments
        val ours = uri.authority == MediaStore.AUTHORITY &&
            path.size == 5 &&
            path[0].startsWith("picker") &&
            path[1] == (Process.myUid() / UIDS_PER_USER).toString() &&
            path[2] in LOCAL_PROVIDERS
        val id = path.lastOrNull()?.toLongOrNull()
        if (!ours || id == null) return null
        val collection = when (item.kind) {
            KIND_VIDEO -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            else -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        return ContentUris.withAppendedId(collection, id)
    }

    /** Android shows the photos and asks the user; replies whether they agreed. */
    private fun deleteOriginals(indexes: List<Int>, result: MethodChannel.Result) {
        val originals = indexes.mapNotNull { picked.getOrNull(it)?.let(::original) }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || originals.isEmpty()) {
            result.error("unsupported", null, null)
            return
        }
        waitFor(result) {
            val request = MediaStore.createDeleteRequest(resolver, originals)
            confirmDelete.launch(IntentSenderRequest.Builder(request.intentSender).build())
        }
    }

    // ---- export ----

    /** Writes a decrypted copy where other apps can see it. */
    private fun export(id: String, name: String, kind: Int, createdAt: Long) {
        val extension = name.substringAfterLast('.', "").lowercase()
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
            ?: "application/octet-stream"
        val target = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // The gallery only takes types it knows; the rest goes to Downloads.
            val (collection, folder) = when {
                kind == KIND_PHOTO && mime.startsWith("image/") ->
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI to Environment.DIRECTORY_PICTURES
                kind == KIND_VIDEO && mime.startsWith("video/") ->
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI to Environment.DIRECTORY_MOVIES
                else ->
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI to Environment.DIRECTORY_DOWNLOADS
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/$EXPORT_FOLDER")
                put(MediaStore.MediaColumns.DATE_TAKEN, createdAt * 1000)
                // Hidden from other apps until it is complete.
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            resolver.insert(collection, values)
        } else {
            exportTree?.let { tree ->
                val folder = DocumentsContract.buildDocumentUriUsingTree(
                    tree, DocumentsContract.getTreeDocumentId(tree),
                )
                DocumentsContract.createDocument(resolver, folder, mime, name)
            }
        } ?: throw TransferException("failed")

        var status = VaultNative.ERROR
        try {
            resolver.openOutputStream(target)?.use { status = VaultNative.exportStream(id, it) }
            if (status == VaultNative.OK && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                if (!publish(target)) status = VaultNative.ERROR
            }
        } catch (e: Exception) {
            status = VaultNative.ERROR
        }
        if (status != VaultNative.OK) {
            // Don't leave part of a decrypted file behind.
            runCatching {
                if (DocumentsContract.isDocumentUri(activity, target)) {
                    DocumentsContract.deleteDocument(resolver, target)
                } else {
                    resolver.delete(target, null, null)
                }
            }
            throw TransferException(if (status == VaultNative.LOCKED) "locked" else "failed")
        }
    }

    /**
     * Shows a finished export to other apps, or empties it and returns false.
     *
     * Android renames the file first and then updates its entry. If only the
     * second step fails (another entry already claims the name), deleting the
     * entry no longer deletes the file. The descriptor still reaches it.
     */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun publish(target: Uri): Boolean {
        val file = resolver.openFileDescriptor(target, "rw") ?: return false
        return file.use {
            // Android picked a free name, so nothing is there yet.
            val renamed = runCatching { publishedFile(target) }.getOrNull()
                ?.takeUnless(File::exists)
            val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            val published = runCatching { resolver.update(target, done, null, null) == 1 }
                .getOrDefault(false)
            if (!published) {
                Os.ftruncate(it.fileDescriptor, 0)
                // Its size can't confirm it's ours: shared storage may still
                // report the old one. It appeared during the update, though.
                if (renamed?.exists() == true) renamed.delete()
            }
            published
        }
    }

    /** Where Android puts the pending export [target] once it is published. */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun publishedFile(target: Uri): File? {
        val columns = arrayOf(MediaStore.MediaColumns.DATA, MediaStore.MediaColumns.DISPLAY_NAME)
        return resolver.query(target, columns, null, null, null)?.use { row ->
            if (!row.moveToFirst() || row.isNull(0) || row.isNull(1)) return@use null
            File(File(row.getString(0)).parentFile, row.getString(1))
        }
    }

    /** Reports progress to Dart, and fails once the user cancels. */
    private inner class CountingInput(input: InputStream, private val total: Long?) :
        FilterInputStream(input) {
        var count = 0L
            private set
        var failed = false
            private set
        private var reportedAt = 0L

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (cancelled) throw IOException()
            val n = try {
                super.read(b, off, len)
            } catch (e: Exception) {
                failed = true
                throw e
            }
            if (n > 0) count += n
            val now = SystemClock.uptimeMillis()
            if (total != null && now - reportedAt >= PROGRESS_INTERVAL_MS) {
                reportedAt = now
                reportProgress((count.toDouble() / total).coerceAtMost(1.0))
            }
            return n
        }
    }

    private class TransferException(val code: String) : IOException()

    private companion object {
        const val KIND_PHOTO = VaultNative.KIND_PHOTO
        const val KIND_VIDEO = VaultNative.KIND_VIDEO
        const val KIND_FILE = VaultNative.KIND_FILE

        const val PDF = "application/pdf"

        /** Must match `MAX_PDF_PAGES` in app/rust/src/documents.rs. */
        const val MAX_PDF_PAGES = 100
        const val MAX_PHOTO_BYTES = 64L * 1024 * 1024
        const val PROGRESS_INTERVAL_MS = 100
        const val EXPORT_FOLDER = "Vaultberry"

        /** `UserHandle.PER_USER_RANGE`, which isn't public. */
        const val UIDS_PER_USER = 100_000

        val LOCAL_PROVIDERS = setOf(
            "com.android.providers.media.photopicker",
            "com.google.android.providers.media.photopicker",
        )

        fun maxPicks(): Int {
            val limit = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                MediaStore.getPickImagesMaxLimit()
            } else {
                100
            }
            return limit.coerceIn(2, 100)
        }
    }
}
