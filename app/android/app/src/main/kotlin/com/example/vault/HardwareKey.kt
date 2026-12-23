package com.example.vault

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.ProviderException
import javax.crypto.KeyGenerator
import javax.crypto.Mac

/**
 * The key that every guess at a PIN, pattern or passphrase needs (threat model
 * R3). It is an HMAC-SHA256 key in the Android Keystore, in StrongBox if there
 * is one, and can't leave the phone. So copied files can't be guessed at
 * elsewhere.
 *
 * It needs no biometric and no screen lock, since such keys are lost when the
 * user changes those, and with them the PIN. There is one for the whole app,
 * so it doesn't show how many vaults there are.
 *
 * Rust calls this (app/rust/src/android.rs), on its own threads. The status
 * codes must match. Nothing here is logged, and no exception gets out.
 */
internal class HardwareKey {
    /** Creates the key if there is none. */
    @Synchronized
    fun ensure(): Int = guarded {
        if (!keyStore().containsAlias(ALIAS)) create()
        OK
    }

    /** Replaces [data] with its HMAC. Never creates a key. */
    @Synchronized
    fun mac(data: ByteArray): Int = guarded {
        val store = keyStore()
        val key = store.getKey(ALIAS, null)
        if (key == null) {
            // Only gone if the Keystore says so too.
            return@guarded if (store.containsAlias(ALIAS)) UNAVAILABLE else LOST
        }
        val out = Mac.getInstance(ALGORITHM).run {
            init(key)
            doFinal(data)
        }
        try {
            if (out.size != data.size) return@guarded UNAVAILABLE
            out.copyInto(data)
            OK
        } finally {
            out.fill(0)
        }
    }

    private inline fun guarded(block: () -> Int): Int = try {
        block()
    } catch (e: KeyPermanentlyInvalidatedException) {
        LOST
    } catch (e: GeneralSecurityException) {
        UNAVAILABLE
    } catch (e: java.io.IOException) {
        UNAVAILABLE
    } catch (e: RuntimeException) {
        // The Keystore reports most of its failures as ProviderException or
        // IllegalStateException.
        UNAVAILABLE
    }

    private fun create() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                return generate { setIsStrongBoxBacked(true) }
            } catch (e: ProviderException) {
                // No StrongBox, or it can't do this.
            }
        }
        generate {}
    }

    private fun generate(more: KeyGenParameterSpec.Builder.() -> Unit) {
        val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
            .setKeySize(256)
            .setDigests(KeyProperties.DIGEST_SHA256)
            .apply(more)
            .build()
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, KEYSTORE).run {
            init(spec)
            generateKey()
        }
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

    private companion object {
        const val OK = 0
        const val LOST = 1
        const val UNAVAILABLE = 2

        const val KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "vaultnest.pin.v1"
        const val ALGORITHM = "HmacSHA256"
    }
}
