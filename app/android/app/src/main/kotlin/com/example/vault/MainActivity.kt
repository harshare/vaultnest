package com.example.vault

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.IOException

/**
 * Hosts the Flutter UI and the photo picker channel used by
 * `lib/src/features/vault/photo_picker.dart`.
 *
 * The picked photo is read from its content URI straight into memory and
 * handed to Dart, which passes it to the Rust core for encryption. Nothing is
 * copied to a cache or temp file (common picker plugins do copy), and no
 * file name or content is logged or put in an error.
 */
class MainActivity : FlutterActivity() {
    private var pendingPick: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PICKER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickPhoto" -> pickPhoto(result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun pickPhoto(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", null, null)
            return
        }
        pendingPick = result
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            // System photo picker: no storage permission needed.
            Intent(MediaStore.ACTION_PICK_IMAGES).setType("image/*")
        } else {
            Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("image/*")
        }
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQUEST_PICK_PHOTO)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST_PICK_PHOTO) {
            @Suppress("DEPRECATION")
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = pendingPick ?: return
        pendingPick = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        // Read off the main thread; reply on it.
        Thread {
            val outcome = try {
                Result.success(readPhoto(uri))
            } catch (e: TooLargeException) {
                Result.failure(e)
            } catch (e: Exception) {
                Result.failure(IOException())
            }
            runOnUiThread {
                outcome.fold(
                    onSuccess = { (name, bytes) ->
                        result.success(mapOf("name" to name, "bytes" to bytes))
                        // The codec has copied the bytes; wipe ours.
                        bytes.fill(0)
                    },
                    onFailure = { e ->
                        val code = if (e is TooLargeException) "too_large" else "read_failed"
                        result.error(code, null, null)
                    },
                )
            }
        }.start()
    }

    private fun readPhoto(uri: Uri): Pair<String, ByteArray> {
        val name = contentResolver
            .query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
            ?.takeIf { it.isNotBlank() }
            ?: "photo"
        val input = contentResolver.openInputStream(uri) ?: throw IOException()
        val bytes = input.use { stream ->
            val out = WipeableByteStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val n = stream.read(buffer)
                if (n < 0) break
                total += n
                if (total > MAX_PHOTO_BYTES) {
                    buffer.fill(0)
                    out.wipe()
                    throw TooLargeException()
                }
                out.write(buffer, 0, n)
            }
            buffer.fill(0)
            out.toByteArray().also { out.wipe() }
        }
        return name to bytes
    }

    private class TooLargeException : IOException()

    /** Lets us zero the stream's internal buffer once copied out. */
    private class WipeableByteStream : ByteArrayOutputStream() {
        fun wipe() = buf.fill(0)
    }

    private companion object {
        const val PICKER_CHANNEL = "vaultnest/photo_picker"
        const val REQUEST_PICK_PHOTO = 0x5650

        /** Must match `PlatformPhotoPicker.maxBytes` in Dart. */
        const val MAX_PHOTO_BYTES = 64L * 1024 * 1024
    }
}
