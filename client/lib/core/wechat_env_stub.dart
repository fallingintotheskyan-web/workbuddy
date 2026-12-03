/// Non-web stub for [isWechatBrowser].
///
/// Selected by conditional import on every non-JS target (Android/iOS/macOS/
/// Windows/Linux), where there is no WeChat in-app browser and no
/// `dart:js_interop`. Native platforms keep the normal muted-autoplay behaviour.
bool isWechatBrowser() => false;
