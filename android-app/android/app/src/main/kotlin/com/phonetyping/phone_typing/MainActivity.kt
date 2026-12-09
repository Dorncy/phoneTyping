package com.phonetyping.phone_typing

import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Main Flutter activity exposing native Android update and APK installation APIs via MethodChannel.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val UPDATER_CHANNEL = "com.phonetyping.phone_typing/updater"
        private const val UPDATES_SUBDIR = "updates"
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UPDATER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            handleUpdaterCall(call, result)
        }
    }

    private fun handleUpdaterCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "getAppVersion" -> result.success(getAppVersionInfo())
                "getSupportedAbis" -> result.success(Build.SUPPORTED_ABIS.toList())
                "getUpdateCacheDir" -> result.success(ensureUpdatesDir().canonicalPath)
                "canRequestPackageInstalls" -> result.success(canRequestPackageInstallsCompat())
                "openUnknownAppSourcesSettings" -> {
                    openUnknownAppSourcesSettingsCompat()
                    result.success(true)
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("INVALID_ARGUMENT", "APK path is required", null)
                        return
                    }
                    installApkFromUpdatesCache(path, result)
                }
                "cleanupOldUpdates" -> result.success(cleanupUpdatesDir())
                else -> result.notImplemented()
            }
        } catch (ex: Exception) {
            result.error("UPDATER_NATIVE_ERROR", ex.message ?: "Unexpected native updater error", null)
        }
    }

    private fun getAppVersionInfo(): Map<String, Any> {
        val packageInfo: PackageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(
                packageName,
                PackageManager.PackageInfoFlags.of(0),
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(packageName, 0)
        }

        val versionCode: Long = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            packageInfo.versionCode.toLong()
        }

        return mapOf(
            "versionName" to (packageInfo.versionName ?: "2.0.0"),
            "versionCode" to versionCode,
        )
    }

    private fun ensureUpdatesDir(): File {
        val dir = File(cacheDir, UPDATES_SUBDIR)
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    private fun canRequestPackageInstallsCompat(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return true
        }
        return packageManager.canRequestPackageInstalls()
    }

    private fun openUnknownAppSourcesSettingsCompat() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val intent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:$packageName"),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
    }

    private fun installApkFromUpdatesCache(rawPath: String, result: MethodChannel.Result) {
        val updatesCanonicalDir = ensureUpdatesDir().canonicalFile
        val targetCanonicalFile = File(rawPath).canonicalFile
        val allowedPrefix = updatesCanonicalDir.path + File.separator

        if (!targetCanonicalFile.path.startsWith(allowedPrefix)) {
            result.error(
                "PATH_NOT_ALLOWED",
                "APK path must be strictly inside cacheDir/updates",
                null,
            )
            return
        }

        if (!targetCanonicalFile.exists() || !targetCanonicalFile.isFile) {
            result.error("APK_NOT_FOUND", "Target APK file does not exist", null)
            return
        }

        if (!targetCanonicalFile.name.endsWith(".apk", ignoreCase = true)) {
            result.error("INVALID_APK_EXTENSION", "Target file must have .apk extension", null)
            return
        }

        val authority = "$packageName.fileprovider"
        val contentUri = FileProvider.getUriForFile(this, authority, targetCanonicalFile)
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(installIntent)
        result.success(true)
    }

    private fun cleanupUpdatesDir(): Int {
        val updatesDir = File(cacheDir, UPDATES_SUBDIR)
        if (!updatesDir.exists() || !updatesDir.isDirectory) {
            return 0
        }
        var deletedCount = 0
        val children = updatesDir.listFiles() ?: return 0
        for (file in children) {
            if (!file.isFile) {
                continue
            }
            val lowerName = file.name.lowercase()
            if (lowerName.endsWith(".apk") || lowerName.endsWith(".part")) {
                if (file.delete()) {
                    deletedCount++
                }
            }
        }
        return deletedCount
    }
}
