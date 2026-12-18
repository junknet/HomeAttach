package com.homeattach.app.data

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

/** Connection settings needed to reach the home PC over SSH. */
data class HostConfig(
    val host: String,
    val port: Int,
    val username: String,
    val privateKeyPem: String,
) {
    val isValid: Boolean
        get() = host.isNotBlank() && username.isNotBlank() && privateKeyPem.isNotBlank() && port in 1..65535
}

/**
 * Persists [HostConfig] in EncryptedSharedPreferences (AES256-GCM/SIV backed by an
 * Android Keystore master key) so the private key material never touches plaintext storage.
 */
class SettingsStore(context: Context) {

    private val prefs: SharedPreferences by lazy {
        val masterKey = MasterKey.Builder(context)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()
        EncryptedSharedPreferences.create(
            context,
            "homeattach_secure_prefs",
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
    }

    fun load(): HostConfig {
        val config = HostConfig(
            host = prefs.getString(KEY_HOST, "") ?: "",
            port = prefs.getInt(KEY_PORT, 22),
            username = prefs.getString(KEY_USERNAME, "") ?: "",
            privateKeyPem = prefs.getString(KEY_KEY_PEM, "") ?: "",
        )
        if (com.homeattach.app.BuildConfig.DEBUG && !config.isValid) {
            val debugConfig = HostConfig(
                host = com.homeattach.app.BuildConfig.HOMEATTACH_DEBUG_HOST,
                port = com.homeattach.app.BuildConfig.HOMEATTACH_DEBUG_PORT,
                username = com.homeattach.app.BuildConfig.HOMEATTACH_DEBUG_USERNAME,
                privateKeyPem = com.homeattach.app.BuildConfig.HOMEATTACH_DEBUG_PRIVATE_KEY,
            )
            if (debugConfig.isValid) {
                save(debugConfig)
                return debugConfig
            }
        }
        return config
    }

    fun save(config: HostConfig) {
        prefs.edit()
            .putString(KEY_HOST, config.host)
            .putInt(KEY_PORT, config.port)
            .putString(KEY_USERNAME, config.username)
            .putString(KEY_KEY_PEM, config.privateKeyPem)
            .apply()
    }

    fun isConfigured(): Boolean = load().isValid

    fun loadTerminalFontPx(default: Int): Int = prefs.getInt(KEY_FONT_PX, default)

    fun saveTerminalFontPx(px: Int) {
        prefs.edit().putInt(KEY_FONT_PX, px).apply()
    }

    /** When the app last asked whether a newer version exists; 0 if it never has. */
    fun loadLastUpdateCheck(): Long = prefs.getLong(KEY_LAST_UPDATE_CHECK, 0L)

    fun saveLastUpdateCheck(atMillis: Long) {
        prefs.edit().putLong(KEY_LAST_UPDATE_CHECK, atMillis).apply()
    }

    fun loadMaxImeHeight(default: Int): Int = prefs.getInt(KEY_MAX_IME_HEIGHT, default)

    fun saveMaxImeHeight(height: Int) {
        prefs.edit().putInt(KEY_MAX_IME_HEIGHT, height).apply()
    }

    fun loadResizeRemotePty(default: Boolean = true): Boolean =
        prefs.getBoolean(KEY_RESIZE_REMOTE_PTY, default)

    fun saveResizeRemotePty(value: Boolean) {
        prefs.edit().putBoolean(KEY_RESIZE_REMOTE_PTY, value).apply()
    }

    companion object {
        private const val KEY_HOST = "host"
        private const val KEY_PORT = "port"
        private const val KEY_USERNAME = "username"
        private const val KEY_KEY_PEM = "key_pem"
        private const val KEY_FONT_PX = "terminal_font_px"
        private const val KEY_MAX_IME_HEIGHT = "max_ime_height"
        private const val KEY_LAST_UPDATE_CHECK = "last_update_check"
        private const val KEY_RESIZE_REMOTE_PTY = "resize_remote_pty"
    }
}
