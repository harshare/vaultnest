package com.example.vault

/**
 * JNI entry points implemented in Rust (app/rust/src/android.rs). The
 * platform key goes from the Keystore straight to Rust and never through
 * Dart. Status codes must match android.rs.
 */
internal object VaultNative {
    const val OK = 0
    const val WRONG_KEY = 1
    const val LOCKED = 2
    const val ERROR = 3

    init {
        // Same library the Dart side opens; the process gets one copy, so
        // both see the same vault store.
        System.loadLibrary("vault_bridge")
    }

    @JvmStatic external fun unlockWithPlatformKey(key: ByteArray): Int

    @JvmStatic external fun enrollPlatformKey(key: ByteArray): Int
}
