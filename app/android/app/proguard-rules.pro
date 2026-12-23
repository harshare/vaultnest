# Release builds are shrunk by R8, which can't see calls from Rust
# (rust/src/android.rs). Flutter's Gradle plugin picks this file up.
# Without the first rule, PINs would silently stay without the phone's key.
-keep class com.example.vault.HardwareKey { *; }
-keep interface com.example.vault.BackupRemote { *; }
-keep class * implements com.example.vault.BackupRemote { *; }
