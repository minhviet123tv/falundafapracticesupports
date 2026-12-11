import 'dart:async';

import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../common/app_webview_config.dart';

/// Xem video học viên tập mẫu trong app.
///
/// Giữ màn hình sáng khi video đang chạy. Hết video, hoặc thoát trang,
/// thì cho phép máy khóa màn hình như bình thường.
class DemoVideoWatchPage extends StatefulWidget {
  final String url;
  final String title;

  const DemoVideoWatchPage({
    required this.url,
    required this.title,
    super.key,
  });

  @override
  State<DemoVideoWatchPage> createState() => _DemoVideoWatchPageState();
}

class _DemoVideoWatchPageState extends State<DemoVideoWatchPage> {
  late final WebViewController _controller;
  int _progress = 0;
  bool _screenHeld = false;

  @override
  void initState() {
    super.initState();
    final controller = AppWebViewConfig.createController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (int progress) {
            if (!mounted) return;
            setState(() => _progress = progress);
          },
          onPageFinished: (String url) {
            unawaited(_onPageFinished());
          },
        ),
      )
      ..addJavaScriptChannel(
        'PlaybackState',
        onMessageReceived: (JavaScriptMessage message) {
          if (!mounted) return;
          final state = message.message.toLowerCase();
          if (state == 'play') {
            unawaited(_setScreenHeld(true));
          } else if (state == 'ended') {
            unawaited(_setScreenHeld(false));
          }
        },
      );
    _controller = controller;
    unawaited(_open());
    // Giữ sáng ngay khi vào trang, kể cả trước khi trang báo sự kiện play.
    unawaited(_setScreenHeld(true));
  }

  Future<void> _open() async {
    await AppWebViewConfig.applyPlatformSettings(
      _controller,
      optimizeForEmbeddedVideo: true,
      allowsBackForwardNavigationGestures: false,
    );
    if (!mounted) return;
    await AppWebViewConfig.enableEmbeddedVideoFullscreen(_controller, context);
    await _controller.loadRequest(Uri.parse(widget.url));
  }

  Future<void> _onPageFinished() async {
    if (!mounted) return;
    await AppWebViewConfig.enableEmbeddedVideoFullscreen(_controller, context);
    await _injectPlaybackTracking();
  }

  Future<void> _injectPlaybackTracking() async {
    try {
      await _controller.runJavaScript('''
        (() => {
          if (window.__fdDemoWakeInstalled) return;
          window.__fdDemoWakeInstalled = true;

          const send = (value) => {
            try {
              if (window.PlaybackState && window.PlaybackState.postMessage) {
                window.PlaybackState.postMessage(value);
              }
            } catch (e) {}
          };

          const collect = (root, out) => {
            if (!root || !root.querySelectorAll) return;
            root.querySelectorAll('video').forEach((node) => out.push(node));
            root.querySelectorAll('*').forEach((el) => {
              if (el.shadowRoot) collect(el.shadowRoot, out);
            });
          };

          const videos = () => {
            const out = [];
            collect(document, out);
            document.querySelectorAll('iframe').forEach((frame) => {
              try {
                if (frame.contentDocument) collect(frame.contentDocument, out);
              } catch (e) {}
            });
            return out;
          };

          const anyPlaying = () => videos().some((video) => !video.paused && !video.ended);

          const bind = (video) => {
            if (!video || video.__fdDemoWakeBound) return;
            video.__fdDemoWakeBound = true;
            const onPlay = () => send('play');
            video.addEventListener('play', onPlay);
            video.addEventListener('playing', onPlay);
            video.addEventListener('ended', () => {
              if (!anyPlaying()) send('ended');
            });
          };

          const scan = () => videos().forEach(bind);
          scan();
          const observer = new MutationObserver(scan);
          observer.observe(document.documentElement, {
            childList: true,
            subtree: true,
          });
          window.setInterval(scan, 1500);
          if (anyPlaying()) send('play');
        })();
      ''');
    } catch (_) {
      // Trang đang đóng hoặc chưa sẵn sàng.
    }
  }

  Future<void> _setScreenHeld(bool held) async {
    if (!mounted && held) return;
    if (_screenHeld == held) return;
    _screenHeld = held;
    if (held) {
      await WakelockPlus.enable();
      if (!mounted) {
        _screenHeld = false;
        await WakelockPlus.disable();
      }
    } else {
      await WakelockPlus.disable();
    }
  }

  @override
  void dispose() {
    _screenHeld = false;
    unawaited(WakelockPlus.disable());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: Colors.black87,
        title: Text(
          widget.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          WebViewWidget(controller: _controller),
          if (_progress < 100)
            Align(
              alignment: Alignment.topCenter,
              child: LinearProgressIndicator(value: _progress / 100),
            ),
        ],
      ),
    );
  }
}
