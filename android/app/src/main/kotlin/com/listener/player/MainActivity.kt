package com.listener.player

import android.content.ContentValues
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

/**
 * 把下载好的音频存进公共 Music 目录。
 *
 * Android 10 起分区存储禁止应用直接往 /storage/emulated/0/Music 写文件，
 * 必须先经 MediaStore 申请一条记录再写入，否则一律 Permission denied。
 * 走 MediaStore 还有个好处：系统音乐播放器与文件管理器能立刻看到。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "listener/media"

    companion object {
        private const val TAG = "ListenerMedia"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "saveAudio" -> saveAudio(
                        call.argument<String>("path"),
                        call.argument<String>("name"),
                        call.argument<Number>("durationMs")?.toLong(),
                        result,
                    )
                    "scanFile" -> scanFile(call.argument<String>("path"), result)
                    "probeDuration" -> probeDuration(
                        call.argument<String>("path"),
                        result,
                    )
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * 让系统媒体库重新扫一个文件。
     *
     * 应用直接 rename 音频文件时，MediaStore 里的旧记录不会自动更新：
     * 系统音乐、相册之类会继续显示一个指向已不存在路径的条目。扫一遍新路径
     * 就能补上新记录，旧的会在系统空闲维护时清掉。
     */
    private fun scanFile(path: String?, result: MethodChannel.Result) {
        if (path.isNullOrEmpty()) {
            result.error("bad_args", "path 不能为空", null)
            return
        }
        try {
            MediaScannerConnection.scanFile(
                applicationContext,
                arrayOf(path),
                null,
            ) { _, _ -> result.success(true) }
        } catch (e: Exception) {
            result.error("scan_failed", e.message ?: "刷新媒体库失败", null)
        }
    }

    /**
     * 用系统解码器读时长。
     *
     * B 站下载的分片 MP4 把时长写在 `sidx` / 片段头里，Dart 侧的
     * audio_metadata_reader 只认 `mvhd`，读到的是 0；MediaMetadataRetriever
     * 会顺着片段算出来，这是补上列表时长的唯一现成手段。
     * 读不到就回 0，让 Dart 侧保持原值，不抛错。
     */
    private fun probeDuration(path: String?, result: MethodChannel.Result) {
        if (path.isNullOrEmpty()) {
            result.success(0L)
            return
        }
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            val ms = retriever
                .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L
            result.success(ms)
        } catch (e: Exception) {
            result.success(0L)
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
                // release 失败无所谓。
            }
        }
    }

    private fun saveAudio(
        srcPath: String?,
        name: String?,
        durationMs: Long?,
        result: MethodChannel.Result,
    ) {
        if (srcPath.isNullOrEmpty() || name.isNullOrEmpty()) {
            result.error("bad_args", "path 与 name 不能为空", null)
            return
        }
        val src = File(srcPath)
        if (!src.exists() || src.length() == 0L) {
            result.error("missing_source", "临时文件不存在或为空", null)
            return
        }
        // 首选 MediaStore：写入即登记，系统音乐与文件管理器能立刻看到。
        val mediaStorePath: String? = try {
            insertViaMediaStore(src, name, durationMs)
        } catch (e: Exception) {
            // 个别 ROM（实测 ColorOS）对 FUSE 上的大文件 openOutputStream 会抛
            // "Read-only file system" / "write failed"。这时绝不能把整次保存判失败：
            // Dart 会据此降级到应用私有目录，用户就再也找不到刚下载的歌了。
            Log.w(TAG, "MediaStore 写入失败，改用直写公共目录", e)
            null
        }
        if (mediaStorePath != null) {
            result.success(mediaStorePath)
            return
        }

        // 二级兜底：已拿到「所有文件访问权限」时，直接用 File 写公共目录。
        try {
            val path = writeDirectly(src, name)
            Log.i(TAG, "已直写公共目录：$path")
            result.success(path)
        } catch (e: Exception) {
            Log.e(TAG, "直写公共目录也失败", e)
            result.error("save_failed", e.message ?: "保存失败", null)
        }
    }

    private fun insertViaMediaStore(src: File, name: String, durationMs: Long?): String {
        val collection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        } else {
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }
        val values = ContentValues().apply {
            put(MediaStore.Audio.Media.DISPLAY_NAME, name)
            put(MediaStore.Audio.Media.MIME_TYPE, "audio/mp4")
            put(MediaStore.Audio.Media.TITLE, name.substringBeforeLast('.'))
            // B 站 DASH 是分片 MP4，头部时长是 0，系统自己也解析不出来；
            // 下载时我们是知道总时长的，直接写进这一列。
            if (durationMs != null && durationMs > 0) {
                put(MediaStore.Audio.Media.DURATION, durationMs)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(
                    MediaStore.Audio.Media.RELATIVE_PATH,
                    Environment.DIRECTORY_MUSIC + "/Listener",
                )
                put(MediaStore.Audio.Media.IS_PENDING, 1)
            }
        }
        val uri: Uri = contentResolver.insert(collection, values)
            ?: throw IOException("MediaStore 插入失败")
        try {
            contentResolver.openOutputStream(uri)?.use { out ->
                src.inputStream().use { input -> input.copyTo(out) }
            } ?: throw IOException("无法打开输出流")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Audio.Media.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            }
        } catch (e: Exception) {
            // 别把 IS_PENDING=1 的半条记录留在媒体库里。
            runCatching { contentResolver.delete(uri, null, null) }
            throw e
        }
        return resolvePath(uri, name)
    }

    /** MediaStore 不可用时的兜底：直接写公共 Music/Listener，再通知系统扫描。 */
    private fun writeDirectly(src: File, name: String): String {
        val canWrite = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                Environment.isExternalStorageManager())
        if (!canWrite) {
            throw IOException("没有公共目录写入权限（MANAGE_EXTERNAL_STORAGE 未授予）")
        }
        val dir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC),
            "Listener",
        )
        if (!dir.exists() && !dir.mkdirs()) {
            throw IOException("无法创建目录 ${dir.absolutePath}")
        }
        val base = name.substringBeforeLast('.')
        val ext = name.substringAfterLast('.', "")
        var out = File(dir, name)
        var index = 1
        while (out.exists()) {
            out = File(dir, if (ext.isEmpty()) "$base ($index)" else "$base ($index).$ext")
            index++
        }
        src.inputStream().use { input ->
            out.outputStream().use { output -> input.copyTo(output) }
        }
        if (out.length() == 0L) {
            out.delete()
            throw IOException("写入后文件为空")
        }
        MediaScannerConnection.scanFile(
            this, arrayOf(out.absolutePath), arrayOf("audio/mp4"), null,
        )
        return out.absolutePath
    }

    /** 取回真实绝对路径，供 Dart 侧当作本地曲目使用。 */
    private fun resolvePath(uri: Uri, name: String): String {
        try {
            contentResolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DATA),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    if (index >= 0) {
                        val value = cursor.getString(index)
                        if (!value.isNullOrEmpty()) return value
                    }
                }
            }
        } catch (_: Exception) {
            // DATA 列在个别 ROM 上不可查，退回按约定拼路径。
        }
        val dir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC),
            "Listener",
        )
        return File(dir, name).absolutePath
    }
}
