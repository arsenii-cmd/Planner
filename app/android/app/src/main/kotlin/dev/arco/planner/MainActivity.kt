package dev.arco.planner

import android.content.ContentValues
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.arco.planner/scanner")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "displayRotation" -> {
                        @Suppress("DEPRECATION")
                        val rotation = windowManager.defaultDisplay.rotation
                        result.success(rotation)
                    }
                    "sensorAspect" -> {
                        val id = call.argument<String>("cameraId")
                        val aspect = runCatching {
                            val manager = getSystemService(CameraManager::class.java)
                            val size = manager?.getCameraCharacteristics(requireNotNull(id))
                                ?.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
                            size?.let { it.width().toDouble() / it.height() }
                        }.getOrNull()
                        result.success(aspect)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.arco.planner/files")
            .setMethodCallHandler { call, result ->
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
