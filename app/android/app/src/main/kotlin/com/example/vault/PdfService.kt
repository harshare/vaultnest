package com.example.vault

import android.app.Service
import android.content.Intent
import android.graphics.pdf.PdfRenderer
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.Process
import java.io.DataOutputStream

/**
 * Draws the pages of one PDF, for [VaultPdf].
 *
 * A PDF can come from anyone, and what draws it is a large piece of C++ in
 * Android. So this runs in a process of its own (`isolatedProcess` in the
 * manifest): it has no permissions, no network, and no access to the app's
 * files or memory. A PDF that takes it over gets that PDF, not the vault. The
 * process ends when the PDF is closed, and what it had in memory with it.
 */
class PdfService : Service() {
    private var pdf: PdfRenderer? = null

    private val binder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            when (code) {
                OPEN -> reply?.writeInt(open(ParcelFileDescriptor.CREATOR.createFromParcel(data)))
                DRAW -> {
                    val page = data.readInt()
                    val side = data.readInt()
                    draw(page, side, ParcelFileDescriptor.CREATOR.createFromParcel(data))
                }
                else -> return super.onTransact(code, data, reply, flags)
            }
            return true
        }
    }

    override fun onBind(intent: Intent): IBinder = binder

    override fun onUnbind(intent: Intent): Boolean {
        // Also ends a page that takes forever.
        Process.killProcess(Process.myPid())
        return false
    }

    /** Returns the number of pages, or one of the codes below. */
    @Synchronized
    private fun open(file: ParcelFileDescriptor): Int = try {
        pdf = PdfRenderer(file)
        pdf?.pageCount ?: UNREADABLE
    } catch (e: SecurityException) {
        file.close()
        NEEDS_PASSWORD
    } catch (e: Exception) {
        file.close()
        UNREADABLE
    }

    /** Writes the length of a JPEG and the JPEG, or nothing if it can't. */
    @Synchronized
    private fun draw(page: Int, side: Int, output: ParcelFileDescriptor) {
        try {
            ParcelFileDescriptor.AutoCloseOutputStream(output).use { stream ->
                val picture = pdf?.openPage(page)
                    ?.use { Previews.ofPdfPage(it, side.coerceIn(1, MAX_SIDE)) } ?: return
                val out = DataOutputStream(stream)
                out.writeInt(picture.size)
                out.write(picture)
                out.flush()
            }
        } catch (e: Exception) {
            // No such page, or nobody waits for it any more.
        } catch (e: OutOfMemoryError) {
            // The other pages may still work.
        }
    }

    companion object {
        /** Takes a file, returns an Int. */
        const val OPEN = IBinder.FIRST_CALL_TRANSACTION

        /** Takes a page, its longest side in pixels, and a pipe for the JPEG. One-way. */
        const val DRAW = IBinder.FIRST_CALL_TRANSACTION + 1

        const val UNREADABLE = 0
        const val NEEDS_PASSWORD = -1

        const val MAX_SIDE = 4096
    }
}
