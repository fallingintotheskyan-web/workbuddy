import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../config/idle_video_config.dart';
import '../../core/app_config.dart';
import '../../core/app_theme.dart';
import '../../core/wechat_env_stub.dart'
    if (dart.library.js_interop) '../../core/wechat_env_web.dart';
import '../recording/recording_page.dart';

/// Idle screen: a dark backdrop, a centered letterboxed video (like a gallery
/// player), and one large call to action that is ALWAYS visible and tappable.
///
/// Degradation strategy:
///
///  1. **WeChat in-app browser** (`MicroMessenger` in the UA): no [Player] is
///     created at all, so there is no `<video>`, no `play()` and no autoplay
///     rejection. The static cover shows from the first frame and the video
///     stays hidden (CSS backstop in `web/index.html`).
///  2. **Normal browsers, muted autoplay succeeds**: the video plays as usual.
///  3. **Normal browsers, autoplay blocked**: we KEEP the video widget on
///     screen (paused first frame) and show a centered "点击播放" overlay.
///     Tapping it calls `play()` inside a real user gesture, which is always
///     allowed. We never hide the video just because autoplay was refused.
///  4. **Genuine media load/decode failure (or missing asset)**: fall back to
///     the static cover. This is the ONLY case where a normal browser hides
///     the video.
///
/// Muting is guaranteed in three layers: `PlayerConfiguration(muted: true)`
/// makes media_kit set `<video muted>` at element creation; we NEVER call
/// `setVolume` (the Web backend unmutes first, which breaks autoplay); and
/// `web/index.html` forces muted/volume=0 on every `play()` call.
///
/// The bottom "开始录音" button lives in its own fixed [Padding] outside the
/// video area, so it is unaffected by any video state or overlay.
class IdlePage extends StatefulWidget {
  const IdlePage({super.key});

  @override
  State<IdlePage> createState() => _IdlePageState();
}

class _IdlePageState extends State<IdlePage> {
  Player? _player;
  VideoController? _controller;
  StreamSubscription<String>? _errorSubscription;
  StreamSubscription<bool>? _playingSubscription;
  Timer? _autoplayCheckTimer;
  IdleVideoConfig? _config;
  bool _ready = false;

  /// True only for a genuine load/decode failure -> static cover.
  bool _videoFailed = false;

  /// True when muted autoplay did not start -> "点击播放" overlay on the video.
  bool _showTapToPlay = false;

  /// True inside WeChat's built-in browser. No player is created there.
  bool _isWechat = false;

  @override
  void initState() {
    super.initState();
    _isWechat = isWechatBrowser();
    if (_isWechat) {
      // Hard bypass: no <video>, no play(), no autoplay DOMException.
      return;
    }
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _autoplayCheckTimer?.cancel();
    unawaited(_errorSubscription?.cancel());
    unawaited(_playingSubscription?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _initialize() async {
    if (mounted) {
      setState(() {
        _videoFailed = false;
        _showTapToPlay = false;
        _ready = false;
      });
    }

    final IdleVideoConfig config = await IdleVideoConfig.load();
    if (!mounted) return;
    _config = config;

    // Missing bundled asset: there is no video to keep, so show the cover.
    if (config.isAsset) {
      try {
        await rootBundle.load(config.value);
      } catch (_) {
        _degradeSilently();
        return;
      }
    }

    await _errorSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _player?.dispose();

    Player? player;
    try {
      // `muted: true` sets <video muted> at element creation, BEFORE play().
      // NEVER call setVolume(): media_kit's Web backend explicitly unmutes the
      // element first, which would break muted autoplay again.
      player = Player(configuration: const PlayerConfiguration(muted: true));
      final VideoController controller = VideoController(player);

      // A genuine load/decode error is the ONLY reason to hide the video.
      // Autoplay rejections are swallowed in web/index.html and never land
      // here; if one does slip through, show the tap-to-play overlay instead.
      _errorSubscription = player.stream.error.listen((String message) {
        if (_isAutoplayMessage(message)) {
          _showPlayOverlay();
        } else {
          _degradeSilently();
        }
      });

      // `playing` is driven by the real DOM onPlay/onPlaying events. It is
      // used to clear the overlay as soon as playback actually starts (either
      // automatically or after the user taps). We deliberately do NOT show
      // the overlay from `false` events here: open(play:false) and looping can
      // emit transient pauses, which would make the overlay flicker.
      _playingSubscription = player.stream.playing.listen((bool playing) {
        if (playing && mounted && _showTapToPlay) {
          setState(() => _showTapToPlay = false);
        }
      });

      await player.setPlaylistMode(PlaylistMode.loop);
      await player.open(Media(config.uri), play: false);
      try {
        await player.play();
      } catch (_) {
        // Never hide the video because of a rejected play(). The timer below
        // and the playing stream handle the overlay instead.
      }

      if (!mounted) {
        await player.dispose();
        return;
      }
      setState(() {
        _player = player;
        _controller = controller;
        _ready = true;
        _showTapToPlay = false;
      });

      // A rejected autoplay fires NO DOM event, so check once shortly after
      // startup. If the element is still paused, show the tap-to-play overlay
      // while KEEPING the video widget visible underneath.
      _autoplayCheckTimer?.cancel();
      _autoplayCheckTimer = Timer(const Duration(milliseconds: 900), () {
        if (!mounted || _videoFailed || _isWechat) return;
        final Player? current = _player;
        if (current != null && !current.state.playing && !_showTapToPlay) {
          setState(() => _showTapToPlay = true);
        }
      });
    } catch (_) {
      await player?.dispose();
      _degradeSilently();
    }
  }

  /// Autoplay-related DOMException messages must NOT hide the video.
  bool _isAutoplayMessage(String message) {
    final String value = message.toLowerCase();
    return value.contains('notallowed') ||
        value.contains('abort') ||
        value.contains('play()') ||
        value.contains('interrupted by a call to pause') ||
        value.contains("didn't interact") ||
        value.contains('user gesture') ||
        value.contains('autoplay');
  }

  /// Keep the video on screen and show the centered "点击播放" overlay.
  void _showPlayOverlay() {
    if (!mounted || _isWechat || _videoFailed) return;
    if (!_showTapToPlay) setState(() => _showTapToPlay = true);
  }

  /// Hide video only for a genuine media failure (or WeChat / missing asset).
  void _degradeSilently() {
    if (!mounted) return;
    setState(() {
      _ready = false;
      _videoFailed = true;
      _showTapToPlay = false;
    });
  }

  /// Runs inside a real user tap: muted playback is then guaranteed to start.
  Future<void> _resumePlayback() async {
    try {
      await _player?.play();
    } catch (_) {
      // A rejection must never produce a visible error; the overlay comes back.
    }
    if (!mounted) return;
    setState(() => _showTapToPlay = false);
    // If the browser still refuses, restore the overlay (never hide video).
    Timer(const Duration(milliseconds: 1200), () {
      if (!mounted || _videoFailed) return;
      final Player? current = _player;
      if (current != null && !current.state.playing && !_showTapToPlay) {
        setState(() => _showTapToPlay = true);
      }
    });
  }

  Future<void> _startRecording() async {
    // In WeChat (and on any failure) _player is null: all calls are no-ops, so
    // the button still navigates to the recorder. This is the core feature and
    // it must never depend on the decorative video or its overlay.
    try {
      await _player?.pause();
    } catch (_) {
      // A pause/play race must never surface an error to the user.
    }
    if (!mounted) return;
    final String? savedPath = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(builder: (_) => const RecordingPage()),
    );
    if (!mounted) return;
    if (savedPath != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('录音已保存至：$savedPath')),
      );
    }
    try {
      await _player?.play();
    } catch (_) {
      _showPlayOverlay();
    }
  }

  /// The video is shown at its natural aspect ratio, so a 90° override needs a
  /// portrait box.
  double get _videoAspect {
    final int rotation = _config?.rotation ?? 0;
    return (rotation == 90 || rotation == 270) ? 9 / 16 : 16 / 9;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        minimum: const EdgeInsets.only(bottom: 8),
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 18, 24, 10),
              child: _buildHeader(),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Center(
                  child: AspectRatio(
                    aspectRatio: _videoAspect,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: _buildVideoArea(),
                    ),
                  ),
                ),
              ),
            ),
            // Fixed, independent of the video area — always visible & tappable.
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: _buildStartButton(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildVideoArea() {
    // In normal browsers the video widget is kept on screen for as long as we
    // have a controller. Only WeChat and genuine media failures remove it.
    final bool showVideo =
        !_isWechat && _ready && !_videoFailed && _controller != null;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        const _IdleCover(),
        if (showVideo) _buildVideoWidget(),
        if (showVideo && _showTapToPlay) _buildTapToPlayOverlay(),
      ],
    );
  }

  Widget _buildVideoWidget() {
    final Video video = Video(
      controller: _controller!,
      fit: BoxFit.contain,
      fill: Colors.black,
      controls: NoVideoControls,
      wakelock: false,
    );
    final int turns = _config?.quarterTurns ?? 0;
    return turns == 0 ? video : RotatedBox(quarterTurns: turns, child: video);
  }

  /// Centered, tappable overlay shown when muted autoplay was blocked. The
  /// video widget stays mounted underneath, so a tap starts real playback.
  Widget _buildTapToPlayOverlay() {
    return Positioned.fill(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _resumePlayback,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.42),
          ),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppTheme.accent.withValues(alpha: 0.94),
                    boxShadow: <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.4),
                        blurRadius: 18,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    size: 42,
                    color: Color(0xFF052622),
                  ),
                ),
                const SizedBox(height: 14),
                const Text(
                  '点击播放',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                    letterSpacing: 1,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '视频已静音 · 点击后开始播放',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Colors.white.withValues(alpha: 0.72),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Row(
      children: <Widget>[
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
          ),
          child: const Icon(Icons.graphic_eq_rounded, color: AppTheme.accent),
        ),
        const SizedBox(width: 12),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              kAppName,
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
              ),
            ),
            Text(
              '实时字幕 · 边听边记',
              style: TextStyle(
                fontSize: 12.5,
                color: Colors.white.withValues(alpha: 0.62),
                letterSpacing: 0.4,
              ),
            ),
          ],
        ),
        const Spacer(),
      ],
    );
  }

  Widget _buildStartButton() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: 64,
              child: FilledButton.icon(
                onPressed: _startRecording,
                icon: const Icon(Icons.mic_rounded, size: 26),
                label: const Text(
                  '开始录音',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: 1),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                  foregroundColor: const Color(0xFF052622),
                  shape: const StadiumBorder(),
                  elevation: 0,
                ),
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              '点击开始录音，实时生成字幕与翻译',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.white54),
            ),
          ],
        ),
      ),
    );
  }
}

/// Static poster shown in WeChat, while the video is unavailable, or on a
/// genuine media load failure. Purely decorative — no error text, no retry
/// button. In normal browsers where autoplay is merely blocked, the video
/// (with a tap-to-play overlay) is shown instead of this cover.
class _IdleCover extends StatelessWidget {
  const _IdleCover();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(-0.35, -0.45),
          radius: 1.15,
          colors: <Color>[Color(0xFF12333A), Color(0xFF081418), Color(0xFF030608)],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white.withValues(alpha: 0.05),
                border: Border.all(color: AppTheme.accent.withValues(alpha: 0.45)),
              ),
              child: const Icon(
                Icons.graphic_eq_rounded,
                size: 36,
                color: AppTheme.accent,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              kAppName,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '轻触下方按钮，开始实时速记',
              style: TextStyle(
                fontSize: 12,
                color: Colors.white.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
