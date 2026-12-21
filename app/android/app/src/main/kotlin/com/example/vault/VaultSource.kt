package com.example.vault

import android.media.MediaDataSource
import java.io.IOException

/** A vault item as the byte source of a platform player. */
internal class VaultSource(private val id: String, private val size: Long) : MediaDataSource() {
    override fun getSize() = size

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (size == 0) return 0
        val n = VaultNative.readAt(id, position, buffer, offset, size)
        return when {
            n > 0 -> n
            n == 0 -> -1 // end of file
            else -> throw IOException()
        }
    }

    override fun close() = Unit
}
