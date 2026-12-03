import 'package:web/web.dart' as web;

/// Web implementation of [isWechatBrowser].
///
/// WeChat's built-in browser (MicroMessenger) imposes the strictest autoplay
/// policy of any mobile browser: even muted `<video>` playback can be blocked,
/// and a rejected `play()` easily surfaces as an error / black frame. We detect
/// it BEFORE creating any player so the idle screen can skip video entirely.
///
/// `navigator.userAgent` is the authoritative signal. `web/index.html` also
/// sets `window.__CLASSROOM_IS_WECHAT__` for its DOM/CSS-level guards, so the
/// two layers stay consistent.
bool isWechatBrowser() {
  try {
    final String ua = web.window.navigator.userAgent;
    return ua.toLowerCase().contains('micromessenger');
  } catch (_) {
    // Fail-safe: if the UA cannot be read (locked-down WebView), skip the
    // decorative video entirely. Showing the static cover is always safe;
    // attempting autoplay in an unknown WebView is what causes black frames.
    return true;
  }
}
