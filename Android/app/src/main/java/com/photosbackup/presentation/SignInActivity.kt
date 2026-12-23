package com.photosbackup.presentation

import android.annotation.SuppressLint
import android.net.http.SslError
import android.os.Bundle
import android.view.WindowManager
import android.webkit.*
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.*
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.lifecycleScope
import com.photosbackup.data.AutomaticSchedule
import com.photosbackup.data.GoogleAuth
import com.photosbackup.data.Store
import com.photosbackup.domain.Policy
import kotlinx.coroutines.*

class SignInActivity : ComponentActivity() {
    companion object {
        /** The account "Sign in again" was asked for; absent when adding one. */
        const val EXPECTED_EMAIL = "expected-email"
    }

    private var web: WebView? = null
    private var checking = false
    private var ownsConnection = false
    private var signedIn = false
    private var message by
        mutableStateOf("Sign in on Google's page. Your password stays with Google.")
    private var job: Job? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (!Store.get(this).beginConnection()) {
            finish()
            return
        }
        ownsConnection = true
        intent.getStringExtra(EXPECTED_EMAIL)?.let {
            message = "Sign in as $it on Google's page. Your password stays with Google."
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        WebView.setWebContentsDebuggingEnabled(false)
        CookieManager.getInstance().removeAllCookies(null)
        setContent {
            BackupTheme {
                SignInLayout(message = message, onCancel = { finish() }) { webModifier ->
                        AndroidView(
                            factory = { context ->
                                WebView(context).apply {
                                    web = this
                                    settings.javaScriptEnabled = true
                                    settings.domStorageEnabled = true
                                    settings.allowFileAccess = false
                                    settings.allowContentAccess = false
                                    settings.mixedContentMode =
                                        WebSettings.MIXED_CONTENT_NEVER_ALLOW
                                    settings.setSupportMultipleWindows(false)
                                    settings.javaScriptCanOpenWindowsAutomatically = false
                                    settings.saveFormData = false
                                    CookieManager.getInstance()
                                        .setAcceptThirdPartyCookies(this, false)
                                    webViewClient =
                                        object : WebViewClient() {
                                            override fun shouldOverrideUrlLoading(
                                                view: WebView,
                                                request: WebResourceRequest,
                                            ): Boolean =
                                                !Policy.allowedGoogleUrl(request.url.toString())

                                            override fun shouldInterceptRequest(
                                                view: WebView,
                                                request: WebResourceRequest,
                                            ): WebResourceResponse? {
                                                return if (
                                                    Policy.allowedGoogleResource(
                                                        request.url.toString()
                                                    )
                                                )
                                                    null
                                                else
                                                    WebResourceResponse(
                                                        "text/plain",
                                                        "UTF-8",
                                                        java.io.ByteArrayInputStream(byteArrayOf()),
                                                    )
                                            }

                                            override fun onReceivedSslError(
                                                view: WebView,
                                                handler: SslErrorHandler,
                                                error: SslError,
                                            ) {
                                                handler.cancel()
                                                message =
                                                    "Google's secure page could not be verified."
                                            }

                                            override fun onPageFinished(
                                                view: WebView,
                                                url: String,
                                            ) {
                                                checkCookie()
                                            }
                                        }
                                    loadUrl("https://accounts.google.com/EmbeddedSetup")
                                }
                            },
                            modifier = webModifier,
                        )
                }
            }
        }
        job =
            lifecycleScope.launch {
                while (isActive) {
                    delay(1500)
                    checkCookie()
                }
            }
    }

    private fun checkCookie() {
        if (checking) return
        val token =
            CookieManager.getInstance()
                .getCookie("https://accounts.google.com")
                ?.split(';')
                ?.map { it.trim().split('=', limit = 2) }
                ?.firstOrNull { it.size == 2 && it[0] == "oauth_token" }
                ?.get(1) ?: return
        checking = true
        web?.stopLoading()
        message = "Checking your Google Photos account…"
        lifecycleScope.launch {
            try {
                val auth =
                    withContext(Dispatchers.IO) {
                        GoogleAuth.exchange(token).also { require(GoogleAuth.validate(it)) }
                    }
                val store = Store.get(this@SignInActivity)
                val account = store.connect(auth)
                signedIn = true
                val expected = intent.getStringExtra(EXPECTED_EMAIL)
                // Google's page lets any account sign in; the address decides which one this was.
                if (expected != null && account.id != Policy.accountKey(expected))
                    store.update {
                        it.copy(notice = "Signed in to ${account.email}, not $expected, which was not changed.")
                    }
                finish()
            } catch (e: Exception) {
                message =
                    "Google Photos did not accept this sign-in. Close and retry, or use advanced credentials in Settings."
            } finally {
                CookieManager.getInstance().removeAllCookies(null)
                CookieManager.getInstance().flush()
            }
        }
    }

    override fun onDestroy() {
        if (ownsConnection) Store.get(this).endConnection()
        // Only now: a run does not start while a sign-in holds the accounts.
        if (signedIn) AutomaticSchedule.triggerLater(this, fromPerson = true)
        job?.cancel()
        web?.apply {
            stopLoading()
            clearHistory()
            clearCache(true)
            destroy()
        }
        web = null
        CookieManager.getInstance().removeAllCookies(null)
        CookieManager.getInstance().flush()
        WebStorage.getInstance().deleteAllData()
        super.onDestroy()
    }
}
