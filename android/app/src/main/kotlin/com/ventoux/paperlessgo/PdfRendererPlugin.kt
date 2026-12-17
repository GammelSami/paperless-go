package com.ventoux.paperlessgo

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class PdfRendererPlugin {
    companion object {
        private const val CHANNEL = "com.ventoux.paperlessgo/pdf_renderer"

        // Dedicated background executor so PdfRenderer + Bitmap.compress never
        // block the Android UI thread (eliminates 400ms+ UI stalls).
        private val executor: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "paperless-pdf-renderer").apply { isDaemon = true }
        }
        private val mainHandler = Handler(Looper.getMainLooper())

        fun register(flutterEngine: FlutterEngine) {
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
                .setMethodCallHandler { call, result ->
                    when (call.method) {
                        "renderPages" -> {
                            val filePath = call.argument<String>("filePath")
                            val scale = (call.argument<Double>("scale") ?: 1.0).toFloat()
                            val format = call.argument<String>("format") ?: "png"
                            val quality = (call.argument<Int>("quality") ?: 85).coerceIn(1, 100)
                            if (filePath == null) {
                                result.error("INVALID_ARGS", "filePath required", null)
                                return@setMethodCallHandler
                            }
                            executor.execute {
                                try {
                                    val pages = renderPages(filePath, scale, format, quality)
                                    mainHandler.post { result.success(pages) }
                                } catch (e: Throwable) {
                                    mainHandler.post {
                                        result.error("RENDER_ERROR", e.message ?: e.javaClass.simpleName, null)
                                    }
                                }
                            }
                        }
                        "renderPagesWithInfo" -> {
                            val filePath = call.argument<String>("filePath")
                            val scale = (call.argument<Double>("scale") ?: 1.5).toFloat()
                            val format = call.argument<String>("format") ?: "jpeg"
                            val quality = (call.argument<Int>("quality") ?: 85).coerceIn(1, 100)
                            if (filePath == null) {
                                result.error("INVALID_ARGS", "filePath required", null)
                                return@setMethodCallHandler
                            }
                            executor.execute {
                                try {
                                    val pages = renderPagesWithInfo(filePath, scale, format, quality)
                                    mainHandler.post { result.success(pages) }
                                } catch (e: Throwable) {
                                    mainHandler.post {
                                        result.error("RENDER_ERROR", e.message ?: e.javaClass.simpleName, null)
                                    }
                                }
                            }
                        }
                        "renderPage" -> {
                            val filePath = call.argument<String>("filePath")
                            val pageIndex = call.argument<Int>("pageIndex")
                            val scale = (call.argument<Double>("scale") ?: 2.0).toFloat()
                            val format = call.argument<String>("format") ?: "jpeg"
                            val quality = (call.argument<Int>("quality") ?: 88).coerceIn(1, 100)
                            if (filePath == null || pageIndex == null) {
                                result.error("INVALID_ARGS", "filePath and pageIndex required", null)
                                return@setMethodCallHandler
                            }
                            executor.execute {
                                try {
                                    val page = renderSinglePage(
                                        filePath,
                                        pageIndex,
                                        scale,
                                        format,
                                        quality
                                    )
                                    mainHandler.post { result.success(page) }
                                } catch (e: Throwable) {
                                    mainHandler.post {
                                        result.error("RENDER_ERROR", e.message ?: e.javaClass.simpleName, null)
                                    }
                                }
                            }
                        }
                        "getPageCount" -> {
                            val filePath = call.argument<String>("filePath")
                            if (filePath == null) {
                                result.error("INVALID_ARGS", "filePath required", null)
                                return@setMethodCallHandler
                            }
                            executor.execute {
                                try {
                                    val count = getPageCount(filePath)
                                    mainHandler.post { result.success(count) }
                                } catch (e: Throwable) {
                                    mainHandler.post {
                                        result.error("RENDER_ERROR", e.message ?: e.javaClass.simpleName, null)
                                    }
                                }
                            }
                        }
                        else -> result.notImplemented()
                    }
                }
        }

        private fun compressFormat(format: String): Bitmap.CompressFormat =
            when (format.lowercase()) {
                "jpeg", "jpg" -> Bitmap.CompressFormat.JPEG
                else -> Bitmap.CompressFormat.PNG
            }

        private fun getPageCount(filePath: String): Int {
            val file = File(filePath)
            val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            return fd.use { pfd ->
                val renderer = PdfRenderer(pfd)
                try {
                    renderer.pageCount
                } finally {
                    renderer.close()
                }
            }
        }

        private fun renderPageToMap(
            renderer: PdfRenderer,
            pageIndex: Int,
            scale: Float,
            format: Bitmap.CompressFormat,
            quality: Int
        ): Map<String, Any> {
            val page = renderer.openPage(pageIndex)
            val width: Int
            val height: Int
            val bitmap: Bitmap
            try {
                width = (page.width * scale).toInt().coerceAtLeast(1)
                height = (page.height * scale).toInt().coerceAtLeast(1)
                bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                try {
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                } catch (e: Throwable) {
                    bitmap.recycle()
                    throw e
                }
            } finally {
                page.close()
            }

            val bytes = try {
                val stream = ByteArrayOutputStream()
                bitmap.compress(format, quality, stream)
                stream.toByteArray()
            } finally {
                bitmap.recycle()
            }
            return mapOf(
                "bytes" to bytes,
                "width" to width,
                "height" to height
            )
        }

        private fun renderSinglePage(
            filePath: String,
            pageIndex: Int,
            scale: Float,
            format: String,
            quality: Int
        ): Map<String, Any> {
            val file = File(filePath)
            val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            val fmt = compressFormat(format)
            return fd.use { pfd ->
                val renderer = PdfRenderer(pfd)
                try {
                    if (pageIndex < 0 || pageIndex >= renderer.pageCount) {
                        throw IndexOutOfBoundsException(
                            "pageIndex $pageIndex out of bounds for ${renderer.pageCount} pages"
                        )
                    }
                    renderPageToMap(renderer, pageIndex, scale, fmt, quality)
                } finally {
                    renderer.close()
                }
            }
        }

        private fun renderPages(
            filePath: String,
            scale: Float,
            format: String,
            quality: Int
        ): List<ByteArray> {
            val file = File(filePath)
            val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            val fmt = compressFormat(format)
            return fd.use { pfd ->
                val renderer = PdfRenderer(pfd)
                try {
                    val pages = ArrayList<ByteArray>(renderer.pageCount)
                    for (i in 0 until renderer.pageCount) {
                        val info = renderPageToMap(renderer, i, scale, fmt, quality)
                        pages.add(info["bytes"] as ByteArray)
                    }
                    pages
                } finally {
                    renderer.close()
                }
            }
        }

        private fun renderPagesWithInfo(
            filePath: String,
            scale: Float,
            format: String,
            quality: Int
        ): List<Map<String, Any>> {
            val file = File(filePath)
            val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            val fmt = compressFormat(format)
            return fd.use { pfd ->
                val renderer = PdfRenderer(pfd)
                try {
                    val pages = ArrayList<Map<String, Any>>(renderer.pageCount)
                    for (i in 0 until renderer.pageCount) {
                        pages.add(renderPageToMap(renderer, i, scale, fmt, quality))
                    }
                    pages
                } finally {
                    renderer.close()
                }
            }
        }
    }
}
