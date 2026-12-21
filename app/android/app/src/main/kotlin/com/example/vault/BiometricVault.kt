package com.example.vault

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import java.io.File
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Opt-in biometric unlock (threat model R4).
 *
 * A random 32-byte platform key is wrapped with an AES-256-GCM key that lives
 * in the Android Keystore (StrongBox when available). The Keystore key:
 * - is usable only right after a strong biometric (BIOMETRIC_STRONG, no
 *   validity window), with the device unlocked;
 * - is permanently invalidated when a new biometric is enrolled.
 *
 * The wrapped key is stored in noBackupFilesDir: it is useless on another
 * device, so it must not be backed up. The unwrapped key goes straight to
 * Rust through [VaultNative] and is wiped here right after.
 *
 * Biometrics are never the only factor: enabling needs a vault already
 * unlocked with its secret, and the passphrase always works.
 *
 * Results are plain status strings; nothing secret or identifying is
 * returned or logged.
 */
class BiometricVault(private val activity: FragmentActivity) {
    private val blobFile = File(activity.noBackupFilesDir, BLOB_FILE)

    /**
     * "available", "none-enrolled" or "unavailable". Needs Android 11 (API
     * 30) for per-use strong-biometric keys; older devices use the
     * passphrase only.
     */
    fun availability(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return "unavailable"
        return when (BiometricManager.from(activity).canAuthenticate(BIOMETRIC_STRONG)) {
            BiometricManager.BIOMETRIC_SUCCESS -> "available"
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "none-enrolled"
            else -> "unavailable"
        }
    }

    fun isEnabled(): Boolean = blobFile.exists() && keyStore().containsAlias(KEY_ALIAS)

    /**
     * Enrols biometric unlock for the unlocked vault. Result: "ok",
     * "cancelled", "lockout", "locked", "unavailable" or "failed".
     */
    fun enable(title: String, cancel: String, done: (String) -> Unit) {
        if (availability() != "available") return done("unavailable")
        val cipher = try {
            deleteKey()
            Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, createKey()) }
        } catch (e: GeneralSecurityException) {
            deleteKey()
            return done("failed")
        }
        prompt(title, cancel, cipher, done) { authed ->
            val platformKey = ByteArray(KEY_LEN).also { SecureRandom().nextBytes(it) }
            try {
                val wrapped = authed.doFinal(platformKey)
                when (VaultNative.enrollPlatformKey(platformKey)) {
                    VaultNative.OK -> try {
                        writeBlob(authed.iv, wrapped)
                        "ok"
                    } catch (e: java.io.IOException) {
                        deleteKey()
                        "failed"
                    }
                    VaultNative.LOCKED -> {
                        deleteKey()
                        "locked"
                    }
                    else -> {
                        deleteKey()
                        "failed"
                    }
                }
            } finally {
                platformKey.fill(0)
            }
        }
    }

    /**
     * Unlocks the vault that holds the matching platform slot. Result: "ok",
     * "cancelled", "lockout", "invalidated" (new biometric enrolled:
     * biometric unlock was turned off), "not-enabled", "failed".
     */
    fun unlock(title: String, cancel: String, done: (String) -> Unit) {
        if (!isEnabled()) return done("not-enabled")
        val blob = readBlob() ?: run {
            disable()
            return done("not-enabled")
        }
        val cipher = try {
            val key = keyStore().getKey(KEY_ALIAS, null) as SecretKey
            Cipher.getInstance(TRANSFORMATION).apply {
                init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_BITS, blob.first))
            }
        } catch (e: KeyPermanentlyInvalidatedException) {
            disable()
            return done("invalidated")
        } catch (e: GeneralSecurityException) {
            return done("failed")
        }
        prompt(title, cancel, cipher, done) { authed ->
            val platformKey = authed.doFinal(blob.second)
            try {
                if (VaultNative.unlockWithPlatformKey(platformKey) == VaultNative.OK) "ok" else "failed"
            } finally {
                platformKey.fill(0)
            }
        }
    }

    /** Forgets the wrapped key and deletes the Keystore key. */
    fun disable() {
        deleteKey()
    }

    private fun prompt(
        title: String,
        cancel: String,
        cipher: Cipher,
        done: (String) -> Unit,
        onAuthed: (Cipher) -> String,
    ) {
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                val authed = result.cryptoObject?.cipher ?: return done("failed")
                val status = try {
                    onAuthed(authed)
                } catch (e: GeneralSecurityException) {
                    "failed"
                }
                done(status)
            }

            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                done(
                    when (errorCode) {
                        BiometricPrompt.ERROR_USER_CANCELED,
                        BiometricPrompt.ERROR_NEGATIVE_BUTTON,
                        BiometricPrompt.ERROR_CANCELED -> "cancelled"
                        BiometricPrompt.ERROR_LOCKOUT,
                        BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> "lockout"
                        else -> "failed"
                    },
                )
            }
            // onAuthenticationFailed (one bad finger) is not final; the
            // prompt stays up, so there is nothing to report yet.
        }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setNegativeButtonText(cancel)
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setConfirmationRequired(false)
            .build()
        BiometricPrompt(activity, ContextCompat.getMainExecutor(activity), callback)
            .authenticate(info, BiometricPrompt.CryptoObject(cipher))
    }

    private fun createKey(): SecretKey {
        fun spec(strongBox: Boolean) = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setKeySize(256)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setUserAuthenticationRequired(true)
            // Timeout 0: every use needs its own biometric prompt.
            .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
            .setInvalidatedByBiometricEnrollment(true)
            .setUnlockedDeviceRequired(true)
            .setIsStrongBoxBacked(strongBox)
            .build()

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
        return try {
            generator.init(spec(strongBox = true))
            generator.generateKey()
        } catch (e: StrongBoxUnavailableException) {
            generator.init(spec(strongBox = false))
            generator.generateKey()
        }
    }

    private fun deleteKey() {
        try {
            keyStore().deleteEntry(KEY_ALIAS)
        } catch (e: GeneralSecurityException) {
            // Nothing to delete.
        }
        blobFile.delete()
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

    // Blob: version (1) | iv length (1) | iv | GCM ciphertext+tag.
    private fun writeBlob(iv: ByteArray, wrapped: ByteArray) {
        val tmp = File(blobFile.parentFile, "$BLOB_FILE.tmp")
        tmp.outputStream().use { out ->
            out.write(BLOB_VERSION)
            out.write(iv.size)
            out.write(iv)
            out.write(wrapped)
            out.fd.sync()
        }
        if (!tmp.renameTo(blobFile)) {
            tmp.delete()
            throw java.io.IOException("rename failed")
        }
    }

    private fun readBlob(): Pair<ByteArray, ByteArray>? {
        val bytes = try {
            blobFile.readBytes()
        } catch (e: java.io.IOException) {
            return null
        }
        if (bytes.size < 2 || bytes[0].toInt() != BLOB_VERSION) return null
        val ivLen = bytes[1].toInt() and 0xff
        if (bytes.size < 2 + ivLen + TAG_BITS / 8 + KEY_LEN) return null
        return bytes.copyOfRange(2, 2 + ivLen) to bytes.copyOfRange(2 + ivLen, bytes.size)
    }

    private companion object {
        const val KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "vaultnest.platform.v1"
        const val BLOB_FILE = "platform_key.v1"
        const val BLOB_VERSION = 1
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val TAG_BITS = 128
        const val KEY_LEN = 32
    }
}
