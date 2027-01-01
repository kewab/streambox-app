package com.streambox.streambox.spider

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.*
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** Off-screen WebView stays out of the TV focus tree; disposal is unconditional. */
class WebResolver(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val gate = java.util.concurrent.Semaphore(1)
    fun resolve(
        url: String,
        headers: JSONObject?,
        click: String = "",
        timeoutMs: Long = 12_000L,
    ): JSONObject {
        check(Looper.myLooper() != Looper.getMainLooper()) { "网页解析需在后台执行" }
        PluginNetwork.requirePublic(url)
        check(gate.tryAcquire(5, TimeUnit.SECONDS)) { "网页解析忙，请重试" }
        val result = CompletableFuture<JSONObject>()
        var view: WebView? = null
        try {
            main.post {
                try {
                    val web = WebView(context); view = web
                    web.settings.javaScriptEnabled = true
                    web.settings.domStorageEnabled = true
                    web.settings.allowFileAccess = false
                    web.settings.allowContentAccess = false
                    web.settings.mediaPlaybackRequiresUserGesture = false
                    web.webViewClient = object : WebViewClient() {
                        override fun shouldInterceptRequest(v: WebView, request: WebResourceRequest): WebResourceResponse? {
                            val media = request.url.toString()
                            if (!result.isDone && Regex("(?i)\\.(m3u8|mp4|flv)(?:[?#]|$)").containsMatchIn(media)) {
                                val h = JSONObject(request.requestHeaders)
                                CookieManager.getInstance().getCookie(media)?.let { h.put("Cookie", it) }
                                result.complete(JSONObject().put("url", media).put("header", h))
                            }
                            val path = request.url.path.orEmpty().lowercase()
                            if (STATIC_ASSET_EXTENSIONS.any(path::endsWith)) return emptyAsset()
                            return null
                        }
                        override fun onPageFinished(v: WebView, address: String) {
                            if (click.isNotBlank()) v.evaluateJavascript(click, null)
                        }
                        override fun onReceivedError(v: WebView, request: WebResourceRequest, error: WebResourceError) {
                            if (request.isForMainFrame) result.completeExceptionally(IllegalStateException("网页解析失败，可切换线路"))
                        }
                    }
                    web.loadUrl(url, SpiderRuntime.stringMap(headers))
                } catch (error: Throwable) { result.completeExceptionally(error) }
            }
            return result.get(timeoutMs.coerceAtLeast(1_000L), TimeUnit.MILLISECONDS)
        } finally {
            main.post { view?.let { it.stopLoading(); it.loadUrl("about:blank"); it.destroy() } }
            gate.release()
        }
    }

    companion object {
        private val STATIC_ASSET_EXTENSIONS = listOf(
            ".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".ico", ".svg",
            ".css", ".woff", ".woff2", ".ttf", ".otf", ".eot",
        )
        private fun emptyAsset() = WebResourceResponse(
            "text/plain", "utf-8", java.io.ByteArrayInputStream(ByteArray(0)),
        )
    }
}
