package io.github.lsiudut.qvrplay

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.media.MediaCodec
import android.media.MediaMuxer
import android.os.PersistableBundle
import android.provider.MediaStore
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.FileProvider
import java.io.File
import java.nio.ByteBuffer
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

data class Account(val host: String, val user: String, val encrypted: String = "", val allow: Boolean = false)

class Accounts(context: Context) {
    private val prefs = context.getSharedPreferences("accounts", Context.MODE_PRIVATE)
    private val alias = "qvrplay.logins.v1"

    fun list(): List<Account> {
        val array = JSONArray(prefs.getString("recent", "[]"))
        return List(array.length()) {
            val row = array.getJSONObject(it)
            Account(row.getString("host"), row.getString("user"), row.optString("secret"), row.optBoolean("allow", false))
        }
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return store.getKey(alias, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            generateKey()
        }
    }

    private fun binding(a: Account) = JSONArray(listOf(a.host, a.user)).toString().toByteArray()

    fun password(a: Account): String {
        if (a.encrypted.isEmpty()) return ""
        val data = Base64.decode(a.encrypted, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, 12))
        cipher.updateAAD(binding(a))
        return String(cipher.doFinal(data, 12, data.size - 12), Charsets.UTF_8)
    }

    fun save(a: Account, password: String?) {
        val secret = if (password == null) "" else {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key())
            cipher.updateAAD(binding(a))
            Base64.encodeToString(cipher.iv + cipher.doFinal(password.toByteArray()), Base64.NO_WRAP)
        }
        write(listOf(a.copy(encrypted = secret)) + list().filterNot { it.host.equals(a.host, true) }.take(7))
    }

    fun forget(a: Account) = write(list() - a)

    private fun write(rows: List<Account>) {
        val array = JSONArray()
        for (a in rows) array.put(JSONObject().put("host", a.host).put("user", a.user).put("secret", a.encrypted).put("allow", a.allow))
        prefs.edit().putString("recent", array.toString()).apply()
    }
}

internal suspend fun copyFrame(context: Context, bitmap: Bitmap) = withContext(Dispatchers.IO) {
    val dir = File(context.cacheDir, "clipboard")
    check(dir.mkdirs() || dir.isDirectory)
    val previous = dir.listFiles()
    // Never reuse a URI. A previous recipient must not see the next frame.
    val file = File.createTempFile("frame-", ".png", dir)
    try {
        file.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        val uri = FileProvider.getUriForFile(context, context.packageName + ".frames", file)
        val clip = ClipData.newUri(context.contentResolver, "QVR Play", uri)
        clip.description.extras = PersistableBundle().apply {
            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
    } catch (e: Exception) {
        file.delete()
        throw e
    }
    previous?.forEach { it.delete() }
}

// Pending entries never appear in the gallery if encoding or cancellation fails.
fun saveMedia(context: Context, bitmap: Bitmap? = null, clip: JSONObject? = null,
              active: () -> Boolean = { true }) {
    val resolver = context.contentResolver
    val images = bitmap != null
    val collection = if (images) MediaStore.Images.Media.EXTERNAL_CONTENT_URI else MediaStore.Video.Media.EXTERNAL_CONTENT_URI
    val values = ContentValues().apply {
        put(MediaStore.MediaColumns.DISPLAY_NAME, "QVR-" + System.currentTimeMillis() + if (images) ".png" else ".mp4")
        put("mime_type", if (images) "image/png" else "video/mp4")
        put("relative_path", if (images) "Pictures/QVR Play" else "Movies/QVR Play")
        put("is_pending", 1)
    }
    val uri = checkNotNull(resolver.insert(collection, values))
    try {
        if (bitmap != null) {
            checkNotNull(resolver.openOutputStream(uri)).use {
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
            }
        } else {
            checkNotNull(resolver.openFileDescriptor(uri, "rw")).use { file ->
                val mux = MediaMuxer(file.fileDescriptor, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                val format = StreamFormat()
                var track = -1
                var first = 0L
                val end = clip!!.getLong("end")
                try {
                    request(clip) { bytes, stamp, hevc ->
                        if (!active() || stamp > end) return@request false
                        val media = format.inspect(Packet(bytes, stamp, hevc))
                        if (track < 0) {
                            if (media == null) return@request true
                            first = stamp
                            track = mux.addTrack(media.mediaFormat())
                            mux.start()
                        }
                        val flags = if (format.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                        val info = MediaCodec.BufferInfo().apply { set(0, bytes.size, (stamp - first) * 1000, flags) }
                        mux.writeSampleData(track, ByteBuffer.wrap(bytes), info)
                        true
                    }
                    check(track >= 0 && active()) { "No recorded keyframe" }
                    mux.stop()
                } finally { mux.release() }
            }
        }
        check(active())
        check(resolver.update(uri, ContentValues().apply { put("is_pending", 0) }, null, null) > 0)
    } catch (e: Throwable) {
        resolver.delete(uri, null, null)
        throw e
    }
}
