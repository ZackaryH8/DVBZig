# The WebView bridge is called by name from JavaScript.
-keepclassmembers class io.github.zackaryh8.dvbzig.tv.** {
    @android.webkit.JavascriptInterface <methods>;
}
