import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:webview_flutter/webview_flutter.dart';

import '../controller_app/link_internet_sachchuyenphapluan_quocte.dart';
import '../common/app_language_sync.dart';
import '../common/app_webview_config.dart';
import '../common/book_reading_placement_dialog.dart';
import '../common/book_webview_scroll_helper.dart';
import '../common/book_webview_state_store.dart';
import '../common/browser_helper.dart';
import '../common/compact_web_url_bar.dart';
import '../common/language_menu_order.dart';
import '../common/webview_immersive_mixin.dart';

/// Trang Book: đọc Chuyển Pháp Luân online theo [LanguageNameOfChuyenPhapLuan].
class ChuyenPhapLuanWebview extends StatefulWidget {
  static const String routeName = 'ChuyenPhapLuanWebview_routeName';

  @override
  State<ChuyenPhapLuanWebview> createState() => _ChuyenPhapLuanWebviewState();
}

class _ChuyenPhapLuanWebviewState extends State<ChuyenPhapLuanWebview>
    with
        WidgetsBindingObserver,
        SingleTickerProviderStateMixin,
        WebviewImmersiveMixin {
  static const String _prefsLanguageKey = 'LanguageNameOfChuyenPhapLuan';
  final double _border10 = 10.0;
  static const int _maxHistoryEntries = 80;

  late final WebViewController _controller;
  late LanguageNameOfChuyenPhapLuan _language;
  int progressLoadWeb = 0;

  BookReadingState _readingState = BookReadingState.empty();
  String? _currentUrl;
  Timer? _scrollSaveDebounce;
  bool _isRestoringScroll = false;
  String? _preserveScrollForUrlKey;
  bool _restoreScrollAfterFinish = false;
  bool _landscapeLocked = false;

  String get _languageCode => _language.name;

  /// Trang Book được xoay ngang để dòng chữ rộng hơn. Các tab khác vẫn khóa dọc.
  Future<void> _allowReadingOrientations() {
    return SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  Future<void> _restorePortrait() {
    return SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }

  /// Nút trên AppBar: khóa ngang để đọc. Bấm lại hoặc thoát trang thì về dọc,
  /// sau đó xoay máy vẫn theo cảm biến như khi vừa mở Book.
  Future<void> _toggleReadingOrientation() async {
    if (_landscapeLocked) {
      setState(() => _landscapeLocked = false);
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 280));
      if (!mounted || _landscapeLocked) return;
      await _allowReadingOrientations();
      return;
    }
    setState(() => _landscapeLocked = true);
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_allowReadingOrientations());
    WidgetsBinding.instance.addObserver(this);
    initImmersive();
    _language = LanguageNameOfChuyenPhapLuan.english;

    final WebViewController controller = AppWebViewConfig.createController();
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (int progress) {
            setState(() {
              progressLoadWeb = progress;
            });
          },
          onPageStarted: (String url) {
            final leaving = _currentUrl;
            if (leaving != null &&
                leaving.isNotEmpty &&
                !BookWebViewScrollHelper.urlsMatch(leaving, url)) {
              unawaited(_captureScrollForUrl(leaving));
            }
            final destKey = BookWebViewScrollHelper.normalizeUrlKey(url);
            final preserve = _preserveScrollForUrlKey != null &&
                _preserveScrollForUrlKey == destKey;
            if (preserve) {
              _preserveScrollForUrlKey = null;
            } else if (!_restoreScrollAfterFinish) {
              _readingState = _readingState.withoutScrollForUrl(destKey);
            }
            onImmersivePageStarted();
          },
          onPageFinished: (String url) {
            unawaited(_onPageFinished(url));
          },
          onWebResourceError: (WebResourceError error) {
            debugPrint('WebView error: ${error.description}');
          },
          onNavigationRequest: (NavigationRequest request) {
            if (request.url.startsWith('https://www.youtube.com/')) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onUrlChange: (UrlChange change) {
            final url = change.url;
            if (url != null && url.isNotEmpty) {
              _currentUrl = url;
            }
          },
        ),
      )
      ..addJavaScriptChannel(
        'ScrollReporter',
        onMessageReceived: (JavaScriptMessage message) {
          _onScrollReported(message.message);
        },
      )
      ..addJavaScriptChannel(
        'Toaster',
        onMessageReceived: (JavaScriptMessage message) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(message.message)),
          );
        },
      );

    _controller = controller;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadSavedLanguageAndOpen();
      if (!mounted) return;
      await BookReadingPlacementDialog.showIfNeeded(
        context,
        languageCode: _language.name,
      );
    });
  }

  void _onScrollReported(String message) {
    if (!mounted) return;
    if (!_isRestoringScroll) {
      BookWebViewScrollHelper.cancelPendingRestoresOnUserScroll();
    }
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map) return;
      final url = decoded['url'];
      final y = decoded['y'];
      final ratio = decoded['ratio'];
      if (url is! String || url.isEmpty) return;
      if (y is! num) return;

      if (!_isRestoringScroll) {
        handleImmersiveScrollReport(message);
      }

      if (_isRestoringScroll) return;

      final position = BookScrollPosition(
        scrollY: y.toDouble(),
        scrollRatio: ratio is num ? ratio.clamp(0.0, 1.0).toDouble() : 0,
      );
      if (position.scrollY <= 0 && position.scrollRatio <= 0) return;

      _currentUrl = url;
      _readingState = _readingState.withScrollForUrl(
        BookWebViewScrollHelper.normalizeUrlKey(url),
        position,
      );
      _schedulePersist();
    } catch (e) {
      debugPrint('Scroll report parse error: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      unawaited(_flushReadingState());
    }
  }

  Future<void> _loadSavedLanguageAndOpen() async {
    await AppWebViewConfig.applyPlatformSettings(
      _controller,
      allowsBackForwardNavigationGestures: false,
    );
    final shared = await SharedPreferences.getInstance();
    final savedName = shared.getString(_prefsLanguageKey) ?? 'english';
    try {
      _language = LanguageNameOfChuyenPhapLuan.values.byName(savedName);
    } catch (_) {
      _language = LanguageNameOfChuyenPhapLuan.english;
    }
    await _loadReadingStateAndOpenUrl();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _loadReadingStateAndOpenUrl() async {
    _readingState = await BookWebViewStateStore.load(_languageCode);

    final defaultUrl = _language.urlChuyenPhapLuan;
    var urlToLoad = _readingState.lastUrl ?? defaultUrl;

    var history = List<String>.from(_readingState.history);
    var historyIndex = _readingState.historyIndex;

    if (history.isEmpty) {
      history = <String>[urlToLoad];
      historyIndex = 0;
    } else {
      final existing = BookWebViewScrollHelper.historyIndexOf(history, urlToLoad);
      if (existing >= 0) {
        urlToLoad = history[existing];
        historyIndex = existing;
      } else {
        history.add(urlToLoad);
        historyIndex = history.length - 1;
      }
    }

    _readingState = _readingState.withNavigation(
      url: urlToLoad,
      history: history,
      historyIndex: historyIndex,
    );
    _currentUrl = urlToLoad;

    _preserveScrollForUrlKey =
        BookWebViewScrollHelper.normalizeUrlKey(urlToLoad);
    _restoreScrollAfterFinish = BookWebViewScrollHelper.scrollForUrl(
          _readingState.scrollByUrl,
          urlToLoad,
        ) !=
        null;

    await _controller.loadRequest(Uri.parse(urlToLoad));
  }

  Future<void> _onPageFinished(String url) async {
    if (!mounted || url.isEmpty) return;

    final resolvedUrl =
        await BookWebViewScrollHelper.readPageUrl(_controller) ??
            await _controller.currentUrl() ??
            url;
    _commitUrlToHistory(resolvedUrl);
    _isRestoringScroll = true;
    try {
      await installImmersivePageChrome(_controller);

      final saved = BookWebViewScrollHelper.scrollForUrl(
        _readingState.scrollByUrl,
        resolvedUrl,
      );
      if (_restoreScrollAfterFinish && saved != null) {
        await BookWebViewScrollHelper.restorePosition(
          _controller,
          saved,
          isMounted: () => mounted,
          useScrollRatio: true,
          retryDelaysMs: const <int>[350],
        );
      }
      _restoreScrollAfterFinish = false;

      await _persistReadingState();
    } finally {
      _isRestoringScroll = false;
    }

    final scrollPos = await BookWebViewScrollHelper.readPosition(_controller);
    await onImmersivePageFinished(scrollY: scrollPos?.scrollY ?? 0);
    if (mounted) {
      setState(() {});
    }
  }

  void _commitUrlToHistory(String url) {
    var history = List<String>.from(_readingState.history);
    var index = _readingState.historyIndex;

    final existingIndex = BookWebViewScrollHelper.historyIndexOf(history, url);
    if (existingIndex >= 0) {
      index = existingIndex;
    } else {
      if (index < history.length - 1) {
        history = history.sublist(0, index + 1);
      }
      history.add(url);
      if (history.length > _maxHistoryEntries) {
        final overflow = history.length - _maxHistoryEntries;
        history = history.sublist(overflow);
        index = history.length - 1;
      } else {
        index = history.length - 1;
      }
    }

    _currentUrl = url;
    _readingState = _readingState.withNavigation(
      url: url,
      history: history,
      historyIndex: index,
    );
  }

  Future<void> _captureScrollForUrl(String url) async {
    if (url.isEmpty || _isRestoringScroll) return;

    final position = await BookWebViewScrollHelper.readPosition(_controller);
    if (position == null) return;
    if (position.scrollY <= 0 && position.scrollRatio <= 0) return;

    _readingState = _readingState.withScrollForUrl(
      BookWebViewScrollHelper.normalizeUrlKey(url),
      position,
    );
  }

  Future<void> _flushReadingState() async {
    _scrollSaveDebounce?.cancel();
    await _captureScrollForCurrentPage();
    await _persistReadingState();
  }

  Future<void> _captureScrollForCurrentPage() async {
    final url = await BookWebViewScrollHelper.readPageUrl(_controller) ??
        await _controller.currentUrl() ??
        _currentUrl;
    if (url == null || url.isEmpty) return;
    _currentUrl = url;
    await _captureScrollForUrl(url);
  }

  @override
  Future<void> toggleImmersiveMode() async {
    if (inImmersiveMode) {
      await _exitImmersiveMode();
    } else {
      await _enterImmersiveMode();
    }
  }

  Future<void> _enterImmersiveMode() async {
    if (!mounted || inImmersiveMode) return;
    unawaited(_captureScrollForCurrentPage());
    unawaited(_persistReadingState());
    await enterImmersiveMode();
  }

  Future<void> _exitImmersiveMode() async {
    if (!mounted) return;
    await _captureScrollForCurrentPage();
    await _persistReadingState();
    if (!mounted) return;
    await exitImmersiveMode();
  }

  void _schedulePersist() {
    _scrollSaveDebounce?.cancel();
    _scrollSaveDebounce = Timer(const Duration(milliseconds: 600), () {
      unawaited(_persistReadingState());
    });
  }

  Future<void> _persistReadingState() async {
    final url = await BookWebViewScrollHelper.readPageUrl(_controller) ??
        await _controller.currentUrl() ??
        _currentUrl;
    if (url != null && url.isNotEmpty) {
      _readingState = _readingState.withNavigation(
        url: url,
        history: _readingState.history,
        historyIndex: _readingState.historyIndex,
      );
    }
    await BookWebViewStateStore.save(_languageCode, _readingState);
  }

  Future<void> _saveLanguagePreference(LanguageNameOfChuyenPhapLuan value) async {
    final shared = await SharedPreferences.getInstance();
    await shared.setString(_prefsLanguageKey, value.name);
  }

  Future<void> _onLanguageChanged(LanguageNameOfChuyenPhapLuan value) async {
    await _captureScrollForCurrentPage();
    await _persistReadingState();

    setState(() {
      _language = value;
    });

    await _saveLanguagePreference(value);
    await AppLanguageSync.onUserSelected(value.name);
    await _loadReadingStateAndOpenUrl();
  }

  void _prepareNavigationTo(String url) {
    _preserveScrollForUrlKey =
        BookWebViewScrollHelper.normalizeUrlKey(url);
    _restoreScrollAfterFinish = BookWebViewScrollHelper.scrollForUrl(
          _readingState.scrollByUrl,
          url,
        ) !=
        null;
  }

  /// Về đầu sách Chuyển Pháp Luân (`urlChuyenPhapLuan`) của ngôn ngữ hiện tại.
  Future<void> _goToZflHomePage() async {
    await _captureScrollForCurrentPage();

    final homeUrl = _language.urlChuyenPhapLuan;
    _currentUrl = homeUrl;
    _restoreScrollAfterFinish = false;
    _preserveScrollForUrlKey = null;
    _readingState = _readingState.withoutScrollForUrl(
      BookWebViewScrollHelper.normalizeUrlKey(homeUrl),
    );

    await _controller.loadRequest(Uri.parse(homeUrl));
    await _persistReadingState();
    if (mounted) setState(() {});
  }

  /// Mở trang toàn bộ sách (`LanguageAllPageFalundafa.booksPage`) theo ngôn ngữ đang chọn.
  Future<void> _goToAllBooksPage() async {
    await _captureScrollForCurrentPage();

    final booksUrl = AppLanguageSync.booksPageUrlForLanguage(_language.name);
    _currentUrl = booksUrl;
    _restoreScrollAfterFinish = false;
    _preserveScrollForUrlKey = null;
    _readingState = _readingState.withoutScrollForUrl(
      BookWebViewScrollHelper.normalizeUrlKey(booksUrl),
    );

    await _controller.loadRequest(Uri.parse(booksUrl));
    await _persistReadingState();
    if (mounted) setState(() {});
  }

  String get _allBooksTooltip => switch (_language) {
        LanguageNameOfChuyenPhapLuan.vietnamese => 'Toàn bộ sách',
        LanguageNameOfChuyenPhapLuan.english => 'All books',
        LanguageNameOfChuyenPhapLuan.chinese ||
        LanguageNameOfChuyenPhapLuan.chineseSimplified =>
          '全部书籍',
        LanguageNameOfChuyenPhapLuan.ChineseTraditional => '全部書籍',
        LanguageNameOfChuyenPhapLuan.korean => '전체 서적',
        LanguageNameOfChuyenPhapLuan.japan => 'すべての書籍',
        LanguageNameOfChuyenPhapLuan.thai => 'หนังสือทั้งหมด',
        LanguageNameOfChuyenPhapLuan.deutsch => 'Alle Bücher',
        LanguageNameOfChuyenPhapLuan.espanol => 'Todos los libros',
        LanguageNameOfChuyenPhapLuan.italiano => 'Tutti i libri',
        LanguageNameOfChuyenPhapLuan.portugues => 'Todos os livros',
        LanguageNameOfChuyenPhapLuan.russian => 'Все книги',
        LanguageNameOfChuyenPhapLuan.turkce => 'Tüm kitaplar',
        LanguageNameOfChuyenPhapLuan.ukraina => 'Усі книги',
        LanguageNameOfChuyenPhapLuan.cesky => 'Všechny knihy',
        LanguageNameOfChuyenPhapLuan.greek => 'Όλα τα βιβλία',
        LanguageNameOfChuyenPhapLuan.nederlands => 'Alle boeken',
        LanguageNameOfChuyenPhapLuan.rumani => 'Toate cărțile',
        LanguageNameOfChuyenPhapLuan.slovencina => 'Všetky knihy',
        LanguageNameOfChuyenPhapLuan.suomi => 'Kaikki kirjat',
        LanguageNameOfChuyenPhapLuan.svenska => 'Alla böcker',
        LanguageNameOfChuyenPhapLuan.latviski => 'Visas grāmatas',
        LanguageNameOfChuyenPhapLuan.magyar => 'Összes könyv',
        _ => 'All books',
      };

  Future<void> _goBack() async {
    await _flushReadingState();

    if (await _controller.canGoBack()) {
      _restoreScrollAfterFinish = true;
      await _controller.goBack();
      return;
    }

    if (_readingState.historyIndex > 0) {
      final newIndex = _readingState.historyIndex - 1;
      final url = _readingState.history[newIndex];
      _readingState = _readingState.withNavigation(
        url: url,
        history: _readingState.history,
        historyIndex: newIndex,
      );
      _currentUrl = url;
      _prepareNavigationTo(url);
      await _controller.loadRequest(Uri.parse(url));
    }
  }

  Future<void> _goForward() async {
    await _flushReadingState();

    if (await _controller.canGoForward()) {
      _restoreScrollAfterFinish = true;
      await _controller.goForward();
      return;
    }

    if (_readingState.historyIndex < _readingState.history.length - 1) {
      final newIndex = _readingState.historyIndex + 1;
      final url = _readingState.history[newIndex];
      _readingState = _readingState.withNavigation(
        url: url,
        history: _readingState.history,
        historyIndex: newIndex,
      );
      _currentUrl = url;
      _prepareNavigationTo(url);
      await _controller.loadRequest(Uri.parse(url));
    }
  }

  Future<bool> _canGoBack() async {
    if (await _controller.canGoBack()) return true;
    return _readingState.historyIndex > 0;
  }

  Future<bool> _canGoForward() async {
    if (await _controller.canGoForward()) return true;
    return _readingState.historyIndex < _readingState.history.length - 1;
  }

  Future<void> _popToMainApp() async {
    if (await handleImmersiveSystemBack()) return;
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  void setState(VoidCallback fn) {
    if (mounted) {
      super.setState(fn);
    }
  }

  @override
  void dispose() {
    unawaited(_restorePortrait());
    disposeImmersive();
    WidgetsBinding.instance.removeObserver(this);
    _scrollSaveDebounce?.cancel();
    unawaited(_flushReadingState());
    super.dispose();
  }

  Widget _languageMenuButton() {
    final label = _language.tengoc.replaceAll('\n', ' ');
    return PopupMenuButton<LanguageNameOfChuyenPhapLuan>(
      tooltip: 'Chọn ngôn ngữ',
      position: PopupMenuPosition.under,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_border10),
      ),
      onSelected: (LanguageNameOfChuyenPhapLuan value) {
        unawaited(_onLanguageChanged(value));
      },
      itemBuilder: (context) {
        final ordered = LanguageMenuOrder.sort(
          LanguageNameOfChuyenPhapLuan.values,
          name: (e) => e.name,
          label: (e) => e.tengoc.replaceAll('\n', ' '),
        );
        return ordered
            .map(
              (value) => PopupMenuItem<LanguageNameOfChuyenPhapLuan>(
                value: value,
                height: 44,
                child: Text(
                  value.tengoc.replaceAll('\n', ' '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            )
            .toList();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 108),
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.start,
                style: const TextStyle(
                  fontWeight: FontWeight.w500,
                  fontSize: 11,
                ),
              ),
            ),
            const SizedBox(width: 2),
            const Icon(Icons.arrow_drop_down, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _buildToolbar() {
    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    onPressed: () => unawaited(_popToMainApp()),
                    icon: const Icon(Icons.arrow_back, size: 20),
                    tooltip: 'Về trang chính',
                  ),
                  _languageMenuButton(),
                  IconButton(
                    onPressed: () => unawaited(_goToAllBooksPage()),
                    icon: const Icon(Icons.menu_book, size: 20),
                    tooltip: _allBooksTooltip,
                  ),
                  IconButton(
                    onPressed: () => unawaited(_goToZflHomePage()),
                    icon: const Icon(Icons.collections_bookmark, size: 20),
                    tooltip: 'Về đầu sách',
                  ),
                ],
              ),
            ),
          ),
        ),
        FutureBuilder<dynamic>(
          future: BrowserHelper.getCurrentUrl(_controller),
          builder: (context, snapshot) {
            if (!snapshot.hasData) {
              return const SizedBox(width: 48, height: 48);
            }
            return IconButton(
              onPressed: () {
                BrowserHelper.launchExternal(
                  Uri.parse(snapshot.data.toString()),
                );
              },
              icon: const Icon(Icons.picture_as_pdf, size: 20),
              tooltip: 'Mở PDF trong trình duyệt',
            );
          },
        ),
        buildImmersiveToggleButton(),
        IconButton(
          onPressed: () => unawaited(_toggleReadingOrientation()),
          icon: _landscapeLocked
              ? const _PortraitRotateIcon()
              : const Icon(Icons.screen_rotation, size: 20),
          tooltip: _landscapeLocked ? 'Về màn hình dọc' : 'Xoay ngang để đọc',
        ),
      ],
    );
  }

  Widget _buildUrlBar() {
    return CompactWebUrlBar(
      controller: _controller,
      currentUrl: _currentUrl ?? _language.urlChuyenPhapLuan,
      onBack: _goBack,
      onForward: _goForward,
      canGoBack: _canGoBack,
      canGoForward: _canGoForward,
    );
  }

  @override
  Widget build(BuildContext context) {
    return buildImmersiveScaffold(
      toolbar: _buildToolbar(),
      urlBar: _buildUrlBar(),
      enableEdgeSwipeToPop: false,
      onPop: () {
        unawaited(_popToMainApp());
      },
      body: progressLoadWeb <= 20
          ? const Center(child: CircularProgressIndicator())
          : WebViewWidget(controller: _controller),
    );
  }
}

/// Điện thoại dọc, hai bên hông có mũi tên xoay hai chiều.
class _PortraitRotateIcon extends StatelessWidget {
  const _PortraitRotateIcon();

  @override
  Widget build(BuildContext context) {
    final color = IconTheme.of(context).color;
    return SizedBox(
      width: 24,
      height: 24,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Icon(Icons.sync, size: 24, color: color),
          Icon(Icons.stay_current_portrait, size: 13, color: color),
        ],
      ),
    );
  }
}
