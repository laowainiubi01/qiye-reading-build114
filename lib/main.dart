import 'sorani_catalog.dart';
import 'sorani_account.dart';
import 'sorani_page.dart';
import 'hongguo_playback.dart';
import 'bundled_guo_sources.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show ImageFilter, PlatformDispatcher;
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'audio_handler.dart';
import 'backend.dart';
import 'models.dart';
import 'reader.dart';
import 'source_tasks.dart';
import 'request_scope.dart';
import 'search_policy.dart';
import 'film_page.dart';
import 'film_backend.dart';
import 'hongguo_series_panel.dart';
import 'hongguo_catalog.dart';
import 'video_playback_resolver.dart' show OfficialVideoEpisode;
import 'sequence_video.dart';
import 'media_link_freshness.dart';
import 'video_poster.dart';
import 'appearance.dart';
import 'discovery_poster.dart';
import 'mobile_shell.dart';
import 'shell_palette.dart';
import 'keyboard_guard.dart';
import 'web_bridge.dart';
import 'web_sync.dart';
import 'source_picker.dart';
import 'adaptive_grid.dart';
import 'app_route.dart';
import 'local_library.dart';
import 'local_page.dart';
import 'sharing.dart';
import 'search_history.dart';
import 'search_snapshots.dart';
import 'disk_cache.dart';
import 'responsive_layout.dart';
import 'app_updates.dart';
import 'source_bank.dart';
import 'source_sync.dart';
import 'chigua_article.dart';
import 'chigua_poster_source.dart';
import 'account_policy.dart';
import 'private_features.dart';
import 'privacy_state.dart';
import 'protected_key.dart';
import 'private_space_sources.dart';
import 'private_library_records.dart';
import 'protected_key_dialogs.dart';
import 'password_field.dart';
import 'vault_page.dart';
import 'child_accounts.dart';
import 'device_sync.dart';
import 'account_devices.dart';
import 'library_actions.dart';
import 'live_tv.dart';
import 'source_execution_page.dart';
import 'account_tools.dart';
import 'account_tools_pages.dart';
import 'video_source_adapter.dart';
import 'video_import_dialog.dart';

const _scriptCategoryVersion = 3;
const _hongguoCategoryVersion = 10;
const _repairedCategoryModules = {'huangdou', 'jinguoduanju', 'beabox', 'chaoliu', 'missav', 'guipian', 'sorani'};
bool _hasVersionedCategories(SourceRule source) =>
    _repairedCategoryModules.contains(source.videoModuleId) ||
    VideoSourceAdapter.is51ChiguaRule(source) || VideoSourceAdapter.isHongguoRule(source);
const _chiguaCategoryVersion = 6;
int _categoryVersionFor(SourceRule source) =>
    source.videoModuleId == 'sorani' ? 116 :
    source.videoModuleId == 'guipian' ? 113 :
    source.videoModuleId == 'beabox' ? 9 :
    VideoSourceAdapter.is51ChiguaRule(source) ? _chiguaCategoryVersion :
    VideoSourceAdapter.isHongguoRule(source) ? _hongguoCategoryVersion : _scriptCategoryVersion;
const _sourceCategoryTimeout = Duration(seconds: 45);
bool audioReady = false;
final ValueNotifier<bool> audioReadyNotifier = ValueNotifier(false);
Future<ReadingAudioHandler>? _audioInitialization;
String? audioInitializationError;

Future<bool> ensureAudioService() async {
  if (audioReady) return true;
  _audioInitialization ??= AudioService.init<ReadingAudioHandler>(
    builder: ReadingAudioHandler.new,
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'net.minyue.qread_plus.audio',
      androidNotificationChannelName: '听书播放',
      androidNotificationOngoing: true,
    ),
  );
  try {
    audioHandler = await _audioInitialization!.timeout(const Duration(seconds: 12));
    audioReady = true;
    audioHandlerAvailable = true;
    audioInitializationError = null;
    audioReadyNotifier.value = true;
    return true;
  } catch (error, stack) {
    audioInitializationError = '$error';
    debugPrint('栖页阅读：听书后台服务初始化失败：$error\n$stack');
    if (error is! TimeoutException) _audioInitialization = null;
    return false;
  }
}

Future<void> stopAudioForAccountChange() async {
  if (audioReady && audioHandler.work != null) {
    try { await audioHandler.stop().timeout(const Duration(seconds: 2), onTimeout: () {}); }
    catch (_) {}
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('栖页阅读 Flutter 异常：${details.exceptionAsString()}\n${details.stack}');
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('栖页阅读平台异常：$error\n$stack');
    return false;
  };
  ErrorWidget.builder = (details) => Material(
    color: const Color(0xfffff8ee),
    child: Center(child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.auto_stories, size: 64),
        const SizedBox(height: 18),
        const Text('页面加载遇到问题', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        SelectableText(details.exceptionAsString(), textAlign: TextAlign.center, maxLines: 8),
        const SizedBox(height: 16),
        const Text('请截图反馈此页面，其他功能可能仍可正常使用。', textAlign: TextAlign.center),
      ]),
    )),
  );
  // Show the first Flutter frame before touching optional native audio services.
  runApp(const ReaderApp());
  unawaited(qiyeAppearance.load().catchError((Object error, StackTrace stack) {
    debugPrint('栖页阅读：主题初始化失败：$error\n$stack');
  }));
  unawaited(ensureAudioService().then((_) {}));
}

class ReaderApp extends StatefulWidget {
  const ReaderApp({super.key});
  @override State<ReaderApp> createState() => _ReaderAppState();
}

class _ReaderAppState extends State<ReaderApp> with WidgetsBindingObserver {
  final space = PrivacySpace.instance;
  DateTime? backgroundSince;
  Timer? backgroundLock;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }
  @override
  void dispose() {
    backgroundLock?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
  void lockSpace() {
    if (!space.active) return;
    space.select(null);
    unawaited(stopAudioForAccountChange());
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final since = backgroundSince, minutes = space.lockMinutes;
      backgroundLock?.cancel();
      backgroundSince = null;
      if (since != null && minutes >= 0 &&
          DateTime.now().difference(since) >= Duration(minutes: minutes)) lockSpace();
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(space.reveal()));
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    if ((state == AppLifecycleState.hidden || state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) && space.active && !space.systemInteraction) {
      final minutes = space.lockMinutes, owner = space.owner;
      if (minutes == 0) {
        lockSpace();
      } else if (minutes > 0 && backgroundSince == null) {
        backgroundSince = DateTime.now();
        backgroundLock?.cancel();
        backgroundLock = Timer(Duration(minutes: minutes), () {
          if (space.owner == owner && backgroundSince != null) lockSpace();
        });
      }
    }
  }
  @override Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: space.changes,
    builder: (_, generation, __) => AnimatedBuilder(animation: qiyeAppearance, builder: (_, __) => MaterialApp(
      key: ValueKey(generation), title: '栖页阅读', debugShowCheckedModeBanner: false,
      theme: qiyeAppearance.scope.endsWith(PrivacySpace.suffix) == space.active
          ? qiyeAppearance.theme : ThemeData.light(),
      actions: <Type, Action<Intent>>{EditableTextTapOutsideIntent: CallbackAction<EditableTextTapOutsideIntent>(
        onInvoke: (intent) { intent.focusNode.unfocus(); return null; })},
      builder: (_, child) {
        final content = KeyboardGuard(child: child ?? const SizedBox.shrink());
        return qiyeAppearance.scope.endsWith(PrivacySpace.suffix) == space.active
            ? ThemeBackdrop(child: content) : content;
      },
      home: const ReaderHome(),
    )),
  );
}

void notice(BuildContext context, String text) {
  if (context.mounted) ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(text)));
}

Future<void> openLocalItem(BuildContext context, LocalEntry entry) async {
  final api = LocalBackend(LocalLibrary.instance, entry.id);
  try { await Navigator.push(context, QiyeRoute(builder: (_) => WorkDetails(work: entry.work, api: api, kind: entry.mediaKind))); }
  finally { api.close(); }
}
Future<void> openLocalLibrary(BuildContext context) => Navigator.push(context, QiyeRoute(builder: (_) =>
  LocalLibraryPage(onOpen: (entry) => openLocalItem(context, entry))));

class ReaderHome extends StatefulWidget {
  final QReadBackend Function(String, String, String?)? backendFactory;
  const ReaderHome({super.key, this.backendFactory});
  @override State<ReaderHome> createState() => _ReaderHomeState();
}
class _ReaderHomeState extends State<ReaderHome> with WidgetsBindingObserver {
  final channelKey = GlobalKey<_ChannelPageState>();
  bool showDiscoveryCategories = true;
  void toggleDiscoveryCategories() =>
      setState(() => showDiscoveryCategories = !showDiscoveryCategories);
  int tab = 0, primaryTab = PrivacySpace.instance.active ? 2 : 1, generation = 0, filmEpoch = 0;
  QReadBackend? api;
  List<SourceRule> sources = [];
  List<Work> shelf = [];
  Map<String, String> overrides = {};
  String? error;
  bool loading = false, sourcesLoading = false, shelfLoading = false;
  bool categoriesLoading = false;
  int categoriesDone = 0, categoriesTotal = 0, categoryFailures = 0;
  RequestScope? syncScope, categoryScope;
  String accountScope = '', defaultsScope = '';
  AccountPolicy policy = const AccountPolicy();
  Timer? presenceTimer;
  StreamSubscription<String>? endedSubscription, librarySubscription;bool endingSession=false;
  Future<void> endSession(String expired) async {
    if (space.active || endingSession) return;
    final current = await QiyeWebStore.isCurrent(expired);
    if (!current || space.active || endingSession) return;
    endingSession = true;
    try {
      await stopAudioForAccountChange();
      if (!await QiyeWebStore.isCurrent(expired) || space.active) return;
      await QiyeWebStore.clear();
      await Prefs.logout(Prefs.defaultServer, Prefs.defaultApiPath);
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
        await bootstrap();
      }
    } finally {
      endingSession = false;
    }
  }
  bool appForeground=true, syncingAppearance=false, syncAppearanceOnResume=false;DateTime? fullSyncAt;
  QiyeWebBridge? foregroundSync;
  QiyeWebBridge? libraryWatch;
  Timer? libraryWatchRetry;
  String libraryWatchScope = '';
  int libraryWatchGeneration = 0;
  Map<String, String> defaultSourceIds = {};
  void appearanceChanged() { if (mounted) setState(() {}); }
  void personalToolsChanged() { if (mounted) setState(() => filmEpoch++); }
  final space = PrivacySpace.instance;
  PrivateFeatures privateFeatures = const PrivateFeatures();
  bool hiddenSpaceConfigured = false;
  bool privacyBusy = false;
  bool get guest => PrivacySpace.isGuest(accountScope);

  Widget sourceManagement() => UserSourceManagementPage(
    api: api, sources: sources, privateAccess: true,
    manageBooks: () => managePrivateSources(),
    manageDrama: () => managePrivateSources(MediaKind.drama),
  );

  Future<void> managePrivateSources([MediaKind? channel]) async {
    await Navigator.push(context, QiyeRoute(builder: (_) => SourceManager(
      api: api, sources: sources, channel: channel)));
    if (mounted) await bootstrap(refresh: true);
  }

  Future<bool> verifiedSpaceOwner(String owner) async =>
      api?.token != null && owner == await Prefs.accountScope() &&
      (await PrivateFeatures.read(owner)).hiddenSpace;

  Future<void> accessPrivateSpace({bool setup = false}) async {
    if (privacyBusy || space.active || !privateFeatures.hiddenSpace || api?.token == null) return;
    privacyBusy = true;
    try {
      final owner = await Prefs.accountScope();
      if (!await verifiedSpaceOwner(owner)) return;
      final key = ProtectedKey(owner, 'hidden-space');
      final exists = await key.exists();
      if (!mounted) return;
      if (exists && setup) {
        hiddenSpaceConfigured = true;
        if (mounted) setState(() {});
        notice(context, '隐藏空间已开启，长按底部「我的」进入');
        return;
      }
      if (!exists && !setup) {
        notice(context, '请先在「我的」页面开启隐藏空间');
        return;
      }
      if (!mounted) return;
      final release = space.protectRoute();
      try {
        if (setup) {
          final password = await newPrivatePassword(context, title: '开启隐藏空间',
            description: '设置并确认一个至少 6 位的独立密码。开启后，长按底部「我的」进入隐藏空间。',
            submitLabel: '开启并进入',
            save: (password) async {
              if (!await verifiedSpaceOwner(owner) || owner != await Prefs.accountScope()) {
                throw const FormatException('当前账号尚未开放隐藏空间');
              }
              final secret = privateRandom(32);
              try { await key.writePassword(password, secret); hiddenSpaceConfigured = true; }
              finally { secret.fillRange(0, secret.length, 0); }
            });
          if (password == null) return;
          unawaited(PrivateFeatures.noteHiddenPassword(owner, 'configured'));
        } else {
          final secret = await unlockPrivateKey(context, key, title: '进入隐藏空间', autoBiometric: true);
          if (secret == null) return;
          secret.fillRange(0, secret.length, 0);
          unawaited(PrivateFeatures.noteHiddenPassword(owner, 'observed'));
        }
        final stoppingAudio = stopAudioForAccountChange();
        final minutes = await PrivacySpace.readLockMinutes(owner);
        await stoppingAudio;
        if (mounted && await verifiedSpaceOwner(owner) && mounted) {
          final state = WidgetsBinding.instance.lifecycleState;
          if (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) {
            space.select(owner, lockMinutes: minutes);
          }
        }
      } finally { release(); }
    } catch (_) {
      if (mounted) notice(context, '无法访问隐藏空间，请重试');
    } finally { privacyBusy = false; }
  }
  void syncLibrary() {
    if (appForeground && accountScope.isNotEmpty && api?.token != null) {
      DeviceSync(accountScope).schedule();
      startLibraryWatch();
    }
  }
  void startPresence() {
    presenceTimer?.cancel();
    presenceTimer=Timer.periodic(const Duration(seconds:30), (_) {
      syncLibrary();
      unawaited(syncWebAppearance());
    });
  }
  void stopLibraryWatch() {
    libraryWatchGeneration++;
    libraryWatch?.close();
    libraryWatch = null;
    libraryWatchRetry?.cancel();
    libraryWatchRetry = null;
    libraryWatchScope = '';
  }

  void startLibraryWatch() {
    final scope = accountScope;
    if (!mounted || !appForeground || scope.isEmpty || api?.token == null ||
        PrivacySpace.isLocalOnly(scope)) {
      stopLibraryWatch();
      return;
    }
    if (libraryWatchScope == scope) return;
    stopLibraryWatch();
    libraryWatchScope = scope;
    final watch = libraryWatchGeneration;
    bool current() => mounted && appForeground && watch == libraryWatchGeneration &&
        scope == accountScope;
    unawaited(() async {
      QiyeWebBridge? web;
      var retry = const Duration(seconds: 2);
      try {
        if (scope != await Prefs.currentScope() || !current()) return;
        web = await QiyeWebStore.current();
        if (!current() || web == null) return;
        libraryWatch = web;
        final sync = DeviceSync(scope);
        int? previousCursor;
        while (current() && scope == await Prefs.currentScope()) {
          final point = await sync.checkpoint();
          if (!current()) return;
          final signal = await web.request('app/library/watch', query: {
            'cursor': '${point.cursor}', 'epoch': point.epoch,
          }, timeout: const Duration(seconds: 24));
          if (!current()) return;
          if (signal['changed'] is! bool) {
            retry = const Duration(seconds: 30);
            break;
          }
          if (signal['changed'] == true) {
            sync.schedule();
            // A pull may already be running. Only the local committed cursor
            // is used for the subsequent wait.
            final delay = point.cursor == previousCursor ? 1500 : 450;
            previousCursor = point.cursor;
            await Future<void>.delayed(Duration(milliseconds: delay));
          } else {
            previousCursor = null;
          }
        }
      } on QiyeWebHttpError catch (error) {
        if (error.status == 404) retry = const Duration(seconds: 30);
      } on SessionEnded {
        retry = const Duration(seconds: 30);
      } catch (_) {
        // The existing foreground sync timer also covers intermittent networks.
      } finally {
        web?.close();
        if (current()) {
          libraryWatch = null;
          libraryWatchRetry = Timer(retry, () {
            if (!current()) return;
            libraryWatchScope = '';
            startLibraryWatch();
          });
        }
      }
    }());
  }

  Future<void> libraryChanged(String scope) async {
    // Archive writes belong to the scope that emitted the mutation. Do this
    // before the UI refresh guard: ReaderHome can be rebuilding while the
    // private scope is being selected, but that must not suppress the upload.
    if (PrivacySpace.isPrivate(scope)) {
      unawaited(PrivateLibraryRecords(PrivacySpace.accountOf(scope)).upload());
    }
    if (scope!=accountScope || !mounted) return;
    try {
      final rows=await DeviceSync(scope).shelf();
      if (mounted && scope==accountScope) setState(() => shelf=rows);
    } catch (_) {}
  }
  @override void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); qiyeAppearance.addListener(appearanceChanged);
    accountTools.addListener(personalToolsChanged);
    librarySubscription=DeviceSync.changes.stream.listen((scope)=>unawaited(libraryChanged(scope)));
    unawaited(bootstrap()); startPresence();endedSubscription=QiyeWebBridge.sessionEnded.stream.listen((expired)=>unawaited(endSession(expired))); }
  @override void didChangeAppLifecycleState(AppLifecycleState state){
    appForeground=state==AppLifecycleState.resumed;
    if(appForeground){fullSyncAt=null;startPresence();syncLibrary();if(syncingAppearance) syncAppearanceOnResume=true; else unawaited(syncWebAppearance());}
    else if(state==AppLifecycleState.hidden||state==AppLifecycleState.paused||state==AppLifecycleState.detached){stopLibraryWatch();presenceTimer?.cancel();presenceTimer=null;foregroundSync?.close();}
  }
  @override void dispose() { WidgetsBinding.instance.removeObserver(this);stopLibraryWatch();presenceTimer?.cancel(); qiyeAppearance.removeListener(appearanceChanged); accountTools.removeListener(personalToolsChanged); generation++;endedSubscription?.cancel();librarySubscription?.cancel(); syncScope?.cancel(); categoryScope?.cancel(); foregroundSync?.close(); api?.close(); super.dispose(); }
  Future<void> bootstrap({bool refresh = false}) async {
    final run = ++generation;
    syncScope?.cancel(); categoryScope?.cancel();
    final scope = syncScope = RequestScope();
    setState(() { loading = true; sourcesLoading = true; shelfLoading = true; error = null;
      categoriesLoading = false; categoryFailures = 0; });
    try {
      final server = await Prefs.server(), path = await Prefs.apiPath();
      final offlineGuest = await Prefs.guest();
      final token = offlineGuest ? null : await Prefs.token(server, path);
      await Future.wait([qiyeAppearance.load(), accountTools.load()]);
      if (!mounted || run != generation) return;
      accountScope = await Prefs.currentScope();
      if (libraryWatchScope.isNotEmpty && libraryWatchScope != accountScope) stopLibraryWatch();
      privateFeatures = await PrivateFeatures.read(PrivacySpace.accountOf(accountScope));
      try { hiddenSpaceConfigured = await ProtectedKey(PrivacySpace.accountOf(accountScope), 'hidden-space').exists(); }
      catch (_) { hiddenSpaceConfigured = false; }
      if (!mounted || run != generation) return;
      if (token != null) unawaited(syncWebAppearance());
      if (api == null || api!.baseUrl != server || api!.apiPath != path || api!.token != token || (widget.backendFactory == null && api!.spaceScope != accountScope)) {
        await stopAudioForAccountChange();
        api?.close();
        api = widget.backendFactory?.call(server, path, token) ?? QReadBackend(server, apiPath: path, token: token, enableLocalSources: true, spaceScope: accountScope);
        sources = []; shelf = [];
      }
      overrides = await Prefs.overrides();
      policy = await AccountPolicy.current();
      if (defaultsScope != accountScope) {
        defaultSourceIds = await Prefs.defaultSources(accountScope); defaultsScope = accountScope;
      }
      if (token == null && !offlineGuest) {
        error = '连接你的轻阅读服务器，登录后同步书源和书架';
      } else {
        final backend = api!;
        final libraryOwner = accountScope;
        try { await libraryChanged(libraryOwner); }
        finally {
          if (mounted && run == generation) setState(() { shelfLoading=false; loading=sourcesLoading; });
        }
        if (!mounted || run != generation) return;
        syncLibrary();
        final saved = await Prefs.snapshot(accountScope);
        final cache = await Prefs.categoryCache(accountScope);
        if (!mounted || run != generation) return;
        if (PrivacySpace.isPrivate(accountScope)) {
          await initializePrivateReadingSources(accountScope);
          await qiyeAppearance.inheritReadingDefaults(accountScope);
          if (!mounted || run != generation) return;
        }
        final bank = SourceBank(accountScope);
        if(widget.backendFactory==null){
          try{await BundledGuoSources.ensure(bank);}catch(_){/* Retry on the next verified source refresh. */}
        }
        final bankSources = await bank.catalog();
        final managed = await bank.policyRevision() != null || PrivacySpace.isPrivate(accountScope) &&
            (await SourceBank(PrivacySpace.accountOf(accountScope)).policyRevision())?.split(':').contains('normal') == true;
        await qiyeAppearance.initializeDramaLibrary(bankSources, expectedScope: accountScope);
        if (!mounted || run != generation) return;
        if (managed || bankSources.isNotEmpty) { sources=bankSources; sourcesLoading=false; loading=shelfLoading; if(mounted&&run==generation)setState(() {}); }
        if (saved['sources'] is List) {
          sources = managed || bankSources.isNotEmpty ? bankSources : unpackList(saved['sources']).map(SourceRule.fromJson).toList();
          await qiyeAppearance.initializeDramaLibrary(sources, expectedScope: accountScope);
          if (!mounted || run != generation) return;
          restoreCategories(cache);
          setState(() {});
          final stamp = saved['time'];
          if (!refresh && stamp is num && DateTime.now().millisecondsSinceEpoch - stamp < 300000) {
            setState(() { loading = false; sourcesLoading = false; shelfLoading = false; });
            return;
          }
        }
        final messages = <String>[];
        await Future.wait([
          backend.sources(scope: scope).then<void>((rows) async {
            if (!mounted || run != generation) return;
            var effectiveRows = rows;
            if (widget.backendFactory == null) {
              try {
                await BundledGuoSources.ensure(bank);
                effectiveRows = await bank.catalog();
              } catch (_) { /* Retry the first installation on a later source sync. */ }
            }
            if (!mounted || run != generation) return;
            await qiyeAppearance.initializeDramaLibrary(effectiveRows, expectedScope: accountScope);
            final currentPolicy = await AccountPolicy.current();
            if (mounted && run == generation) {
              sources = effectiveRows; policy=currentPolicy;
              restoreCategories(cache);
            }
          })
              .catchError((Object e) { if (e is! RequestCancelled) messages.add('书源：$e'); })
              .whenComplete(() {
                if (mounted && run == generation) setState(() {
                  sourcesLoading = false; loading = shelfLoading;
                  error = messages.isEmpty ? null : messages.join('\n');
                });
              }),
        ]);
        if (mounted && run == generation && !scope.cancelled) {
          error = messages.isEmpty ? null : messages.join('\n');
          await DeviceSync(accountScope).prepare();
          if (mounted && run==generation) {
            await Prefs.saveSnapshot(accountScope,sources,null,fresh:messages.isEmpty);
          }
        }
      }
    } catch (e) { if (run == generation) error = '$e'; }
    if (mounted && run == generation) setState(() {
      loading = false; sourcesLoading = false; shelfLoading = false;
    });
  }
  Future<void> syncWebAppearance() async {
    if(!mounted||!appForeground||syncingAppearance||guest)return;
    syncingAppearance=true;
    QiyeWebBridge? web;
    try {
      final scope = await Prefs.currentScope();
      final owner = PrivacySpace.accountOf(scope);
      final features = await PrivateFeatures.refresh(owner);
      if (!mounted || !appForeground || owner != await Prefs.accountScope()) return;
      setState(() => privateFeatures = features);
      if ((!features.hiddenSpace && space.owner == owner) ||
          (!features.fileVault && PrivateFeatures.openVaultOwner == owner)) {
        Navigator.of(context).popUntil((route) => route.isFirst);
        if (!features.hiddenSpace && space.owner == owner) {
          space.select(null);
          await stopAudioForAccountChange();
          return;
        }
      }
      if (features.hiddenSpace) {
        unawaited(PrivateFeatures.flush(owner));
        unawaited(PrivateLibraryRecords(owner).upload());
      }
      if (PrivacySpace.isPrivate(scope)) {
        web = await QiyeWebStore.privateSources();
        if (web == null || !mounted || !appForeground) return;
        foregroundSync = web;
        final bank = SourceBank(scope);
        final previousRevision = await bank.policyRevision();
        var rows = await SourceSync.catalog(web, bank);
        if(widget.backendFactory==null){
          try{await BundledGuoSources.ensure(bank);rows=await bank.catalog();}catch(_){}
        }
        final changed = previousRevision != await bank.policyRevision();
        if (!mounted || scope != await Prefs.currentScope()) return;
        final activePolicy = await AccountPolicy.current();
        final cache = await Prefs.categoryCache(scope);
        if (!mounted || scope != await Prefs.currentScope()) return;
        final syncRules = changed || fullSyncAt == null || DateTime.now().difference(fullSyncAt!) > const Duration(minutes: 1);
        if (syncRules) fullSyncAt = DateTime.now();
        await qiyeAppearance.initializeDramaLibrary(rows, expectedScope: scope);
        if (!mounted || scope != await Prefs.currentScope()) return;
        setState(() { sources = rows; policy = activePolicy; restoreCategories(cache); });
        if (changed) channelKey.currentState?.cancel();
        if (syncRules) await SourceSync.synchronize(web, bank, rows);
        return;
      }
      if (PrivacySpace.isLocalOnly(scope)) return;
      web=await QiyeWebStore.current();
      if(web==null||!mounted||!appForeground||scope!=await Prefs.currentScope())return;
      foregroundSync=web;
      final bank = SourceBank(scope);
      final full = fullSyncAt == null || DateTime.now().difference(fullSyncAt!) > const Duration(minutes: 1);
      if (full) fullSyncAt = DateTime.now();
      final presence = await web.request('presence/ping', body: {}).catchError((Object _) => <String, dynamic>{});
      if (!mounted || scope != await Prefs.currentScope()) return;
      final revision = presence['sourcePolicyRevision'];
      final sourceChanged = revision is String && revision != await bank.policyRevision();
      if (presence.isNotEmpty) {
        final values = await bank.variables('_account');
        final next = {...policy.data, 'permissions': presence['permissions'] ?? policy.data['permissions'],
          'downloadAllowed': presence['downloadAllowed'] ?? policy.downloadAllowed,
          'shareAllowed': presence['shareAllowed'] ?? policy.shareAllowed};
        await bank.saveVariables('_account', {...values, 'policy': next});
        if (mounted && scope == await Prefs.currentScope()) setState(() => policy = AccountPolicy(next));
      }
      await Future.wait([
        if (full || sourceChanged) qiyeAppearance.sync(web),
        if (full || sourceChanged) QiyeSync.filmSources(web, accountScope: scope),
        if (full || sourceChanged) SourceSync.catalog(web, bank).then<void>((rows) async {
          if (!mounted || scope != await Prefs.currentScope()) return;
          if(widget.backendFactory==null){
            try{await BundledGuoSources.ensure(bank);rows=await bank.catalog();}catch(_){}
          }
          await qiyeAppearance.initializeDramaLibrary(rows, expectedScope: scope);
          final updated = await AccountPolicy.current();
          final cachedCategories = await Prefs.categoryCache(scope);
          if (mounted && scope == await Prefs.currentScope()) {
            if (sourceChanged) channelKey.currentState?.cancel();
            setState(() { policy = updated; sources = rows; restoreCategories(cachedCategories); });
          }
        }).catchError((Object _) {}),
      ]);
      if (full && mounted && scope == await Prefs.currentScope()) {
        await accountTools.sync(web);
        if (api?.enableLocalSources == true) {
          final local = await SourceBank(scope).catalog(), cache = await Prefs.categoryCache(scope);
          if (mounted && scope == await Prefs.currentScope()) setState(() { sources = local; restoreCategories(cache); });
        }
      }
    } catch (_) { /* Keep the last local profile and sources while offline. */ }
    finally {
      web?.close(); foregroundSync = null; syncingAppearance = false;
      if (syncAppearanceOnResume) {
        syncAppearanceOnResume = false;
        if (mounted && appForeground) unawaited(syncWebAppearance());
      }
    }
  }
  void restoreCategories(Map<String, dynamic> cache) {
    for (final source in List<SourceRule>.of(sources)) {
      final saved = cache[source.url];
      if (saved is Map && saved['categories'] is List) {
        final categories = parseExploreCategories(saved['categories']);
        final version = saved['scriptCategoryVersion'];
        if (version != _categoryVersionFor(source) && _hasVersionedCategories(source)) continue;
        final nativeKinds = saved['nativeKinds'] is List ? (saved['nativeKinds'] as List).whereType<String>().toList() : <String>[];
        replaceSource(source.withCategories(categories, nativeKinds: nativeKinds));
      }
    }
  }
  void pauseBackground() {
    generation++;
    categoryScope?.cancel(); syncScope?.cancel();
    if (mounted) setState(() { categoriesLoading = false; loading = false;
      sourcesLoading = false; shelfLoading = false; });
  }
  void replaceSource(SourceRule source) {
    final index = sources.indexWhere((s) => s.url == source.url);
    if (index < 0) return;
    final current = sources[index];
    final allowed = current.serverCategories;
    sources[index] = allowed == null ? source : current.withCategories(source.categories.where((category) =>
      allowed.contains(category.kind ?? classifySource(current))).toList(),
      nativeKinds: allowed.where(source.nativeCategoryLoaded).map((kind) => kind.name).toList());
  }
  MediaKind kind(SourceRule source) => classifySource(source, parseKind(overrides[source.url]));
  MediaKind workKind(Work work) {
    final explicit = parseKind('${work.raw['_category'] ?? work.raw['category'] ?? ''}');
    if (explicit != null) return explicit;
    for (final source in sources) { if (source.url == work.sourceUrl) return kind(source); }
    return work.type == 1 ? MediaKind.audio : work.type == 2 ? MediaKind.comic : MediaKind.novel;
  }
  Future<void> account() async {
    if (space.active) { notice(context, '请先退出隐藏空间'); return; }
    channelKey.currentState?.cancel();
    pauseBackground();
    await Navigator.push(context, QiyeRoute(builder: (_) => SettingsPage(api: api)));
    if (mounted) { await bootstrap(); if (mounted) setState(() => filmEpoch++); }
  }
  Future<void> sourceManager() async {
    if (!space.active || !policy.canManageChildren) return;
    channelKey.currentState?.cancel();
    pauseBackground();
    await Navigator.push(context, QiyeRoute(builder: (_) => SourceManager(api: api, sources: sources,
      channel: tab < 4 ? MediaKind.values[tab] : null)));
    if (mounted) await bootstrap();
  }
  List<SourceRule> availableSources(MediaKind kind) => qiyeAppearance.library(sources, kind)
    .where((source) => !accountTools.sourceBlocked(accountTools.sourceSection(kind), source.url)).toList();
  List<SourceRule> eligible(MediaKind kind) => availableSources(kind).where((s) => s.enabled &&
    (sourceKinds(s, parseKind(overrides[s.url])).contains(kind) ||
     (s.serverCategories == null && s.isComposite && s.raw['categoriesLoaded'] != true))).toList();
  List<SourceRule> selectedSources(MediaKind kind) {
    final enabled = availableSources(kind).where((s) => s.enabled).toList();
    if (!qiyeAppearance.selectionInitialized) {
      var id = defaultSourceIds[kind.name];
      // A partially refreshed catalog may temporarily omit the saved source.
      // Preserve that identity instead of overwriting it with the first row.
      if (id == null) {
        final candidates = eligible(kind);
        if (candidates.isEmpty) return [];
        id = candidates.first.url; defaultSourceIds[kind.name] = id;
        if (accountScope.isNotEmpty) unawaited(Prefs.saveDefaultSource(accountScope, kind, id));
      }
      return enabled.where((s) => s.url == id).toList();
    }
    final selected = (qiyeAppearance.selected[kind.name] ?? []).toSet();
    return enabled.where((s) => selected.contains(s.url)).toList();
  }
  Future<void> chooseSources() async {
    final owner = accountScope;
    final kind = MediaKind.values[tab];
    final available = availableSources(kind).where((s) => s.enabled).toList();
    final chosen = selectedSources(kind).map((s) => s.url).toSet();
    final result = await showModalBottomSheet<SourcePickerResult>(context: context, isScrollControlled: true,
      builder: (_) => SourcePicker(sources: available, selected: chosen, kind: kind,
        showManage: space.active && policy.canManageChildren));
    if (!mounted || result == null || owner != accountScope || owner != await Prefs.currentScope()) return;
    if (result.manage) { await sourceManager(); return; }
    final next = <String, List<String>>{};
    for (final item in MediaKind.values) {
      next[item.name] = qiyeAppearance.selectionInitialized ? List.of(qiyeAppearance.selected[item.name] ?? []) :
        selectedSources(item).map((s) => s.url).toList();
    }
    next[kind.name] = result.selected.toList();
    await qiyeAppearance.change({'selected': next, 'sourceSelectionInitialized': true}, expectedScope: owner);
  }
  Future<void> settings() async {
    final appInfo = await AppUpdatePlatform.currentBuild();
    if (!mounted) return;
    await Navigator.push(context, QiyeRoute(builder: (_) => ListenableBuilder(listenable: accountTools, builder: (_, __) => Scaffold(
      appBar: AppBar(title: const Text('设置')), body: ListView(children: [
        ListTile(leading: const Icon(Icons.palette_outlined), title: const Text('主题装扮'),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const ThemePage()))),
        ListTile(leading: const Icon(Icons.image_outlined), title: const Text('发现页海报'),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const DiscoveryPosterPage()))),
        ListTile(leading: const Icon(Icons.person_outline), title: const Text('个人资料'),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const ProfilePage()))),
        if (space.active && !guest)
          ListTile(leading: const Icon(Icons.offline_pin_outlined), title: const Text('本机书源'),
            onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const SourceExecutionPage()))),
        const Divider(height: 12),
        ListTile(leading: const Icon(Icons.info_outline), title: const Text('当前版本'),
          subtitle: Text(appInfo.label)),
      ])))));
  }
  Future<void> configureSpaceLock() async {
    var enteredMinutes = space.lockMinutes > 0 ? '${space.lockMinutes}' : '5';
    var mode = space.lockMinutes == -1 ? -1 : space.lockMinutes == 0 ? 0 : 1;
    String? error;
    final choice = await showDialog<int>(context: context, builder: (dialog) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: const Text('后台自动锁定'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButton<int>(value: mode, isExpanded: true, onChanged: (value) {
            if (value != null) update(() { mode = value; error = null; });
          }, items: const [
            DropdownMenuItem(value: 0, child: Text('立即锁定')),
            DropdownMenuItem(value: 1, child: Text('后台定时锁定')),
            DropdownMenuItem(value: -1, child: Text('关闭锁定')),
          ]),
          if (mode == 1) TextFormField(initialValue: enteredMinutes, onChanged: (text) => enteredMinutes = text,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: '后台分钟数（1–600）', errorText: error)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () {
            final value = mode == 1 ? int.tryParse(enteredMinutes.trim()) : mode;
            if (value == null || mode == 1 && (value < 1 || value > 600)) {
              update(() => error = '请输入 1–600 分钟');
              return;
            }
            Navigator.pop(dialog, value);
          }, child: const Text('保存')),
        ],
      ),
    ));
    if (choice != null && mounted) await space.setLockMinutes(choice);
  }
  Future<void> setupPrivateSpace() async {
    if (privacyBusy || space.active || hiddenSpaceConfigured) return;
    final accepted = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
      title: const Text('开启隐藏空间'),
      content: const Text('隐藏空间使用独立密码，与普通书架分开保存。开启后，长按底部「我的」进入；进入隐藏空间后，长按「我的」页面头像可打开加密文件。请牢记独立密码。'),
      actions: [
        TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: const Text('继续')),
      ],
    ));
    if (accepted == true) await accessPrivateSpace(setup: true);
  }

  Future<void> openPrivateFiles() async {
    if (!space.active || !privateFeatures.fileVault) return;
    final owner = PrivacySpace.accountOf(accountScope);
    await openEncryptedVault(context, owner);
  }

  void selectTab(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    channelKey.currentState?.cancel();
    if (tab != index || primaryTab != 1) setState(() { tab = index; primaryTab = 1; });
  }

  void selectPrimaryTab(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (index == 1) channelKey.currentState?.cancel();
    if (primaryTab != index) setState(() => primaryTab = index);
  }

  @override Widget build(BuildContext context) {
    final profile = qiyeAppearance.scope.endsWith(PrivacySpace.suffix) == space.active
        ? qiyeAppearance.profile : const <String, dynamic>{};
    final display = '${profile['displayName'] ?? ''}'.trim();
    final image = avatarImage('${profile['avatar'] ?? ''}');
    final signature = '${profile['signature'] ?? ''}'.trim();
    final shell = QiyeShellPalette.of(context);
    final poster = qiyeAppearance.scope == accountScope &&
        PrivacySpace.isPrivate(accountScope) == space.active ? qiyeAppearance.discoveryPoster : null;
    final discoveryTabs = <(int, String)>[
      (0, '小说'), (1, '短剧'), (2, '听书'), (3, '漫画'), (4, '影视'), (6, '直播'),
    ];
    final allowed = discoveryTabs.where((entry) => policy.allows(
      entry.$1 == 6 ? 'live' : entry.$1 == 4 ? 'film' : MediaKind.values[entry.$1].name,
    )).toList();
    if (allowed.isNotEmpty && !allowed.any((entry) => entry.$1 == tab)) tab = allowed.first.$1;

    Widget channels() => SizedBox(
      height: 44 * MediaQuery.textScalerOf(context).scale(1).clamp(1, 1.6).toDouble(),
      child: Material(color: Colors.transparent, child: LayoutBuilder(builder: (context, box) {
        return SingleChildScrollView(
          key: const ValueKey('discovery-category-list'),
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: box.maxWidth.clamp(0, 690).toDouble()),
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              for (final entry in allowed)
                QiyeTabLabel(label: entry.$2, selected: tab == entry.$1, onTap: () => selectTab(entry.$1)),
            ]),
          ),
        );
      })),
    );

    Widget discoveryPage() {
      final Widget content;
      if (allowed.isEmpty) {
        content = const Center(child: Text('暂无可用栏目'));
      } else if (tab == 6 || tab == 4) {
        content = Column(children: [
          channels(),
          Expanded(child: tab == 6
            ? LiveTvPage(key: ValueKey('live-$accountScope'))
            : FilmPage(
                key: ValueKey('film-$accountScope-$filmEpoch'),
                onSettings: () => selectPrimaryTab(2),
                showCategories: showDiscoveryCategories,
                onToggleCategories: toggleDiscoveryCategories,
              )),
        ]);
      } else {
        content = ChannelPage(key: channelKey, kind: MediaKind.values[tab], api: api,
          sources: selectedSources(MediaKind.values[tab]), loadingSources: sourcesLoading,
          error: error, onSources: chooseSources, categoriesLoading: categoriesLoading,
          categoriesDone: categoriesDone, categoriesTotal: categoriesTotal,
          categoryFailures: categoryFailures, preferredSources: shelf.map((w) => w.sourceUrl).toSet(),
          onForegroundWork: pauseBackground,
          onSourceUpdated: (source) { if (mounted) setState(() => replaceSource(source)); },
          onConnect: account, onRefresh: () => bootstrap(refresh: true),
          channelTabs: channels(), discoveryPoster: poster,
          showCategories: showDiscoveryCategories,
          toggleCategories: toggleDiscoveryCategories,
        );
      }
      return Align(alignment: Alignment.topCenter,
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1500), child: content));
    }

    Widget actionTile(IconData icon, String title, String subtitle, Color color, VoidCallback onTap) =>
      InkWell(onTap: onTap, borderRadius: BorderRadius.circular(10), child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 9),
        child: Row(children: [
          Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ])),
          const SizedBox(width: 6),
          DecoratedBox(decoration: BoxDecoration(color: color.withValues(alpha: .13),
            borderRadius: BorderRadius.circular(9)),
            child: Padding(padding: const EdgeInsets.all(7), child: Icon(icon, color: color, size: 18))),
        ]),
      ));

    Widget myPage() {
      final signedIn = api?.token != null && !guest;
      final private = space.active;
      final canSetupHidden = !private && signedIn && privateFeatures.hiddenSpace && policy.verifiedOwner && !hiddenSpaceConfigured;
      final theme = Theme.of(context);
      final pale = theme.brightness == Brightness.light;
      final panelColor = pale ? Colors.white : theme.colorScheme.surface;
      final columns = MediaQuery.sizeOf(context).width >= 700 ? 4 : 2;
      final tileHeight = 67 + (MediaQuery.textScalerOf(context).scale(1) - 1).clamp(0, 2).toDouble() * 37;
      Future<void> profileAction() async {
        if (!signedIn) { await account(); return; }
        await Navigator.push(context, QiyeRoute(builder: (_) => const ProfilePage()));
      }
      Widget panel(String title, Widget child) => Card(color: panelColor,
        margin: const EdgeInsets.only(bottom: 11), child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 8, 3),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: Text(title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
            const SizedBox(height: 5), child,
          ]),
        ));
      final settingsTiles = <Widget>[
        if (!private) ListTile(leading: const Icon(Icons.manage_accounts_outlined),
          title: const Text('我的账号'), trailing: const Icon(Icons.chevron_right), onTap: account),
        ListTile(leading: const Icon(Icons.palette_outlined), title: const Text('主题装扮'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(appPalettes.where((palette) => palette.$1 == qiyeAppearance.themeId)
              .firstOrNull?.$2 ?? '自定义', style: theme.textTheme.bodySmall),
            const SizedBox(width: 4), const Icon(Icons.chevron_right),
          ]),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const ThemePage()))),
        ListTile(leading: const Icon(Icons.image_outlined), title: const Text('发现页海报'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(poster == null ? '默认' : '自定义', style: theme.textTheme.bodySmall),
            const SizedBox(width: 4), const Icon(Icons.chevron_right),
          ]),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const DiscoveryPosterPage()))),
        if (canSetupHidden) ListTile(leading: const Icon(Icons.lock_outline),
          title: const Text('开启隐藏空间'), trailing: const Icon(Icons.chevron_right),
          onTap: setupPrivateSpace),
        if (private && !guest) ListTile(leading: const Icon(Icons.offline_pin_outlined),
          title: const Text('本机书源'), trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const SourceExecutionPage()))),
        if (private && !guest && policy.canManageChildren) ListTile(leading: const Icon(Icons.source_outlined),
          title: const Text('隐藏空间书源管理'), trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => sourceManagement()))),
        if (private) ...[
          ListTile(leading: const Icon(Icons.lock_clock_outlined), title: const Text('后台自动锁定'),
            trailing: const Icon(Icons.chevron_right), onTap: configureSpaceLock),
          ListTile(leading: const Icon(Icons.password), title: const Text('隐藏空间密码设置'),
            trailing: const Icon(Icons.chevron_right), onTap: () async {
              final owner = PrivacySpace.accountOf(accountScope);
              await manageProtectedKey(context, ProtectedKey(owner, 'hidden-space'), title: '隐藏空间密码设置',
                onPasswordChanged: () => unawaited(PrivateFeatures.noteHiddenPassword(owner, 'changed')));
            }),
          ListTile(leading: const Icon(Icons.logout), title: const Text('退出隐藏空间'),
            trailing: const Icon(Icons.chevron_right), onTap: () async {
              space.select(null); await stopAudioForAccountChange();
            }),
        ],
      ];
      return ListView(padding: EdgeInsets.zero, children: [
        ColoredBox(color: qiyeAppearance.themeId == 'white' ? Colors.white : Colors.transparent,
          child: Padding(padding: const EdgeInsets.fromLTRB(16, 17, 16, 14), child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              InkWell(onTap: profileAction, borderRadius: BorderRadius.circular(12),
                child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Row(children: [
                  GestureDetector(
                    key: const ValueKey('my-profile-avatar-gesture'),
                    onTap: profileAction,
                    onLongPress: private && privateFeatures.fileVault ? () => unawaited(openPrivateFiles()) : null,
                    child: CircleAvatar(radius: 26,
                      backgroundColor: shell.pureWhite ? const Color(0xfffcebef) : theme.colorScheme.primaryContainer,
                      backgroundImage: image, child: image == null
                        ? Icon(Icons.person_outline, size: 26,
                          color: shell.pureWhite ? shell.selectedLabel : theme.colorScheme.onPrimaryContainer) : null),
                  ),
                  const SizedBox(width: 13),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(signedIn ? display.isEmpty ? '我的书房' : display : guest ? '访客模式' : '点击登录',
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
                    Text(signedIn ? signature.isEmpty ? '查看个人资料' : signature : '登录后同步收藏、历史和进度',
                      maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                  ])),
                  const Icon(Icons.chevron_right),
                ])),
              ),
            ],
          ))),
        ColoredBox(
          color: qiyeAppearance.themeId == 'white' ? const Color(0xfff5f5f7) : Colors.transparent,
          child: Padding(padding: const EdgeInsets.fromLTRB(15, 13, 15, 22), child: Column(children: [
            panel('常用功能', GridView.count(shrinkWrap: true, padding: EdgeInsets.zero,
              physics: const NeverScrollableScrollPhysics(), crossAxisCount: columns, mainAxisExtent: tileHeight,
              children: [
                actionTile(Icons.person_outline, '个人资料', '头像与昵称', const Color(0xffba3851), profileAction),
                if (!private && signedIn && policy.canManageChildren)
                  actionTile(Icons.people_alt_outlined, '子账号', '成员与权限', const Color(0xff6355b6), () async {
                    await Navigator.push(context, QiyeRoute(builder: (_) => const ChildAccountsPage()));
                  }),
                actionTile(Icons.file_download_outlined, '本地与下载', '文件与缓存',
                  const Color(0xff966326), () => openLocalLibrary(context)),
                if (policy.shareAllowed)
                  actionTile(Icons.ios_share_outlined, '我的分享', '分享管理', const Color(0xff29796d), () async {
                    await Navigator.push(context, QiyeRoute(builder: (_) => const ShareManagerPage()));
                  }),
              ],
            )),
            panel('设置', Column(children: [
              for (var i = 0; i < settingsTiles.length; i++) ...[
                if (i > 0) const Divider(height: 1, indent: 8, endIndent: 8),
                ListTileTheme(
                  data: shell.pureWhite ? const ListTileThemeData() : ListTileThemeData(
                    textColor: shell.menuText, iconColor: shell.menuIcon),
                  child: settingsTiles[i],
                ),
              ],
            ])),
            Card(color: panelColor, margin: EdgeInsets.zero, child: const ListTile(
              leading: Icon(Icons.info_outline), title: Text('当前版本'),
              trailing: Text('1.4.9 · Build 113'),
            )),
          ])),
        ),
      ]);
    }

    Widget audioMiniPlayer() {
      return ValueListenableBuilder<bool>(
        valueListenable: audioReadyNotifier,
        builder: (_, ready, __) {
          if (!ready) return const SizedBox.shrink();
          return StreamBuilder<MediaItem?>(
            stream: audioHandler.mediaItem,
            builder: (_, snapshot) {
              if (snapshot.data == null || audioHandler.work == null) return const SizedBox.shrink();
              return StreamBuilder<PlaybackState>(
                stream: audioHandler.playbackState,
                builder: (_, state) {
                  if (state.data?.processingState == AudioProcessingState.idle) return const SizedBox.shrink();
                  return Material(
                    color: Theme.of(context).colorScheme.secondaryContainer,
                    child: ListTile(dense: true, leading: const Icon(Icons.headphones),
                      title: Text(snapshot.data!.album ?? '', maxLines: 1), subtitle: Text(snapshot.data!.title, maxLines: 1),
                      trailing: IconButton(icon: Icon(state.data?.playing == true ? Icons.pause : Icons.play_arrow),
                        onPressed: () => state.data?.playing == true ? audioHandler.pause() : audioHandler.play()),
                      onTap: () => Navigator.push(context, QiyeRoute(builder: (_) => const AudioPage()))),
                  );
                },
              );
            },
          );
        },
      );
    }

    final pages = <Widget>[
      QiyeLibraryPage(key: ValueKey('library-$accountScope'), api: api, workKind: workKind,
        embedded: true, fileVaultAllowed: privateFeatures.hiddenSpace && privateFeatures.fileVault && space.active),
      discoveryPage(),
      myPage(),
    ];
    return Scaffold(
      backgroundColor: qiyeAppearance.themeId == 'white' ? Colors.white : Colors.transparent,
      body: SafeArea(bottom: false, child: Column(children: [
        if (loading) const LinearProgressIndicator(minHeight: 2),
        Expanded(child: IndexedStack(index: primaryTab, children: pages)),
      ])),
      bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
        audioMiniPlayer(),
        QiyeBottomNav(index: primaryTab, onSelect: selectPrimaryTab,
          openHiddenSpace: !space.active && hiddenSpaceConfigured && privateFeatures.hiddenSpace
            ? () => unawaited(accessPrivateSpace()) : null),
      ]),
    );
  }

}

class QiyeLibraryPage extends StatefulWidget {
  final QReadBackend? api;
  final MediaKind Function(Work) workKind;
  final bool embedded, fileVaultAllowed;
  const QiyeLibraryPage({super.key, required this.api, required this.workKind,
    this.embedded = false, this.fileVaultAllowed = false});
  @override State<QiyeLibraryPage> createState() => _QiyeLibraryPageState();
}

class _QiyeLibraryPageState extends State<QiyeLibraryPage> {
  String section = 'shelf', groupFilter = '';
  String owner = '';
  bool selecting = false;
  int _loadId = 0;
  final _oldest = <String,bool>{};
  bool get oldest => _oldest[section] ?? false;
  bool manualShelfOrder = false;
  List<String> shelfOrderKeys = [];
  Map<String, List<String>> folderOrders = {};
  int _shelfOrderEdit = 0;
  EdgeDraggingAutoScroller? _shelfScroller;
  String? _draggedWork;
  String? _folderHoverKey;
  bool _folderHoverReady = false;
  int _folderBlinkTick = 0;
  Timer? _folderHoverTimer, _folderBlinkTimer;
  List<String> _dragPreviousKeys = [];
  bool _dragWasManual = false;
  String? _lastReorderTarget;
  final _dragMoving = ValueNotifier(false);
  final _folderUpdates = ValueNotifier(0);
  Offset? _dragPointerStart;
  OverlayEntry? _workMenuEntry;

  StreamSubscription<String>? _records;
  final selected = <String>{};
  List<Work> shelves = [], histories = [];
  List<FilmSource> filmSources = [];
  List<Map<String, dynamic>> groups = [];
  Map<String, List<String>> memberships = {};
  bool groupSyncAvailable = false, openingVault = false;
  bool? vaultConfigured;
  String? get vaultOwner {
    if (!widget.fileVaultAllowed || !PrivacySpace.isPrivate(owner)) return null;
    final account = PrivacySpace.accountOf(owner);
    return PrivacySpace.instance.owner == account ? account : null;
  }

  Future<void> refreshVaultSetup() async {
    final account = vaultOwner;
    if (account == null) return;
    try {
      final configured = await ProtectedKey(account, 'file-vault').exists();      if (mounted && vaultOwner == account) setState(() => vaultConfigured = configured);
    } catch (_) {
      // The vault checks secure storage again before opening or initializing.
      if (mounted && vaultOwner == account) setState(() => vaultConfigured = false);
    }
  }

  @override
  void didUpdateWidget(covariant QiyeLibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fileVaultAllowed != widget.fileVaultAllowed) vaultConfigured = null;
  }

  Future<void> openVault() async {
    final account = vaultOwner;
    if (account == null || openingVault) return;
    openingVault = true;
    try {
      await openEncryptedVault(context, account);
    } finally {
      openingVault = false;
      await refreshVaultSetup();
    }
  }

  @override
  void initState() {
    super.initState();
    accountTools.addListener(libraryAccountChanged);
    _records = DeviceSync.changes.stream.listen((scope) {
      if (mounted && scope == owner) unawaited(load());
    });
    unawaited(load());
  }

  void libraryAccountChanged() {
    if (!mounted) return;
    if (owner.isNotEmpty && owner != accountTools.scope) {
      _loadId++;
      _endShelfDrag();
      _shelfOrderEdit++;
      setState(() {
        owner=''; shelves=[]; histories=[]; filmSources=[]; groups=[]; memberships={}; selected.clear();
        manualShelfOrder = false; shelfOrderKeys = [];
      });
    }
    unawaited(load());
  }

  @override
  void dispose() {
    _records?.cancel();
    _endShelfDrag();
    _dragMoving.dispose();
    _folderUpdates.dispose();
    _removeWorkMenu();
    accountTools.removeListener(libraryAccountChanged);
    super.dispose();
  }

  bool film(Work work) => work.raw['filmRecord'] == true || work.url.startsWith('film://');

  List<String> groupIdsFor(Work work) =>
      memberships[LibraryActions.groupKey(work)] ?? const [];

  Future<void> load() async {
    final orderEdit = _shelfOrderEdit;
    final id = ++_loadId, requested = await Prefs.currentScope();
    if (!mounted || id != _loadId) return;
    if (owner != requested) owner = requested;
    final sync = DeviceSync(requested);
    try {
      final shelf = await sync.shelf(), history = await sync.books('history');
      final groupData = await sync.groups(), permissions = await AccountPolicy.current();
      final oldestShelf = await sync.oldest('shelf'), oldestHistory = await sync.oldest('history');
      final shelfOrder = await sync.shelfOrder();
      final localFilmSources = await FilmStore.sources(scope: requested);
      bool allowed(Work work) => permissions.allows(film(work) ? 'film' : widget.workKind(work).name);
      if (!mounted || id != _loadId || requested != await Prefs.currentScope()) return;
      setState(() {
        shelves = shelf.where(allowed).toList();
        histories = history.where(allowed).toList();
        filmSources = localFilmSources;
        groups = unpackList(groupData['groups']);
        final raw = groupData['memberships'];
        memberships = {
          if (raw is Map) for (final entry in raw.entries)
            if (entry.value is List) '${entry.key}':(entry.value as List).whereType<String>().toList(),
        };
        final rawFolderOrders = groupData['folderOrders'];
        folderOrders = {
          if (rawFolderOrders is Map) for (final entry in rawFolderOrders.entries)
            if (entry.value is List) '${entry.key}': (entry.value as List).whereType<String>().toList(),
        };
        _oldest['shelf']=oldestShelf;
        _oldest['history']=oldestHistory;
        if (orderEdit == _shelfOrderEdit && _draggedWork == null) {
          final remoteLayout = (groupData['layout'] as List?)?.whereType<String>().toList();
          manualShelfOrder = shelfOrder.active || remoteLayout != null && shelfOrder.keys.isEmpty;
          shelfOrderKeys = manualShelfOrder ? remoteLayout ?? shelfOrder.keys : shelfOrder.keys;
        }
        groupSyncAvailable = true;
      });
      _folderUpdates.value++;
    } catch (error) {
      if (mounted && id == _loadId) notice(context,'无法读取本地书架：$error');
    }
  }

  Future<void> changeSort() async {
    final kind = section, next = !oldest;
    setState(() => _oldest[kind]=next);
    try { await DeviceSync(owner).setOldest(kind,next); }
    catch (error) { if (mounted) notice(context,'排序保存失败：$error'); }
  }

  List<Work> orderedShelf() {
    if (!manualShelfOrder) {
      return oldest ? shelves.reversed.toList() : List.of(shelves);
    }
    final pending = {for (final work in shelves) LibraryActions.key(work): work};
    return [
      for (final key in shelfOrderKeys)
        if (pending.remove(key) case final work?) work,
      ...pending.values,
    ];
  }

  List<String> _shelfKeys(List<Work> loose, List<Map<String, dynamic>> folders) {
    final keys = [
      ...loose.map(LibraryActions.key),
      ...folders.map((folder) => "folder:${folder['id']}"),
    ];
    if (!manualShelfOrder) return keys;
    final remaining = keys.toSet();
    return [for (final key in shelfOrderKeys) if (remaining.remove(key)) key, ...remaining];
  }

  List<String> _currentShelfKeys() => _shelfKeys(
    orderedShelf().where((work) => groupIdsFor(work).isEmpty).toList(), groups);

  Future<void> changeShelfSort(String mode) async {
    final scope = owner;
    if (scope.isEmpty) return;
    final sync = DeviceSync(scope);
    final active = mode == 'manual';
    final keys = shelfOrderKeys.isNotEmpty ? shelfOrderKeys : _currentShelfKeys();
    _shelfOrderEdit++;
    setState(() {
      manualShelfOrder = active;
      shelfOrderKeys = keys;
      if (!active) _oldest['shelf'] = mode == 'oldest';
    });
    try {
      await sync.setShelfOrder(active, keys);
      if (!active) await sync.setOldest('shelf', mode == 'oldest');
    } catch (error) {
      if (mounted && owner == scope) notice(context, '排序保存失败：$error');
    }
  }

  void _previewReorder(String from, String to) {
    if (_draggedWork != from || from == to || to == _lastReorderTarget) return;
    final keys = _currentShelfKeys();
    final start = keys.indexOf(from), end = keys.indexOf(to);
    if (start < 0 || end < 0) return;
    keys.insert(end, keys.removeAt(start));
    _lastReorderTarget = to;
    _shelfOrderEdit++;
    setState(() { manualShelfOrder = true; shelfOrderKeys = keys; });
  }

  Future<void> _saveReorderedShelf() async {
    final scope = owner;
    if (scope.isEmpty || !manualShelfOrder || _lastReorderTarget == null) return;
    try {
      final keys = List<String>.of(shelfOrderKeys);
      await DeviceSync(scope).setShelfOrder(true, keys);
      await LibraryActions.groupOperation('layout', keys: keys, expectedScope: scope);
    } catch (error) {
      if (mounted && owner == scope) notice(context, '顺序保存失败：$error');
    }
  }

  void _removeWorkMenu() {
    _workMenuEntry?.remove();
    _workMenuEntry = null;
  }

  void _showShelfMenu(BuildContext cardContext,
      List<({IconData icon, String title, VoidCallback action})> items) {
    _removeWorkMenu();
    final overlay = Overlay.of(cardContext);
    final overlayBox = overlay.context.findRenderObject() as RenderBox?;
    final cardBox = cardContext.findRenderObject() as RenderBox?;
    if (overlayBox == null || cardBox == null) return;
    final origin = cardBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final right = overlayBox.size.width - origin.dx - cardBox.size.width;
    final menuWidth = (overlayBox.size.width - 16).clamp(0, 178).toDouble();
    final left = right >= menuWidth + 12
        ? origin.dx + cardBox.size.width + 8
        : (origin.dx - menuWidth - 8).clamp(8.0, overlayBox.size.width - menuWidth - 8).toDouble();
    final top = origin.dy.clamp(8.0, (overlayBox.size.height - 180).clamp(8.0, double.infinity)).toDouble();
    _workMenuEntry = OverlayEntry(builder: (overlayContext) {
      final colors = QiyeShellPalette.of(overlayContext);
      return Stack(children: [
        Positioned.fill(child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _removeWorkMenu,
          child: const SizedBox.expand(),
        )),
        Positioned(left: left, top: top, width: menuWidth, child: Material(
          elevation: 12, color: colors.menuSurface, surfaceTintColor: Colors.transparent,
          borderRadius: BorderRadius.circular(16), clipBehavior: Clip.antiAlias,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final item in items) _sideMenuItem(overlayContext, item.icon, item.title, () {
              _removeWorkMenu();
              item.action();
            }),
          ]),
        )),
      ]);
    });
    overlay.insert(_workMenuEntry!);
  }

  void _showWorkMenu(BuildContext cardContext, Work work) {
    _showShelfMenu(cardContext, [
      if (section == 'shelf') ...[
        (icon: Icons.folder_open_outlined, title: '移入文件夹', action: () => unawaited(assignToGroup([work]))),
        (icon: Icons.bookmark_remove_outlined, title: '取消收藏', action: () => unawaited(remove([work]))),
      ] else ...[
        (icon: Icons.bookmark_add_outlined, title: '加入收藏', action: () async {
          final api = widget.api;
          if (api == null) { notice(context, '请先连接账号'); return; }
          await LibraryActions.add(Work.fromJson({...work.raw, '_category': widget.workKind(work).name}), api);
          await load();
          if (mounted) notice(context, '已加入收藏');
        }),
        (icon: Icons.history_toggle_off, title: '移除浏览记录', action: () => unawaited(remove([work]))),
      ],
    ]);
  }

  Widget _sideMenuItem(BuildContext context, IconData icon, String title, VoidCallback action) {
    final colors = QiyeShellPalette.of(context);
    return InkWell(onTap: action, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 13),
      child: Row(children: [Icon(icon, size: 19, color: colors.pureWhite ? null : colors.menuIcon),
        const SizedBox(width: 10), Expanded(child: Text(title,
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: colors.pureWhite ? null : colors.menuText)))])));
  }

  void _startShelfDrag(BuildContext context, String key, VoidCallback showMenu) {
    final pointerStart = _dragPointerStart;
    _endShelfDrag(restore: true);
    _dragPointerStart = pointerStart;
    _draggedWork = key;
    _dragWasManual = manualShelfOrder;
    _dragPreviousKeys = List.of(shelfOrderKeys);
    _shelfScroller = EdgeDraggingAutoScroller(Scrollable.of(context), velocityScalar: 12);
    showMenu();
  }

  void _moveShelfDrag(DragUpdateDetails details, String key) {
    final start = _dragPointerStart;
    if (start != null && (details.globalPosition - start).distance > 9) {
      _dragMoving.value = true;
      _removeWorkMenu();
    }
    final scroller = _shelfScroller;
    if (scroller == null || !_dragMoving.value || _draggedWork != key) return;
    final height = scroller.scrollable.position.viewportDimension.clamp(1, 84).toDouble();
    scroller.startAutoScrollIfNecessary(Rect.fromCenter(center: details.globalPosition, width: 1, height: height));
  }

  void _clearFolderHover() {
    _folderHoverTimer?.cancel(); _folderHoverTimer = null;
    _folderBlinkTimer?.cancel(); _folderBlinkTimer = null;
    _folderHoverKey = null; _folderHoverReady = false; _folderBlinkTick = 0;
  }

  void _endShelfDrag({bool restore = false}) {
    if (restore && _lastReorderTarget != null && mounted) {
      _shelfOrderEdit++;
      setState(() { manualShelfOrder = _dragWasManual; shelfOrderKeys = _dragPreviousKeys; });
    }
    _draggedWork = null;
    _dragMoving.value = false;
    _clearFolderHover();
    _shelfScroller?.stopAutoScroll();
    _shelfScroller = null;
    _dragPointerStart = null;
    _lastReorderTarget = null;
    _dragPreviousKeys = [];
  }

  void _hoverShelfWork(String target) {
    final source = _draggedWork;
    if (source == null || source == target || _folderHoverKey == target) return;
    _folderHoverTimer?.cancel(); _folderBlinkTimer?.cancel();
    setState(() { _folderHoverKey = target; _folderHoverReady = false; _folderBlinkTick = 0; });
    _folderHoverTimer = Timer(const Duration(milliseconds: 720), () {
      if (!mounted || _draggedWork != source || _folderHoverKey != target) return;
      setState(() => _folderHoverReady = true);
      var count = 0;
      _folderBlinkTimer = Timer.periodic(const Duration(milliseconds: 145), (timer) {
        if (!mounted || _draggedWork != source || _folderHoverKey != target || count >= 6) {
          timer.cancel(); return;
        }
        count++;
        setState(() => _folderBlinkTick = count);
      });
    });
  }

  void _leaveShelfWork(String target) {
    if (_folderHoverKey == target && mounted) setState(_clearFolderHover);
  }

  Future<bool> _assignToGroupId(String id, List<Work> works) async {
    final scope = owner;
    if (works.isEmpty || scope.isEmpty) return false;
    try {
      final result = await LibraryActions.groupOperation('assign', id: id,
        books: works, expectedScope: scope);
      final saved = result['memberships'] as Map;
      if (!works.every((work) {
        final ids = saved[LibraryActions.key(work)];
        return ids is List && ids.contains(id);
      })) throw const FormatException('归组记录未保存');
      await load();
      if (mounted && owner == scope) notice(context, '${works.length} 部作品已移入文件夹');
      return mounted && owner == scope;
    } catch (error) {
      if (mounted && owner == scope) notice(context, '移入文件夹失败：$error');
      return false;
    }
  }

  Future<void> _createFolderFromDrop(String sourceKey, String targetKey) async {
    final scope = owner;
    final source = shelves.where((work) => LibraryActions.key(work) == sourceKey).firstOrNull;
    final target = shelves.where((work) => LibraryActions.key(work) == targetKey).firstOrNull;
    if (source == null || target == null || sourceKey == targetKey || scope.isEmpty) return;
    var name = '新建文件夹'; var suffix = 2;
    final names = groups.map((group) => '${group['name']}'.toLowerCase()).toSet();
    while (names.contains(name.toLowerCase())) { name = '新建文件夹 $suffix'; suffix++; }
    try {
      final created = await LibraryActions.groupOperation('create', name: name,
        books: [source, target], expectedScope: scope);
      final folder = unpackList(created['groups']).where((group) => group['name'] == name).firstOrNull;
      if (folder == null) throw const FormatException('文件夹创建结果无效');
      await load();
      if (mounted && owner == scope) notice(context, '已创建文件夹，并放入两部作品');
    } catch (error) {
      if (mounted && owner == scope) notice(context, '自动创建文件夹失败：$error');
    }
  }

  Widget shelfDragCard(Work work, Widget card, {required bool canReorder}) {
    final key = LibraryActions.key(work);
    final colors = QiyeShellPalette.of(context);
    final hover = colors.tabIndicator;
    return Builder(builder: (tileContext) => Listener(
      onPointerDown: (event) => _dragPointerStart = event.position,
      child: DragTarget<String>(
        onWillAcceptWithDetails: (details) => details.data != key && details.data == _draggedWork,
        onMove: (details) {
          final start = _dragPointerStart;
          if (start == null || (details.offset - start).distance <= 9 || !canReorder) return;
          if (!_dragMoving.value) { _dragMoving.value = true; _removeWorkMenu(); }
          final box = tileContext.findRenderObject() as RenderBox?;
          if (box == null || !box.hasSize) return;
          final point = box.globalToLocal(details.offset);
          if (!details.data.startsWith('folder:') && point.dx > box.size.width * .18 && point.dx < box.size.width * .82) {
            _hoverShelfWork(key);
          } else {
            if (_folderHoverKey != null) setState(_clearFolderHover);
            _previewReorder(details.data, key);
          }
        },
        onLeave: (_) => _leaveShelfWork(key),
        onAcceptWithDetails: (details) {
          if (!_dragMoving.value || !canReorder) return;
          if (!details.data.startsWith('folder:') && _folderHoverKey == key && _folderHoverReady) {
            _endShelfDrag(restore: true);
            unawaited(_createFolderFromDrop(details.data, key));
          } else {
            _previewReorder(details.data, key);
            unawaited(_saveReorderedShelf());
          }
        },
        builder: (context, candidates, _) => LayoutBuilder(
          builder: (context, bounds) => LongPressDraggable<String>(
            data: key,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            maxSimultaneousDrags: 1,
            onDragStarted: () => _startShelfDrag(tileContext, key, () => _showWorkMenu(tileContext, work)),
            onDragUpdate: (details) => _moveShelfDrag(details, key),
            onDragCompleted: () { if (mounted && _draggedWork == key) _endShelfDrag(); },
            onDraggableCanceled: (_, _) {
              if (mounted && _draggedWork == key) _endShelfDrag(restore: true);
            },
            feedback: ValueListenableBuilder<bool>(
              valueListenable: _dragMoving,
              builder: (_, moving, child) => moving ? child! : const SizedBox.shrink(),
              child: Transform.translate(
                offset: Offset(-bounds.maxWidth / 2, -bounds.maxHeight * .37),
                child: Material(type: MaterialType.transparency,
                  child: SizedBox(width: bounds.maxWidth, height: bounds.maxHeight,
                    child: Transform.scale(scale: .88, child: card))),
              ),
            ),
            childWhenDragging: ValueListenableBuilder<bool>(
              valueListenable: _dragMoving,
              builder: (_, moving, child) => Opacity(opacity: moving ? .22 : 1, child: child),
              child: card,
            ),
            child: Stack(fit: StackFit.expand, children: [
              card,
              if (_folderHoverKey == key)
                IgnorePointer(child: AnimatedContainer(duration: const Duration(milliseconds: 105),
                  decoration: BoxDecoration(
                    color: hover.withValues(alpha: _folderHoverReady && _folderBlinkTick.isOdd ? .18 : .06),
                    border: Border.all(color: hover, width: _folderHoverReady ? 2 : 1),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  alignment: Alignment.topRight,
                  child: _folderHoverReady ? Padding(padding: const EdgeInsets.all(4),
                    child: CircleAvatar(radius: 11, backgroundColor: colors.selectedIcon,
                      child: Icon(Icons.create_new_folder_outlined, size: 14, color: colors.iconDetail))) : null,
                )),
            ]),
          ),
        ),
      ),
    ));
  }

  List<Work> _folderContents(String id) {
    final pending = {
      for (final work in orderedShelf())
        if (groupIdsFor(work).contains(id)) LibraryActions.key(work): work,
    };
    return [
      for (final key in folderOrders[id] ?? const <String>[])
        if (pending.remove(key) case final work?) work,
      ...pending.values,
    ];
  }

  WorkGridCard _shelfWorkCard(Work work, {VoidCallback? onSelect,
      VoidCallback? onLongPress, VoidCallback? onReturn, bool enableLongPress = true}) =>
      WorkGridCard(work: work, api: widget.api, kind: widget.workKind(work), libraryScope: owner,
        filmSource: film(work) ? filmSources.where((source) => FilmStore.matchesSource(work, source)).firstOrNull : null,
        onReturn: onReturn ?? () => unawaited(load()), showFavoriteAction: false,
        enableLongPress: enableLongPress, onLongPress: onLongPress, onSelect: onSelect);

  Future<void> _moveOutOfFolder(String id, List<Work> works) async {
    final requested = owner;
    if (works.isEmpty || requested.isEmpty) return;
    try {
      await LibraryActions.groupOperation('extract', id: id, books: works, expectedScope: requested);
      await load();
      if (mounted && owner == requested) notice(context, '已移回收藏外层');
    } catch (error) {
      if (mounted && owner == requested) notice(context, '移出文件夹失败：$error');
    }
  }

  Future<void> _openFolder(Map<String, dynamic> group) async {
    final id = '${group['id']}', scope = owner;
    if (id.isEmpty || scope.isEmpty) return;
    try {
      await showDialog<void>(
        context: context,
        barrierColor: const Color(0x37232330),
        builder: (_) => ListenableBuilder(
          listenable: Listenable.merge([accountTools, _folderUpdates]),
          builder: (dialogContext, _) {
            if (!mounted || owner != scope || (accountTools.scope.isNotEmpty && scope != accountTools.scope)) {
              return const SizedBox.shrink();
            }
            final title = groups.where((group) => group['id'] == id).firstOrNull?['name'];
            return _LibraryFolderDialog(
              title: '${title ?? group['name'] ?? '文件夹'}',
              works: title == null ? const [] : _folderContents(id),
              buildCard: (work, selected) => _shelfWorkCard(work, onSelect: selected, enableLongPress: false),
              showMenu: _showShelfMenu, closeMenu: _removeWorkMenu,
              onRemove: (works) => remove(works),
              onExtract: (works) => _moveOutOfFolder(id, works),
              onOrder: (keys) async {
                try {
                  await LibraryActions.groupOperation('folderOrder', id: id, keys: keys, expectedScope: scope);
                  await load();
                } catch (error) {
                  if (mounted && owner == scope) notice(context, '顺序保存失败：$error');
                }
              },
            );
          },
        ),
      );
    } finally {
      _removeWorkMenu();
    }
    if (mounted && owner == scope) await load();
  }

  void _showFolderMenu(BuildContext context, Map<String, dynamic> group) {
    _showShelfMenu(context, [
      (icon: Icons.edit_outlined, title: '修改名称', action: () => unawaited(renameGroup(group))),
      (icon: Icons.delete_outline, title: '删除文件夹', action: () => unawaited(deleteGroup(group))),
    ]);
  }

  Widget folderGridTile(Map<String, dynamic> group, List<Work> contents) {
    final id = '${group['id'] ?? ''}', key = 'folder:$id';
    final title = '${group['name'] ?? '文件夹'}', caption = '${contents.length} 部作品';
    final covers = contents.take(4).map((work) => _shelfWorkCard(work).coverImage()).toList();
    return Builder(builder: (tileContext) => Listener(
      onPointerDown: (event) => _dragPointerStart = event.position,
      child: DragTarget<String>(
        onWillAcceptWithDetails: (details) => details.data != key && details.data == _draggedWork,
        onMove: (details) {
          if (_dragMoving.value && details.data.startsWith('folder:')) _previewReorder(details.data, key);
        },
        onAcceptWithDetails: (details) {
          if (!_dragMoving.value) return;
          if (details.data.startsWith('folder:')) {
            _previewReorder(details.data, key);
            unawaited(_saveReorderedShelf());
          } else {
            final work = shelves.where((item) => LibraryActions.key(item) == details.data).firstOrNull;
            _endShelfDrag(restore: true);
            if (work != null) unawaited(_assignToGroupId(id, [work]));
          }
        },
        builder: (context, candidates, _) {
          final card = Semantics(
            button: true, label: '$title，$caption',
            child: InkWell(onTap: () => _openFolder(group), borderRadius: BorderRadius.circular(13),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: FolderGlass(covers: covers, hovered: candidates.any((item) =>
                  item != null && !item.startsWith('folder:')))),
                const SizedBox(height: 5),
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                Text(caption, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ]),
            ),
          );
          if (selecting) return card;
          return LayoutBuilder(builder: (context, bounds) => LongPressDraggable<String>(
            data: key,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            maxSimultaneousDrags: 1,
            onDragStarted: () => _startShelfDrag(tileContext, key, () => _showFolderMenu(tileContext, group)),
            onDragUpdate: (details) => _moveShelfDrag(details, key),
            onDragCompleted: () { if (mounted && _draggedWork == key) _endShelfDrag(); },
            onDraggableCanceled: (_, _) {
              if (mounted && _draggedWork == key) _endShelfDrag(restore: true);
            },
            feedback: ValueListenableBuilder<bool>(
              valueListenable: _dragMoving,
              builder: (_, moving, child) => moving ? child! : const SizedBox.shrink(),
              child: Transform.translate(offset: Offset(-bounds.maxWidth / 2, -bounds.maxHeight * .37),
                child: Material(type: MaterialType.transparency,
                  child: SizedBox(width: bounds.maxWidth, height: bounds.maxHeight, child: card))),
            ),
            childWhenDragging: ValueListenableBuilder<bool>(
              valueListenable: _dragMoving,
              builder: (_, moving, child) => Opacity(opacity: moving ? .25 : 1, child: child),
              child: card,
            ),
            child: card,
          ));
        },
      ),
    ));
  }

  Future<String?> askGroupName({String title = '新建文件夹', String initial = ''}) {
    var name = initial;
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(
            hintText: '例如：正在追、稍后看、喜欢的小说',
          ),
          onChanged: (value) => name = value,
          onFieldSubmitted: (value) => Navigator.pop(dialogContext, value.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, name.trim()), child: const Text('保存')),
        ],
      ),
    );
  }

  Future<void> createGroup() async {
    final name = await askGroupName();
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      await LibraryActions.groupOperation('create', name: name.trim(), expectedScope: owner);
      await load();
      if (mounted) notice(context, '分组已创建');
    } catch (error) {
      if (mounted) notice(context, '创建分组失败：' + error.toString());
    }
  }

  Future<void> renameGroup(Map<String, dynamic> group) async {
    final name = await askGroupName(title: '修改文件夹名称', initial: group['name']?.toString() ?? '');
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      await LibraryActions.groupOperation('rename', id: group['id'].toString(), name: name.trim(), expectedScope: owner);
      await load();
      if (mounted) notice(context, '分组名称已更新');
    } catch (error) {
      if (mounted) notice(context, '重命名失败：' + error.toString());
    }
  }

  Future<void> deleteGroup(Map<String, dynamic> group) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('删除分组“' + group['name'].toString() + '”？'),
        content: const Text('只解除作品与该分组的归组关系，不会删除书架收藏、阅读进度或本地文件。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('删除分组')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await LibraryActions.groupOperation('delete', id: group['id'].toString(), expectedScope: owner);
      await load();
      if (mounted) notice(context, '分组已删除，作品收藏保留');
    } catch (error) {
      if (mounted) notice(context, '删除分组失败：' + error.toString());
    }
  }

  Future<void> manageGroups() async {
    final colors = QiyeShellPalette.of(context);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: colors.pureWhite ? null : colors.menuSurface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * 0.65,
          child: Column(
            children: [
              ListTile(
                title: const Text('管理书架分组'),
                subtitle: const Text('一部作品可以同时加入多个分组'),
                trailing: IconButton(
                  tooltip: '新建分组',
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    unawaited(createGroup());
                  },
                  icon: const Icon(Icons.add),
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: groups.isEmpty
                    ? const Center(child: Text('还没有分组，点击右上角 + 创建'))
                    : ListView(
                        children: groups.map((group) => ListTile(
                          leading: const Icon(Icons.folder_outlined),
                          title: Text(group['name'].toString()),
                          onTap: () {
                            Navigator.pop(sheetContext);
                            unawaited(_openFolder(group));
                          },
                          trailing: Wrap(
                            spacing: 0,
                            children: [
                              IconButton(
                                tooltip: '重命名',
                                onPressed: () {
                                  Navigator.pop(sheetContext);
                                  unawaited(renameGroup(group));
                                },
                                icon: const Icon(Icons.edit_outlined),
                              ),
                              IconButton(
                                tooltip: '删除分组',
                                onPressed: () {
                                  Navigator.pop(sheetContext);
                                  unawaited(deleteGroup(group));
                                },
                                icon: const Icon(Icons.delete_outline),
                              ),
                            ],
                          ),
                        )).toList(),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> assignToGroup(List<Work> works) async {
    if (works.isEmpty) return;
    if (groups.isEmpty) {
      notice(context, groupSyncAvailable ? '请先创建一个分组' : '请先连接栖页网页账号以同步分组');
      return;
    }
    final colors = QiyeShellPalette.of(context);
    final id = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: colors.pureWhite ? null : colors.menuSurface,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * 0.6,
          child: Column(
            children: [
              const ListTile(title: Text('添加到分组'), subtitle: Text('可重复选择，让作品同时属于多个分组')),
              Expanded(
                child: ListView(
                  children: groups.map((group) => ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(group['name'].toString()),
                    onTap: () => Navigator.pop(sheetContext, group['id'].toString()),
                  )).toList(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (id == null) return;
    if (mounted && await _assignToGroupId(id, works) && mounted) setState(selected.clear);
  }

  Future<void> unassignFromGroup(Work work, String groupId) async {
    try {
      await LibraryActions.groupOperation('unassign', id: groupId, books: [work], expectedScope: owner);
      await load();
      if (mounted) notice(context, '已从当前分组移除，收藏仍保留');
    } catch (error) {
      if (mounted) notice(context, '移出分组失败：' + error.toString());
    }
  }

  Future<void> showWorkActions(Work work, [BuildContext? cardContext]) async {
    _showWorkMenu(cardContext ?? context, work);
  }

  Future<void> remove(List<Work> rows) async {
    if (rows.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('移除 ' + rows.length.toString() + ' 项' + (section == 'shelf' ? '收藏？' : '历史？')),
        content: const Text('仅移除列表记录，保留作品文件和续播进度。删除收藏会同时解除所有分组关系。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('移除')),
        ],
      ),
    );
    if (ok != true) return;
    await LibraryActions.remove(rows, section);
    if (mounted) setState(() => selected.clear());
    await load();
  }

  @override
  Widget build(BuildContext context) {
    final colors = QiyeShellPalette.of(context);
    final sourceRows = section == 'shelf' ? orderedShelf() : oldest ? histories.reversed.toList() : histories;
    final rows = section == 'shelf'
        ? sourceRows.where((work) => groupIdsFor(work).isEmpty).toList()
        : sourceRows;
    final visibleGroups = section == 'shelf' && groupFilter.isEmpty ? groups : <Map<String, dynamic>>[];
    final cards = {for (final work in rows) LibraryActions.key(work): work};
    final folders = {for (final group in visibleGroups) "folder:${group['id']}": group};
    final positions = section == 'shelf'
        ? _shelfKeys(rows, visibleGroups)
        : rows.map(LibraryActions.key).toList();

    return Scaffold(
      appBar: widget.embedded ? null : AppBar(),
      body: Column(children: [
        Padding(padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
          child: Material(color: Colors.transparent, child: Column(children: [
            Row(children: [
              for (final entry in const {'shelf': '收藏作品', 'history': '浏览历史'}.entries)
                QiyeTabLabel(label: entry.value, selected: section == entry.key, onTap: () {
                  if (section == entry.key) return;
                  _endShelfDrag(restore: true);
                  _removeWorkMenu();
                  setState(() { section = entry.key; groupFilter = ''; selected.clear(); selecting = false; });
                }),
              const Spacer(),
              IconButton(tooltip: '刷新', onPressed: () {
                if (owner.isNotEmpty) DeviceSync(owner).schedule();
                unawaited(load());
              }, icon: const Icon(Icons.refresh)),
            ]),
            const Divider(height: 1),
          ]))),
        if (section == 'shelf') Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
          child: Row(children: [
            Expanded(child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
              for (final entry in const {'': '全部收藏', '__ungrouped__': '未分组'}.entries) ...[
                FilterChip(label: Text(entry.value), visualDensity: VisualDensity.compact,
                  shape: const StadiumBorder(), side: BorderSide.none,
                  showCheckmark: false, selected: groupFilter == entry.key,
                  onSelected: (_) => setState(() => groupFilter = entry.key)),
                const SizedBox(width: 6),
              ],
            ]))),
            IconButton(tooltip: '管理文件夹', onPressed: manageGroups, icon: const Icon(Icons.folder_copy_outlined)),
            IconButton(tooltip: '新建文件夹', onPressed: createGroup, icon: const Icon(Icons.create_new_folder_outlined)),
          ]),
        ),
        Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          if (section == 'shelf') PopupMenuButton<String>(
            tooltip: '收藏排序', initialValue: manualShelfOrder ? 'manual' : oldest ? 'oldest' : 'newest',
            onSelected: changeShelfSort,
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'manual', child: Text('自定义排序')),
              PopupMenuItem(value: 'newest', child: Text('最近收藏优先')),
              PopupMenuItem(value: 'oldest', child: Text('最早收藏优先')),
            ],
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.sort, size: 18, color: colors.pureWhite ? null : colors.tabIndicator), const SizedBox(width: 6),
                Text(manualShelfOrder ? '自定义排序' : oldest ? '最早优先' : '最近优先',
                  style: colors.pureWhite ? null : TextStyle(color: colors.selectedTab)),
              ])),
          ) else TextButton.icon(onPressed: changeSort, icon: const Icon(Icons.sort),
            label: Text(oldest ? '最早优先' : '最近优先')),
          TextButton(onPressed: () => setState(() { selecting = !selecting; selected.clear(); }),
            child: Text(selecting ? '完成' : '多选')),
          if (selecting) ...[
            TextButton(onPressed: () => setState(() => selected.addAll(rows.map(LibraryActions.key))), child: const Text('全选')),
            if (section == 'shelf') TextButton(
              onPressed: selected.isEmpty ? null : () => assignToGroup(rows.where((work) => selected.contains(LibraryActions.key(work))).toList()),
              child: const Text('批量归组')),
            TextButton(onPressed: selected.isEmpty ? null : () => remove(rows.where((work) => selected.contains(LibraryActions.key(work))).toList()),
              child: const Text('删除所选')),
          ] else TextButton(onPressed: rows.isEmpty ? null : () => remove(rows), child: const Text('清空')),
          if (section == 'shelf' && !groupSyncAvailable)
            const Text('连接网页账号后可同步文件夹', style: TextStyle(fontSize: 11, color: Colors.grey)),
        ]),
        Expanded(child: RefreshIndicator(
          onRefresh: load,
          child: LayoutBuilder(builder: (context, constraints) => GridView.builder(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 22),
            physics: const AlwaysScrollableScrollPhysics(),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: constraints.maxWidth < 600 ? 4 : (constraints.maxWidth / 132).floor().clamp(5, 10).toInt(),
              childAspectRatio: .51, crossAxisSpacing: constraints.maxWidth >= 600 ? 13 : 8,
              mainAxisSpacing: 11),
            itemCount: positions.length,
            findChildIndexCallback: (key) {
              if (key is! ValueKey<String>) return null;
              final index = positions.indexOf(key.value);
              return index < 0 ? null : index;
            },
            itemBuilder: (context, index) {
              final key = positions[index];
              final group = folders[key];
              if (group != null) {
                final id = '${group['id']}';
                return KeyedSubtree(key: ValueKey(key),
                  child: folderGridTile(group, _folderContents(id)));
              }
              final work = cards[key]!;
              final canDrag = section == 'shelf' && !selecting && positions.length > 1;
              final card = Stack(fit: StackFit.expand, children: [
                Positioned.fill(child: WorkGridCard(
                  work: work, api: widget.api, kind: widget.workKind(work), libraryScope: owner,
                  filmSource: film(work) ? filmSources.where((source) => FilmStore.matchesSource(work, source)).firstOrNull : null,
                  showFavoriteAction: false, onReturn: () => unawaited(load()),
                  enableLongPress: !canDrag && !selecting,
                  onLongPress: selecting ? null : () => _showWorkMenu(context, work),
                  onSelect: selecting ? () => setState(() {
                    final key = LibraryActions.key(work);
                    if (selected.contains(key)) selected.remove(key); else selected.add(key);
                  }) : null,
                )),
                if (selecting) Positioned(top: 0, right: 0, child: Checkbox(
                  value: selected.contains(LibraryActions.key(work)),
                  onChanged: (value) => setState(() {
                    final key = LibraryActions.key(work);
                    if (value == true) selected.add(key); else selected.remove(key);
                  }),
                )),
              ]);
              return KeyedSubtree(key: ValueKey(key),
                child: canDrag ? shelfDragCard(work, card, canReorder: positions.length > 1) : card);
            },
          )),
        )),
      ]),
    );
  }

}

class _LibraryFolderDialog extends StatefulWidget {
  const _LibraryFolderDialog({
    required this.title, required this.works, required this.buildCard,
    required this.showMenu, required this.closeMenu, required this.onRemove,
    required this.onExtract, required this.onOrder,
  });

  final String title;
  final List<Work> works;
  final Widget Function(Work, VoidCallback?) buildCard;
  final void Function(BuildContext, List<({IconData icon, String title, VoidCallback action})>) showMenu;
  final VoidCallback closeMenu;
  final Future<void> Function(List<Work>) onRemove, onExtract;
  final Future<void> Function(List<String>) onOrder;

  @override
  State<_LibraryFolderDialog> createState() => _LibraryFolderDialogState();
}

class _LibraryFolderDialogState extends State<_LibraryFolderDialog> {
  final _selected = <String>{};
  final _positions = <String>[];
  final _scroll = ScrollController();
  final _dragFeedback = ValueNotifier(false);
  EdgeDraggingAutoScroller? _autoScroll;
  bool _selecting = false, _moved = false, _saving = false;
  String? _dragged, _target;
  Offset? _start;

  List<Work> get _works {
    final pending = {for (final work in widget.works) LibraryActions.key(work): work};
    return [
      for (final key in _positions) if (pending.remove(key) case final work?) work,
      ...pending.values,
    ];
  }

  @override
  void didUpdateWidget(covariant _LibraryFolderDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    final keys = widget.works.map(LibraryActions.key).toSet();
    _selected.removeWhere((key) => !keys.contains(key));
    if (_dragged == null && !_saving) _positions.clear();
  }

  @override
  void dispose() {
    _autoScroll?.stopAutoScroll();
    _scroll.dispose();
    _dragFeedback.dispose();
    super.dispose();
  }

  void _resetDrag() {
    _autoScroll?.stopAutoScroll();
    _autoScroll = null;
    if (!mounted) return;
    _dragFeedback.value = false;
    setState(() {
      _dragged = null;
      _target = null;
      _moved = false;
      _start = null;
      _positions.clear();
    });
  }

  void _preview(String from, String to) {
    if (_dragged != from || from == to || !_moved || _target == to) return;
    final keys = _works.map(LibraryActions.key).toList();
    final start = keys.indexOf(from), end = keys.indexOf(to);
    if (start < 0 || end < 0) return;
    keys.insert(end, keys.removeAt(start));
    setState(() { _target = to; _positions..clear()..addAll(keys); });
  }

  Future<void> _saveOrder(String from, String to) async {
    _preview(from, to);
    final keys = _works.map(LibraryActions.key).toList();
    _saving = true;
    try { await widget.onOrder(keys); }
    finally { _saving = false; _resetDrag(); }
  }

  void _toggle(String key) {
    setState(() { if (!_selected.remove(key)) _selected.add(key); });
  }

  Widget _card(BuildContext context, Work work) {
    final key = LibraryActions.key(work);
    final card = Stack(fit: StackFit.expand, children: [
      widget.buildCard(work, _selecting ? () => _toggle(key) : null),
      if (_selecting) Positioned(top: 0, right: 0, child: Checkbox(
        value: _selected.contains(key), onChanged: (_) => _toggle(key))),
    ]);
    if (_selecting) return card;
    return Builder(builder: (tileContext) => Listener(
      onPointerDown: (event) => _start = event.position,
      child: DragTarget<String>(
        onWillAcceptWithDetails: (details) => details.data == _dragged && details.data != key,
        onMove: (details) => _preview(details.data, key),
        onAcceptWithDetails: (details) {
          if (_moved) unawaited(_saveOrder(details.data, key));
        },
        builder: (_, candidates, rejected) => LayoutBuilder(builder: (context, bounds) =>
          LongPressDraggable<String>(
            data: key,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            maxSimultaneousDrags: _saving || _dragged != null && _dragged != key ? 0 : 1,
            onDragStarted: () {
              setState(() { _dragged = key; _moved = false; });
              _autoScroll = EdgeDraggingAutoScroller(Scrollable.of(tileContext), velocityScalar: 12);
              widget.showMenu(tileContext, [
                (icon: Icons.bookmark_remove_outlined, title: '取消收藏',
                  action: () => unawaited(widget.onRemove([work]))),
                (icon: Icons.folder_open_outlined, title: '移出文件夹',
                  action: () => unawaited(widget.onExtract([work]))),
                (icon: Icons.checklist, title: '多选', action: () {
                  if (mounted) setState(() { _selecting = true; _selected.add(key); });
                }),
              ]);
            },
            onDragUpdate: (details) {
              final start = _start;
              if (!_moved && start != null && (details.globalPosition - start).distance > 9) {
                _dragFeedback.value = true;
                setState(() => _moved = true);
                widget.closeMenu();
              }
              if (_moved) _autoScroll?.startAutoScrollIfNecessary(Rect.fromCenter(
                center: details.globalPosition, width: 1, height: 42));
            },
            onDragEnd: (_) { if (!_saving) _resetDrag(); },
            feedback: ValueListenableBuilder<bool>(
              valueListenable: _dragFeedback,
              builder: (_, moving, child) => moving ? child! : const SizedBox.shrink(),
              child: Transform.translate(offset: Offset(-bounds.maxWidth / 2, -bounds.maxHeight * .3),
                child: Material(type: MaterialType.transparency,
                  child: SizedBox(width: bounds.maxWidth, height: bounds.maxHeight, child: card))),
            ),
            childWhenDragging: Opacity(opacity: _moved ? .24 : 1, child: card),
            child: candidates.isEmpty || !_moved ? card : DecoratedBox(
              decoration: BoxDecoration(border: Border.all(color: Theme.of(context).colorScheme.primary, width: 2),
                borderRadius: BorderRadius.circular(9)), position: DecorationPosition.foreground, child: card),
          ),
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final works = _works;
    final chosen = works.where((work) => _selected.contains(LibraryActions.key(work))).toList();
    final colors = QiyeShellPalette.of(context), theme = Theme.of(context);
    final frame = BorderRadius.circular(22);
    final size = MediaQuery.sizeOf(context);
    final panel = Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 17, vertical: 16),
      child: ClipRRect(borderRadius: frame, child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 11, sigmaY: 11),
        child: Container(
          constraints: BoxConstraints(maxWidth: 520, maxHeight: size.height * .67),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 15),
          decoration: BoxDecoration(
            color: colors.folderSurface.withValues(alpha: colors.dark ? .91 : .87),
            borderRadius: frame,
            border: Border.all(color: colors.pureWhite ? Colors.white.withValues(alpha: .93) : colors.glassEdge),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800))),
              IconButton(tooltip: '关闭文件夹', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close)),
            ]),
            Text('${works.length} 部作品', style: theme.textTheme.bodySmall),
            if (_selecting) Wrap(children: [
              TextButton(onPressed: () => setState(() { _selected.clear(); _selecting = false; }), child: const Text('完成')),
              TextButton(onPressed: () => setState(() => _selected.addAll(works.map(LibraryActions.key))), child: const Text('全选')),
              TextButton(onPressed: chosen.isEmpty ? null : () => unawaited(widget.onExtract(chosen)), child: const Text('移出文件夹')),
              TextButton(onPressed: chosen.isEmpty ? null : () => unawaited(widget.onRemove(chosen)), child: const Text('取消收藏')),
            ]),
            const SizedBox(height: 10),
            if (works.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 18), child: Text('此文件夹暂无作品')),
            if (works.isNotEmpty) Flexible(child: Scrollbar(
              controller: _scroll,
              child: GridView.builder(
                controller: _scroll, shrinkWrap: true, itemCount: works.length,
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3, crossAxisSpacing: 8, mainAxisSpacing: 12, childAspectRatio: .53),
                findChildIndexCallback: (key) {
                  final index = works.indexWhere((work) => ValueKey(LibraryActions.key(work)) == key);
                  return index < 0 ? null : index;
                },
                itemBuilder: (context, index) => KeyedSubtree(key: ValueKey(LibraryActions.key(works[index])),
                  child: _card(context, works[index])),
              ),
            )),
          ]),
        ),
      )),
    );
    return Stack(children: [
      Positioned.fill(child: DragTarget<String>(
        onWillAcceptWithDetails: (details) => details.data == _dragged,
        onAcceptWithDetails: (details) {
          if (!_moved) return;
          final work = works.where((work) => LibraryActions.key(work) == details.data).firstOrNull;
          if (work == null) return;
          Navigator.pop(context);
          unawaited(widget.onExtract([work]));
        },
        builder: (_, candidates, rejected) => IgnorePointer(child: Align(
          alignment: Alignment.bottomCenter,
          child: _moved ? SafeArea(child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Material(
              color: candidates.isEmpty ? colors.menuSurface : theme.colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(22),
              child: const Padding(padding: EdgeInsets.symmetric(horizontal: 17, vertical: 10),
                child: Text('拖到文件夹外，移回收藏')),
            ),
          )) : null,
        )),
      )),
      panel,
    ]);
  }
}

class ChannelPage extends StatefulWidget {
  final MediaKind kind;
  final QReadBackend? api;
  final List<SourceRule> sources;
  final bool loadingSources;
  final bool categoriesLoading;
  final int categoriesDone, categoriesTotal, categoryFailures;
  final Set<String> preferredSources;
  final VoidCallback? onForegroundWork;
  final ValueChanged<SourceRule>? onSourceUpdated;
  final String? error;
  final VoidCallback onSources, onConnect;
  final Future<void> Function() onRefresh;
  final Widget? channelTabs;
  final ImageProvider<Object>? discoveryPoster;
  final bool showCategories;
  final VoidCallback? toggleCategories;
  const ChannelPage({super.key, required this.kind, required this.api,
    required this.sources, this.loadingSources = false, required this.error, required this.onSources,
    this.categoriesLoading = false, this.categoriesDone = 0, this.categoriesTotal = 0, this.categoryFailures = 0,
    this.preferredSources = const {}, this.onForegroundWork, this.onSourceUpdated,
    required this.onConnect, required this.onRefresh, this.channelTabs, this.discoveryPoster,
    this.showCategories = true, this.toggleCategories});
  @override State<ChannelPage> createState() => _ChannelPageState();
}
class _ChannelPageState extends State<ChannelPage> with WidgetsBindingObserver {
  final controller = TextEditingController();
  final resultsScroll = ScrollController();
  List<Work> results = [];
  List<String> errors = [];
  bool searching = false, fromCache = false;
  bool browsing = true;
  int run = 0, page = 1, completed = 0, searchTotal = 0;
  String keyword = '', selectedSource = '';
  RequestScope? searchScope;
  List<SourceRule> remainingSources = [], failedSources = [];
  final hongguoProgress = <String, ({int loadedThrough, int lastPage})>{};
  final hongguoFailures = <String, Map<int, String>>{};
  bool _hasHongguoNextPage(String source) {
    final progress = hongguoProgress[source];
    return progress == null || progress.loadedThrough < progress.lastPage;
  }
  Map<String, dynamic> stats = {};
  int visibleResults = 60, categoryRun = 0;
  bool extended = false, fetchingCategories = false;
  bool categoriesForeground = true, categoryRescan = false;
  final Map<String, SourceRule> loadedSources = {};
  final Set<String> categoryAttempted = {};
  RequestScope? discoveryScope;
  @override void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    resultsScroll.addListener(_searchScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(fetchCategories()));
  }
  void cancelCategoryDiscovery() {
    categoryRun++;
    discoveryScope?.cancel();
    discoveryScope = null;
    fetchingCategories = false;
    categoryRescan = false;
  }
  @override void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !categoriesForeground) {
      categoriesForeground = true;
      categoryAttempted.clear();
      unawaited(fetchCategories(retryFailed: true));
    } else if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      categoriesForeground = false;
      if (discoveryScope != null) setState(cancelCategoryDiscovery);
    }
  }
  void _searchScroll(){
    if(!mounted||browsing||searching||keyword.isEmpty||remainingSources.isNotEmpty||!resultsScroll.hasClients||resultsScroll.position.extentAfter>480)return;
    if(results.length>visibleResults){setState(()=>visibleResults=(visibleResults+60).clamp(0,results.length));return;}
    final chosen=widget.sources.where((s)=>selectedSource.isEmpty||selectedSource=='*'||s.url==selectedSource).toList();
    if(chosen.length==1&&VideoSourceAdapter.isHongguoRule(chosen.single)&&
        hongguoProgress.containsKey(chosen.single.url)&&_hasHongguoNextPage(chosen.single.url))unawaited(search(more:true));
  }
  @override void dispose() { WidgetsBinding.instance.removeObserver(this); run++; searchScope?.cancel(); cancelCategoryDiscovery(); controller.dispose(); resultsScroll.dispose(); super.dispose(); }
  @override void didUpdateWidget(covariant ChannelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api || oldWidget.kind != widget.kind) {
      searchScope?.cancel(); remainingSources = []; failedSources = [];
      hongguoProgress.clear();
      hongguoFailures.clear();
      run++; searching = false; results = []; errors = []; keyword = '';
      selectedSource = ''; browsing = true;
      controller.clear(); visibleResults = 60; loadedSources.clear(); categoryAttempted.clear();
      cancelCategoryDiscovery();
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) unawaited(fetchCategories()); });
    }
    if (selectedSource != '*' && !widget.sources.any((s) => s.url == selectedSource)) selectedSource = '';
    final oldIds = oldWidget.sources.map((s) => s.url).toSet(), newIds = widget.sources.map((s) => s.url).toSet();
    if (!newIds.containsAll(oldIds)) {
      searchScope?.cancel(); run++; searching = false;
      results = results.where((work) => newIds.contains(work.sourceUrl)).toList();
      remainingSources = remainingSources.where((source) => newIds.contains(source.url)).toList();
      failedSources = failedSources.where((source) => newIds.contains(source.url)).toList();
      loadedSources.removeWhere((id, _) => !newIds.contains(id));
      hongguoProgress.removeWhere((id, _) => !newIds.contains(id));
      hongguoFailures.removeWhere((id, _) => !newIds.contains(id));
      categoryAttempted.removeWhere((key) => !newIds.contains(key));
      cancelCategoryDiscovery();
    }
    if (oldWidget.api == widget.api && oldWidget.kind == widget.kind &&
        (!oldIds.containsAll(newIds) || !newIds.containsAll(oldIds))) {
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) unawaited(fetchCategories()); });
    }
  }
  SourceRule currentSource(SourceRule source) => loadedSources[source.url] ?? source;
  Future<void> fetchCategories({bool refresh = false, bool retryFailed = false}) async {
    final backend = widget.api;
    if (!mounted || !categoriesForeground || backend == null) return;
    if (discoveryScope != null) {
      if (!refresh) { categoryRescan = true; return; }
      cancelCategoryDiscovery();
    }
    if (refresh) categoryAttempted.clear();
    final localScope = discoveryScope = RequestScope(), id = ++categoryRun, kind = widget.kind;
    bool isActive() => mounted && id == categoryRun && !localScope.cancelled;
    final account = await Prefs.currentScope();
    final cached = await Prefs.categoryCache(account), now = DateTime.now().millisecondsSinceEpoch;
    if (!isActive()) return;
    final pending = widget.sources.map(currentSource).where((source) {
      if (!source.enabledExplore || categoryAttempted.contains(source.url)) return false;
      final saved = cached[source.url];
      final prior = saved is Map && _hasVersionedCategories(source) &&
          saved['scriptCategoryVersion'] != _categoryVersionFor(source) ? null : saved;
      final failure = prior is Map && source.isQiyeAggregate && prior['failedKinds'] is Map
        ? prior['failedKinds'][kind.name] : prior is Map ? prior['failedAt'] : null;
      if (!refresh && !retryFailed && failure is num && now - failure < const Duration(minutes: 10).inMilliseconds) return false;
      return refresh || (source.isQiyeAggregate ? !source.nativeCategoryLoaded(kind) :
        source.categories.isEmpty && source.raw['categoriesLoaded'] != true);
    }).toList();
    if (pending.isNotEmpty) setState(() => fetchingCategories = true);
    Future<void> writes = Future.value();
    await runSourceTasks<List<ExploreCategory>>(pending, concurrency: 3,
      isActive: isActive,
      task: (source) async {
        final scope = RequestScope();
        unawaited(localScope.abortTrigger.then((_) => scope.cancel()));
        try {
          return await scope.waitFor(backend.categories(source, kind: kind, refresh: refresh, scope: scope),
            timeout: _sourceCategoryTimeout);
        } finally { scope.cancel(); }
      },
      onResult: (source, fetched) {
        categoryAttempted.add(source.url);
        final existing = currentSource(source);
        final rows = source.isQiyeAggregate ? [...existing.categories.where((c) => (c.kind ?? classifySource(existing)) != kind), ...fetched] : fetched;
        final updated = existing.withCategories(rows, nativeKind: source.isQiyeAggregate ? kind : null);
        loadedSources[source.url] = updated;
        if (mounted && id == categoryRun) { setState(() {}); widget.onSourceUpdated?.call(updated); }
        writes = writes.then((_) async {
          final cache = await Prefs.categoryCache(account);
          if (!isActive()) return;
          final old = cache[source.url] is Map ? Map<String, dynamic>.from(cache[source.url]) : <String, dynamic>{};
          old.remove('failedAt');
          if (old['failedKinds'] is Map) {
            final failed = Map<String, dynamic>.from(old['failedKinds']); failed.remove(kind.name); old['failedKinds'] = failed;
          }
          cache[source.url] = {...old, 'time': DateTime.now().millisecondsSinceEpoch, 'categories': rows.map((c) => c.toJson()).toList(),
            'scriptCategoryVersion': _categoryVersionFor(source),
            if (updated.raw['qiyeNativeKinds'] is List) 'nativeKinds': updated.raw['qiyeNativeKinds']};
          await Prefs.saveCategoryCache(account, cache);
        }).catchError((Object _) {});
      },
      onError: (source, e) {
        categoryAttempted.add(source.url);
        if (mounted && id == categoryRun) setState(() => errors.add('${source.name} 分类：$e'));
        writes = writes.then((_) async {
          final cache = await Prefs.categoryCache(account);
          if (!isActive()) return;
          final old = cache[source.url] is Map ? Map<String, dynamic>.from(cache[source.url]) : <String, dynamic>{};
          final version = _categoryVersionFor(source);
          if (_hasVersionedCategories(source) && old['scriptCategoryVersion'] != version) {
            old.remove('categories');
          }
          final failed = old['failedKinds'] is Map ? Map<String, dynamic>.from(old['failedKinds']) : <String, dynamic>{};
          failed[kind.name] = DateTime.now().millisecondsSinceEpoch;
          cache[source.url] = {...old, 'failedAt': DateTime.now().millisecondsSinceEpoch, 'failedKinds': failed,
            'scriptCategoryVersion': version};
          await Prefs.saveCategoryCache(account, cache);
        }).catchError((Object _) {});
      },
    );
    await writes;
    if (!isActive()) return;
    final rescan = categoryRescan;
    setState(cancelCategoryDiscovery);
    if (rescan) unawaited(fetchCategories());
  }
  void cancel() { searchScope?.cancel(); setState(() { run++; searching = false; }); }
  Future<void> search({bool more = false, bool remaining = false, bool retry = false, bool fresh = false}) async {
    if (widget.api == null || widget.sources.isEmpty) return;
    final query = more || remaining || retry ? keyword : controller.text.trim();
    if (!more && !remaining && !retry && resultsScroll.hasClients) resultsScroll.jumpTo(0);
    if (query.isEmpty) return;
    if(!more&&!remaining&&!retry||fresh)HongguoPlayback.invalidateSearch(query);
    searchScope?.cancel();
    final id = ++run;
    final scope = searchScope = RequestScope();
    widget.onForegroundWork?.call();
    final backend = widget.api!;
    final previousPage = page;
    final collected = <Work>[if (more || remaining || retry) ...results];
    setState(() { searching = true; browsing = false; fromCache = false; completed = 0; if (!remaining) errors = [];
      if (!more && !remaining && !retry) {
        results = []; page = 1; keyword = query; visibleResults = 60;
        hongguoProgress.clear();
        hongguoFailures.clear();
      }
      else if (more) { page++; }
    });
    final accountScope = await Prefs.currentScope();
    stats = await Prefs.searchStats(accountScope);
    if (!mounted || id != run || scope.cancelled) return;
    final eligibleSources = widget.sources.where((s) => selectedSource.isEmpty || selectedSource == '*' || s.url == selectedSource).toList();
    final useSnapshots = !eligibleSources.any(VideoSourceAdapter.isHongguoRule);
    final policyRevision=await SourceBank(accountScope).policyRevision();
    final sourceConfig = SearchSnapshots.config([...eligibleSources.map((s)=>s.url),
      if (eligibleSources.any(VideoSourceAdapter.is51ChiguaRule)) 'chigua:$_chiguaCategoryVersion',
      if(policyRevision!=null)'policy:$policyRevision']);
    if (useSnapshots && !fresh && !more && !remaining && !retry) {
      final saved = await SearchSnapshots.read(accountScope, widget.kind.name, query, sourceConfig);
      if (!mounted || id != run || scope.cancelled) return;
      if (saved != null) {
        final ids = saved.remaining.toSet();
        setState(() { results = saved.rows; fromCache = true; completed = saved.searched.length;
          searchTotal = saved.searched.length; remainingSources = widget.sources.where((s) => ids.contains(s.url)).toList(); });
        if (saved.complete) { setState(() => searching = false); scope.cancel(); return; }
      }
    }
    late List<SourceRule> sourceList;
    if (retry) {
      sourceList = [
        ...failedSources,
        ...eligibleSources.where((source) => hongguoFailures[source.url]?.isNotEmpty == true),
      ];
    }
    else if (remaining) {
      sourceList = remainingSources.take(quickSearchCount).toList();
      remainingSources = remainingSources.skip(quickSearchCount).toList();
    } else {
      final sorted = prioritizeSources(eligibleSources, stats, preferred: widget.preferredSources);
      sourceList = selectedSource.isEmpty ? sorted.take(quickSearchCount).toList() : sorted;
      remainingSources = selectedSource.isEmpty ? sorted.skip(quickSearchCount).toList() : [];
    }
    if (more) sourceList = sourceList.where((source) => _hasHongguoNextPage(source.url)).toList();
    setState(() { if (!remaining) failedSources = []; searchTotal = sourceList.length; });
    final requestedPage = page;
    final hongguoPages = <String, HongguoSearchPage>{};
    final hongguoAttempts = <String, int>{};
    final singleHongguo = sourceList.length == 1 && VideoSourceAdapter.isHongguoRule(sourceList.single);
    await runSourceTasks<List<Work>>(sourceList,
      concurrency: searchConcurrency, isActive: () => mounted && id == run && !scope.cancelled,
      task: (source) async {
        final watch = Stopwatch()..start();
        final hongguo = VideoSourceAdapter.isHongguoRule(source);
        final retryPage = retry ? hongguoFailures[source.url]?.keys.firstOrNull : null;
        final sourcePage = hongguo
          ? retryPage ?? (hongguoProgress[source.url]?.loadedThrough ?? 0) + 1
          : requestedPage;
        if (hongguo){
          hongguoAttempts[source.url] = sourcePage;
          if(retry)HongguoPlayback.invalidateSearch(query,fromPage:sourcePage);
        }
        try {
          final rows = await backend.searchOneSource(query, source, page: sourcePage, scope: scope,
            timeout: retry ? retrySearchTimeout : extended ? extendedSearchTimeout : quickSearchTimeout,
            refresh: retry || fresh, kind: widget.kind,
            onHongguoPage: (state) { hongguoPages[source.url] = state; });
          if (id == run && !scope.cancelled) stats[source.url] = {'milliseconds': watch.elapsedMilliseconds,
            'found': rows.isNotEmpty, 'failed': false};
          return rows;
        } catch (e) {
          if (id == run && !scope.cancelled) stats[source.url] = {'milliseconds': watch.elapsedMilliseconds, 'failed': true};
          rethrow;
        }
      },
      onResult: (source, rows) {
        collected.addAll(rows);
        setState(() {
          results = rankSearchResults(collected, query); fromCache = false; completed++;
          final currentPage = hongguoAttempts[source.url];
          final state = hongguoPages[source.url];
          if (currentPage != null && state != null) {
            final progress = hongguoProgress[source.url];
            final furthest = progress?.loadedThrough ?? 0;
            var last = state.lastPage;
            if (state.issue case final issue?) {
              (hongguoFailures[source.url] ??= {})[currentPage] =
                '${source.name}：第 $currentPage 页暂未完整加载（$issue）';
              if (rows.isNotEmpty && last <= currentPage) last = currentPage + 1;
            } else {
              hongguoFailures[source.url]?.remove(currentPage);
            }
            // An earlier page can recover without moving the next-page cursor backwards.
            if (progress != null && currentPage < furthest && progress.lastPage > last) {
              last = progress.lastPage;
            }
            final through = currentPage > furthest ? currentPage : furthest;
            hongguoProgress[source.url] = (loadedThrough: through, lastPage: last);
            if (singleHongguo) {
              page = through;
              if (more && results.length > visibleResults) visibleResults = results.length;
            }
          }
        });
      },
      onError: (source, e) {
        setState(() {
          final attempted = hongguoAttempts[source.url];
          if (attempted != null) {
            (hongguoFailures[source.url] ??= {})[attempted] = '${source.name}：$e';
            if (singleHongguo) page = previousPage;
          } else {
            errors.add('${source.name}：$e');
            failedSources.add(source);
          }
          completed++;
        });
        if (e is FormatException && e.message.contains('登录已失效')) scope.cancel();
      },
    );
    if (mounted && id == run) {      setState(() { searching = false; results = rankSearchResults(collected, query); fromCache = false; });
      await Prefs.saveSearchStats(accountScope, stats);
      if (useSnapshots && requestedPage == 1 && !scope.cancelled) await SearchSnapshots.save(accountScope, widget.kind.name, query, sourceConfig,
        SearchSnapshot(results, sourceList.map((s) => s.url).toList(), remainingSources.map((s) => s.url).toList(), failedSources.isEmpty));
    }
    scope.cancel();
  }
  @override Widget build(BuildContext context) {
    final searchSources = widget.sources.where((source) =>
      selectedSource.isEmpty || selectedSource == '*' || source.url == selectedSource);
    final hongguoHasMore = hongguoProgress.keys.any(_hasHongguoNextPage);
    final canSearchMore = searchSources.any((source) => _hasHongguoNextPage(source.url));
    final hongguoErrors = [
      for (final source in searchSources) ...?hongguoFailures[source.url]?.values,
    ];
    final searchErrors = [...errors, ...hongguoErrors];
    final entries = <(SourceRule, ExploreCategory)>[];
    for (final original in widget.sources) {
      final source = currentSource(original);
      if (!source.nativeCategoryLoaded(widget.kind)) continue;
      for (final category in categoriesFor(source, widget.kind).where((c) => !c.isHeader &&
          !accountTools.bookCategoryBlocked(source, widget.kind, c))) {
        entries.add((source, category));
      }
    }
    return RefreshIndicator(onRefresh: () async { await widget.onRefresh(); await fetchCategories(refresh: true); },
      child: ListView(controller: resultsScroll, physics: const AlwaysScrollableScrollPhysics(), keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 30), children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: HistorySearchField(controller: controller, channel: widget.kind.name, account: widget.api,
            suggestionKey:selectedSource,
            suggestions:widget.kind==MediaKind.drama&&searchSources.any(VideoSourceAdapter.isHongguoRule)?HongguoCatalog.suggestions:null,
            hint: '搜索${widget.kind.label}名称、作者…', searching: searching, onCancel: cancel,
            onSearch: (_) => unawaited(search()), compact: widget.channelTabs != null)),
          if (widget.channelTabs != null) Semantics(
            toggled: widget.showCategories,
            child: TextButton.icon(
              onPressed: widget.toggleCategories,
              icon: Icon(widget.showCategories ? Icons.grid_view_rounded : Icons.grid_view_outlined, size: 17),
              label: Text(widget.showCategories ? '关闭分类' : '打开分类'),
            ),
          ),
        ]),
        if (widget.channelTabs != null) widget.channelTabs!,
        if (widget.channelTabs != null && browsing && (entries.isNotEmpty || widget.discoveryPoster != null))
          _featuredDiscovery(entries),
        if (widget.channelTabs == null || browsing)
          Align(alignment: Alignment.centerRight, child: TextButton.icon(onPressed: widget.onSources,
            icon: const Icon(Icons.tune, size: 17),
            label: Text(widget.sources.isEmpty ? (widget.kind == MediaKind.drama ? '选择短剧源' : '选择书源')
              : widget.kind == MediaKind.drama ? '${widget.sources.length} 个短剧源'
              : '${widget.sources.length} 个${widget.kind.label}书源'))),
        if (widget.error != null) Card(child: ListTile(title: Text(widget.error!), trailing: const Icon(Icons.settings_outlined), onTap: widget.onConnect)),
        if (fetchingCategories || widget.categoriesLoading) const Padding(padding: EdgeInsets.only(top: 10), child: LinearProgressIndicator()),
        if (browsing && widget.showCategories && entries.isNotEmpty) ...[const SizedBox(height: 12), Wrap(spacing: 6, runSpacing: 6,
          children: entries.take(80).map((entry) => ActionChip(label: Text(entry.$2.title),
            onPressed: () => openCategory(entry.$1, entry.$2))).toList()),
          if (entries.length > 80) TextButton(onPressed: () => openDiscovery(entries[80].$1), child: const Text('查看全部分类'))],
        if (browsing && widget.showCategories && widget.sources.isNotEmpty) Align(alignment: Alignment.centerLeft,
          child: TextButton.icon(onPressed: fetchingCategories ? null : () => fetchCategories(refresh: true),
            icon: const Icon(Icons.refresh, size: 15), label: const Text('刷新分类'))),
        Row(children: [Expanded(child: Text(browsing ? (widget.sources.isEmpty ? '选择喜欢的书源，开始探索内容' : '选择分类或搜索作品') :
          searching ? '已搜索 $completed/$searchTotal 个书源 · ${results.length} 个结果' : '${results.length} 个结果 · 第 $page 页',
          style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12))),
          if (!browsing) TextButton.icon(key: const ValueKey('back-to-categories'),
            onPressed: () { searchScope?.cancel(); setState(() { run++; searching = false; browsing = true; });
              if (resultsScroll.hasClients) resultsScroll.jumpTo(0); },
            icon: const Icon(Icons.category_outlined, size: 16), label: const Text('返回分类'))]),
        if (browsing && keyword.isNotEmpty) Align(alignment: Alignment.centerLeft,
          child: TextButton.icon(onPressed: () { setState(() => browsing = false); if (resultsScroll.hasClients) resultsScroll.jumpTo(0); },
            icon: const Icon(Icons.search), label: Text('返回搜索结果 · $keyword'))),
        if (!browsing && fromCache) Align(alignment: Alignment.centerLeft, child: TextButton.icon(
          onPressed: () => search(fresh: true), icon: const Icon(Icons.refresh, size: 16), label: const Text('已加载最近搜索 · 刷新结果'))),
        if (searchErrors.isNotEmpty) ExpansionTile(title: Text('${searchErrors.length} 个请求暂未成功'),
          children: searchErrors.map((e) => Padding(padding: const EdgeInsets.all(12), child: SelectableText(e))).toList()),
        if (widget.sources.isEmpty && !widget.loadingSources) Padding(padding: const EdgeInsets.symmetric(vertical: 36), child: Column(children: [
          const Icon(Icons.auto_stories_outlined, size: 42), const SizedBox(height: 10), const Text('发现属于你的精彩'),
          TextButton(onPressed: widget.onSources, child: const Text('设置当前分类书源'))])),
        if (!browsing && results.isNotEmpty) LayoutBuilder(builder: (context, constraints) =>
          GridView.builder(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
            itemCount: results.take(visibleResults).length,
            gridDelegate: posterGridDelegate(constraints.maxWidth),
            itemBuilder: (_, i) => WorkGridCard(key: ValueKey(workCacheIdentity(results[i],widget.kind.name) ?? results[i]),work: results[i], api: widget.api, kind: widget.kind,
              onOpen: searching ? cancel : null))),
        if (!browsing && results.length > visibleResults)
          TextButton(onPressed: () => setState(() => visibleResults += 60), child: const Text('显示更多结果')),
        if (!browsing && keyword.isNotEmpty && !searching && results.isEmpty)
          Padding(padding: const EdgeInsets.all(16), child: Text(hongguoHasMore
            ? '本页暂无新增作品，可以继续翻页' : '没有找到匹配作品，可换关键词或查看失败原因')),
        if (!browsing && remainingSources.isNotEmpty) TextButton(onPressed: searching ? null : () => search(remaining: true),
          child: Text('继续搜索剩余 ${remainingSources.length} 个书源')),
        if (!browsing && (failedSources.isNotEmpty || hongguoErrors.isNotEmpty))
          TextButton(onPressed: searching ? null : () => search(retry: true),
            child: Text(failedSources.isEmpty ? '重试红果未完整加载的页' : '延长等待并重试失败书源')),
        if (!browsing && (results.isNotEmpty || hongguoHasMore) && remainingSources.isEmpty && canSearchMore)
          TextButton(onPressed: searching ? null : () => search(more: true), child: const Text('搜索下一页')),
      ]));
  }
  Widget _featuredDiscovery(List<(SourceRule, ExploreCategory)> entries) {
    final preferred = entries.where((item) => RegExp(r'推荐|精选|畅销|排行').hasMatch(item.$2.title)).firstOrNull;
    final feature = preferred ?? entries.firstOrNull;
    return Padding(
      padding: const EdgeInsets.only(top: 5, bottom: 6),
      child: DiscoveryBanner(
        key: const ValueKey('discovery-banner'),
        poster: widget.discoveryPoster,
        showDefault: widget.kind == MediaKind.novel,
        label: feature == null ? '发现页海报' : null,
        onTap: feature == null ? null : () => openCategory(feature.$1, feature.$2),
        child: feature == null ? null : Column(
          mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(feature.$1.name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Color(0xfff1d9d2), fontSize: 11)),
            const SizedBox(height: 6),
            Text(feature.$2.title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w800)),
            const SizedBox(height: 5),
            const Text('查看作品 ›', style: TextStyle(color: Color(0xfff5e6e4), fontSize: 11)),
          ],
        ),
      ),
    );
  }

  void openDiscovery(SourceRule source) {
    cancel();
    widget.onForegroundWork?.call();
    if (widget.api != null) Navigator.push(context, QiyeRoute(builder: (_) =>
      SourceDiscoveryPage(source: source, api: widget.api!, kind: widget.kind, onLoaded: widget.onSourceUpdated)));
  }
  void openCategory(SourceRule source, ExploreCategory category) {
    cancel();
    widget.onForegroundWork?.call();
    if (widget.api != null) unawaited(_visitCategory(context, source, category, widget.api!, widget.kind));
  }
}

Future<bool> _soraniLogin(BuildContext context, String source) async {
  final owner=await Prefs.currentScope();
  Future<bool> active() async {
    if (owner!=await Prefs.currentScope() || !(await AccountPolicy.current()).allows('drama')) return false;
    final rows=await SourceBank(owner).catalog();
    return rows.any((s)=>s.enabled && s.url==source && s.videoModuleId=='sorani' &&
        VideoSourceAdapter.supports(s)) && !accountTools.sourceBlocked('drama',source);
  }
  if(!context.mounted)return false;
  return await Navigator.of(context).push<bool>(MaterialPageRoute<bool>(
    builder:(_)=>SoraniPage(SoraniAccount(owner,source,active)))) ?? false;
}

Widget _soraniButton(BuildContext context,String url,{VoidCallback? signedIn}) =>
  IconButton(tooltip:'青空账号 · 登录或退出',icon:const Icon(Icons.manage_accounts_outlined),
    onPressed:()async{
      final ok=await _soraniLogin(context,url);
      if(ok && context.mounted){
        signedIn?.call();
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('已登录青空')));
      }
    });

class SourceDiscoveryPage extends StatefulWidget {
  final SourceRule source;
  final QReadBackend api;
  final MediaKind kind;
  final ValueChanged<SourceRule>? onLoaded;
  final bool fixedKind;
  const SourceDiscoveryPage({super.key, required this.source, required this.api, required this.kind, this.onLoaded, this.fixedKind = false});
  @override State<SourceDiscoveryPage> createState() => _SourceDiscoveryPageState();
}
class _SourceDiscoveryPageState extends State<SourceDiscoveryPage> with WidgetsBindingObserver {
  late SourceRule source = widget.source;
  late MediaKind kind = widget.kind;
  String filter = '';
  String? error;
  bool loading = false, foreground = true, retryOnResume = false;
  RequestScope? categoryScope;
  @override void dispose() { WidgetsBinding.instance.removeObserver(this); categoryScope?.cancel(); super.dispose(); }
  @override void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!widget.fixedKind && !sourceKinds(source).contains(kind)) kind = sourceKinds(source).first;
    unawaited(load());
  }
  @override void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !foreground) {
      foreground = true;
      final refresh = retryOnResume || error != null;
      retryOnResume = false;
      unawaited(load(refresh: refresh));
    } else if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      foreground = false;
      if (categoryScope != null) {
        categoryScope!.cancel();
        categoryScope = null;
        retryOnResume = true;
        setState(() => loading = false);
      }
    }
  }
  Future<void> load({bool refresh = false}) async {
    if (loading || !foreground) return;
    final requested = kind;
    if (!refresh && (source.isQiyeAggregate
        ? source.nativeCategoryLoaded(requested)
        : source.raw['categoriesLoaded'] == true || source.categories.isNotEmpty)) return;
    final scope = categoryScope = RequestScope();
    bool isCurrent() => mounted && identical(categoryScope, scope);
    setState(() { loading = true; error = null; });
    try {
      final accountScope = await Prefs.currentScope();
      if (!isCurrent()) return;
      final fetched = await scope.waitFor(widget.api.categories(source, refresh: refresh, scope: scope, kind: requested),
        timeout: _sourceCategoryTimeout);
      final categories = source.isQiyeAggregate
        ? [...source.categories.where((c) => (c.kind ?? classifySource(source)) != requested), ...fetched]
        : fetched;
      if (!isCurrent()) return;
      source = source.withCategories(categories, nativeKind: source.isQiyeAggregate ? requested : null);
      widget.onLoaded?.call(source);
      final cache = await Prefs.categoryCache(accountScope);
      if (!isCurrent()) return;
      cache[source.url] = {'time': DateTime.now().millisecondsSinceEpoch,
        'categories': categories.map((c) => c.toJson()).toList(),
        'scriptCategoryVersion': _categoryVersionFor(source),
        if (source.raw['qiyeNativeKinds'] is List) 'nativeKinds': source.raw['qiyeNativeKinds']};
      await Prefs.saveCategoryCache(accountScope, cache);
      if (isCurrent() && !widget.fixedKind && !sourceKinds(source).contains(kind)) kind = sourceKinds(source).first;
    } catch (e) {
      if (isCurrent()) error = '$e';
    } finally {
      scope.cancel();
      if (isCurrent()) {
        categoryScope = null;
        setState(() => loading = false);
        if (kind != requested) unawaited(load());
      }
    }
  }
  @override Widget build(BuildContext context) {
    final categories = source.nativeCategoryLoaded(kind)
      ? categoriesFor(source, kind).where((c) => c.title.contains(filter) && !accountTools.bookCategoryBlocked(source, kind, c)).toList() : <ExploreCategory>[];
    return Scaffold(appBar: AppBar(title: Text(source.displayName), actions: [
      if(source.videoModuleId=='sorani')_soraniButton(context,source.url),
      IconButton(tooltip: '重新读取分类', onPressed: loading ? null : () => load(refresh: true), icon: const Icon(Icons.refresh)),
    ]), body: RefreshIndicator(onRefresh: () => load(refresh: true), child: ListView(
      physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.all(20), children: [
        if (!widget.fixedKind) Wrap(spacing: 8, children: MediaKind.values.where((k) => sourceKinds(source).contains(k)).map((k) =>
          ChoiceChip(label: Text(k.label), selected: kind == k, onSelected: (_) { setState(() => kind = k); unawaited(load()); })).toList()),
        const SizedBox(height: 12),
        TextField(onChanged: (v) => setState(() => filter = v),
          decoration: const InputDecoration(hintText: '筛选分类、榜单或题材', prefixIcon: Icon(Icons.search))),
        if (loading) const LinearProgressIndicator(),
        if (error != null) ListTile(title: Text(error!), trailing: TextButton(
          onPressed: loading ? null : () => load(refresh: true), child: const Text('重试'))),
        if (!loading && error == null && categories.isEmpty)
          const Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Text('书源未提供匹配的发现分类，可刷新分类或返回搜索')),
        Wrap(spacing: 8, runSpacing: 8, children: categories.where((category) => !category.isHeader).map((category) =>
          ActionChip(label: Text(category.title), onPressed: () =>
            _visitCategory(context, source, category, widget.api, kind))).toList()),
      ])));
  }
}

Future<void> _visitCategory(BuildContext context, SourceRule source,
    ExploreCategory category, QReadBackend api, MediaKind kind) async {
  var target = category;
  if (source.videoModuleId == 'sorani' && kind == MediaKind.drama &&
      Uri.tryParse(category.url)?.queryParameters['t'] == 'sorani:filters') {
    final available = <String,String>{};
    for (final row in categoriesFor(source, kind)) {
      final key = Uri.tryParse(row.url)?.queryParameters['t'];
      if (key != null && RegExp(r'^\d{1,6}$').hasMatch(key) &&
          !accountTools.bookCategoryBlocked(source, kind, row)) available[key] = row.title;
    }
    final choice = await chooseSoraniFilters(context, available);
    if (choice == null || !context.mounted) return;
    final uri = Uri.parse(category.url);
    target = ExploreCategory(choice.label(available),
        uri.replace(queryParameters:{...uri.queryParameters,'t':choice.id}).toString(),
        kind,category.webEntryId);
  }
  if (!context.mounted || accountTools.bookCategoryBlocked(source,kind,target)) return;
  await Navigator.push(context, QiyeRoute(builder: (_) =>
    CategoryBooksPage(source: source, category: target, api: api, kind: kind)));
}

class CategoryBooksPage extends StatefulWidget {
  final SourceRule source;
  final ExploreCategory category;
  final QReadBackend api;
  final MediaKind kind;
  const CategoryBooksPage({super.key, required this.source, required this.category,
    required this.api, required this.kind});
  @override State<CategoryBooksPage> createState() => _CategoryBooksPageState();
}
class _CategoryBooksPageState extends State<CategoryBooksPage> {
  List<Work> works = [];
  bool loading = false, hasMore = true;
  String? error;
  int page = 0, consecutiveNoNewPages = 0;
  bool errorOnMore = false;
  RequestScope? scope;
  final seenPageSignatures = <String>{};

  bool get _hongguo => VideoSourceAdapter.isHongguoRule(widget.source);

  @override void initState() {
    super.initState();
    unawaited(load());
  }

  @override void dispose() {
    scope?.cancel();
    super.dispose();
  }

  bool _onScroll(ScrollUpdateNotification notification) {
    if (notification.depth == 0 && notification.dragDetails != null &&
        (notification.scrollDelta ?? 0) > 0 && notification.metrics.extentAfter < 700 &&
        page > 0 && error == null && consecutiveNoNewPages < (_hongguo ? 3 : 1)) {
      unawaited(load(more: true));
    }
    return false;
  }

  Future<void> load({bool more = false}) async {
    if (loading || (more && !hasMore)) return;
    final targetPage = more ? page + 1 : 1;
    final request = scope = RequestScope();
    setState(() {
      loading = true;
      error = null;
      errorOnMore = more;
    });
    try {
      final account=widget.api.spaceScope ?? await Prefs.currentScope();
      final revision=await SourceBank(account).policyRevision();
      final key=cacheKey([account,revision,widget.kind.name,widget.source.url,
        widget.category.webEntryId,widget.category.url,widget.category.title,targetPage,
        if (VideoSourceAdapter.is51ChiguaRule(widget.source)) _chiguaCategoryVersion,
        if (_hongguo) _hongguoCategoryVersion]);
      final cached=accountTools.bookCategoryBlocked(widget.source,widget.kind,widget.category)
          ? null : await QiyeDiskCache.instance.readJson(CacheBucket.category,key);
      if (!mounted || request.cancelled || account!=await Prefs.currentScope()) return;
      final cachedRows=cached==null?null:unpackList(cached['rows']).map(Work.fromJson)
          .where((work)=>workCacheIdentity(work,widget.kind.name)!=null).toList();
      if (!more && works.isEmpty && cachedRows?.isNotEmpty==true) {
        setState(() {works=cachedRows!;page=1;hasMore=cached!['hasMore']!=false;});
      }
      // Hongguo page numbers belong to the current set of cursors.
      // Disk entries from a previous browse cannot advance these cursors.
      final fromCache=more && cachedRows!=null && !_hongguo;
      final result=fromCache?(items:cachedRows,hasMore:cached!['hasMore']!=false,sourcePagination:true)
          : await widget.api.explorePage(widget.source,widget.category,page:targetPage,scope:request);
      final rows=result.items;
      if (!mounted || request.cancelled || account!=await Prefs.currentScope()) return;

      final unique = <String, Work>{
        if (more) for (final work in works) LibraryActions.key(work): work,
      };
      final previousCount = unique.length;
      final keys = <String>{};
      for (final work in rows) {
        final key = LibraryActions.key(work);
        keys.add(key);
        final old = unique[key];
        if (old == null || (old.cover.isEmpty && work.cover.isNotEmpty)) unique[key] = work;
      }

      final signature = jsonEncode(keys.toList()..sort());
      setState(() {
        if (!more) {
          seenPageSignatures.clear();
          consecutiveNoNewPages = 0;
        }
        final repeated = !seenPageSignatures.add(signature);
        consecutiveNoNewPages = unique.length == previousCount ? consecutiveNoNewPages + 1 : 0;
        hasMore = targetPage<500&&result.hasMore!=false&&
          (result.sourcePagination ? result.hasMore==true : rows.isNotEmpty && !repeated && consecutiveNoNewPages < 2);
        works = unique.values.toList();
        page = targetPage;
      });
      final cacheable=rows.map((work)=>cacheWork(work,widget.kind.name)).nonNulls.toList();
      if (!fromCache && (cacheable.isNotEmpty || rows.isEmpty)) {
        unawaited(QiyeDiskCache.instance.writeJson(CacheBucket.category,key,{
          'rows':cacheable,'hasMore':hasMore,
        }));
      }
    } on RequestCancelled {
      // Leaving this category cancels only its current request.
    } catch (e) {
      if (mounted) {
        setState(() {
          if (e is QiyeSourceUnavailable) {works=[];page=0;hasMore=false;}
          error=e is TimeoutException?'分类加载超时，可以重试':e is FormatException?e.message:'$e';
        });
      }
    } finally {
      request.cancel();
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _addToShelf(Work work) async {
    try {
      await LibraryActions.add(
        Work.fromJson({...work.raw, '_category': widget.kind.name}),
        widget.api,
      );
      if (mounted) showFavoriteConfirmation(context);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('加入书架失败：' + e.toString())),
        );
      }
    }
  }

  Future<void> _showWorkActions(Work work) async {
    var saved = false;
    try {
      final rows = await widget.api.bookshelf();
      final visible = await LibraryActions.visible(rows, 'shelf');
      saved = visible.any((row) => LibraryActions.key(row) == LibraryActions.key(work));
    } catch (_) {}
    if (!mounted) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(title: Text(work.name), subtitle: const Text('作品操作')),
          ListTile(
            leading: Icon(saved ? Icons.bookmark_remove_outlined : Icons.bookmark_add_outlined),
            title: Text(saved ? '取消收藏 / 移出书架' : '加入书架'),
            onTap: () => Navigator.pop(sheetContext, saved ? 'remove' : 'add'),
          ),
        ],
      )),
    );
    if (action == null || !mounted) return;
    try {
      if (action == 'remove') {
        await LibraryActions.remove([work], 'shelf');
        if (mounted) notice(context, '已从书架移除，阅读进度和本地文件已保留');
      } else {
        await _addToShelf(work);
      }
    } catch (e) {
      if (mounted) notice(context, '书架操作失败：$e');
    }
  }



  @override Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.category.title)),
    body: RefreshIndicator(
      onRefresh: () => load(),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: _onScroll,
        child: LayoutBuilder(builder: (context, constraints) => CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(widget.source.displayName + ' · ' + widget.kind.label),
            )),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverGrid(
                gridDelegate: posterGridDelegate(constraints.maxWidth - 32),
                delegate: SliverChildBuilderDelegate((_, i) {
                  final work = works[i];
                  return WorkGridCard(
                    key: ValueKey(workCacheIdentity(work,widget.kind.name) ?? work),
                    work: work,
                    api: widget.api,
                    kind: widget.kind,
                    onLongPress: () => _showWorkActions(work),
                  );
                }, childCount: works.length),
              ),
            ),
            SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.all(16),
              child: _footer(),
            )),
          ],
        )),
      ),
    ),
  );

  Widget _footer() {
    if (loading) return const SizedBox(height: 48, child: Center(child: LinearProgressIndicator()));
    if (error != null) {
      return Card(child: ListTile(
        title: Text(works.isNotEmpty ? '加载失败，已保留当前作品。\n$error' : error!),
        trailing: TextButton(onPressed: () => load(more: errorOnMore), child: const Text('重试')),
      ));
    }
    if (works.isEmpty && (!_hongguo || !hasMore)) return const Center(child: Text('此分类暂未返回作品'));
    if (!hasMore) return Center(child: Text('已显示 ${works.length} 部作品，暂无更多结果'));
    return Center(child: TextButton(onPressed: () => load(more: true), child: Text(consecutiveNoNewPages>0?'本页无新增，继续翻页':'加载下一页')));
  }
}



class WorkGridCard extends StatelessWidget {
  final Work work;
  final QReadBackend? api;
  final MediaKind kind;
  final VoidCallback? onOpen, onReturn, onSelect, onLongPress;
  final bool showFavoriteAction, enableLongPress;
  final String? libraryScope;
  final FilmSource? filmSource;

  const WorkGridCard({
    super.key,
    required this.work,
    required this.api,
    required this.kind,
    this.onOpen,
    this.onReturn,
    this.onSelect,
    this.onLongPress,
    this.showFavoriteAction = false,
    this.enableLongPress = true,
    this.libraryScope,
    this.filmSource,
  });

  bool get film => work.raw['filmRecord'] == true || work.url.startsWith('film://');

  Future<ReadProgress> progress() async {
    if (film) return FilmStore.displayProgress(await FilmStore.progressForWork(work, scope: libraryScope));
    var p = await Prefs.progress(work, accountScope: libraryScope);
    final web = work.raw['_webProgress'];
    if (web is Map && (web['updatedAt'] as num? ?? 0) > p.updatedAt) {
      p = ReadProgress(
        chapter: (web['index'] as num? ?? 0).toInt(),
        milliseconds: ((web['seconds'] as num? ?? 0) * 1000).round(),
        updatedAt: (web['updatedAt'] as num? ?? 0).toInt(),
        cleared: web['seenPlayback'] == false,
      );
    }
    return p;
  }

  ImageProvider<Object>? coverImage() {
    final owner = libraryScope, url = api?.posterUri(work.cover) ?? Uri.tryParse(work.cover);
    if (owner != null && owner.isNotEmpty) {
      return film ? filmRecordPoster(work, owner, filmSource) :
          recordPoster(work, kind.name, owner, url: url);
    }
    return workPoster(work, film ? 'film' : kind.name, url: url, scope: api?.spaceScope);
  }

  Future<void> addToShelf(BuildContext context) async {
    if (api == null) return;
    try {
      await LibraryActions.add(
        Work.fromJson({...work.raw, '_category': kind.name}),
        api!,
      );
      if (context.mounted) showFavoriteConfirmation(context);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('加入书架失败：' + e.toString())),
        );
      }
    }
  }

  Future<void> showWorkActions(BuildContext context) async {
    if (api == null) return;
    var saved = false;
    try {
      final rows = await api!.bookshelf();
      final visible = await LibraryActions.visible(rows, 'shelf');
      saved = visible.any((row) => LibraryActions.key(row) == LibraryActions.key(work));
    } catch (_) {}
    if (!context.mounted) return;
    final overlayBox = Overlay.of(context).context.findRenderObject() as RenderBox?;
    final cardBox = context.findRenderObject() as RenderBox?;
    if (overlayBox == null || cardBox == null) return;
    final origin = cardBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final rightSpace = overlayBox.size.width - origin.dx - cardBox.size.width;
    const menuWidth = 190.0;
    final left = rightSpace >= menuWidth + 12
        ? origin.dx + cardBox.size.width + 8
        : (origin.dx - menuWidth - 8).clamp(8.0, overlayBox.size.width - menuWidth - 8).toDouble();
    final top = origin.dy.clamp(8.0, overlayBox.size.height - 120).toDouble();
    final anchor = Rect.fromLTWH(left, top, 1, 1);
    final position = RelativeRect.fromRect(anchor, Offset.zero & overlayBox.size);
    final colors = QiyeShellPalette.of(context);
    final action = await showMenu<String>(
      context: context,
      position: position,
      items: [
        PopupMenuItem<String>(value: saved ? 'remove' : 'add', child: Row(children: [
          Icon(saved ? Icons.bookmark_remove_outlined : Icons.bookmark_add_outlined,
            size: 19, color: colors.pureWhite ? null : colors.menuIcon),
          const SizedBox(width: 10),
          Flexible(child: Text(saved ? '取消收藏 / 移出书架' : '加入书架')),
        ])),
      ],
    );
    if (action == null || !context.mounted) return;
    try {
      if (action == 'remove') {
        await LibraryActions.remove([work], 'shelf');
        if (context.mounted) notice(context, '已从书架移除，阅读进度和本地文件已保留');
      } else {
        await addToShelf(context);
      }
    } catch (error) {
      if (context.mounted) notice(context, '书架操作失败：$error');
    }
  }

  Widget _coverFailure(String message) => Semantics(
      label: '笔盒封面加载失败，$message',
      child: const Icon(Icons.broken_image_outlined),
  );

  @override Widget build(BuildContext context) {
    final poster = coverImage();
    final boxCover = isBeaboxWorkPoster(work);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onSelect ?? (api == null && !film ? null : () async {
        onOpen?.call();
        if (film) {
          await openLibraryFilm(context, work);
        } else {
          await Prefs.recordHistory(work, kind);
          if (context.mounted) {
            await Navigator.push(context, QiyeRoute(
              builder: (_) => WorkDetails(work: work, api: api!, kind: kind),
            ));
          }
        }
        if (context.mounted) onReturn?.call();
      }),
      onLongPress: enableLongPress ? onLongPress ?? (api == null ? null : () => showWorkActions(context)) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              width: double.infinity,
              color: const Color(0xffdce5f4),
              child: poster == null
                  ? boxCover ? _coverFailure('当前目录没有返回封面地址') :
                    const Icon(Icons.auto_stories_outlined)
                  : Image(
                image: poster,
                fit: BoxFit.cover,
                frameBuilder: (_, child, frame, __) => frame == null ? const Icon(Icons.auto_stories_outlined) : child,
                errorBuilder: (context, error, _) => boxCover
                    ? _coverFailure(beaboxPosterFailure(error))
                    : const Icon(Icons.auto_stories_outlined),
              ),
            ),
          )),
          const SizedBox(height: 5),
          Text(
            work.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          FutureBuilder<ReadProgress>(
            future: progress(),
            builder: (_, snap) => Text(
              snap.hasData ? progressCaption(snap.data!, film ? MediaKind.drama : kind) : '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.primary),
            ),
          ),
        ],
      ),
    );
  }
}

class WorkTile extends StatelessWidget {
  final Work work;
  final QReadBackend? api;
  final MediaKind kind;
  final VoidCallback? onOpen, onReturn;
  const WorkTile({super.key, required this.work, required this.api, required this.kind, this.onOpen, this.onReturn});
  @override Widget build(BuildContext context) {
    final poster = workPoster(work, kind.name, url: api?.posterUri(work.cover), scope: api?.spaceScope);
    return Card(child: ListTile(
      leading: poster == null ? const Icon(Icons.auto_stories) :
        Image(image: poster, width: 48, height: 64, fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const Icon(Icons.auto_stories)),
      title: Text(work.name, maxLines: 2),
      subtitle: Text(work.author.isEmpty ? plainText(work.intro) : work.author, maxLines: 2),
      trailing: IconButton(tooltip: '加入书架', icon: const Icon(Icons.add_circle_outline),
        onPressed: api == null ? null : () async {
          try { await LibraryActions.add(Work.fromJson({...work.raw, '_category': kind.name}), api!); if (context.mounted) showFavoriteConfirmation(context); }
          catch (e) { if (context.mounted) notice(context, '加入失败：$e'); }
        }),
      onTap: api == null ? null : () async {
        onOpen?.call();
        await Prefs.recordHistory(work, kind);
        if (context.mounted) await Navigator.push(context, QiyeRoute(
          builder: (_) => WorkDetails(work: work, api: api!, kind: kind)));
        if (context.mounted) onReturn?.call();
      },
    ));
  }
}

class WorkDetails extends StatefulWidget {
  final Work work;
  final QReadBackend api;
  final MediaKind kind;
  const WorkDetails({super.key, required this.work, required this.api, required this.kind});
  @override State<WorkDetails> createState() => _WorkDetailsState();
}
class _WorkDetailsState extends State<WorkDetails> {
  List<Chapter>? chapters;
  ReadProgress progress = const ReadProgress();
  String? error, detailScope;
  AccountPolicy actionPolicy = const AccountPolicy();
  bool saved = false, savingFavorite = false;
  int favoriteRevision = 0;
  ({Chapter chapter, DateTime? resolvedAt, MediaLink? resolved, Future<MediaLink> link, bool speculative})? initialDramaAddress;
  bool openingDrama = false, cachedDirectory = false, progressLoaded = false;
  bool hongguoWork = false, soraniWork = false;
  int _directoryRequest = 0;
  Uri? _chiguaUrl;
  List<Uri> _chiguaOrigins = [];

  String? get _hongguoSeriesId {
    if (!hongguoWork) return null;
    final id = VideoSourceAdapter.workId(widget.work);
    return RegExp(r'^\d{4,25}$').hasMatch(id) ? id : null;
  }

  @override void initState() {
    super.initState();
    unawaited(load());
    unawaited(checkFavorite());
    unawaited(_loadSeriesIdentity());
  }

  Future<void> _loadSeriesIdentity() async {
    if (widget.kind != MediaKind.drama) return;
    try {
      final owner = await Prefs.currentScope();
      if (widget.api.spaceScope != null && widget.api.spaceScope != owner) return;
      final rule = await SourceBank(owner).rule(widget.work.sourceUrl);
      final activeOwner = await Prefs.currentScope();
      if (mounted && owner == activeOwner) {
        setState(() => hongguoWork = rule != null && VideoSourceAdapter.isHongguoRule(rule));
      }
    } catch (_) { /* Optional related seasons must not block the directory. */ }
  }

  Future<void> checkFavorite() async {
    final revision = favoriteRevision;
    try {
      final api = widget.api;
      final bool exists;
      if (api.enableLocalSources || api.localOnly) {
        final owner = api.spaceScope ?? await Prefs.currentScope();
        exists = await DeviceSync(owner).onShelf(widget.work);
      } else {
        final visible = await LibraryActions.visible(await api.bookshelf(), 'shelf');
        exists = visible.any((row) => LibraryActions.key(row) == LibraryActions.key(widget.work));
      }
      if (mounted && revision == favoriteRevision) setState(() => saved = exists);
    } catch (_) {}
  }

  Future<void> toggleFavorite() async {
    if (savingFavorite) return;
    favoriteRevision++;
    setState(() => savingFavorite = true);
    try {
      if (saved) {
        await LibraryActions.remove([widget.work], 'shelf');
        if (mounted) {
          setState(() => saved = false);
          notice(context, '已从书架移除，阅读进度和本地文件已保留');
        }
      } else {
        await LibraryActions.add(
          Work.fromJson({...widget.work.raw, '_category': widget.kind.name}),
          widget.api,
        );
        if (mounted) {
          setState(() => saved = true);
          showFavoriteConfirmation(context);
        }
      }
    } catch (e) {
      if (mounted) notice(context, '收藏操作失败：' + e.toString());
    } finally {
      if (mounted) setState(() => savingFavorite = false);
    }
  }
  Future<void> load() async {
    final id = ++_directoryRequest, owner = await Prefs.currentScope(), api = widget.api;
    Future<bool> active() async {
      final current = await Prefs.currentScope();
      return mounted && id == _directoryRequest && owner == current;
    }
    if (!mounted || id != _directoryRequest || api.spaceScope != null && api.spaceScope != owner) return;
    setState(() { error=null; detailScope=owner; });
    try {
      final localResume = api.enableLocalSources || api.localOnly;
      final localProgress = localResume
          ? await api.resumeProgress(widget.work)
          : await Prefs.progress(widget.work, accountScope: owner);
      if (!await active()) return;
      setState(() { progress=localProgress; progressLoaded=true; });
      final policy = await AccountPolicy.current();
      if (!await active()) return;
      setState(() => actionPolicy=policy);
      if (!localResume) {
        final resumed = await api.resumeProgress(widget.work);
        if (!await active()) return;
        if (resumed.updatedAt >= progress.updatedAt) setState(() => progress=resumed);
      }
      final workRaw = widget.work.raw;
      final chiguaIdentity = [
        workRaw['_videoSourceBaseUrl'],
        workRaw['_videoSourceName'],
        workRaw['sourceName'],
        widget.work.sourceUrl,
      ].whereType<Object>().join(' ');
      final is51ChiguaWork = workRaw['_is51Chigua'] == true ||
          RegExp(r'51\s*吃瓜|51chigua', caseSensitive: false)
              .hasMatch(chiguaIdentity);
      final sourceId = widget.work.sourceUrl;
      if (widget.kind == MediaKind.drama && (is51ChiguaWork ||
          sourceId.startsWith('qiye-drama:') || sourceId.startsWith('qiye-video:'))) {
        final rule = await SourceBank(owner).rule(widget.work.sourceUrl);
        if (!await active()) return;
        soraniWork = rule?.videoModuleId == 'sorani' || workRaw['_videoModuleId']=='sorani';
        if (rule != null && VideoSourceAdapter.is51ChiguaRule(rule)) {
          final adapter = await api.videoAdapter(widget.work.sourceUrl, source: rule);
          if (!await active()) return;
          if (adapter == null) throw const FormatException('51吃瓜源未能连接，请重新同步短剧源');
          final id = '${widget.work.raw['_videoId'] ?? Uri.tryParse(widget.work.url)?.queryParameters['ids'] ?? ''}';
          if (!RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(id)) {
            throw const FormatException('51吃瓜作品 ID 无效，请返回分类重新进入');
          }
          final domains = await adapter.domainCandidates();
          final origins = <Uri>[];
          final seen = <String>{};
          for (final raw in domains) {
            final uri = Uri.tryParse(raw);
            if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) continue;
            final origin = Uri.parse(uri.origin);
            if (seen.add(origin.origin)) origins.add(origin);
          }
          if (origins.isEmpty) {
            final ext = adapter.source.script['ext'];
            final raw = ext is Map ? '${ext['baseUrl'] ?? ''}' : '';
            final fallback = Uri.tryParse(raw);
            if (fallback != null && fallback.scheme == 'https' && fallback.host.isNotEmpty) origins.add(Uri.parse(fallback.origin));
          }
          if (origins.isEmpty) throw const FormatException('51吃瓜源没有可用的入口地址');
          final listed = Uri.tryParse('${workRaw['_chiguaArticleUrl'] ?? ''}');
          final listedPath = listed?.path.replaceFirst(RegExp(r'/+$'), '');
          final pageUrl = listed != null && listed.scheme == 'https' && listed.port == 443 &&
              listed.userInfo.isEmpty && !listed.hasQuery && !listed.hasFragment &&
              (seen.contains(listed.origin) || isChiguaArticleHost(listed.host) ||
                  isChiguaCameraHost(listed.host) &&
                      origins.any((origin) => isChiguaCameraHost(origin.host))) &&
              listedPath == '/archives/$id'
              ? listed : origins.first.resolve('/archives/$id/');
          if (!await active()) return;
          setState(() {
            _chiguaOrigins = origins;
            _chiguaUrl = pageUrl;
          });
          return;
        }
      }
      final saved = await api.cachedChapters(widget.work, widget.kind);
      if (!await active()) return;
      setState(() {
        if (!soraniWork && chapters==null && saved!=null) {
          chapters=saved.where((chapter)=>!chapter.isVolume).toList();
          cachedDirectory=true;
        }
      });
      final list=await api.chapters(widget.work,kind:widget.kind);
      if (!await active()) return;
      setState(() {
        chapters=list.where((c)=>!c.isVolume).toList();
        cachedDirectory=false;
      });
      if (widget.kind==MediaKind.drama && chapters!.isNotEmpty &&
          widget.work.raw['localLibraryId']==null) {
        final next=chapters!.firstWhere((chapter)=>chapter.index==progress.chapter,
            orElse:()=>chapters!.first);
        prepareDramaAddress(next);
      }
    } catch (e) {
      if (mounted && id==_directoryRequest) setState(() {
        if (e is QiyeSourceUnavailable) chapters=null;
        error='$e';
      });
    }
  }
  Future<MediaLink> resolveDrama(Chapter chapter, {required bool prepare, bool refresh = false}) async {
    final api = widget.api;
    final link = await api.media(widget.work, chapter, kind: MediaKind.drama,
      prepare: prepare, refresh: refresh);
    if (link.uri.scheme == 'file' && widget.work.raw['localLibraryId'] != null) return link;
    final path = link.uri.path.toLowerCase();
    final root = api.server.path.toLowerCase();
    final apiPath = api.apiPath.toLowerCase().replaceAll(RegExp(r'^/|/$'), '');
    if (path.startsWith('/bridge/media') || path.contains('/bridge/media/') ||
        (link.uri.origin == api.server.origin &&
         (path.startsWith('${root}bridge/media') || path.startsWith('$root$apiPath/')))) {
      throw const FormatException('书源仅返回服务器代理地址，无法按直连方式播放');
    }
    return link;
  }

  void prepareDramaAddress(Chapter chapter, {bool speculative = true}) {
    final current = initialDramaAddress;
    final now = DateTime.now();
    if (current != null && identical(current.chapter, chapter) &&
        (current.resolved == null || mediaLinkFresh(current.resolved!, current.resolvedAt!, now))) return;
    final job = resolveDrama(chapter, prepare: speculative);
    initialDramaAddress = (chapter: chapter, resolvedAt: null, resolved: null, link: job, speculative: speculative);
    unawaited(job.then<void>((link) {
      if (identical(initialDramaAddress?.link, job)) {
        initialDramaAddress = (chapter: chapter, resolvedAt: DateTime.now(), resolved: link, link: job, speculative: speculative);
      }
    }, onError: (Object _) {
      if (identical(initialDramaAddress?.link, job)) initialDramaAddress = null;
    }));
  }

  Future<void> open(int index, {bool resume = false}) async {
    if (cachedDirectory && (widget.kind==MediaKind.audio || chapters![index].url.isEmpty)) {
      notice(context,'已显示本地目录，播放前请刷新分集');
      return;
    }
    final selected = chapters![index], list = videoPlaybackChapters(chapters!, chapters![index]);
    index = list.indexOf(selected);
    if (widget.kind == MediaKind.audio) {
      if (!await ensureAudioService()) {
        if (mounted) notice(context, '听书后台服务暂不可用，其他栏目仍可正常使用。${audioInitializationError ?? ''}');
        return;
      }
      try {
        if (audioHandler.work?.url != widget.work.url || audioHandler.current != index ||
            audioHandler.api?.baseUrl != widget.api.baseUrl || audioHandler.api?.token != widget.api.token || audioHandler.player.processingState.name == 'idle') {
          unawaited(audioHandler.open(widget.api, widget.work, list, index,
            position: resume ? Duration(milliseconds: progress.milliseconds) : Duration.zero)
            .catchError((Object e) { if (mounted) notice(context, '播放失败：$e'); }));
        }
        if (mounted) await Navigator.push(context, QiyeRoute(builder: (_) => const AudioPage()));
      } catch (e) { if (mounted) notice(context, '播放失败：$e'); }
    } else if (widget.kind == MediaKind.drama) {
      if (openingDrama) return;
      openingDrama = true;
      final isLocal = widget.work.raw['localLibraryId'] != null;
      if (!isLocal) prepareDramaAddress(selected, speculative: false);
      final prepared = initialDramaAddress;
      initialDramaAddress = null;
      try {
        if (audioReady && audioHandler.work != null) await audioHandler.pause();
        final accountScope = await Prefs.currentScope();
        if (!mounted) return;
        Future<void> write = Future.value();
        var usePrepared = prepared != null && identical(prepared.chapter, selected);
        Future<MediaLink> resolveVideo(int i, {bool refresh = false}) async {
          if (!refresh && usePrepared && i == index && prepared != null) {
            usePrepared = false;
            await widget.api.checkMediaAccess(widget.work, MediaKind.drama);
            MediaLink? link;
            try { link = await prepared.link; }
            on QiyeSourceUnavailable { rethrow; }
            on OfficialVideoEpisode { rethrow; }
            catch (_) { if (!prepared.speculative) rethrow; }
            if (link != null) {
              final now = DateTime.now();
              if (mediaLinkFresh(link, prepared.resolvedAt ?? now, now)) return link;
              return resolveDrama(list[i], prepare: false, refresh: true);
            }
          }
          return resolveDrama(list[i], prepare: i != index, refresh: refresh);
        }
        final startupCover = widget.work.cover.isEmpty ? null : recordPoster(
          widget.work, widget.kind.name, accountScope, url: widget.api.posterUri(widget.work.cover),
        );
        await Navigator.push(context, QiyeRoute(builder: (_) => SequenceVideoPage(
          title: widget.work.name, episodes: list.map((c) => c.title).toList(), initialIndex: index,
          settingsKey: 'drama:${widget.work.url}:${widget.kind.name}', earlyPreload:true,
          fastStartup: true, startupCover: startupCover, shortDrama: true,
          onSoraniLogin:soraniWork && selected.raw['_soraniManaged']!=true?(ctx)=>_soraniLogin(ctx,widget.work.sourceUrl):null,
          sourceRevision: widget.work.raw['_videoSourceRevision'] is String ? widget.work.raw['_videoSourceRevision'] as String : null,
          initialPosition: resume ? Duration(milliseconds: progress.milliseconds) : Duration.zero,
          resolve: (i) => resolveVideo(i),
          refresh: (i) => resolveVideo(i, refresh: true),
          onFavorite: toggleFavorite,
          favoriteLabel: '收藏/取消收藏',
          onProgress: (i, position, duration) {
            final saved = ReadProgress(chapter: list[i].index, milliseconds: position.inMilliseconds);
            write = write.then((_) => Prefs.saveProgress(widget.work, saved, accountScope: accountScope)).catchError((Object _) {});
            final fraction = duration.inMilliseconds > 0 ? position.inMilliseconds / duration.inMilliseconds : 0.0;
            unawaited(widget.api.syncProgress(widget.work, list[i], fraction, kind: MediaKind.drama, position: position, duration: duration).catchError((Object _) {}));
          })));
        await write;
      } finally { openingDrama = false; }
    } else if (mounted) {
      await Navigator.push(context, QiyeRoute(builder: (_) => ReadingPage(
        api: widget.api, work: widget.work, kind: widget.kind, chapters: list,
        initial: index, resume: resume ? progress : const ReadProgress())));
    }
    progress = await Prefs.progress(widget.work, accountScope: widget.api.spaceScope ?? detailScope);
    if (mounted) setState(() {});
  }
  Future<void> download() async {
    final api = widget.api.playbackClient(), book = widget.work, kind = widget.kind;
    final spec = DownloadSpec(work: book, kind: kind, chapters: chapters!,
      text: (ch) => api.content(book, ch),
      images: (ch) async {
        // The webpage bridge already knows the same image decoding rules.
        try { final values = await api.comicViaWeb(book, ch); if (values.isNotEmpty) return values; } catch (_) {}
        final text = await api.content(book, ch);
        return parseImages(text, base: Uri.tryParse(ch.url) ?? api.server).map((v) =>
          MediaLink(api.imageUri(v.uri.toString()), v.headers)).toList();
      }, media: (ch) => api.media(book, ch, kind: kind), onDispose: api.close);
    await showDownloadOptions(context, spec, onManage: () { if (mounted) openLocalLibrary(context); });
  }
  Future<void> clearProgress()async{final ok=await showDialog<bool>(context:context,builder:(c)=>AlertDialog(title:const Text('清空阅读／播放进度？'),content:const Text('将从开头重新开始，保留收藏、历史记录和本地文件。'),actions:[TextButton(onPressed:()=>Navigator.pop(c,false),child:const Text('取消')),FilledButton(onPressed:()=>Navigator.pop(c,true),child:const Text('清空进度'))]));if(ok!=true)return;if(audioReady&&audioHandler.work?.url==widget.work.url)await audioHandler.stop();await LibraryActions.reset(widget.work,widget.kind);if(mounted)setState(()=>progress=const ReadProgress(cleared:true));}
  Future<void> share() => showShareDialog(context, {...widget.work.raw, 'name': widget.work.name,
    'bookUrl': widget.work.url, 'origin': widget.work.sourceUrl, '_category': widget.kind.name}, widget.kind.name);
  @override Widget build(BuildContext context) {
    if (_chiguaUrl != null) {
      return ChiguaArticlePage(
        url: _chiguaUrl!,
        title: widget.work.name,
        categoryText: '${widget.work.raw['_sourceCategoryTitle'] ?? ''}',
        candidateOrigins: _chiguaOrigins,
        cover: workPosterUri(widget.work),
        actions: [
          TextButton.icon(
            onPressed: savingFavorite ? null : toggleFavorite,
            icon: Icon(saved ? Icons.bookmark_added_outlined : Icons.bookmark_add_outlined),
            label: Text(saved ? '已加入书架' : '加入书架'),
          ),
        ],
      );
    }
    final owner = widget.api.spaceScope ?? detailScope;
    final directory = chapters ?? const <Chapter>[];
    return Scaffold(
    appBar: AppBar(title: Text(widget.work.name), actions: [
      if (soraniWork && chapters?.firstOrNull?.raw['_soraniManaged']!=true) _soraniButton(context,widget.work.sourceUrl,
        signedIn:(){initialDramaAddress=null; unawaited(load());}),
      TextButton.icon(
        onPressed: savingFavorite ? null : toggleFavorite,
        icon: Icon(saved ? Icons.bookmark_added_outlined : Icons.bookmark_add_outlined),
        label: Text(saved ? '已加入书架' : '加入书架'),
      ),
      if (widget.work.raw['localLibraryId'] == null) ...[
        if(actionPolicy.shareAllowed)ShareAction(onPressed: share),
        if(actionPolicy.downloadAllowed)IconButton(tooltip: '下载到本地', onPressed: chapters == null || chapters!.isEmpty ? null : download, icon: const Icon(Icons.download_outlined)),
      ],
    ]),
    body: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1200),
      child: CustomScrollView(slivers: [
        SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 88, height: 124, child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: owner == null ? const Icon(Icons.auto_stories_outlined) : Image(
                image: recordPoster(widget.work, widget.kind.name, owner,
                    url: widget.api.posterUri(widget.work.cover)),
                fit: BoxFit.cover,
                frameBuilder: (_, child, frame, __) => frame == null ? const Icon(Icons.auto_stories_outlined) : child,
                errorBuilder: (_, __, ___) => const Icon(Icons.auto_stories_outlined),
              ),
            )),
            const SizedBox(width: 16),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.work.name, style: Theme.of(context).textTheme.headlineSmall),
              if (widget.work.author.isNotEmpty) Text(widget.work.author),
              if (progressLoaded) Text(progressCaption(progress,widget.kind),key:const ValueKey('detail-progress')),
              if (progressLoaded) TextButton.icon(onPressed:clearProgress,
                icon:const Icon(Icons.restart_alt),label:const Text('清空阅读／播放进度')),
            ])),
          ]),
          if (widget.work.intro.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 12),
            child: Text(plainText(widget.work.intro))),
          if(_hongguoSeriesId case final String seriesId)
            HongguoSeriesPanel(seriesId:seriesId,onSelected:(season){
              final uri=Uri.parse(widget.work.url).replace(queryParameters:{...Uri.parse(widget.work.url).queryParameters,'ids':season.seriesId});
              final work=Work.fromJson({...widget.work.raw,'bookUrl':'$uri','name':season.title,'coverUrl':season.coverUrl,'intro':'','_videoId':season.seriesId,'latestChapterTitle':'共${season.episodeCount}集'});
              Navigator.pushReplacement(context,QiyeRoute(builder:(_)=>WorkDetails(work:work,api:widget.api,kind:widget.kind)));
            }),
          const SizedBox(height: 16),
          if (cachedDirectory) Text(error==null?'已显示本地目录，正在检查更新':'已显示本地目录，刷新失败'),
          if (error != null) ListTile(contentPadding: EdgeInsets.zero, title: Text(error!),
            trailing: TextButton(onPressed: load, child: const Text('重试')))
          else if (chapters == null) const LinearProgressIndicator(),
          if (directory.isNotEmpty) FilledButton.icon(onPressed: () {
            final found = directory.indexWhere((c) => c.index == progress.chapter);
            open(found < 0 ? 0 : found, resume: found >= 0);
          }, icon: const Icon(Icons.play_arrow), label: const Text('继续阅读 / 播放')),
        ]))),
        if (chapters != null && directory.isEmpty) const SliverToBoxAdapter(child: ListTile(title: Text('目录为空，请检查书源'))),
        if(directory.isNotEmpty)SliverPadding(padding:const EdgeInsets.fromLTRB(16,0,16,24),sliver:SliverToBoxAdapter(child:ProgressDirectory(titles:directory.map((c)=>c.title).toList(),selected:directory.indexWhere((c)=>c.index==progress.chapter).clamp(0,directory.length-1).toInt(),compact:widget.kind==MediaKind.drama,onTap:(i)=>open(i)))),
      ]))),
    );
  }
}

class SettingsPage extends StatefulWidget {
  final QReadBackend? api;
  final QReadBackend Function(String, String, String?)? backendFactory;
  final Future<({QiyeWebBridge bridge, String username})> Function(String, String, String)? webLogin;
  const SettingsPage({super.key, required this.api, this.backendFactory, this.webLogin});
  @override State<SettingsPage> createState() => _SettingsPageState();
}
class _SettingsPageState extends State<SettingsPage> {
  final username = TextEditingController(), password = TextEditingController();
  bool busy = false, loggedIn = false, initialized = false, guest = false;
  bool localAccessUnlocked = false;
  String? status;
  RequestScope? operationScope;
  @override void initState() { super.initState(); unawaited(load()); }
  Future<void> load() async {
    final localAccess = await Prefs.localAccessUnlocked();
    final localGuest = await Prefs.guest();
    final user = localGuest ? '' : await Prefs.username(Prefs.defaultServer, Prefs.defaultApiPath);
    final token = localGuest ? null : await Prefs.token(Prefs.defaultServer, Prefs.defaultApiPath);
    if (mounted) setState(() {
      username.text = user; loggedIn = token != null; guest = localGuest; initialized = true;
      localAccessUnlocked = localAccess;
    });  }
  @override void dispose() { operationScope?.cancel(); username.dispose(); password.dispose(); super.dispose(); }
  Future<void> connectWeb(QReadBackend backend, RequestScope scope, String user, String pass) async {
    final info = await backend.readWithOptions('getUserInfo', scope: scope);
    if (scope.cancelled) throw const RequestCancelled();
    final userInfo = info is Map ? info['userInfo'] : null;
    final canonical = userInfo is Map ? '${userInfo['username'] ?? ''}' : '';
    final result = await (widget.webLogin?.call(QiyeWebStore.defaultAddress, user, pass) ??
      QiyeWebBridge.login(QiyeWebStore.defaultAddress, user, pass));
    final web = result.bridge;
    try {
      if (scope.cancelled) throw const RequestCancelled();
      if (canonical.isNotEmpty && result.username.toLowerCase() != canonical.toLowerCase()) {
        throw const FormatException('两个服务返回的账号不一致');
      }
      final owner = Prefs.scope(backend.baseUrl, backend.apiPath, user);
      var savingSession = false;
      try {
        await QiyeWebStore.save(web, scope: owner);
        if (scope.cancelled) throw const RequestCancelled();
        savingSession = true;
        await Prefs.setSession(backend.baseUrl, backend.apiPath, user, backend.token!);
        await Prefs.setGuest(false);
      } catch (_) {
        await QiyeWebStore.clear(owner: owner);
        if (savingSession) await Prefs.logout(backend.baseUrl, backend.apiPath);
        rethrow;
      }
      try {
        await qiyeAppearance.load();
        await qiyeAppearance.sync(web);
        await QiyeSync.filmSources(web, accountScope: owner);
      } catch (_) { /* A successful login remains available with the device cache. */ }
    } finally { web.close(); }
  }
  Future<void> guestLogin(bool enabled) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await stopAudioForAccountChange();
      await Prefs.setGuest(enabled);
      if (!mounted) return;
      if (enabled && Navigator.canPop(context)) Navigator.pop(context);
      else await load();
    } catch (error) { if (mounted) setState(() => status = '$error'); }
    finally { if (mounted) setState(() => busy = false); }
  }
  Future<void> execute(String action) async {
    if (busy) return;
    final scope = operationScope = RequestScope();
    setState(() { busy = true; status = action == 'login' ? '正在连接服务器并登录…' : '正在处理…'; });
    QReadBackend? backend;
    try {
      const s = Prefs.defaultServer, a = Prefs.defaultApiPath;
      final token = action == 'login' ? null : await Prefs.token(s, a);
      backend = widget.backendFactory?.call(s, a, token) ?? QReadBackend(s, apiPath: a, token: token);
      if (action == 'login') {
        final user = username.text.trim(), pass = password.text;
        if (user.isEmpty || pass.isEmpty) throw const FormatException('请填写账号和密码');
        await backend.login(user, pass, scope: scope, persistSession: false);
        if (scope.cancelled) throw const RequestCancelled();
        if (mounted) setState(() => status = '正在验证设备登录…');
        await stopAudioForAccountChange();
        await Prefs.setServer(s, a);
        await connectWeb(backend, scope, user, pass);
        status = '登录成功';
        if (mounted) password.clear();
      } else if (action == 'logout') {
        final web=await QiyeWebStore.current();try{await web?.request('logout',body:{});}catch(_){}finally{web?.close();}
        await stopAudioForAccountChange(); await QiyeWebStore.clear(); await Prefs.logout(s, a);
        status = '已退出账号';
      } else if (action == 'test') {
        await backend.health(scope: scope);
        final web = await QiyeWebStore.current();
        if (web == null) { status = '阅读服务已连接，请退出后重新登录以恢复影视和账号同步'; }
        else { try { await web.preferences(); status = '连接正常'; } finally { web.close(); } }
      }
    } on RequestCancelled { status = '已取消'; }
    catch (e) { status = '$e'; }
    finally {
      backend?.close();
      if (mounted) { await load(); if (mounted) setState(() => busy = false); }
    }
  }
  Future<void> changePassword() async {
    final old = TextEditingController(), next = TextEditingController(), confirm = TextEditingController();
    final values = await showDialog<(String, String)>(context: context, builder: (context) => AlertDialog(
      title: const Text('修改密码'), content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        PasswordField(controller: old, decoration: const InputDecoration(labelText: '当前密码')),
        const SizedBox(height: 12), PasswordField(controller: next, decoration: const InputDecoration(labelText: '新密码（6～15 位）')),
        const SizedBox(height: 12), PasswordField(controller: confirm, decoration: const InputDecoration(labelText: '再次输入新密码')),
      ])), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () {
          if (old.text.isEmpty || next.text.length < 6 || next.text.length > 15 || next.text != confirm.text) {
            notice(context, '请检查当前密码、新密码长度及两次输入'); return;
          }
          Navigator.pop(context, (old.text, next.text));
        }, child: const Text('保存'))]));
    WidgetsBinding.instance.addPostFrameCallback((_) { old.dispose(); next.dispose(); confirm.dispose(); });
    if (values == null || !mounted) return;
    setState(() { busy = true; operationScope = null; status = '正在修改密码…'; });
    final web = await QiyeWebStore.current();
    try {
      if (web == null) throw const FormatException('请退出后重新登录，再修改密码');
      await web.request('account/password', body: {'currentPassword': values.$1, 'newPassword': values.$2});
      await stopAudioForAccountChange(); await QiyeWebStore.clear();
      await Prefs.logout(Prefs.defaultServer, Prefs.defaultApiPath);
      status = '密码已修改，请使用新密码登录';
    } catch (e) { status = '$e'; }
    finally { web?.close(); if (mounted) { await load(); if (mounted) setState(() => busy = false); } }
  }
  @override Widget build(BuildContext context) => Scaffold(appBar: AppBar(title: const Text('我的账号')),
    body: !initialized ? const Center(child: CircularProgressIndicator()) : ListView(
      padding: const EdgeInsets.all(24), keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag, children: [
        const SizedBox(height: 24), Center(child: CircleAvatar(radius: 36,
          backgroundImage: avatarImage('${qiyeAppearance.profile['avatar'] ?? ''}'),
          child: avatarImage('${qiyeAppearance.profile['avatar'] ?? ''}') == null ? const Icon(Icons.person_outline, size: 38) : null)),
        const SizedBox(height: 20),
        if (loggedIn) ...[
          Text(username.text, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 28),
          ListTile(leading: const Icon(Icons.lock_outline), title: const Text('修改密码'), onTap: busy ? null : changePassword),
          ListTile(leading:const Icon(Icons.devices_outlined),title:const Text('登录设备'),onTap:()=>Navigator.push(context,QiyeRoute(builder:(_)=>const AccountDevicesPage()))),
          ListTile(leading: const Icon(Icons.wifi_tethering), title: const Text('检测连接'), onTap: busy ? null : () => execute('test')),
          ListTile(leading: const Icon(Icons.logout), title: const Text('退出账号'), onTap: busy ? null : () => execute('logout')),
        ] else ...[
          if (guest) const ListTile(
            leading: Icon(Icons.person_outline), title: Text('访客模式'),
            subtitle: Text('仅使用本机资料，源库为空。')),
          AutofillGroup(child: Column(children: [
            TextField(controller: username, autocorrect: false, autofillHints: const [AutofillHints.username],
              decoration: const InputDecoration(labelText: '账号 / 邮箱')),
            const SizedBox(height: 14), PasswordField(controller: password,
              autofillHints: const [AutofillHints.password],
              onSubmitted: (_) => execute('login'),
              decoration: const InputDecoration(labelText: '密码')),
          ])),
          const SizedBox(height: 24), FilledButton(onPressed: busy ? null : () => execute('login'), child: const Text('登录')),
          const SizedBox(height: 10),
          if (guest) TextButton(onPressed: busy ? null : () => guestLogin(false), child: const Text('退出访客模式'))
          else if (localAccessUnlocked) OutlinedButton.icon(onPressed: busy ? null : () => guestLogin(true),
            icon: const Icon(Icons.person_outline), label: const Text('访客登录')),
        ],
        if (busy) const LinearProgressIndicator(),
        if (busy && operationScope != null) TextButton(onPressed: () => operationScope?.cancel(), child: const Text('取消等待')),
        if (status != null) Padding(padding: const EdgeInsets.all(16), child: Text(status!, textAlign: TextAlign.center)),
    ]));
}

class SourceManager extends StatefulWidget {
  final QReadBackend? api;
  final List<SourceRule> sources;
  final MediaKind? channel;
  const SourceManager({super.key, required this.api, required this.sources, this.channel});
  @override State<SourceManager> createState() => _SourceManagerState();
}
class _SourceManagerState extends State<SourceManager> {
  Map<String, String> overrides = {};
  late List<SourceRule> sources = List.of(widget.sources);
  String filter = '';
  bool busy = false, removing = false;
  final removalIds = <String>{};
  bool get drama => widget.channel == MediaKind.drama;
  List<SourceRule> get library => drama ? qiyeAppearance.library(sources, MediaKind.drama) :
      sources.where((s) => s.raw['channelScope'] != 'drama').toList();
  Set<String> get dramaIds => (qiyeAppearance.sourceLibraries['drama'] ?? <String>[]).toSet();
  @override void initState() { super.initState(); unawaited(load()); }
  Future<void> load() async {
    overrides = await Prefs.overrides();
    await qiyeAppearance.load();
    if (widget.api?.enableLocalSources == true) {
      final bank=SourceBank(await Prefs.currentScope());
      if(drama)await BundledGuoSources.ensure(bank);
      sources=await bank.catalog();
    }
    if (drama) await qiyeAppearance.initializeDramaLibrary(sources);
    if (mounted) setState(() {});
  }
  Future<void> addExisting() async {
    final picked = await showModalBottomSheet<SourcePickerResult>(context: context,
      isScrollControlled: true, builder: (_) => SourcePicker(
        sources: sources.where((s) => s.raw['channelScope'] == null || s.raw['channelScope'] == 'drama').toList(),
        selected: dramaIds, kind: MediaKind.drama, showManage: false));
    if (!mounted || picked == null || picked.manage) return;
    await qiyeAppearance.setLibrary(MediaKind.drama, picked.selected);
    if (mounted) setState(() {});
  }
  Future<void> removeDrama(Set<String> ids) async {
    await qiyeAppearance.setLibrary(MediaKind.drama, dramaIds.difference(ids));
    removalIds.clear(); removing = false;
    if (mounted) {
      setState(() {});
      notice(context, '已从短剧移除，原书源、收藏和观看记录仍保留');
    }
  }
  Future<void> importSources() async {
    if (drama) {
      final input = await showVideoImportDialog(context, '导入短剧源');
      if (input != null && mounted) await _saveImportedSources(input.text, filePath: input.filePath);
      return;
    }
    final controller = TextEditingController();
    final text = await showDialog<String>(context: context, builder: (context) => AlertDialog(
      title: Text(drama ? '导入短剧源' : '导入书源'), content: SizedBox(width: 500,
        child: TextField(controller: controller, minLines: 6, maxLines: 12,
          decoration: InputDecoration(hintText: drama ? '粘贴书源 JSON、CMS、TVBox 或 JS / JS.MD5 地址' : '粘贴书源 JSON 数组'))),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('导入'))],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 300)); controller.dispose();
    if (text != null && mounted) await _saveImportedSources(text);
  }

  Future<void> _saveImportedSources(String text, {String? filePath}) async {
    if (widget.api == null) return;
    setState(() => busy = true);
    try {
      final owner = await Prefs.currentScope();
      final imported = await widget.api!.importSources(text, channel: drama ? MediaKind.drama : null, filePath: filePath);
      if (!mounted || owner != await Prefs.currentScope()) return;
      sources = widget.api!.enableLocalSources ? await SourceBank(owner).catalog() : await widget.api!.sources();
      if (!mounted || owner != await Prefs.currentScope()) return;
      if (drama) {
        await qiyeAppearance.setLibrary(MediaKind.drama, {...dramaIds, ...imported});
      }
      if (mounted) notice(context, drama ? '已加入短剧源' : '书源已导入并刷新');
    } catch (e) { if (mounted) notice(context, '导入失败：$e'); }
    if (mounted) setState(() => busy = false);
  }
  Future<void> changeDramaRule(SourceRule rule, bool rollback) async {
    if (busy || widget.api == null) return;
    setState(() => busy = true);
    try {
      final adapter = await widget.api!.videoAdapter(rule.url, source: rule);
      if (adapter == null) return;
      final changed = await adapter.backend.updateScript(adapter.source, rollback: rollback);
      if (mounted) notice(context, changed ? (rollback ? '已恢复上一版规则' : '规则已更新')
        : (rollback ? '没有可恢复的上一版' : '当前已是此规则版本'));
    } catch (e) {
      if (mounted) notice(context, '规则处理失败：$e');
    } finally { if (mounted) setState(() => busy = false); }
  }

  @override Widget build(BuildContext context) {
    final visible = library.where((s) => '${s.displayName} ${s.group}'.contains(filter)).toList();
    return Scaffold(
      appBar: AppBar(title: Text(drama ? '短剧源管理' : '书源与频道'), actions: [
        IconButton(tooltip: drama ? '导入短剧源' : '导入书源',
          onPressed: busy || widget.api == null || (!widget.api!.enableLocalSources && widget.api!.token == null)
            ? null : importSources, icon: const Icon(Icons.add))]),
      body: Column(children: [
        Padding(padding: const EdgeInsets.all(16), child: TextField(onChanged: (v) => setState(() => filter = v),
          decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: drama ? '筛选短剧源' : '筛选书源名称或分组'))),
        if (drama) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Row(children: [
          Text('共 ${library.length} 个短剧源'), const Spacer(),
          TextButton(onPressed: busy ? null : addExisting, child: const Text('从已有书源添加')),
          TextButton(onPressed: busy ? null : () => setState(() { removing = !removing; removalIds.clear(); }),
            child: Text(removing ? '完成' : '批量移除')),
        ])),
        if (drama && removing) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Row(children: [
          TextButton(onPressed: () => setState(() => removalIds.addAll(visible.map((s) => s.url))), child: const Text('全选')),
          const Spacer(), TextButton(onPressed: removalIds.isEmpty ? null : () => removeDrama(Set.of(removalIds)),
            child: Text('移除所选（${removalIds.length}）')),
        ])),
        if (busy) const LinearProgressIndicator(),
        if (drama && library.isEmpty) const Padding(padding: EdgeInsets.all(24),
          child: Text('暂无短剧源，可从已有书源添加；小说书源保持原样')),
        Expanded(child: ListView(children: visible.map((s) {
          final open = widget.api == null || !s.enabledExplore ? null : () => Navigator.push(context,
            QiyeRoute(builder: (_) => SourceDiscoveryPage(source: s, api: widget.api!,
              kind: drama ? MediaKind.drama : classifySource(s), fixedKind: drama)));
          if (drama && removing) return CheckboxListTile(value: removalIds.contains(s.url), title: Text(s.displayName),
            onChanged: (v) => setState(() { if (v == true) { removalIds.add(s.url); } else { removalIds.remove(s.url); } }));
          final script = drama && VideoSourceAdapter.supports(s)
            ? FilmSource.fromJson(s.raw['videoSource']) : null;
          final module = script?.guoVersionLabel ?? '';
          return ListTile(title: Text(s.displayName), subtitle: Text('${s.enabled ? '' : '已停用 · '}${module.isEmpty ? s.group : module}\n'
            '${s.isComposite && s.raw['categoriesLoaded'] != true ? '综合书源 · 打开后自动识别分类' : '已识别：${sourceKinds(s, parseKind(overrides[s.url])).map((k) => k.label).join('、')}'}', maxLines: 3),
            onTap: open,
            trailing: drama ? Row(mainAxisSize: MainAxisSize.min, children: [
              if (s.videoModuleId=='sorani' && s.enabled)_soraniButton(context,s.url),
              if (script?.supportsScriptUpdate == true) PopupMenuButton<bool>(
                tooltip: '规则版本', onSelected: (rollback) => changeDramaRule(s, rollback),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: false, child: Text('检查规则更新')),
                  PopupMenuItem(value: true, child: Text('恢复上一版规则')),
                ]),
              IconButton(tooltip: '从短剧移除', onPressed: () => removeDrama({s.url}),
                icon: const Icon(Icons.remove_circle_outline)),
            ]) : DropdownButton<String>(
                value: parseKind(overrides[s.url])?.name ?? 'auto', items: [
                  const DropdownMenuItem(value: 'auto', child: Text('自动识别')),
                  ...MediaKind.values.map((k) => DropdownMenuItem(value: k.name, child: Text('补充${k.label}'))),
                ], onChanged: (v) async {
                  if (v == null) return;
                  if (v == 'auto') { overrides.remove(s.url); } else { overrides[s.url] = v; }
                  await Prefs.setOverrides(overrides); if (mounted) setState(() {});
                }));
        }).toList())),
      ]),
    );
  }
}




