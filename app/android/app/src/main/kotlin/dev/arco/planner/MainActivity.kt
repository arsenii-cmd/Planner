package dev.arco.planner

import android.content.ContentValues
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.arco.planner/files")
            .setMethodCallHandler { call, result ->
                if (call.method == "isInstalled") {
                    val pkg = call.argument<String>("package") ?: ""
                    result.success(try {
                        packageManager.getPackageInfo(pkg, 0); true
                    } catch (e: Exception) { false })
                    return@setMethodCallHandler
                }
                if (call.method == "shareToPackage") {
                    try {
                        shareToPackage(
                            call.argument<String>("path")!!,
                            call.argument<String>("name") ?: "file",
                            call.argument<String>("mime") ?: "application/octet-stream",
                            call.argument<String>("package")!!,
                        )
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("share", e.message, null)
                    }
                    return@setMethodCallHandler
                }
                if (call.method != "saveToDownloads") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                val name = call.argument<String>("name")
                val mime = call.argument<String>("mime") ?: "application/octet-stream"
                if (path == null || name == null) {
                    result.error("args", "path/name required", null)
                    return@setMethodCallHandler
                }
                // Copy off the main thread: files can be large.
                Thread {
                    val main = Handler(Looper.getMainLooper())
                    try {
                        val out = saveToDownloads(File(path), name, mime)
                        main.post { result.success(out) }
                    } catch (e: Exception) {
                        main.post { result.error("save", e.message, null) }
                    }
                }.start()
            }
    }

    /** Sends one file straight to [pkg] (ACTION_SEND) through a FileProvider content URI. */
    private fun shareToPackage(path: String, name: String, mime: String, pkg: String) {
        // Copy under the wanted display name so the receiver shows it.
        val dir = File(cacheDir, "scanshare").also { it.mkdirs() }
        dir.listFiles()?.forEach { it.delete() }
        val copy = File(dir, name.replace(Regex("[\\\\/:*?\"<>|]"), "_"))
        File(path).copyTo(copy, overwrite = true)
        val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.scanshare", copy)
        val intent = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
            type = mime
            putExtra(android.content.Intent.EXTRA_STREAM, uri)
            setPackage(pkg)
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
            clipData = android.content.ClipData.newRawUri(name, uri)
        }
        startActivity(intent)
    }

    /** API 29+: MediaStore.Downloads (no storage permission). Older: app-specific external dir. */
    private fun saveToDownloads(src: File, name: String, mime: String): Map<String, String> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, mime)
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val resolver = contentResolver
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert failed")
            try {
                resolver.openOutputStream(uri)!!.use { o -> FileInputStream(src).use { it.copyTo(o) } }
                val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                resolver.update(uri, done, null, null)
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
            return mapOf("where" to "downloads")
        }
        val dir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
        dir.mkdirs()
        var dst = File(dir, name)
        var n = 2
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        while (dst.exists()) dst = File(dir, "$stem ($n)$ext").also { n++ }
        src.copyTo(dst)
        return mapOf("where" to "app", "path" to dst.absolutePath)
    }
}
