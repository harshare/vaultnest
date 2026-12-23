package com.example.vault

import java.io.InputStream
import java.io.OutputStream

/**
 * JNI entry points implemented in Rust (app/rust/src/android.rs). The
 * platform key and the bytes of imported, exported, played and captured media
 * go straight between Kotlin and Rust, never through Dart. The constants must
 * match android.rs.
 */
internal object VaultNative {
    const val OK = 0
    const val WRONG_KEY = 1
    const val LOCKED = 2
    const val ERROR = 3

    const val KIND_PHOTO = 0
    const val KIND_VIDEO = 1
    const val KIND_FILE = 2

    /** Whether a reply is an item id, not a status code. */
    fun isId(reply: String) = reply.length == 32

    init {
        // Same library the Dart side opens; the process gets one copy, so
        // both see the same vault store.
        System.loadLibrary("vault_bridge")
    }

    /** The key for vaults opened from now on. Call it before Dart starts. */
    @JvmStatic external fun setHardwareKey(key: HardwareKey)

    @JvmStatic external fun unlockWithPlatformKey(key: ByteArray): Int

    @JvmStatic external fun enrollPlatformKey(key: ByteArray): Int

    /**
     * What the functions that add something need, or a negated status code. It
     * is good until the vault locks, so that nothing ends in a vault opened
     * later. Ask for it as soon as the user does something, not when the slow
     * work is done.
     */
    @JvmStatic external fun session(): Long

    /**
     * Encrypts everything from [input] into the open vault. [kind] is 0
     * photo, 1 video, 2 file. [stripLocation] leaves out where a JPEG was
     * taken; anything but a JPEG then fails. Returns the new item's id (see
     * [isId]), or a status code as a decimal string.
     */
    @JvmStatic external fun importStream(
        session: Long,
        input: InputStream,
        name: String,
        kind: Int,
        createdAt: Long,
        albumId: String?,
        thumbnail: ByteArray?,
        stripLocation: Boolean,
    ): String

    /**
     * Decrypts an item to [output] and returns a status code. Unless it is
     * [OK], discard what was written.
     */
    @JvmStatic external fun exportStream(id: String, output: OutputStream): Int

    /**
     * Decrypts part of an item into [buffer]. Returns the number of bytes
     * copied, 0 at the end, or a negated status code.
     */
    @JvmStatic external fun readAt(
        id: String,
        position: Long,
        buffer: ByteArray,
        offset: Int,
        size: Int,
    ): Int

    /**
     * Starts a video in the open vault, encrypted while it is recorded. H.264
     * and AAC only. [location] is ISO 6709. Without [audioConfig] it has no
     * sound. Returns a status code.
     */
    @JvmStatic external fun startRecording(
        session: Long,
        name: String,
        createdAt: Long,
        albumId: String?,
        rotation: Int,
        location: String?,
        width: Int,
        height: Int,
        sps: ByteArray,
        pps: ByteArray,
        sampleRate: Int,
        channels: Int,
        audioConfig: ByteArray?,
    ): Int

    /** Adds the encoded frame in the first [size] bytes of [data]. Returns a status code. */
    @JvmStatic external fun recordSample(
        audio: Boolean,
        data: ByteArray,
        size: Int,
        timeUs: Long,
        keyframe: Boolean,
    ): Int

    /** Completes the video. Replies like [importStream]. */
    @JvmStatic external fun finishRecording(): String

    /** Drops an unfinished video, if there is one. Nothing of it is kept. */
    @JvmStatic external fun cancelRecording()

    /**
     * Adds a photo (JPEG or PNG) to the scan that is being made, which is
     * only in memory. Returns the new page's id, or a negated status code.
     */
    @JvmStatic external fun addScanPage(session: Long, photo: ByteArray): Int

    /**
     * Adds the picture of the next page of a PDF, before [importPdf]. Returns
     * a status code.
     */
    @JvmStatic external fun addPdfPage(session: Long, jpeg: ByteArray): Int

    /** Encrypts a PDF into the vault with those pictures. Replies like [importStream]. */
    @JvmStatic external fun importPdf(
        session: Long,
        input: InputStream,
        name: String,
        createdAt: Long,
    ): String

    /** Drops the pictures added so far. */
    @JvmStatic external fun clearPdf()

    /**
     * Finishes the copy of a document that Dart made, as a PDF or a JPEG, and
     * keeps it in memory for [readShared], also while the vault is locked.
     * Returns its size, or a negated status code.
     */
    @JvmStatic external fun shareCopy(copy: Int, token: Long, pdf: Boolean): Long

    /** Like [readAt], for the file that was shared with this [token]. */
    @JvmStatic external fun readShared(
        token: Long,
        position: Long,
        buffer: ByteArray,
        offset: Int,
        size: Int,
    ): Int

    /** Wipes that file. */
    @JvmStatic external fun withdrawCopy(token: Long)

    /** Gives an item a thumbnail. Returns a status code. */
    @JvmStatic external fun setThumbnail(id: String, jpeg: ByteArray): Int

    /** An item's size in bytes, or a negated status code. */
    @JvmStatic external fun itemSize(id: String): Long

    // Backups. They need no Dart and no open vault, except downloadBackup.

    const val BACKUP_WIFI = 1
    const val BACKUP_NETWORK = 2
    const val BACKUP_PENDING = 4

    /**
     * What the vaults under [root] need to be backed up: 0 if none has backup
     * on, [BACKUP_WIFI], or [BACKUP_NETWORK]; plus [BACKUP_PENDING] if
     * something is waiting to be uploaded.
     */
    @JvmStatic external fun backupNeeds(root: String): Int

    /** Uploads what is new. Returns a [BackupStatus]. */
    @JvmStatic external fun runBackup(root: String, metered: Boolean, remote: BackupRemote): Int

    /** First step of a restore. Returns a [BackupStatus]. */
    @JvmStatic external fun fetchBackups(root: String, remote: BackupRemote): Int

    /**
     * Downloads and verifies the backup that Dart opened. Returns the number
     * of damaged items, or a negated [BackupStatus].
     */
    @JvmStatic external fun downloadBackup(remote: BackupRemote): Int

    /**
     * Where Rust last panicked, for [Crashes]: a hash of the source file's
     * path in the upper 32 bits, the line in the lower. 0 if it hasn't since
     * the last call.
     */
    @JvmStatic external fun takePanic(): Long
}
