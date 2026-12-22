package com.example.vault

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONException
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.ProviderException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Where the key for [ExpiryFile] is. Tests have their own. */
internal interface ExpiryKey {
    /** Null if there is none. */
    @Throws(GeneralSecurityException::class, IOException::class)
    fun get(): SecretKey?

    @Throws(GeneralSecurityException::class, IOException::class)
    fun create(): SecretKey

    fun delete()
}

/**
 * Keeps the [ExpiryPlan] encrypted with AES-256-GCM. The key is in the Android
 * Keystore and never leaves it, so a copy of the file is of no use elsewhere.
 *
 * Reminders come while the vault is locked, so the vault's own key can't
 * protect this. Anyone who can run code as this app on this phone can read it
 * (docs/threat-model.md).
 *
 * File: version (1) | iv length (1) | iv | ciphertext and tag. The plaintext
 * is JSON, padded with spaces so that the size says little about how many
 * documents there are.
 */
internal class ExpiryFile(private val file: File, private val key: ExpiryKey) {
    /** Whether anything is stored, readable or not. */
    fun exists(): Boolean = file.exists()

    /** Null if there is none, or it can't be read. */
    fun read(): ExpiryPlan? = try {
        val bytes = file.readBytes()
        val key = key.get()
        if (key == null || bytes.size < 2 || bytes[0] != VERSION) {
            null
        } else {
            val body = 2 + (bytes[1].toInt() and 0xff)
            if (bytes.size < body + TAG_BITS / 8) {
                null
            } else {
                val cipher = Cipher.getInstance(TRANSFORMATION)
                val iv = bytes.copyOfRange(2, body)
                cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_BITS, iv))
                cipher.updateAAD(AAD)
                val plain = cipher.doFinal(bytes, body, bytes.size - body)
                ExpiryPlan.fromJson(String(plain, Charsets.UTF_8)).also { plain.fill(0) }
            }
        }
    } catch (_: IOException) {
        null
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: ProviderException) {
        // Unchecked: the Keystore itself failed.
        null
    } catch (_: JSONException) {
        null
    }

    @Throws(GeneralSecurityException::class, IOException::class)
    fun write(plan: ExpiryPlan) {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key.get() ?: key.create())
        cipher.updateAAD(AAD)
        val json = plan.toJson().toByteArray(Charsets.UTF_8)
        val plain = json.copyOf((json.size / BLOCK + 1) * BLOCK)
        plain.fill(' '.code.toByte(), json.size, plain.size)
        val sealed = cipher.doFinal(plain)
        json.fill(0)
        plain.fill(0)
        val temporary = File(file.parentFile, "${file.name}.tmp")
        temporary.outputStream().use { out ->
            out.write(VERSION.toInt())
            out.write(cipher.iv.size)
            out.write(cipher.iv)
            out.write(sealed)
            out.fd.sync()
        }
        if (!temporary.renameTo(file)) {
            temporary.delete()
            throw IOException("rename failed")
        }
    }

    /** Without its key, whatever is left of it can't be read. */
    fun delete() {
        file.delete()
        key.delete()
    }

    companion object {
        private const val VERSION: Byte = 1
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val TAG_BITS = 128
        private const val BLOCK = 4096
        private val AAD = "vaultnest/v1/expiry".toByteArray()

        /** Not in Android's or our own backup: the key can't leave the phone. */
        fun of(context: Context) =
            ExpiryFile(File(context.noBackupFilesDir, "expiry.v1"), KeystoreExpiryKey)
    }
}

/** No user authentication: it is needed while nobody is there. */
private object KeystoreExpiryKey : ExpiryKey {
    private const val KEYSTORE = "AndroidKeyStore"
    private const val ALIAS = "vaultnest.expiry.v1"

    override fun get() = keyStore().getKey(ALIAS, null) as SecretKey?

    override fun create(): SecretKey =
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE).apply {
            init(
                KeyGenParameterSpec.Builder(
                    ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setKeySize(256)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build(),
            )
        }.generateKey()

    override fun delete() {
        try {
            keyStore().deleteEntry(ALIAS)
        } catch (_: GeneralSecurityException) {
            // Nothing to delete.
        } catch (_: IOException) {
            // The same.
        }
    }

    private fun keyStore() = KeyStore.getInstance(KEYSTORE).apply { load(null) }
}
