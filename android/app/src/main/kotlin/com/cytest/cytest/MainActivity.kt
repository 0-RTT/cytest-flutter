package com.cytest.cytest

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Log
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.File

/**
 * 暴露三件事：
 * 1. nativeLibraryDir；
 * 2. 系统文件选择器（SAF），导入 proxyip CSV；
 * 3. **原生 WebView 抓 Censys**（照搬 Kotlin 版 `CensysWebFetcher`）。
 *
 * 为什么抓取要用原生 WebView 而不是插件的 WebView：
 * - 站点是 Fastly 分级放行，纯 HTTP（哪怕带齐浏览器头）会在 TLS 层被拒；
 * - 插件的 `HeadlessInAppWebView` 实现有指纹缺陷（零视口、渲染缺失），过不了挑战；
 * - **原生 `WebView(this)` 不 attach 也能过挑战**（Kotlin 版就是这样，见
 *   `CensysWebFetcher.kt:40`：创建后从不 setContentView / addView）。
 *
 * 关键实现点（全部照抄 Kotlin 版，不要"优化"）：
 * - 轮询而不是等 onPageFinished：每 400ms 读正文开头 4KB，判断是否已返回 JSON；
 * - 正文长度连续 2 轮不变才整段读（避免读到半截）；
 * - 大字符串必须分片读（`evaluateJavascript` 有返回值大小上限），6000 字符一片；
 * - 出现 Fastly clearance cookie（`_fs_ch_st_`）后 reload 一次；
 * - 超时 25s，销毁 WebView。
 */
class MainActivity : FlutterActivity() {
    private val nativeChannelName = "cytest/native"
    private val fileChannelName = "cytest/file"
    private val censysChannelName = "cytest/censys"

    /** 文件选择的回调（同一时刻只允许一个选择器）。 */
    private var pendingPick: MethodChannel.Result? = null

    /** 等用户选完保存位置再写的内容（与 [pendingPick] 同生命周期）。 */
    private var pendingSaveText: String? = null

    /** 同一时刻只允许一个 Censys 抓取（WebView 很重，并发没有收益）。 */
    private var censysBusy = false

    /**
     * 本轮抓取里被 URL 白名单拦下的域（最多留 5 个）。
     *
     * 白名单是「防投毒」的必要代价，但拦错了会表现成「登录卡白屏」——
     * 只有 logcat 里有痕迹，而用户在日志面板里看不到 logcat。把域带进超时文案，
     * 这类失败才第一次变成可诊断的。
     */
    private val blockedHosts = linkedSetOf<String>()

    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 打包进 jniLibs 的 libpipeline.so / libxray.so 会被系统解压到该目录并赋予
        // 可执行权限；直接在 filesDir 里 chmod 会被 SELinux 拦掉。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, nativeChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "nativeLibraryDir" -> result.success(applicationInfo.nativeLibraryDir)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, fileChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickTextFile" -> startPickTextFile(result)
                    "pickKeyFile" -> startPickKeyFile(result)
                    "pickKeyFolder" -> startPickKeyFolder(result)
                    "saveTextFile" -> {
                        val name = call.argument<String>("name") ?: "export.txt"
                        val content = call.argument<String>("content").orEmpty()
                        startSaveTextFile(name, content, result)
                    }
                    "importKeyUri" -> {
                        val uri = call.argument<String>("uri")
                        if (uri == null) {
                            result.error("bad_args", "缺少 uri", null)
                        } else {
                            importKeyUri(Uri.parse(uri), result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, censysChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "fetchSearch" -> {
                        val query = call.argument<String>("query").orEmpty()
                        val proxyPort = call.argument<Int>("proxyPort")
                        val timeoutMs = (call.argument<Int>("timeoutMs") ?: 25000).toLong()
                        startCensysFetch(result, query, proxyPort, timeoutMs)
                    }

                    // 抓取成功后把 WebView 内核里的 Cookie 读回去，Dart 侧存进设置，
                    // 下次走「纯 HTTP 快速路径」时带上（干净出口 IP 可能直接命中）。
                    "readCookie" -> {
                        val url = call.argument<String>("url")
                            ?: "https://platform.censys.io"
                        val cookie = CookieManager.getInstance().getCookie(url).orEmpty()
                        result.success(cookie)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    // ------------------------------------------------------------------
    // proxyip 文件选择（SAF）
    // ------------------------------------------------------------------

    private fun startPickTextFile(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "已有一个文件选择器打开，请先完成它", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            // 只给宽松类型：不同文件管理器上报的 MIME 不一致，限定太死会出现
            // 「文件明明在但选不了」。真正的格式校验在 Dart 侧做。
            type = "*/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf(
                    "text/*",
                    "text/csv",
                    "text/comma-separated-values",
                    "application/csv",
                    "application/octet-stream",
                ),
            )
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_PICK_TEXT)
        } catch (e: Exception) {
            pendingPick = null
            result.error("no_picker", "无法打开系统文件选择器：${e.message}", null)
        }
    }

    // ------------------------------------------------------------------
    // SSH 私钥选择（SAF）
    // ------------------------------------------------------------------
    //
    // 单独一个入口，且**不带 EXTRA_MIME_TYPES**，原因：
    // 私钥文件通常没有后缀（id_rsa / id_ed25519），SAF 拿不到 MIME 时会把它报成
    // application/octet-stream 甚至没有类型；一旦用 EXTRA_MIME_TYPES 限定类型，
    // 这类文件在选择器里会直接变灰 —— 用户看到的就是「文件明明在，却选不了」。
    // 所以这里只给 type="*/*" 全量列出，格式对不对交给 SSH 解析去报错。
    //
    // 返回值是**应用私有目录里的副本路径**：content:// 只能读一次、也不能给
    // dartssh2 当文件路径用，复制一份到 filesDir/keys/ 才能在后续每次连接时复用。
    private fun startPickKeyFile(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "已有一个文件选择器打开，请先完成它", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_PICK_KEY)
        } catch (e: Exception) {
            pendingPick = null
            result.error("no_picker", "无法打开系统文件选择器：${e.message}", null)
        }
    }

    // ------------------------------------------------------------------
    // 另存为文本（导出 CSV / data.txt）
    // ------------------------------------------------------------------

    /**
     * 用 SAF 的「新建文档」让用户选保存位置，然后把内容写进去。
     *
     * 为什么不用写外部存储：Android 10+ 要 MEDIA/MANAGE 权限或 MediaStore，
     * 而 SAF 一次授权就够、还不占权限声明。返回绝对路径（拿不到就返回 null），
     * 调用方只用来提示「存到哪」。
     */
    private fun startSaveTextFile(name: String, content: String, result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "已有一个文件选择器打开，请先完成它", null)
            return
        }
        pendingPick = result
        pendingSaveText = content
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "text/plain"
            putExtra(Intent.EXTRA_TITLE, name)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_SAVE_TEXT)
        } catch (e: Exception) {
            pendingPick = null
            pendingSaveText = null
            result.error("no_picker", "无法打开保存对话框：${e.message}", null)
        }
    }

    private fun handleSaveText(resultCode: Int, data: Intent?) {
        val result = pendingPick
        val content = pendingSaveText
        pendingPick = null
        pendingSaveText = null
        if (result == null) return
        val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            result.success(null) // 用户取消
            return
        }
        try {
            contentResolver.openOutputStream(uri, "wt")?.use { out ->
                out.write((content ?: "").toByteArray(Charsets.UTF_8))
                out.flush()
            } ?: throw IllegalStateException("无法写入所选文件")
            result.success(uri.toString())
        } catch (e: Exception) {
            result.error("write_failed", "写入失败：${e.message}", null)
        }
    }

    // ------------------------------------------------------------------
    // 私钥：改为「选文件夹 → 应用内列出文件」
    // ------------------------------------------------------------------
    //
    // 为什么不再直接选文件：Android 17 的 DocumentsUI 严格按 MIME 过滤，
    // 无后缀的密钥（id_rsa / id_ed25519）连 */* 都不显示 —— 用户看到的是
    // 「文件夹能进，里面一个文件都没有」。
    //
    // 树 URI 拿到的是**目录**的读权限，之后用 DocumentsContract 自己列子项、
    // 自己读字节，全程不经过 MIME 判断，无后缀也能选。
    private fun startPickKeyFolder(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "已有一个文件选择器打开，请先完成它", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_PICK_KEY_DIR)
        } catch (e: Exception) {
            pendingPick = null
            result.error("no_picker", "无法打开系统文件夹选择器：${e.message}", null)
        }
    }

    private fun handlePickKeyFolder(resultCode: Int, data: Intent?) {
        val result = pendingPick
        pendingPick = null
        if (result == null) return
        val tree: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (tree == null) {
            result.success(null) // 用户取消
            return
        }
        try {
            runCatching {
                contentResolver.takePersistableUriPermission(
                    tree,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
            val treeDocId = DocumentsContract.getTreeDocumentId(tree)
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, treeDocId)
            val cols = arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
            )
            val items = ArrayList<Map<String, Any>>()
            contentResolver.query(childrenUri, cols, null, null, null)?.use { c ->
                while (c.moveToNext() && items.size < MAX_KEY_FILES) {
                    val mime = c.getString(3)
                    if (mime == DocumentsContract.Document.MIME_TYPE_DIR) continue
                    val docId = c.getString(0) ?: continue
                    val name = c.getString(1) ?: continue
                    val size = if (c.isNull(2)) -1L else c.getLong(2)
                    val docUri = DocumentsContract.buildDocumentUriUsingTree(tree, docId)
                    items.add(
                        mapOf(
                            "name" to name,
                            "size" to size,
                            "uri" to docUri.toString(),
                        ),
                    )
                }
            }
            items.sortBy { (it["name"] as String).lowercase() }
            result.success(items)
        } catch (e: Exception) {
            result.error("read_failed", "读取文件夹失败：${e.message}", null)
        }
    }

    /** 把选中的子项复制到 filesDir/keys，返回绝对路径。 */
    private fun importKeyUri(uri: Uri, result: MethodChannel.Result) {
        try {
            val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                ?: throw IllegalStateException("无法打开所选文件（openInputStream 返回 null）")
            if (bytes.isEmpty()) {
                result.error("read_failed", "所选文件是空的", null)
                return
            }
            if (bytes.size > MAX_KEY_BYTES) {
                result.error("too_large", "文件过大：${bytes.size} 字节（上限 $MAX_KEY_BYTES）", null)
                return
            }
            val dir = File(filesDir, "keys")
            if (!dir.exists() && !dir.mkdirs()) {
                result.error("read_failed", "无法创建 keys 目录", null)
                return
            }
            val name = displayName(uri) ?: "ssh_key_${System.currentTimeMillis()}"
            val file = File(dir, safeFileName(name))
            file.writeBytes(bytes)
            result.success(file.absolutePath)
        } catch (e: Exception) {
            result.error("read_failed", "读取密钥失败：${e.message}", null)
        }
    }

    private fun handlePickKey(resultCode: Int, data: Intent?) {
        val result = pendingPick
        pendingPick = null
        if (result == null) return
        val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            result.success(null) // 用户取消
            return
        }
        try {
            val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                ?: throw IllegalStateException("无法打开所选文件（openInputStream 返回 null）")
            if (bytes.isEmpty()) {
                result.error("read_failed", "所选文件是空的", null)
                return
            }
            if (bytes.size > MAX_KEY_BYTES) {
                result.error("too_large", "文件过大：${bytes.size} 字节（上限 $MAX_KEY_BYTES）", null)
                return
            }
            val dir = File(filesDir, "keys")
            if (!dir.exists() && !dir.mkdirs()) {
                result.error("read_failed", "无法创建 keys 目录", null)
                return
            }
            val file = File(dir, safeFileName(displayName(uri)))
            file.writeBytes(bytes)
            result.success(file.absolutePath)
        } catch (e: Exception) {
            result.error("read_failed", "读取密钥失败：${e.message}", null)
        }
    }

    private fun displayName(uri: Uri): String? = try {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
    } catch (_: Exception) {
        null
    }

    /** 文件名只保留安全字符：内容管理器给的显示名可能带路径分隔符或中文。 */
    private fun safeFileName(raw: String?): String {
        val base = raw.orEmpty().substringAfterLast('/').substringAfterLast('\\')
        val cleaned = base.replace(Regex("[^A-Za-z0-9._-]"), "_").trim('_', '.')
        if (cleaned.isEmpty()) return "ssh_key_${System.currentTimeMillis()}"
        return cleaned
    }

    @Deprecated("FlutterActivity 基类在不同 Flutter 版本间变化，经典 API 更稳")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        when (requestCode) {
            REQUEST_PICK_KEY -> {
                handlePickKey(resultCode, data)
                return
            }
            REQUEST_PICK_KEY_DIR -> {
                handlePickKeyFolder(resultCode, data)
                return
            }
            REQUEST_SAVE_TEXT -> {
                handleSaveText(resultCode, data)
                return
            }
            REQUEST_PICK_TEXT -> Unit
            else -> {
                super.onActivityResult(requestCode, resultCode, data)
                return
            }
        }
        val result = pendingPick
        pendingPick = null
        if (result == null) return

        val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            result.success(null) // 用户取消：返回 null，不抛异常
            return
        }
        try {
            val known = contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1L
            if (known > MAX_BYTES) {
                result.error("too_large", "文件过大：$known 字节（上限 $MAX_BYTES）", null)
                return
            }
            val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                ?: throw IllegalStateException("无法打开所选文件（openInputStream 返回 null）")
            if (bytes.size > MAX_BYTES) {
                result.error("too_large", "文件过大：${bytes.size} 字节（上限 $MAX_BYTES）", null)
                return
            }
            result.success(String(bytes, Charsets.UTF_8))
        } catch (e: Exception) {
            result.error("read_failed", "读取文件失败：${e.message}", null)
        }
    }

    // ------------------------------------------------------------------
    // 原生 WebView 抓 Censys
    // ------------------------------------------------------------------

    /** 一次抓取的状态（跨多次 Handler 回调）。 */
    private class FetchState(
        val result: MethodChannel.Result,
        val url: String,
        val deadlineMs: Long,
    ) {
        var finished = false
        var webView: WebView? = null
        var proxyMode = "none"
        var sawChallenge = false
        var reloaded = false
        var lastLen = -1
        var stable = 0
        var lastPreview = ""
    }

    private fun startCensysFetch(
        result: MethodChannel.Result,
        query: String,
        proxyPort: Int?,
        timeoutMs: Long,
    ) {
        if (censysBusy) {
            result.error("busy", "上一次抓取还没结束，请稍等", null)
            return
        }
        censysBusy = true
        blockedHosts.clear()
        // WebView 必须在主线程创建
        mainHandler.post {
            val url = "https://platform.censys.io/api/search?q=" + Uri.encode(query)
            val state = FetchState(result, url, System.currentTimeMillis() + timeoutMs)
            try {
                val webView = buildCensysWebView()
                state.webView = webView
                if (proxyPort != null) {
                    applyProxyOverride(state, proxyPort) { ok ->
                        if (!ok) return@applyProxyOverride
                        webView.loadUrl(url)
                        pollCensys(state)
                    }
                    return@post
                }
                webView.loadUrl(url)
                pollCensys(state)
            } catch (e: Throwable) {
                finishCensys(state, error = "创建 WebView 失败：${e.message}")
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildCensysWebView(): WebView {
        // 注意：**不要** attach 到任何 View / setContentView —— Kotlin 版就是
        // 创建后不挂载，照样能过 Fastly 挑战。挂载反而引入尺寸/生命周期问题。
        val webView = WebView(this)
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            loadsImagesAutomatically = true
            blockNetworkImage = false
            userAgentString = CENSYS_UA
        }
        CookieManager.getInstance().apply {
            setAcceptCookie(true)
            // 三方 cookie 保留为 true，是刻意取舍而不是疏忽：
            // Censys 的登录是跨站 OAuth，accounts.google.com / github.com /
            // login.microsoftonline.com 各自在自己的域上设 cookie，关掉三方
            // cookie 会让「用 Google 账号登录 Censys」直接失败 —— 而登录正是
            // 这个 WebView 存在的唯一理由。
            // 风险面有限：cookie 的作用域仍是「设置它的那个域」，投毒页拿不到
            // censys.io 的会话。真正的防线是下面的 URL 白名单 + Dart 侧解析前的
            // JSON 形状校验，不是这个开关。
            setAcceptThirdPartyCookies(webView, true)
        }
        webView.webViewClient = object : WebViewClient() {
            // 空实现等于放行一切导航。一旦页面跳转或被投毒，那份 HTML 的
            // document.body.textContent 会被上层当 Censys JSON 解析，其中的
            // host:port 随后被引擎真实探测 —— 等于拿用户设备当端口扫描器。
            // 这里只放行抓取与登录必需的域，其余拦下。
            override fun shouldOverrideUrlLoading(
                view: WebView,
                request: WebResourceRequest,
            ): Boolean {
                val url = request.url
                val scheme = url.scheme?.lowercase().orEmpty()
                // about:blank / data: / blob: 是页面内部构造，不产生外部请求。
                if (scheme == "about" || scheme == "data" || scheme == "blob") return false
                val host = url.host?.lowercase().orEmpty()
                if (isAllowedHost(host)) return false
                // 拦截要有反馈：只有 Log.w 的话，用户看到的是「点了登录卡在白屏」，
                // 日志面板也看不到原因（它在 Dart 侧，读不到 logcat）。
                // 记下被拦的域，超时文案里带上，这样失败原因能直接被人看见。
                if (host.isNotEmpty() && blockedHosts.size < 5) blockedHosts += host
                Log.w(TAG, "blocked navigation: $url")
                return true
            }
        }
        return webView
    }

    /** 抓取与登录流程需要的域；子域用 `.<suffix>` 后缀匹配放行。 */
    private fun isAllowedHost(host: String): Boolean {
        if (host.isEmpty()) return false
        return ALLOWED_HOSTS.any { host == it || host.endsWith(".$it") }
    }

    /**
     * 给 WebView 内核设代理。
     *
     * [onDone] 只回调一次：true = 已生效，false = 失败（此时已把可读错误回给 Dart）。
     * 先试 `http://`，不支持再试 `socks://` —— 与 Kotlin 版一致（默认 scheme 是 http）。
     */
    private fun applyProxyOverride(
        state: FetchState,
        port: Int,
        onDone: (Boolean) -> Unit,
    ) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
            finishCensys(
                state,
                error = "当前系统 WebView 不支持代理覆盖（PROXY_OVERRIDE），无法控制浏览器内核的出口",
            )
            onDone(false)
            return
        }
        val schemes = listOf("http://127.0.0.1:$port", "socks://127.0.0.1:$port")
        var index = 0

        fun attempt() {
            if (state.finished) {
                onDone(false)
                return
            }
            if (index >= schemes.size) {
                finishCensys(state, error = "WebView 代理覆盖没有生效（http/socks 均无回调）")
                onDone(false)
                return
            }
            val rule = schemes[index++]
            val config = ProxyConfig.Builder().addProxyRule(rule).build()
            var called = false
            // 回调要在主线程执行：setProxyOverride 的 executor 决定回调线程
            val mainExecutor = java.util.concurrent.Executor { command -> command.run() }
            ProxyController.getInstance().setProxyOverride(
                config,
                mainExecutor,
            ) {
                if (called) return@setProxyOverride
                called = true
                state.proxyMode = rule
                onDone(true)
            }
            // 6s 没有回调就换下一种 scheme
            mainHandler.postDelayed({
                if (!called) {
                    called = true
                    attempt()
                }
            }, 6000)
        }
        attempt()
    }

    /** 轮询正文，直到拿到完整 JSON / 超时。 */
    private fun pollCensys(state: FetchState) {
        if (state.finished) return
        val webView = state.webView ?: return
        if (System.currentTimeMillis() > state.deadlineMs) {
            finishCensys(state, error = timeoutMessage(state))
            return
        }
        evalJs(webView, SLICE_HEAD_JS) { headRaw ->
            if (state.finished) return@evalJs
            val headText = decodeJsString(headRaw)
            if (headText.isNullOrBlank()) {
                mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                return@evalJs
            }
            val head: String = headText
            if (!head.trimStart().startsWith("{")) {
                state.lastPreview = head.take(PREVIEW_CHARS).replace('\n', ' ')
                if (looksChallenged(head)) state.sawChallenge = true
                // 拿到 Fastly clearance cookie 后 reload 一次：挑战通过时页面会自己
                // 重新请求并返回 JSON，但 WebView 不会自动重试当前文档。
                val cookie = CookieManager.getInstance().getCookie(state.url).orEmpty()
                if (cookie.contains(CLEARANCE_COOKIE)) state.sawChallenge = true
                if (!state.reloaded && cookie.contains(CLEARANCE_COOKIE)) {
                    state.reloaded = true
                    state.sawChallenge = false
                    state.stable = 0
                    state.lastLen = -1
                    webView.loadUrl(state.url)
                }
                mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                return@evalJs
            }
            // 看起来是 JSON：等长度稳定两轮再整段读，避免读到半截
            evalJs(webView, LENGTH_JS) { lenRaw ->
                if (state.finished) return@evalJs
                val total = decodeJsString(lenRaw)?.trim()?.toIntOrNull() ?: -1
                if (total <= 0) {
                    mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                    return@evalJs
                }
                if (total != state.lastLen) {
                    state.lastLen = total
                    state.stable = 0
                    mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                    return@evalJs
                }
                state.stable += 1
                if (state.stable < STABLE_ROUNDS) {
                    mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                    return@evalJs
                }
                readAll(webView, total, 0, StringBuilder(total)) { body ->
                    if (state.finished) return@readAll
                    if (body != null && body.trimEnd().endsWith("}")) {
                        finishCensys(state, json = body)
                    } else {
                        state.lastLen = -1
                        state.stable = 0
                        mainHandler.postDelayed({ pollCensys(state) }, POLL_MS)
                    }
                }
            }
        }
    }

    /**
     * 分片读回整段正文。
     *
     * 为什么必须分片：`evaluateJavascript` 的返回值会经 Binder 传输，超大字符串会被
     * 截断（实测 > 100KB 就开始丢），而 Censys 响应可能 500KB+。Kotlin 版用 6000
     * 字符一片，这里保持一致。
     */
    private fun readAll(
        webView: WebView,
        total: Int,
        start: Int,
        buffer: StringBuilder,
        onDone: (String?) -> Unit,
    ) {
        if (start >= total) {
            onDone(buffer.toString())
            return
        }
        val end = minOf(start + CHUNK, total)
        val js = SLICE_RANGE_JS.replace("@S", start.toString()).replace("@E", end.toString())
        evalJs(webView, js) { raw ->
            val part = decodeJsString(raw) ?: ""
            if (part.length != end - start) {
                onDone(null) // 读到空白/被截断：调用方下一轮重试
                return@evalJs
            }
            buffer.append(part)
            readAll(webView, total, end, buffer, onDone)
        }
    }

    private fun finishCensys(
        state: FetchState,
        json: String? = null,
        error: String? = null,
    ) {
        if (state.finished) return
        state.finished = true
        censysBusy = false
        val webView = state.webView
        state.webView = null
        if (json != null) {
            state.result.success(json)
        } else {
            state.result.error(
                "fetch_failed",
                error ?: "未知错误",
                mapOf(
                    "proxyMode" to state.proxyMode,
                    "sawChallenge" to state.sawChallenge,
                    "preview" to state.lastPreview,
                ),
            )
        }
        mainHandler.post {
            runCatching { webView?.stopLoading() }
            runCatching { webView?.destroy() }
        }
    }

    private fun timeoutMessage(state: FetchState): String = buildString {
        append("WebView 抓取超时（${TIMEOUT_MS / 1000}s）")
        if (state.sawChallenge) {
            append("，一直停在人机验证页（Fastly 挑战未通过：出口 IP 或 WebView 指纹被拒）")
        }
        if (blockedHosts.isNotEmpty()) {
            append("，被 URL 白名单拦下的域：${blockedHosts.joinToString("、")}")
            append("（登录流程可能需要它：把域加进 ALLOWED_HOSTS 再试）")
        }
        if (state.lastPreview.isNotBlank()) append("，最后页面开头：${state.lastPreview}")
    }

    private fun looksChallenged(body: String): Boolean {
        val lower = body.lowercase()
        return CHALLENGE_MARKS.any { lower.contains(it) }
    }

    private fun evalJs(webView: WebView, js: String, onResult: (String?) -> Unit) {
        try {
            webView.evaluateJavascript(js) { raw -> onResult(raw) }
        } catch (e: Throwable) {
            onResult(null)
        }
    }

    /** `evaluateJavascript` 返回的是 JSON 字面量（带引号与转义），这里解回原文。 */
    private fun decodeJsString(raw: String?): String? {
        if (raw == null || raw == "null" || raw.isEmpty()) return null
        return runCatching { JSONArray("[$raw]").getString(0) }.getOrElse { raw }
    }

    companion object {
        private const val TAG = "cytest"

        private const val REQUEST_PICK_TEXT = 4321
        private const val REQUEST_PICK_KEY = 4322
        private const val REQUEST_PICK_KEY_DIR = 4323
        private const val REQUEST_SAVE_TEXT = 4324

        /** 列目录时最多返回多少个文件：私钥目录通常只有几个，200 足够且不会卡 UI。 */
        private const val MAX_KEY_FILES = 200

        /** 私钥上限 64KB：OpenSSH 私钥几 KB，超过大概率选错了文件。 */
        private const val MAX_KEY_BYTES = 64L * 1024

        /** 单文件上限 5MB：proxyip 列表几百 KB 就到头，超大概率是选错了文件。 */
        private const val MAX_BYTES = 5L * 1024 * 1024

        // --- Censys 抓取参数（全部照搬 Kotlin CensysWebFetcher） ---
        private const val POLL_MS = 400L
        private const val STABLE_ROUNDS = 2
        private const val CHUNK = 6000
        private const val PREVIEW_CHARS = 300
        private const val TIMEOUT_MS = 25_000L
        private const val CLEARANCE_COOKIE = "_fs_ch_st_"

        /**
         * 抓取与登录流程必需的主机。
         *
         * 白名单偏宽是刻意的取舍：漏掉任何一个 OAuth 中转域，登录流程就会在
         * 中途被打断，而登录是这个 WebView 存在的唯一理由。所以这里的目标是
         * 「降低被导航到投毒页的概率」，不是「严格隔离」—— 真正的输入校验在
         * Dart 侧（解析前确认 JSON 形状，见 parseCsv / dominantAsn）。
         */
        private val ALLOWED_HOSTS = listOf(
            "censys.io",
            "accounts.google.com",
            // OAuth 中转常落在下面这些域：漏一个，登录就会在中途被拦成白屏。
            // 它们是「按后缀匹配」的，所以 google.com 一并覆盖 myaccount.google.com。
            "google.com",
            "googleusercontent.com",
            "gstatic.com",
            "github.com",
            "githubusercontent.com",
            "login.microsoftonline.com",
            "microsoftonline.com",
            "live.com",
            // Fastly / Cloudflare 的人机验证与中转
            "cloudflare.com",
            "fastly.net",
        )

        /** 与 Kotlin 版一致的 Android Chrome UA（不是桌面 UA：原生 WebView 用它反而更像真机）。 */
        private const val CENSYS_UA =
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36"

        /** 先取 `<pre>`（JSON 会被 Chrome 渲染进 pre），没有再退回 body。 */
        private const val TEXT_EXPR =
            "var p=document.querySelector('pre');" +
                "var t=p?p.textContent:(document.body?document.body.textContent:'');"

        private val SLICE_HEAD_JS =
            "(function(){try{$TEXT_EXPR" + "return t.slice(0,4096)}catch(e){return ''}})()"

        private val LENGTH_JS =
            "(function(){try{$TEXT_EXPR" + "return t.length}catch(e){return -1}})()"

        private val SLICE_RANGE_JS =
            "(function(){try{$TEXT_EXPR" + "return t.slice(@S,@E)}catch(e){return ''}})()"

        /** Fastly 挑战页特征（来自项目记忆 e2088dd）。 */
        private val CHALLENGE_MARKS = listOf(
            "/_fs-ch-",
            "fst-post-back",
            "_fs_ch_st",
            "just a moment",
            "checking your browser",
        )
    }
}
