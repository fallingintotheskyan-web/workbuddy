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
/// Degradation strategy (ordered from strictest to normal browsers):
///
///  1. **WeChat in-app browser** (`MicroMessenger` in the UA): we never create
///     a [Player] at all, so there is no `<video>` element, no `play()` call and
///     no autoplay rejection. The static cover is shown from the first frame.
///  2. **Any playback / load error**: `player.stream.error` (media_kit's
///     equivalent of a video `onError`) and `web/index.html`'s DOM `error`
///     capture listener both hide the video. No error text is ever rendered.
///  3. **Normal browsers**: `PlayerConfiguration(muted: true)` makes media_kit
///     create the `<video>` element already muted BEFORE `play()`. We deliberately
///     NEVER call `setVolume` — media_kit's WebPlayer.setVolume explicitly
///     unmutes the element first, which would break autoplay again.
///
/// The static cover is the bottom layer of a [Stack], so hiding/removing the
/// video simply reveals the dark gradient beneath it: no black frame, no popup.
/// The bottom "开始录音" button lives in its own fixed [Padding] outside the
/// video area, so it is unaffected by any video state.
class IdlePage extends StatefulWidget {
  const IdlePage({super.key});

  @override
  State<IdlePage> createState() => _IdlePageState();
}

class _IdlePageState extends State<IdlePage> {
  Player? _player;
  VideoController? _controller;
  StreamSubscription<String>? _errorSubscription;
  IdleVideoConfig? _config;
  bool _ready = false;
  bool _videoFailed = false;

  /// True inside WeChat's built-in browser. In that case no player is created.
  bool _isWechat = false;

  @override
  void initState() {
    super.initState();
    _isWechat = isWechatBrowser();
    if (_isWechat) {
      // Hard bypass: no <video>, no play(), no autoplay DOMException.
      // The cover is already the bottom layer of the Stack — nothing to set up.
      return;
    }
    unawaited(_initialize());
  }

  @override
  void dispose() {
    unawaited(_errorSubscription?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _initialize() async {
    if (mounted) {
      setState(() {
        _videoFailed = false;
        _ready = false;
      });
    }

    final IdleVideoConfig config = await IdleVideoConfig.load();
    if (!mounted) return;
    _config = config;

    // Missing bundled asset: degrade silently instead of showing an error card.
    if (config.isAsset) {
      try {
        await rootBundle.load(config.value);
      } catch (_) {
        _degradeSilently();
        return;
      }
    }

    await _errorSubscription?.cancel();
    await _player?.dispose();

    Player? player;
    try {
      // `muted: true` sets <video muted> at element creation, BEFORE play().
      player = Player(configuration: const PlayerConfiguration(muted: true));
      final VideoController controller = VideoController(player);

      // Playback / load errors are used ONLY to reveal the static cover.
      // They must never be surfaced as an error message in the UI.
      _errorSubscription = player.stream.error.listen((_) => _degradeSilently());

      await player.setPlaylistMode(PlaylistMode.loop);
      await player.open(Media(config.uri), play: false);
      try {
        await player.play();
      } catch (_) {
        // Swallow play() exceptions; the error stream above handles fallback.
        _degradeSilently();
        await player.dispose();
        return;
      }

      if (!mounted) {
        await player.dispose();
        return;
      }
      setState(() {
        _player = player;
        _controller = controller;
        _ready = true;
      });
    } catch (_) {
      await player?.dispose();
      _degradeSilently();
    }
  }

  /// Hide the video and reveal the static cover, without any visible error text.
  void _degradeSilently() {
    if (!mounted) return;
    setState(() {
      _ready = false;
      _videoFailed = true;
    });
  }

  Future<void> _startRecording() async {
    // In WeChat (and on any failure) _player is null: all calls are no-ops, so
    // the button still navigates to the recorder. This is the core feature and
    // it must never depend on the decorative video.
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
      _degradeSilently();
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
    final bool showVideo =
        !_isWechat && _ready && !_videoFailed && _controller != null;
    // Bottom layer is ALWAYS the static dark-gradient cover. If the video is
    // absent (WeChat), still loading, or hidden by an error, the cover simply
    // shows through — no black frame and no red error card.
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        const _IdleCover(),
        if (showVideo) _buildVideoWidget(),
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

/// Static poster shown in WeChat, while the video is unavailable, or when the
/// browser refuses autoplay. Purely decorative — no error text, no retry button.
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
