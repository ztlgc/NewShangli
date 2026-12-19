package com.example.newshangli

import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private val downloadManager: DownloadManager
        get() = getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "liji/app_update")
            .setMethodCallHandler { call, result ->
                val args = call.arguments as? Map<*, *>
                when (call.method) {
                    "installedVersion" -> result.success(
                        mapOf(
                            "version" to getString(R.string.liji_version_name),
                            "build" to getString(R.string.liji_build_number),
                        ),
                    )
                    "openRelease" -> openRelease(call.arguments as? String, result)
                    "startDownload" -> startDownload(args, result)
                    "downloadStatus" -> downloadStatus(args, result)
                    "cancelDownload" -> cancelDownload(args, result)
                    "installApk" -> installApk(args, result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun openRelease(value: String?, result: MethodChannel.Result) {
        val uri = value?.let { Uri.parse(it) }
        if (uri == null || uri.scheme != "https" ||
            uri.host != "github.com" || uri.port != -1 ||
            uri.userInfo != null || uri.query != null || uri.fragment != null ||
            uri.pathSegments.size != 5 ||
            uri.pathSegments.take(4) != listOf("ztlgc", "NewShangli", "releases", "tag")
        ) {
            result.error("invalid_url", "更新页面地址无效", null)
            return
        }
        try {
            startActivity(
                Intent(Intent.ACTION_VIEW, uri)
                    .addCategory(Intent.CATEGORY_BROWSABLE),
            )
            result.success(true)
        } catch (_: ActivityNotFoundException) {
            result.success(false)
        } catch (_: SecurityException) {
            result.error("open_failed", "无法打开更新页面", null)
        }
    }

    private fun startDownload(args: Map<*, *>?, result: MethodChannel.Result) {
        val urlRaw = args?.get("url") as? String
        val fileName = args?.get("fileName") as? String
        val uri = urlRaw?.let { Uri.parse(it) }
        if (!isAllowedDownloadUrl(uri) || !isSafeApkFileName(fileName)) {
            result.error("invalid_download", "更新下载地址无效", null)
            return
        }
        try {
            val downloadDir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            if (downloadDir == null) {
                result.error("storage_unavailable", "无法访问下载目录", null)
                return
            }
            downloadDir.mkdirs()
            val target = File(downloadDir, fileName!!)
            if (target.exists()) target.delete()
            val request = DownloadManager.Request(uri)
                .setTitle("正在下载礼记更新")
                .setDescription(fileName)
                .setMimeType("application/vnd.android.package-archive")
                .setNotificationVisibility(
                    DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED,
                )
                .setAllowedOverMetered(true)
                .setAllowedOverRoaming(false)
                .setDestinationInExternalFilesDir(
                    this,
                    Environment.DIRECTORY_DOWNLOADS,
                    fileName,
                )
            result.success(downloadManager.enqueue(request))
        } catch (e: Exception) {
            result.error("download_failed", e.message ?: "无法开始下载更新", null)
        }
    }

    private fun downloadStatus(args: Map<*, *>?, result: MethodChannel.Result) {
        val downloadId = (args?.get("downloadId") as? Number)?.toLong()
        if (downloadId == null || downloadId <= 0) {
            result.error("invalid_download_id", "下载任务无效", null)
            return
        }
        try {
            val query = DownloadManager.Query().setFilterById(downloadId)
            val cursor = downloadManager.query(query)
            try {
                if (!cursor.moveToFirst()) {
                    result.success(null)
                    return
                }
                fun longColumn(name: String, fallback: Long = -1): Long {
                    val index = cursor.getColumnIndex(name)
                    return if (index < 0 || cursor.isNull(index)) fallback else cursor.getLong(index)
                }

                val statusCode = longColumn(DownloadManager.COLUMN_STATUS, 0).toInt()
                val status = when (statusCode) {
                    DownloadManager.STATUS_PENDING -> "pending"
                    DownloadManager.STATUS_RUNNING -> "running"
                    DownloadManager.STATUS_PAUSED -> "paused"
                    DownloadManager.STATUS_SUCCESSFUL -> "successful"
                    DownloadManager.STATUS_FAILED -> "failed"
                    else -> "unknown"
                }
                val localUriIndex = cursor.getColumnIndex(DownloadManager.COLUMN_LOCAL_URI)
                val localUri = if (localUriIndex >= 0 && !cursor.isNull(localUriIndex)) {
                    cursor.getString(localUriIndex)
                } else {
                    null
                }
                result.success(
                    mapOf(
                        "downloadId" to downloadId,
                        "status" to status,
                        "bytesDownloaded" to longColumn(
                            DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                            0,
                        ),
                        "totalBytes" to longColumn(DownloadManager.COLUMN_TOTAL_SIZE_BYTES),
                        "reason" to longColumn(DownloadManager.COLUMN_REASON, 0),
                        "localUri" to localUri,
                    ),
                )
            } finally {
                cursor.close()
            }
        } catch (e: Exception) {
            result.error("status_failed", e.message ?: "无法读取下载状态", null)
        }
    }

    private fun cancelDownload(args: Map<*, *>?, result: MethodChannel.Result) {
        val downloadId = (args?.get("downloadId") as? Number)?.toLong()
        if (downloadId == null || downloadId <= 0) {
            result.error("invalid_download_id", "下载任务无效", null)
            return
        }
        try {
            result.success(downloadManager.remove(downloadId) > 0)
        } catch (e: Exception) {
            result.error("cancel_failed", e.message ?: "无法取消下载", null)
        }
    }

    private fun installApk(args: Map<*, *>?, result: MethodChannel.Result) {
        val fileName = args?.get("fileName") as? String
        if (!isSafeApkFileName(fileName)) {
            result.success("file_missing")
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName"),
                    ),
                )
                result.success("permission_required")
            } catch (e: Exception) {
                result.success("failed")
            }
            return
        }
        val downloadDir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
        val file = if (downloadDir == null) null else File(downloadDir, fileName!!)
        if (file == null || !file.exists() || file.length() <= 0) {
            result.success("file_missing")
            return
        }
        try {
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file,
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                clipData = ClipData.newRawUri(fileName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            result.success("started")
        } catch (_: ActivityNotFoundException) {
            result.success("failed")
        } catch (_: SecurityException) {
            result.success("failed")
        } catch (_: IllegalArgumentException) {
            result.success("failed")
        }
    }

    private fun isAllowedDownloadUrl(uri: Uri?): Boolean {
        if (uri == null) return false
        val path = uri.path ?: return false
        return uri.scheme == "https" &&
            uri.host == "github.com" &&
            uri.port == -1 &&
            uri.userInfo == null &&
            uri.query == null &&
            uri.fragment == null &&
            path.startsWith("/ztlgc/NewShangli/releases/download/") &&
            path.lowercase().endsWith(".apk")
    }

    private fun isSafeApkFileName(name: String?): Boolean {
        if (name.isNullOrBlank() || name.length > 160) return false
        if (name.contains('/') || name.contains('\\') || name.contains('\u0000')) {
            return false
        }
        return name.lowercase().endsWith(".apk")
    }
}
