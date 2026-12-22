package com.example.vault

import java.io.File
import java.util.concurrent.TimeUnit
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** [DriveRemote] against a small imitation of the Google Drive API. */
class DriveRemoteTest {
    @get:Rule val folder = TemporaryFolder()

    private val server = MockWebServer()
    private val drive = FakeDrive()
    private val tokens = FakeTokens()
    private val progress = mutableListOf<Pair<Long, Long>>()
    private lateinit var resume: File

    @Before fun start() {
        server.dispatcher = drive
        server.start()
        resume = File(folder.root, "resume")
    }

    @After fun stop() = server.shutdown()

    private fun remote(stop: () -> Boolean = { false }) = DriveRemote(
        tokens,
        resume,
        onProgress = { done, total -> progress += done to total },
        stop = stop,
        base = server.url("/").toString().trimEnd('/'),
        pieceSize = PIECE,
        retryDelayMs = 1,
    )

    private fun file(size: Int): File = folder.newFile().apply {
        writeBytes(ByteArray(size) { (it * 31 + it / 256).toByte() })
    }

    @Test fun `small and large files come back as they were`() {
        for (size in listOf(0, 1, 100_000, LARGE, LARGE + PIECE / 2)) {
            val file = file(size)
            val remote = remote()
            assertEquals(BackupStatus.OK, remote.upload("f$size", file.path))
            val stored = drive.files.values.single { it.name == "f$size" }
            assertArrayEquals(file.readBytes(), stored.data)
            assertEquals(listOf("appDataFolder"), stored.parents)

            val back = File(folder.root, "back$size")
            assertEquals(BackupStatus.OK, remote.download(stored.id, back.path, size.toLong()))
            assertArrayEquals(file.readBytes(), back.readBytes())
        }
        assertFalse(resume.exists())
    }

    @Test fun `lists every page of the hidden folder`() {
        repeat(5) { drive.add("name$it", ByteArray(it)) }
        val lines = remote().list().lines().filter { it.isNotEmpty() }
        assertEquals(List(5) { "id$it\tname$it\t$it" }, lines)
        assertTrue(drive.log.all { "spaces=appDataFolder" in it })
        assertTrue(drive.log.size > 1)
    }

    @Test fun `an interrupted upload continues where it stopped`() {
        val file = file(LARGE)
        drive.failPieceAt = 2L * PIECE
        drive.failures = 100
        assertEquals(BackupStatus.UNAVAILABLE, remote().upload("big", file.path))
        assertTrue(drive.files.isEmpty())

        drive.failures = 0
        drive.log.clear()
        assertEquals(BackupStatus.OK, remote().upload("big", file.path))
        assertArrayEquals(file.readBytes(), drive.files.values.single().data)
        assertTrue("not started again", drive.log.none { it.startsWith("POST") })
        assertEquals(1 + (LARGE - 2 * PIECE + PIECE - 1) / PIECE, drive.log.size)
        assertFalse(resume.exists())
    }

    @Test fun `an upload that Google forgot starts again`() {
        val file = file(LARGE)
        drive.failPieceAt = PIECE.toLong()
        drive.failures = 100
        remote().upload("big", file.path)
        drive.failures = 0
        drive.uploads.clear()
        assertEquals(BackupStatus.OK, remote().upload("big", file.path))
        assertArrayEquals(file.readBytes(), drive.files.values.single().data)
    }

    @Test fun `another file never continues it, and the token goes only to Google`() {
        drive.failPieceAt = PIECE.toLong()
        drive.failures = 100
        remote().upload("big", file(LARGE).path)
        drive.failures = 0
        val other = file(LARGE + 1)
        assertEquals(BackupStatus.OK, remote().upload("other", other.path))
        assertArrayEquals(other.readBytes(), drive.files.values.single().data)

        resume.writeText(
            JSONObject().put("name", "x").put("size", LARGE)
                .put("url", "https://evil.example/").toString(),
        )
        assertEquals(BackupStatus.OK, remote().upload("x", file(LARGE).path))
    }

    @Test fun `temporary failures are tried again`() {
        drive.add("a", ByteArray(3))
        drive.errors += listOf(503 to "backendError", 403 to "userRateLimitExceeded", 429 to "")
        assertTrue(remote().list().startsWith("id0"))
        repeat(20) { drive.errors += 500 to "" }
        assertEquals("!${BackupStatus.UNAVAILABLE}", remote().list())
        drive.errors.clear()
        server.shutdown()
        assertEquals("!${BackupStatus.UNAVAILABLE}", remote().list())
    }

    @Test fun `an expired token is renewed once`() {
        tokens.next = ArrayDeque(listOf("expired", "good"))
        assertEquals("", remote().list())
        assertEquals(listOf("expired"), tokens.refused)

        tokens.next = ArrayDeque(listOf("expired", "expired"))
        assertEquals("!${BackupStatus.SIGN_IN}", remote().list())
        tokens.next = ArrayDeque()
        assertEquals("!${BackupStatus.SIGN_IN}", remote().list())
    }

    @Test fun `failures the user can solve are told apart`() {
        val small = file(10).path
        drive.errors += 403 to "storageQuotaExceeded"
        assertEquals(BackupStatus.FULL, remote().upload("a", small))
        drive.errors += 403 to "insufficientPermissions"
        assertEquals(BackupStatus.SIGN_IN, remote().upload("a", small))
        drive.errors += 403 to "accessNotConfigured"
        assertEquals(BackupStatus.FAILED, remote().upload("a", small))
    }

    @Test fun `deletes, and a missing file is fine`() {
        val id = drive.add("a", ByteArray(1))
        assertEquals(BackupStatus.OK, remote().delete(id))
        assertTrue(drive.files.isEmpty())
        assertEquals(BackupStatus.OK, remote().delete(id))
    }

    @Test fun `a download that is too long or cut off fails`() {
        val id = drive.add("a", ByteArray(500_000))
        val target = File(folder.root, "target")
        assertEquals(BackupStatus.FAILED, remote().download(id, target.path, 499_999))
        drive.cutOff = true
        assertEquals(BackupStatus.UNAVAILABLE, remote().download(id, target.path, 500_000))
    }

    @Test fun `stops when told to`() {
        val file = file(LARGE)
        assertEquals(BackupStatus.STOPPED, remote { true }.upload("a", file.path))
        assertTrue(drive.log.isEmpty())

        // From another thread, in the middle of a request that hangs.
        drive.hang = true
        val remote = remote()
        val canceller = Thread {
            server.takeRequest(5, TimeUnit.SECONDS)
            Thread.sleep(100)
            remote.cancel()
        }.apply { start() }
        val before = System.nanoTime()
        assertEquals("!${BackupStatus.STOPPED}", remote.list())
        assertTrue(System.nanoTime() - before < 10_000_000_000)
        canceller.join()
    }

    @Test fun `reports bytes on top of the files before`() {
        val remote = remote()
        remote.progress(1000, 1000 + LARGE.toLong())
        remote.upload("a", file(LARGE).path)
        assertEquals(1000L + LARGE to 1000L + LARGE, progress.last())
        assertEquals(progress.map { it.first }.sorted(), progress.map { it.first })
    }

    @Test fun `does not tell Google the phone's model`() {
        remote().list()
        assertEquals("vault", server.takeRequest().getHeader("User-Agent"))
    }

    private class FakeTokens : DriveRemote.Tokens {
        var next: ArrayDeque<String>? = null
        val refused = mutableListOf<String>()

        override fun get() = next.let { if (it == null) "good" else it.removeFirstOrNull() }

        override fun invalidate(token: String) {
            refused += token
        }
    }

    private class Stored(
        val id: String,
        val name: String,
        val parents: List<String>,
        val data: ByteArray,
    )

    private class Upload(val metadata: JSONObject, val size: Long, val data: Buffer = Buffer())

    private inner class FakeDrive : Dispatcher() {
        val files = linkedMapOf<String, Stored>()
        val uploads = mutableMapOf<String, Upload>()
        val log = mutableListOf<String>()

        /** Codes and reasons for the next requests. */
        val errors = ArrayDeque<Pair<Int, String>>()

        /** Fail pieces from this position on, so often. */
        var failPieceAt = -1L
        var failures = 0
        var cutOff = false
        var hang = false
        private var ids = 0

        fun add(name: String, data: ByteArray, parents: List<String> = emptyList()): String {
            val id = "id${ids++}"
            files[id] = Stored(id, name, parents, data)
            return id
        }

        private fun add(metadata: JSONObject, data: ByteArray) = add(
            metadata.getString("name"),
            data,
            metadata.getJSONArray("parents").let { all -> List(all.length(), all::getString) },
        )

        override fun dispatch(request: RecordedRequest): MockResponse {
            val url = request.requestUrl!!
            log += "${request.method} ${request.path}"
            if (hang) return MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE)
            if (request.getHeader("Authorization") != "Bearer good") return error(401, "authError")
            errors.removeFirstOrNull()?.let { (code, reason) -> return error(code, reason) }
            val id = url.pathSegments.last()
            return when {
                request.method == "GET" && id == "files" -> list(url.queryParameter("pageToken"))
                request.method == "GET" -> files[id]?.let {
                    val body = Buffer().write(it.data)
                    MockResponse().setBody(body).apply {
                        if (cutOff) socketPolicy = SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY
                    }
                } ?: error(404, "notFound")
                request.method == "DELETE" ->
                    if (files.remove(id) == null) {
                        error(404, "notFound")
                    } else {
                        MockResponse().setResponseCode(204)
                    }
                url.queryParameter("uploadType") == "multipart" -> multipart(request)
                url.queryParameter("uploadType") == "resumable" -> {
                    val key = "u${uploads.size}"
                    uploads[key] = Upload(
                        JSONObject(request.body.readUtf8()),
                        request.getHeader("X-Upload-Content-Length")!!.toLong(),
                    )
                    MockResponse().setHeader("Location", server.url("/session?key=$key"))
                }
                request.method == "PUT" -> piece(request, url.queryParameter("key"))
                else -> error(400, "badRequest")
            }
        }

        private fun list(token: String?): MockResponse {
            val from = token?.toInt() ?: 0
            val page = files.values.drop(from).take(2)
            val reply = JSONObject().put(
                "files",
                JSONArray(
                    page.map {
                        JSONObject().put("id", it.id).put("name", it.name)
                            .put("size", "${it.data.size}")
                    },
                ),
            )
            if (from + 2 < files.size) reply.put("nextPageToken", "${from + 2}")
            return MockResponse().setBody(reply.toString())
        }

        private fun multipart(request: RecordedRequest): MockResponse {
            val boundary = request.getHeader("Content-Type")!!.substringAfter("boundary=")
            val body = request.body.readByteArray().toString(Charsets.ISO_8859_1)
            val parts = body.removeSuffix("\r\n--$boundary--\r\n").split("--$boundary\r\n")
            val (json, data) = parts.drop(1).map { it.substringAfter("\r\n\r\n") }
            add(JSONObject(json), data.toByteArray(Charsets.ISO_8859_1))
            return MockResponse().setBody("{}")
        }

        private fun piece(request: RecordedRequest, key: String?): MockResponse {
            val upload = uploads[key] ?: return error(404, "notFound")
            val range = request.getHeader("Content-Range")!!.removePrefix("bytes ")
            if (!range.startsWith("*")) {
                val start = range.substringBefore('-').toLong()
                assertEquals(upload.data.size, start)
                assertEquals("$start-${start + request.bodySize - 1}/${upload.size}", range)
                if (failures > 0 && start >= failPieceAt) {
                    failures--
                    return error(503, "backendError")
                }
                upload.data.writeAll(request.body)
            }
            if (upload.data.size == upload.size) {
                uploads.remove(key)
                add(upload.metadata, upload.data.readByteArray())
                return MockResponse().setBody("{}")
            }
            return MockResponse().setResponseCode(308).apply {
                if (upload.data.size > 0) setHeader("Range", "bytes=0-${upload.data.size - 1}")
            }
        }

        private fun error(code: Int, reason: String) = MockResponse().setResponseCode(code).setBody(
            """{"error":{"code":$code,"errors":[{"reason":"$reason"}]}}""",
        )
    }

    private companion object {
        const val PIECE = 1024 * 1024
        const val LARGE = 5 * 1024 * 1024 + 123
    }
}
