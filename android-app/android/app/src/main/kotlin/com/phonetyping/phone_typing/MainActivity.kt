package com.phonetyping.phone_typing

import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Size
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * Main Flutter activity exposing native Android update, APK installation, and media transfer APIs via MethodChannel.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val UPDATER_CHANNEL = "com.phonetyping.phone_typing/updater"
        private const val MEDIA_CHANNEL = "com.phonetyping.phone_typing/media"
        private const val UPDATES_SUBDIR = "updates"
        private const val TRANSFERS_SUBDIR = "transfers"
        private const val MEDIA_SUBDIR = "phoneTyping"
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
        private const val REQ_PICK_MEDIA = 17891
        private const val REQ_PICK_FILES = 17892
        private const val MAX_CHUNK_READ_BYTES = 4 * 1024 * 1024
        private const val STREAM_BUFFER_BYTES = 64 * 1024
        private const val DEFAULT_PREVIEW_MAX_PX = 720
        private const val MIN_PREVIEW_MAX_PX = 64
        private const val MAX_PREVIEW_MAX_PX = 1024
        private const val PREVIEW_JPEG_QUALITY = 82
    }

    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val previewExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val sharedItemsLock = Any()
    private val pendingSharedItems = mutableListOf<Map<String, Any>>()

    private var mediaChannel: MethodChannel? = null
    private var pendingPickerResult: MethodChannel.Result? = null
    private var pendingPickerRequestCode: Int = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractSharedItemsFromIntent(intent, pushImmediately = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractSharedItemsFromIntent(intent, pushImmediately = true)
    }

    override fun onDestroy() {
        pendingPickerResult?.error("ACTIVITY_DESTROYED", "Activity destroyed before picker completed", null)
        pendingPickerResult = null
        pendingPickerRequestCode = 0
        ioExecutor.shutdownNow()
        previewExecutor.shutdownNow()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UPDATER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            handleUpdaterCall(call, result)
        }

        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            MEDIA_CHANNEL,
        )
        channel.setMethodCallHandler { call, result ->
            handleMediaCall(call, result)
        }
        mediaChannel = channel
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

    private fun handleMediaCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pickMedia" -> launchMediaPicker(result)
                "pickFiles" -> launchFilePicker(result)
                "readUriChunk" -> {
                    val uriStr = call.argument<String>("uri")
                    val offsetNum = call.argument<Number>("offset")
                    val lengthNum = call.argument<Number>("length")
                    if (uriStr.isNullOrBlank() || offsetNum == null || lengthNum == null) {
                        result.error("INVALID_ARGUMENT", "uri, offset, and length are required", null)
                        return
                    }
                    val offset = offsetNum.toLong()
                    val length = lengthNum.toInt()
                    if (offset < 0 || length <= 0 || length > MAX_CHUNK_READ_BYTES) {
                        result.error(
                            "INVALID_RANGE",
                            "offset must be >= 0 and length must be between 1 and $MAX_CHUNK_READ_BYTES",
                            null,
                        )
                        return
                    }
                    readUriChunkAsync(uriStr, offset, length, result)
                }
                "consumeSharedItems" -> {
                    val items: List<Map<String, Any>>
                    synchronized(sharedItemsLock) {
                        items = pendingSharedItems.toList()
                        pendingSharedItems.clear()
                    }
                    result.success(items)
                }
                "saveDownloadedFile" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mime = call.argument<String>("mime") ?: "application/octet-stream"
                    val kind = call.argument<String>("kind") ?: "file"
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                        result.error("INVALID_ARGUMENT", "sourcePath and fileName are required", null)
                        return
                    }
                    saveDownloadedFileAsync(sourcePath, fileName, mime, kind, result)
                }
                "getTransferCacheDir" -> result.success(ensureTransfersDir().canonicalPath)
                "cleanupOldTransfers" -> result.success(cleanupTransfersDir())
                "loadMediaPreview" -> {
                    val uriStr = call.argument<String>("uri")
                    val kind = call.argument<String>("kind") ?: "file"
                    val rawMax = call.argument<Number>("maxSizePx")?.toInt() ?: DEFAULT_PREVIEW_MAX_PX
                    if (uriStr.isNullOrBlank()) {
                        result.success(null)
                        return
                    }
                    val maxSizePx = rawMax.coerceIn(MIN_PREVIEW_MAX_PX, MAX_PREVIEW_MAX_PX)
                    loadMediaPreviewAsync(uriStr, kind, maxSizePx, result)
                }
                else -> result.notImplemented()
            }
        } catch (ex: Exception) {
            result.error("MEDIA_NATIVE_ERROR", ex.message ?: "Unexpected native media error", null)
        }
    }

    private fun launchMediaPicker(result: MethodChannel.Result) {
        if (pendingPickerResult != null) {
            result.error("PICKER_BUSY", "Another picker activity is already active", null)
            return
        }
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                putExtra(
                    MediaStore.EXTRA_PICK_IMAGES_MAX,
                    MediaStore.getPickImagesMaxLimit(),
                )
            }
        } else {
            Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            }
        }
        pendingPickerResult = result
        pendingPickerRequestCode = REQ_PICK_MEDIA
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQ_PICK_MEDIA)
    }

    private fun launchFilePicker(result: MethodChannel.Result) {
        if (pendingPickerResult != null) {
            result.error("PICKER_BUSY", "Another picker activity is already active", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        pendingPickerResult = result
        pendingPickerRequestCode = REQ_PICK_FILES
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQ_PICK_FILES)
    }

    @Deprecated("Deprecated in AndroidX Activity, retained for FlutterActivity compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_PICK_MEDIA || requestCode == REQ_PICK_FILES) {
            val callback = pendingPickerResult
            pendingPickerResult = null
            pendingPickerRequestCode = 0
            if (callback == null) {
                return
            }
            if (resultCode != Activity.RESULT_OK || data == null) {
                callback.success(emptyList<Map<String, Any>>())
                return
            }
            val uris = collectUrisFromPickerIntent(data)
            ioExecutor.execute {
                try {
                    val items = uris.mapNotNull { uri -> queryUriMetadata(uri) }
                    runOnUiThread { callback.success(items) }
                } catch (ex: Exception) {
                    runOnUiThread {
                        callback.error(
                            "PICKER_RESOLVE_ERROR",
                            ex.message ?: "Failed to resolve picked media metadata",
                            null,
                        )
                    }
                }
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun collectUrisFromPickerIntent(data: Intent): List<Uri> {
        val result = LinkedHashSet<Uri>()
        val clipData = data.clipData
        if (clipData != null && clipData.itemCount > 0) {
            for (i in 0 until clipData.itemCount) {
                val uri = clipData.getItemAt(i)?.uri
                if (uri != null) {
                    result.add(uri)
                }
            }
        } else {
            data.data?.let { result.add(it) }
        }
        return result.toList()
    }

    private fun extractSharedItemsFromIntent(sourceIntent: Intent?, pushImmediately: Boolean) {
        if (sourceIntent == null) {
            return
        }
        val action = sourceIntent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) {
            return
        }

        val uris = LinkedHashSet<Uri>()
        if (action == Intent.ACTION_SEND) {
            val singleUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                sourceIntent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                sourceIntent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (singleUri != null) {
                uris.add(singleUri)
            }
        } else {
            val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                sourceIntent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                sourceIntent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            if (list != null) {
                for (uri in list) {
                    if (uri != null) {
                        uris.add(uri)
                    }
                }
            }
        }

        // Prevent re-processing the same share intent on configuration changes.
        sourceIntent.action = null
        if (uris.isEmpty()) {
            return
        }

        ioExecutor.execute {
            val resolved = uris.mapNotNull { uri -> queryUriMetadata(uri) }
            if (resolved.isEmpty()) {
                return@execute
            }
            if (pushImmediately && mediaChannel != null) {
                runOnUiThread {
                    val channel = mediaChannel
                    if (channel != null) {
                        channel.invokeMethod("onSharedItems", resolved)
                    } else {
                        synchronized(sharedItemsLock) {
                            pendingSharedItems.addAll(resolved)
                        }
                    }
                }
            } else {
                synchronized(sharedItemsLock) {
                    pendingSharedItems.addAll(resolved)
                }
            }
        }
    }

    private fun queryUriMetadata(uri: Uri): Map<String, Any>? {
        if (!"content".equals(uri.scheme, ignoreCase = true)) {
            return null
        }
        var displayName: String? = null
        var fileSize: Long = -1L

        try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                        displayName = cursor.getString(nameIdx)
                    }
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                        fileSize = cursor.getLong(sizeIdx)
                    }
                }
            }
        } catch (_: Exception) {
            // Fall through to AssetFileDescriptor fallback if cursor query fails.
        }

        if (fileSize < 0L) {
            try {
                contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
                    if (pfd.statSize >= 0L) {
                        fileSize = pfd.statSize
                    }
                }
            } catch (_: Exception) {
                // Fall through to AssetFileDescriptor fallback.
            }
        }
        if (fileSize < 0L) {
            try {
                contentResolver.openAssetFileDescriptor(uri, "r")?.use { afd ->
                    if (afd.length >= 0L) {
                        fileSize = afd.length
                    }
                }
            } catch (_: Exception) {
                fileSize = 0L
            }
        }
        if (fileSize < 0L) {
            fileSize = 0L
        }

        val mime = contentResolver.getType(uri)?.takeIf { it.isNotBlank() }
            ?: "application/octet-stream"
        val safeName = sanitizeDisplayName(
            displayName ?: uri.lastPathSegment ?: "shared_file",
        )
        val kind = inferMediaKind(mime)

        return mapOf(
            "uri" to uri.toString(),
            "name" to safeName,
            "size" to fileSize,
            "mime" to mime,
            "kind" to kind,
        )
    }

    private fun inferMediaKind(mime: String): String {
        val lower = mime.lowercase()
        return when {
            lower.startsWith("image/") -> "photo"
            lower.startsWith("video/") -> "video"
            else -> "file"
        }
    }

    /**
     * Loads a downsampled thumbnail and optional video duration for a content:// URI on a dedicated worker thread.
     */
    private fun loadMediaPreviewAsync(
        uriStr: String,
        kind: String,
        maxSizePx: Int,
        result: MethodChannel.Result,
    ) {
        if (kind != "photo" && kind != "video") {
            result.success(null)
            return
        }
        if (previewExecutor.isShutdown || isFinishing || isDestroyed) {
            result.success(null)
            return
        }
        try {
            previewExecutor.execute {
                val payload: Map<String, Any>? = try {
                    val uri = Uri.parse(uriStr)
                    if (!"content".equals(uri.scheme, ignoreCase = true)) {
                        null
                    } else if (kind == "video") {
                        decodeVideoPreview(uri, maxSizePx)
                    } else {
                        decodePhotoPreview(uri, maxSizePx)
                    }
                } catch (_: Exception) {
                    null
                } catch (_: OutOfMemoryError) {
                    null
                }
                runOnUiThread {
                    result.success(payload)
                }
            }
        } catch (_: RejectedExecutionException) {
            result.success(null)
        }
    }

    private fun decodePhotoPreview(uri: Uri, maxSizePx: Int): Map<String, Any>? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val loaded = try {
                contentResolver.loadThumbnail(uri, Size(maxSizePx, maxSizePx), null)
            } catch (_: Exception) {
                null
            } catch (_: OutOfMemoryError) {
                null
            }
            if (loaded != null) {
                val encoded = encodePreviewBitmap(loaded, maxSizePx)
                if (encoded != null) {
                    return encoded
                }
            }
        }

        val fallback = decodeDownsampledImageBitmap(uri, maxSizePx) ?: return null
        return encodePreviewBitmap(fallback, maxSizePx)
    }

    private fun encodePreviewBitmap(source: Bitmap, maxSizePx: Int): Map<String, Any>? {
        var working: Bitmap? = source
        return try {
            val software = ensureSoftwareBitmap(working!!) ?: return null
            working = software
            val scaled = scaleDownBitmapIfNeeded(software, maxSizePx)
            working = scaled
            val bytes = compressBitmapToJpeg(scaled) ?: return null
            mapOf(
                "bytes" to bytes,
                "width" to scaled.width,
                "height" to scaled.height,
            )
        } catch (_: Exception) {
            null
        } catch (_: OutOfMemoryError) {
            null
        } finally {
            val bmp = working
            if (bmp != null && !bmp.isRecycled) {
                bmp.recycle()
            }
        }
    }

    private fun ensureSoftwareBitmap(bitmap: Bitmap): Bitmap? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            bitmap.config == Bitmap.Config.HARDWARE
        ) {
            val copied = try {
                bitmap.copy(Bitmap.Config.ARGB_8888, false)
            } catch (t: Throwable) {
                if (!bitmap.isRecycled) {
                    bitmap.recycle()
                }
                throw t
            }
            if (!bitmap.isRecycled) {
                bitmap.recycle()
            }
            return copied
        }
        return bitmap
    }

    private fun decodeDownsampledImageBitmap(uri: Uri, maxSizePx: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use { stream ->
            BitmapFactory.decodeStream(stream, null, bounds)
        } ?: return null

        val srcWidth = bounds.outWidth
        val srcHeight = bounds.outHeight
        if (srcWidth <= 0 || srcHeight <= 0) {
            return null
        }

        var inSampleSize = 1
        while ((srcWidth / inSampleSize) > maxSizePx * 2 || (srcHeight / inSampleSize) > maxSizePx * 2) {
            inSampleSize *= 2
        }

        val decodeOpts = BitmapFactory.Options().apply {
            this.inSampleSize = inSampleSize
            inPreferredConfig = Bitmap.Config.RGB_565
        }
        val decoded = contentResolver.openInputStream(uri)?.use { stream ->
            BitmapFactory.decodeStream(stream, null, decodeOpts)
        } ?: return null

        val rotated = applyExifOrientationIfNeeded(uri, decoded)
        return scaleDownBitmapIfNeeded(rotated, maxSizePx)
    }

    private fun applyExifOrientationIfNeeded(uri: Uri, bitmap: Bitmap): Bitmap {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            return bitmap
        }
        val orientation = try {
            contentResolver.openInputStream(uri)?.use { stream ->
                ExifInterface(stream).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL,
                )
            } ?: ExifInterface.ORIENTATION_NORMAL
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.preScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.preScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.preScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.preScale(-1f, 1f)
            }
            else -> return bitmap
        }
        val transformed = try {
            Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
        } catch (t: Throwable) {
            if (!bitmap.isRecycled) {
                bitmap.recycle()
            }
            throw t
        }
        if (transformed !== bitmap && !bitmap.isRecycled) {
            bitmap.recycle()
        }
        return transformed
    }

    private fun decodeVideoPreview(uri: Uri, maxSizePx: Int): Map<String, Any>? {
        var durationMs: Long? = null
        var frame: Bitmap? = null
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(this, uri)
            val rawDuration = retriever
                .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull()
            if (rawDuration != null && rawDuration > 0L) {
                durationMs = rawDuration
            }
            frame = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                retriever.getScaledFrameAtTime(
                    -1L,
                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    maxSizePx,
                    maxSizePx,
                )
            } else {
                retriever.getFrameAtTime(-1L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
        } catch (_: Exception) {
            // Fall through to ContentResolver.loadThumbnail fallback below.
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
                // Ignore retriever release errors.
            }
        }

        if (frame == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                frame = contentResolver.loadThumbnail(uri, Size(maxSizePx, maxSizePx), null)
            } catch (_: Exception) {
                frame = null
            }
        }

        val payload = mutableMapOf<String, Any>()
        if (durationMs != null) {
            payload["durationMs"] = durationMs
        }
        if (frame != null) {
            val encoded = encodePreviewBitmap(frame, maxSizePx)
            if (encoded != null) {
                payload.putAll(encoded)
            }
        }
        return if (payload.isEmpty()) null else payload
    }

    private fun scaleDownBitmapIfNeeded(bitmap: Bitmap, maxSizePx: Int): Bitmap {
        val maxDim = maxOf(bitmap.width, bitmap.height)
        if (maxDim <= maxSizePx || maxDim <= 0) {
            return bitmap
        }
        val ratio = maxSizePx.toFloat() / maxDim.toFloat()
        val dstW = (bitmap.width * ratio).toInt().coerceAtLeast(1)
        val dstH = (bitmap.height * ratio).toInt().coerceAtLeast(1)
        val scaled = try {
            Bitmap.createScaledBitmap(bitmap, dstW, dstH, true)
        } catch (t: Throwable) {
            if (!bitmap.isRecycled) {
                bitmap.recycle()
            }
            throw t
        }
        if (scaled !== bitmap && !bitmap.isRecycled) {
            bitmap.recycle()
        }
        return scaled
    }

    private fun compressBitmapToJpeg(bitmap: Bitmap): ByteArray? {
        val out = ByteArrayOutputStream()
        val ok = bitmap.compress(Bitmap.CompressFormat.JPEG, PREVIEW_JPEG_QUALITY, out)
        if (!ok || out.size() <= 0) {
            return null
        }
        return out.toByteArray()
    }

    private fun readUriChunkAsync(
        uriStr: String,
        offset: Long,
        length: Int,
        result: MethodChannel.Result,
    ) {
        ioExecutor.execute {
            try {
                val uri = Uri.parse(uriStr)
                if (!"content".equals(uri.scheme, ignoreCase = true)) {
                    runOnUiThread {
                        result.error(
                            "URI_SCHEME_NOT_ALLOWED",
                            "Only content:// URIs are permitted for chunked reads",
                            null,
                        )
                    }
                    return@execute
                }

                val data: ByteArray = readUriChunkViaFileChannel(uri, offset, length)
                    ?: readUriChunkViaInputStream(uri, offset, length)
                    ?: run {
                        runOnUiThread {
                            result.error("URI_OPEN_FAILED", "Could not open input stream for URI", null)
                        }
                        return@execute
                    }

                runOnUiThread { result.success(data) }
            } catch (ex: Exception) {
                runOnUiThread {
                    result.error(
                        "READ_CHUNK_FAILED",
                        ex.message ?: "Failed to read URI chunk",
                        null,
                    )
                }
            }
        }
    }

    private fun readUriChunkViaFileChannel(uri: Uri, offset: Long, length: Int): ByteArray? {
        return try {
            val pfd = contentResolver.openFileDescriptor(uri, "r") ?: return null
            pfd.use { descriptor ->
                FileInputStream(descriptor.fileDescriptor).use { fis ->
                    val channel = fis.channel
                    channel.position(offset)
                    val buffer = ByteArray(length)
                    val byteBuffer = ByteBuffer.wrap(buffer)
                    while (byteBuffer.hasRemaining()) {
                        val n = channel.read(byteBuffer)
                        if (n <= 0) {
                            break
                        }
                    }
                    val totalRead = byteBuffer.position()
                    if (totalRead == length) buffer else buffer.copyOf(totalRead)
                }
            }
        } catch (_: Exception) {
            // Virtual/pipe SAF streams may not support FileChannel seeking; fall back to InputStream.
            null
        }
    }

    private fun readUriChunkViaInputStream(uri: Uri, offset: Long, length: Int): ByteArray? {
        val stream = contentResolver.openInputStream(uri) ?: return null
        return stream.use { input ->
            var remainingToSkip = offset
            val discardBuffer = ByteArray(8192)
            while (remainingToSkip > 0L) {
                val skipped = input.skip(remainingToSkip)
                if (skipped > 0L) {
                    remainingToSkip -= skipped
                } else {
                    val toRead = minOf(remainingToSkip, discardBuffer.size.toLong()).toInt()
                    val n = input.read(discardBuffer, 0, toRead)
                    if (n <= 0) {
                        return@use ByteArray(0)
                    }
                    remainingToSkip -= n.toLong()
                }
            }

            val buffer = ByteArray(length)
            var totalRead = 0
            while (totalRead < length) {
                val n = input.read(buffer, totalRead, length - totalRead)
                if (n <= 0) {
                    break
                }
                totalRead += n
            }
            if (totalRead == length) buffer else buffer.copyOf(totalRead)
        }
    }

    private fun saveDownloadedFileAsync(
        rawSourcePath: String,
        rawFileName: String,
        mime: String,
        kind: String,
        result: MethodChannel.Result,
    ) {
        ioExecutor.execute {
            try {
                val transfersCanonicalDir = ensureTransfersDir().canonicalFile
                val sourceCanonicalFile = File(rawSourcePath).canonicalFile
                val allowedPrefix = transfersCanonicalDir.path + File.separator

                if (!sourceCanonicalFile.path.startsWith(allowedPrefix)) {
                    runOnUiThread {
                        result.error(
                            "PATH_NOT_ALLOWED",
                            "Download source path must be strictly inside cacheDir/transfers",
                            null,
                        )
                    }
                    return@execute
                }

                if (!sourceCanonicalFile.exists() || !sourceCanonicalFile.isFile) {
                    runOnUiThread {
                        result.error(
                            "FILE_NOT_FOUND",
                            "Temporary transfer file does not exist",
                            null,
                        )
                    }
                    return@execute
                }

                val safeName = sanitizeDisplayName(rawFileName)
                val normalizedKind = when (kind.lowercase()) {
                    "photo", "video", "file" -> kind.lowercase()
                    else -> inferMediaKind(mime)
                }
                val savedLocation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    commitToMediaStoreQ(sourceCanonicalFile, safeName, mime, normalizedKind)
                } else {
                    commitToLegacyExternalDir(sourceCanonicalFile, safeName, normalizedKind)
                }

                // Clean up temporary file after successful commit.
                sourceCanonicalFile.delete()
                runOnUiThread { result.success(savedLocation) }
            } catch (ex: Exception) {
                runOnUiThread {
                    result.error(
                        "SAVE_DOWNLOAD_FAILED",
                        ex.message ?: "Failed to commit downloaded file to MediaStore",
                        null,
                    )
                }
            }
        }
    }

    private fun resolveMediaStoreMime(rawMime: String, fileName: String): String {
        val cleaned = rawMime.trim().lowercase()
        if (cleaned.isNotEmpty() && cleaned != "application/octet-stream") {
            return cleaned
        }
        val dotIndex = fileName.lastIndexOf('.')
        if (dotIndex > 0 && dotIndex < fileName.length - 1) {
            val ext = fileName.substring(dotIndex + 1).lowercase()
            val explicit = when (ext) {
                "heic" -> "image/heic"
                "heif" -> "image/heif"
                "webp" -> "image/webp"
                "avif" -> "image/avif"
                "mkv" -> "video/x-matroska"
                "m4v" -> "video/x-m4v"
                else -> null
            }
            if (explicit != null) {
                return explicit
            }
            val mapped = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!mapped.isNullOrBlank()) {
                return mapped.lowercase()
            }
        }
        return "application/octet-stream"
    }

    private fun commitToMediaStoreQ(
        sourceFile: File,
        fileName: String,
        mime: String,
        kind: String,
    ): String {
        val effectiveMime = resolveMediaStoreMime(mime, fileName)
        val collectionUri: Uri
        val relativeDir: String
        when {
            kind == "photo" && effectiveMime.startsWith("image/") -> {
                collectionUri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                relativeDir = "${Environment.DIRECTORY_PICTURES}/$MEDIA_SUBDIR"
            }
            kind == "video" && effectiveMime.startsWith("video/") -> {
                collectionUri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                relativeDir = "${Environment.DIRECTORY_MOVIES}/$MEDIA_SUBDIR"
            }
            else -> {
                collectionUri = MediaStore.Downloads.EXTERNAL_CONTENT_URI
                relativeDir = "${Environment.DIRECTORY_DOWNLOADS}/$MEDIA_SUBDIR"
            }
        }

        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, effectiveMime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativeDir)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }

        val insertedUri = contentResolver.insert(collectionUri, values)
            ?: throw IOException("MediaStore insert returned null URI")

        try {
            contentResolver.openOutputStream(insertedUri)?.use { output ->
                FileInputStream(sourceFile).use { input ->
                    val buffer = ByteArray(STREAM_BUFFER_BYTES)
                    while (true) {
                        val n = input.read(buffer)
                        if (n <= 0) {
                            break
                        }
                        output.write(buffer, 0, n)
                    }
                    output.flush()
                }
            } ?: throw IOException("Failed to open MediaStore output stream")

            val publishValues = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            contentResolver.update(insertedUri, publishValues, null, null)
            return "$relativeDir/$fileName"
        } catch (ex: Exception) {
            try {
                contentResolver.delete(insertedUri, null, null)
            } catch (_: Exception) {
                // Ignore cleanup failure for incomplete MediaStore entry.
            }
            throw ex
        }
    }

    private fun commitToLegacyExternalDir(
        sourceFile: File,
        fileName: String,
        kind: String,
    ): String {
        val envType = when (kind) {
            "photo" -> Environment.DIRECTORY_PICTURES
            "video" -> Environment.DIRECTORY_MOVIES
            else -> Environment.DIRECTORY_DOWNLOADS
        }
        val baseDir = getExternalFilesDir(envType)
            ?: File(filesDir, envType)
        val targetDir = File(baseDir, MEDIA_SUBDIR)
        if (!targetDir.exists()) {
            targetDir.mkdirs()
        }

        val destFile = resolveUniqueFile(targetDir, fileName)
        FileInputStream(sourceFile).use { input ->
            FileOutputStream(destFile).use { output ->
                val buffer = ByteArray(STREAM_BUFFER_BYTES)
                while (true) {
                    val n = input.read(buffer)
                    if (n <= 0) {
                        break
                    }
                    output.write(buffer, 0, n)
                }
                output.flush()
            }
        }
        return destFile.canonicalPath
    }

    private fun resolveUniqueFile(dir: File, fileName: String): File {
        var candidate = File(dir, fileName)
        if (!candidate.exists()) {
            return candidate
        }
        val dotIndex = fileName.lastIndexOf('.')
        val stem = if (dotIndex > 0) fileName.substring(0, dotIndex) else fileName
        val ext = if (dotIndex > 0) fileName.substring(dotIndex) else ""
        var index = 1
        while (candidate.exists()) {
            candidate = File(dir, "$stem ($index)$ext")
            index++
        }
        return candidate
    }

    private fun sanitizeDisplayName(rawName: String): String {
        val leaf = rawName
            .replace('\\', '/')
            .substringAfterLast('/')
            .replace(Regex("[\\x00-\\x1F\\x7F]"), "")
            .replace("..", "_")
            .trim()
        if (leaf.isEmpty() || leaf == "." || leaf == "..") {
            return "file"
        }
        return if (leaf.length > 200) leaf.substring(0, 200) else leaf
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
            "versionName" to (packageInfo.versionName ?: "3.0.0"),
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

    private fun ensureTransfersDir(): File {
        val dir = File(cacheDir, TRANSFERS_SUBDIR)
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

    private fun cleanupTransfersDir(): Int {
        val transfersDir = File(cacheDir, TRANSFERS_SUBDIR)
        if (!transfersDir.exists() || !transfersDir.isDirectory) {
            return 0
        }
        var deletedCount = 0
        val children = transfersDir.listFiles() ?: return 0
        for (file in children) {
            if (!file.isFile) {
                continue
            }
            val lowerName = file.name.lowercase()
            if (lowerName.endsWith(".part") || lowerName.endsWith(".tmp")) {
                if (file.delete()) {
                    deletedCount++
                }
            }
        }
        return deletedCount
    }
}
