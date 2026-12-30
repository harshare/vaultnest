package com.example.vault

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import org.json.JSONException
import org.json.JSONObject

/**
 * [BackupRemote] on the Google Drive REST API, in the app's own hidden folder
 * (`appDataFolder`). Plain HTTPS, without Google's Drive library.
 *
 * Large files are uploaded in pieces. The address of a started upload is kept
 * in [resumeFile], so that it continues where it stopped, even after a
 * restart. Google forgets it after a week.
 *
 * Nothing is logged, and no error text leaves this class.
 *
 * Free of Android classes, so it is tested on the JVM (DriveRemoteTest).
 */
internal class DriveRemote(
    private val tokens: Tokens,
    private val resumeFile: File,
    private val onProgress: (done: Long, total: Long) -> Unit = { _, _ -> },
    private val stop: () -> Boolean = { false },
    private val base: String = "https://www.googleapis.com",
    private val pieceSize: Int = 8 * 1024 * 1024,
    private val retryDelayMs: Long = 1000,
) : BackupRemote {
    /** Access tokens for the user's Drive. */
    interface Tokens {
        /** Null if the user has to sign in. Throws [IOException] if offline. */
        fun get(): String?

        /** Google refused [token]: don't return it again. */
        fun invalidate(token: String)
    }

    private class Failure(val status: Int) : Exception()

    private class Reply(val code: Int, val body: String, val headers: (String) -> String?)

    @Volatile private var cancelled = false

    @Volatile private var connection: HttpURLConnection? = null

    private var token: String? = null
    private var done = 0L
    private var total = 0L

    /** Stops a running transfer at once. Callable from any thread. */
    fun cancel() {
        cancelled = true
        connection?.disconnect()
    }

    override fun cancelled() = cancelled || stop()

    override fun progress(done: Long, total: Long) {
        this.done = done
        this.total = total
        onProgress(done, total)
    }

    override fun list(): String {
        val lines = StringBuilder()
        val status = status {
            var page: String? = null
            do {
                var url = "$base/drive/v3/files?spaces=appDataFolder&pageSize=1000" +
                    "&fields=" + encode("nextPageToken,files(id,name,size)")
                if (page != null) url += "&pageToken=" + encode(page)
                val reply = JSONObject(expectOk(request("GET", url)).body)
                val files = reply.getJSONArray("files")
                for (i in 0 until files.length()) {
                    val file = files.getJSONObject(i)
                    val fields = listOf("id", "name", "size").map { file.optString(it, "0") }
                    // Not ours, whatever it is.
                    if (fields.any { it.contains('\t') || it.contains('\n') }) continue
                    lines.append(fields.joinToString("\t")).append('\n')
                }
                page = reply.optString("nextPageToken", "").ifEmpty { null }
            } while (page != null)
        }
        return if (status == BackupStatus.OK) lines.toString() else "!$status"
    }

    override fun upload(name: String, path: String): Int = status {
        val file = File(path)
        val size = file.length()
        if (size <= SMALL) uploadSmall(name, file, size) else uploadLarge(name, file, size)
    }

    override fun download(id: String, path: String, max: Long): Int = status {
        val url = "$base/drive/v3/files/${encode(id)}?alt=media"
        val reply = request("GET", url, readBody = { input ->
            File(path).outputStream().use { copy(input, it, max) }
        })
        expectOk(reply)
    }

    override fun delete(id: String): Int = status {
        val reply = request("DELETE", "$base/drive/v3/files/${encode(id)}")
        if (reply.code != HttpURLConnection.HTTP_NOT_FOUND) expectOk(reply)
    }

    /** One request with the file and its name. */
    private fun uploadSmall(name: String, file: File, size: Long) {
        val boundary = "vaultberry-part"
        val head = (
            "--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n" +
                metadata(name) +
                "\r\n--$boundary\r\nContent-Type: application/octet-stream\r\n\r\n"
            ).toByteArray()
        val tail = "\r\n--$boundary--\r\n".toByteArray()
        val reply = request(
            "POST",
            "$base/upload/drive/v3/files?uploadType=multipart&fields=id",
            mapOf("Content-Type" to "multipart/related; boundary=$boundary"),
            length = head.size + size + tail.size,
        ) { output ->
            output.write(head)
            file.inputStream().use { send(it, output, size, 0) }
            output.write(tail)
        }
        expectOk(reply)
    }

    private fun uploadLarge(name: String, file: File, size: Long) {
        var address = savedUpload(name, size)
        var sent = 0L
        if (address != null) {
            val reply = request("PUT", address, mapOf("Content-Range" to "bytes */$size"), 0) {}
            when {
                reply.code in 200..299 -> {
                    resumeFile.delete()
                    return
                }
                reply.code == RESUME -> sent = received(reply)
                // Expired: start again.
                else -> address = null
            }
        }
        if (address == null) {
            val body = metadata(name).toByteArray()
            val reply = request(
                "POST",
                "$base/upload/drive/v3/files?uploadType=resumable&fields=id",
                mapOf(
                    "Content-Type" to "application/json; charset=UTF-8",
                    "X-Upload-Content-Type" to "application/octet-stream",
                    "X-Upload-Content-Length" to "$size",
                ),
                body.size.toLong(),
            ) { it.write(body) }
            address = expectOk(reply).headers("Location") ?: throw Failure(BackupStatus.FAILED)
            resumeFile.writeText(
                JSONObject().put("name", name).put("size", size).put("url", address).toString(),
            )
        }
        while (true) {
            if (cancelled()) throw Failure(BackupStatus.STOPPED)
            val start = sent
            val length = minOf(pieceSize.toLong(), size - start)
            val reply = request(
                "PUT",
                address,
                mapOf("Content-Range" to "bytes $start-${start + length - 1}/$size"),
                length,
            ) { output ->
                FileInputStream(file).use { input ->
                    input.channel.position(start)
                    send(input, output, length, start)
                }
            }
            if (reply.code != RESUME) {
                if (reply.code == HttpURLConnection.HTTP_NOT_FOUND) {
                    // Expired meanwhile. The next run starts it again.
                    resumeFile.delete()
                    throw Failure(BackupStatus.UNAVAILABLE)
                }
                expectOk(reply)
                resumeFile.delete()
                return
            }
            sent = received(reply)
            // Never loop without getting anywhere.
            if (sent <= start) throw Failure(BackupStatus.UNAVAILABLE)
        }
    }

    /** The address of an upload of this very file that was cut short. */
    private fun savedUpload(name: String, size: Long): String? = try {
        val saved = JSONObject(resumeFile.readText())
        saved.getString("url").takeIf {
            saved.getString("name") == name && saved.getLong("size") == size &&
                // The token goes along, so only ever to Google.
                it.startsWith("$base/")
        }
    } catch (_: IOException) {
        null
    } catch (_: JSONException) {
        null
    }

    /** How many bytes Google has, from "Range: bytes=0-1234". */
    private fun received(reply: Reply): Long =
        reply.headers("Range")?.substringAfterLast('-')?.toLongOrNull()?.plus(1) ?: 0

    private fun metadata(name: String): String =
        JSONObject().put("name", name).put("parents", org.json.JSONArray().put("appDataFolder"))
            .toString()

    /**
     * Sends a request. A refused token is renewed once, and temporary failures
     * are tried again a few times.
     */
    private fun request(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        length: Long = -1,
        readBody: ((InputStream) -> Long)? = null,
        writeBody: ((OutputStream) -> Unit)? = null,
    ): Reply {
        var renewed = false
        var attempt = 0
        while (true) {
            if (cancelled()) throw Failure(BackupStatus.STOPPED)
            val current = token ?: tokens.get()?.also { token = it }
                ?: throw Failure(BackupStatus.SIGN_IN)
            val reply = once(method, url, headers, length, current, readBody, writeBody)
            when {
                reply.code == HttpURLConnection.HTTP_UNAUTHORIZED && !renewed -> {
                    renewed = true
                    token = null
                    tokens.invalidate(current)
                }
                isTemporary(reply) && attempt < RETRIES -> {
                    Thread.sleep(retryDelayMs shl attempt)
                    attempt++
                }
                else -> return reply
            }
        }
    }

    private fun once(
        method: String,
        url: String,
        headers: Map<String, String>,
        length: Long,
        token: String,
        readBody: ((InputStream) -> Long)?,
        writeBody: ((OutputStream) -> Unit)?,
    ): Reply {
        val http = URL(url).openConnection() as HttpURLConnection
        connection = http
        try {
            http.requestMethod = method
            http.connectTimeout = TIMEOUT_MS
            http.readTimeout = TIMEOUT_MS
            // 308 means "go on" here, not a redirect.
            http.instanceFollowRedirects = false
            http.useCaches = false
            http.setRequestProperty("Authorization", "Bearer $token")
            // The default names the phone's model.
            http.setRequestProperty("User-Agent", "vault")
            for ((name, value) in headers) http.setRequestProperty(name, value)
            if (writeBody != null) {
                http.doOutput = true
                http.setFixedLengthStreamingMode(length)
                http.outputStream.use(writeBody)
            }
            val code = http.responseCode
            val ok = code in 200..299
            if (ok && readBody != null) {
                val length = http.contentLengthLong
                // Not every HTTP stack reports a body that was cut off.
                if (http.inputStream.use(readBody) < length) throw IOException()
                return Reply(code, "", http::getHeaderField)
            }
            val body = (if (ok) http.inputStream else http.errorStream)
                ?.use { it.readBytes().decodeToString() }.orEmpty()
            return Reply(code, body, http::getHeaderField)
        } finally {
            connection = null
            http.disconnect()
        }
    }

    private fun isTemporary(reply: Reply) = reply.code == 429 || reply.code >= 500 ||
        reason(reply) in setOf("rateLimitExceeded", "userRateLimitExceeded")

    private fun expectOk(reply: Reply): Reply {
        if (reply.code in 200..299) return reply
        throw Failure(
            when {
                isTemporary(reply) -> BackupStatus.UNAVAILABLE
                reply.code == HttpURLConnection.HTTP_UNAUTHORIZED -> BackupStatus.SIGN_IN
                else -> when (reason(reply)) {
                    "storageQuotaExceeded" -> BackupStatus.FULL
                    "insufficientPermissions", "insufficientFilePermissions" ->
                        BackupStatus.SIGN_IN
                    else -> BackupStatus.FAILED
                }
            },
        )
    }

    private fun reason(reply: Reply): String? = try {
        JSONObject(reply.body).getJSONObject("error").getJSONArray("errors")
            .getJSONObject(0).getString("reason")
    } catch (_: JSONException) {
        null
    }

    private fun send(input: InputStream, output: OutputStream, length: Long, before: Long) {
        val buffer = ByteArray(BUFFER)
        var left = length
        while (left > 0) {
            if (cancelled()) throw Failure(BackupStatus.STOPPED)
            val n = input.read(buffer, 0, minOf(left, buffer.size.toLong()).toInt())
            // Shorter than when we started: the item was deleted.
            if (n < 0) throw Failure(BackupStatus.UNAVAILABLE)
            output.write(buffer, 0, n)
            left -= n
            report(before + length - left)
        }
    }

    /** Returns the number of bytes copied. */
    private fun copy(input: InputStream, output: OutputStream, max: Long): Long {
        val buffer = ByteArray(BUFFER)
        var copied = 0L
        while (true) {
            if (cancelled()) throw Failure(BackupStatus.STOPPED)
            val n = input.read(buffer)
            if (n < 0) return copied
            copied += n
            if (copied > max) throw Failure(BackupStatus.FAILED)
            output.write(buffer, 0, n)
            report(copied)
        }
    }

    private fun report(ofThisFile: Long) =
        onProgress(minOf(done + ofThisFile, total), total)

    /** Runs [action] and turns whatever goes wrong into a status. */
    private fun status(action: () -> Unit): Int = try {
        action()
        BackupStatus.OK
    } catch (e: Failure) {
        if (cancelled()) BackupStatus.STOPPED else e.status
    } catch (_: IOException) {
        if (cancelled()) BackupStatus.STOPPED else BackupStatus.UNAVAILABLE
    } catch (_: JSONException) {
        BackupStatus.FAILED
    } catch (_: InterruptedException) {
        BackupStatus.STOPPED
    }

    private fun encode(text: String) = URLEncoder.encode(text, "UTF-8")

    private companion object {
        const val SMALL = 4L * 1024 * 1024
        const val BUFFER = 64 * 1024
        const val TIMEOUT_MS = 30_000
        const val RETRIES = 3

        /** "Resume Incomplete". */
        const val RESUME = 308
    }
}
