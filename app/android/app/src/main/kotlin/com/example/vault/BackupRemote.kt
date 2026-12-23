package com.example.vault

/**
 * Backup storage as Rust sees it (app/rust/src/android.rs). It handles only
 * encrypted files and random names. Functions return a status from
 * [BackupStatus].
 */
internal interface BackupRemote {
    /** A line of id, name and size, separated by tabs, for each file; or "!" and a status. */
    fun list(): String

    fun upload(name: String, path: String): Int

    /** Fails if the file is longer than [max] bytes. */
    fun download(id: String, path: String, max: Long): Int

    fun delete(id: String): Int

    /** Bytes done before the next file, and in total. */
    fun progress(done: Long, total: Long)

    fun cancelled(): Boolean
}

/** Must match android.rs. */
internal object BackupStatus {
    const val OK = 0

    /** No connection or a temporary failure: try again later. */
    const val UNAVAILABLE = 1
    const val STOPPED = 2
    const val SIGN_IN = 3
    const val FULL = 4
    const val FAILED = 5
    const val NOT_FOUND = 6
}
