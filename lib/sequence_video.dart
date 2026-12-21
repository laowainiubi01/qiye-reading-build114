import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'models.dart';
import 'media_link_freshness.dart';
import 'adaptive_grid.dart';
import 'video_quality.dart';
import 'airplay.dart';
import 'media_prefetch_cache.dart';
import 'playback_progress.dart';
import 'app_updates.dart';
import 'native_video.dart';
import 'privacy_state.dart';
import 'playback_policy.dart';
import 'video_frame_health.dart';
import 'video_portrait_frame.dart';
import 'video_scrub_bar.dart';
import 'video_hold_speed.dart';
import 'video_frame_preview.dart';
import 'video_playback_resolver.dart' show OfficialVideoEpisode;
import 'hongguo_playback.dart';
import 'hongguo_switch.dart';
import 'hongguo_recovery.dart';
import 'danmaku.dart';
import 'playback_failure.dart';

class _PlaybackCancelled implements Exception {
  const _PlaybackCancelled();
}

class _PlaybackOpenFailure implements Exception {
  const _PlaybackOpenFailure(this.stage, this.cause);
  final String stage;
  final Object cause;
  @override String toString() => cause.toString();
}

class _PortraitFrameCheck {
  int attempts = 0;
  bool pending = false;
  Duration? lastPosition;
  double? ratio;
}

enum _PlaybackPhase {
  resolving('正在提取播放链接'),
  refreshing('正在刷新播放链接'),
  alternate('正在切换备用线路'),
  sourceMedia('正在获取红果播放线路'),
  preparingCache('正在准备本机缓冲'),
  downloading('正在下载视频'),
  preparingMedia('正在处理视频'),
  initializing('正在连接并加载视频'),
  resuming('正在定位上次播放位置'),
  firstFrame('正在等待视频首帧'),
  buffering('正在缓冲视频'),
  reconnecting('正在重新连接视频');

  const _PlaybackPhase(this.label);
  final String label;
}

typedef HongguoMediaPreparer = Future<MediaLink> Function(
  HongguoEpisodeLink link, bool Function() cancelled, {required bool background});

typedef _NativeNextEpisode = ({int token, int index, MediaLink link, MediaLink media,
  Duration start, Duration outro});

String _playbackFailureCode(Object error) {
  return playbackFailureCode(error is _PlaybackOpenFailure ? error.cause : error);
}

/// Sequential playback prepares the immediate next item on the native queue
/// when the stream supports keeping the same player and display surface.
class SequenceVideoPage extends StatefulWidget {
  final String title;
  final bool isLive, enableDeviceCache, earlyPreload, fastStartup, shortDrama;
  final ImageProvider<Object>? startupCover;
  final String? sourceRevision, sourceFingerprint, sourceId, sourceHost, sourceSpace;
  final DateTime Function()? now;
  final int Function()? receivedMediaBytes;
  final NativeVideoBridge? nativeBridge;
  /// Optional media-preparation adapter for platform integration tests.
  final HongguoMediaPreparer? hongguoMediaPreparer;
  final Future<bool> Function(BuildContext)? onSoraniLogin;
  final List<String> episodes;
  final int initialIndex;
  final Duration initialPosition;
  final Future<MediaLink> Function(int) resolve;
  final Future<MediaLink> Function(int)? refresh;
  /// Number of alternate source addresses to try when the first player
  /// initialization fails. Defaults to zero to preserve existing sources.
  final int initialFallbackRetries;
  final String? settingsKey;
  final Future<List<VideoQuality>> Function(MediaLink)? qualityLoader;
  final void Function(int, Duration, Duration)? onProgress;
  final Future<void> Function()? onFavorite;
  final String favoriteLabel;
  const SequenceVideoPage({super.key, required this.title, required this.episodes,
    required this.initialIndex, required this.resolve, this.refresh, this.settingsKey,
    this.initialPosition = Duration.zero, this.onProgress, this.onFavorite, this.favoriteLabel = '加入/取消收藏', this.qualityLoader, this.isLive = false, this.enableDeviceCache = false, this.earlyPreload = false, this.fastStartup = false, this.shortDrama = false, this.startupCover, this.sourceRevision, this.sourceFingerprint, this.sourceId, this.sourceHost, this.sourceSpace, this.now, this.nativeBridge, this.hongguoMediaPreparer, this.onSoraniLogin, this.initialFallbackRetries = 0, this.receivedMediaBytes});
  @override State<SequenceVideoPage> createState() => _SequenceVideoPageState();
}

class _SequenceVideoPageState extends State<SequenceVideoPage> with WidgetsBindingObserver {
  VideoPlayerController? current, prepared;
  Future<void>? nativePlayerDisposal;
  final danmaku = DanmakuFeed(HongguoPlayback.loadDanmaku);
  final danmakuPreference = DanmakuPreference();
  final playerDanmaku = Expando<Uri>();
  final nativeAspectRatios = Expando<double>();
  final portraitFrameChecks = Expando<_PortraitFrameCheck>();
  final detectedPortraitRatios = Expando<double>();
  void _configureDanmaku() =>
    danmaku.configure(active: foreground && !sleeping && !advancing, enabled: danmakuPreference.ready && danmakuPreference.enabled);

  final playerLinks=<VideoPlayerController,MediaLink>{};
  final hongguoFiles=<VideoPlayerController,MediaLink>{};
  // Queued local files stay owned until the native item is removed, promoted,
  // or its player is disposed. A channel timeout never deletes a live asset.
  final queuedHongguoFiles=<VideoPlayerController,Map<int,MediaLink>>{};
  Future<void>? preparing;
  Future<VideoPlayerController>? preparingPlayer;
  int? claimedPreparation;
  String lastHandoff='none';
  int lastHandoffMs=0;
  int extraAddressFor=-1;
  final mediaCache = MediaPrefetchCache();
  late final nativeVideo = widget.nativeBridge ?? NativeVideoBridge(
    enabled: Platform.isIOS || Platform.isAndroid && !widget.isLive,
  );
  _NativeNextEpisode? nativeNext;
  MediaLink? nativeActiveMedia;
  int nativeQueueRevision = 0;
  int? nativeActiveToken, nativeCancellingToken;
  bool preparingNativeNext = false;
  int nativeNextFailures = 0;
  DateTime? nativeQueueRetryAt;
  StreamSubscription<NativeQueueEvent>? nativeQueueEvents;
  Map<String,Object?> nativeSnapshot=const {'available':false};
  bool nativeProbeBusy=false;
  final nativeNudged=Expando<bool>();
  Duration? pendingNativeFirstFrame;
  final frameHealth = VideoFrameHealth();
  final outputRefreshedAt = Expando<DateTime>();
  late bool useNativeSurface = preferNativeVideoSurface && !widget.isLive;
  DateTime? lastNativeProbe, preloadBlockedUntil;
  String lastStallKind='none';
  Timer? prepareRetry;
  int prepareFailures = 0;
  int index = 0, preparedIndex = -1, ticket = 0, prepareTicket = 0;
  int? failedTarget;
  Duration failedResume = Duration.zero;
  bool loading = true, advancing = false, fullscreen = true, ended = false, controlsVisible = false;
  bool routePopped = false;
  String? error;
  _PlaybackPhase phase = _PlaybackPhase.resolving;
  VideoPlayerController? initializingPlayer;
  bool waitingForFrame = false;
  Duration initialFramePosition = Duration.zero;
  DateTime phaseStarted = DateTime.now();
  DateTime? _transferSampleAt, _bufferingSince;
  int _transferSample = 0, _sourceBytes = 0;
  double _transferRate = 0;
  final _framePreview = VideoFramePreview();
  final playerPreviewMedia = Expando<MediaLink>();
  String? openFailureStage, openFailureCode;
  String lastPlaybackEndpoint = 'unresolved';
  int? lastPlaybackEndpointEpisode;
  final failureJournal = PlaybackFailureJournal();
  final refreshOnNextResolve = <int>{};
  Map<String, Object?> hongguoResolution = const {};
  Map<String, Object?> standbyReport = const {};
  Timer? _emptyTimer;
  int _emptySeconds = 0;
  bool _retryingEmpty = false;

  void _cancelEmptyRetry() {
    _emptyTimer?.cancel();
    _emptyTimer = null;
    _emptySeconds = 0;
  }

  // Only wait for the part of the local window not spent on standby.
  // Do not poll, retry prefetches or resume an abandoned episode.
  DateTime? _localRetryDue;
  void _queueEmptyRetry(int request, int target, Duration resume, Duration wait) {
    _cancelEmptyRetry();
    final remaining = _localRetryDue?.difference(clockNow) ?? wait;
    final ms = remaining.inMilliseconds.clamp(0, wait.inMilliseconds);
    _emptySeconds = (ms / 1000).ceil().clamp(1, 5);
    void tick(int left) {
      final step = left > 1000 ? 1000 : left;
      _emptyTimer = Timer(Duration(milliseconds: step + (left == step ? 50 : 0)), () {
        if (!mounted || !foreground || sleeping || request != ticket ||
            !wantsPlayback || failedTarget != target || error == null ||
            ModalRoute.of(context)?.isCurrent == false) {
          _cancelEmptyRetry();
          if (mounted) setState(() {});
          return;
        }
        if (left > step) {
          setState(() => _emptySeconds = ((left - step) / 1000).ceil());
          tick(left - step);
          return;
        }
        _cancelEmptyRetry();
        unawaited(open(target, resume: resume, emptyRetry: true));
      });
    }
    tick(ms);
  }

  Future<void> _openHongguoPage(Uri url) async {
    _cancelEmptyRetry();
    setState(() {});
    if (!await AppUpdatePlatform.openHongguoEpisode(url) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('暂时无法打开红果官网')));
    }
  }
  Uri? officialEpisode;
  double speed = 1;
  VideoPlayerController? _heldSpeedPlayer;
  double get effectiveSpeed => _heldSpeedPlayer == null ? speed : heldVideoSpeed;
  int speedRevision=0,addressStartedFor=-1,addressRenewedFor=-1;
  Future<void> speedChanges=Future<void>.value();
  final links = <int, MediaLink>{};
  String? lastResolvedMediaHost;
  int? lastResolvedMediaEpisode;
  final linkResolvedAt = <int, DateTime>{};
  final resolvingLinks = <int, Future<MediaLink>>{};
  final resolvedEpochs = <int, int>{};
  int sourceEpoch = 0, preparedEpoch = 0;
  bool sleeping = false;
  Completer<void> backgroundSignal = Completer<void>();
  int prefetchStartedFor = -1, refreshedFor = -1;
  DateTime get clockNow => widget.now?.call() ?? DateTime.now();
  DateTime? preparedAt;
  int introSeconds = 0, outroSeconds = 0, introAppliedIndex = -1;
  int preloadBufferSeconds = PlaybackPolicy.defaultPreloadSeconds, scrubRevision = 0;
  late final preloadSettingKey = PrivacySpace.instance.storageKey('qiye.video.preload-buffer-seconds.v1');
  bool autoSkipIntro = true, autoSkipOutro = true, skipSettingsLoaded = false;
  List<VideoQuality> qualities = [];
  VideoQuality? selectedQuality;
  Timer? controlsTimer, reconnectTimer, healthTimer, startupTimer;
  late bool startupPending = widget.fastStartup;
  final startupClock = Stopwatch();
  int? startupPlayRequestMs, startupProgressMs, startupResolveMs, startupInitializeMs;
  Duration startupPosition = Duration.zero;
  final progressHealth = PlaybackProgress();
  bool foreground = true, scrubbingVideo = false,externalPlayback=false,routeBusy=false;
  bool get playbackActive=>foreground||externalPlayback;
  Future<void> updateRoute()async{final player=current;if(routeBusy||player==null||!nativeVideo.enabled)return;routeBusy=true;try{final snapshot=await nativeVideo.snapshot(player);if(!mounted||!identical(player,current))return;externalPlayback=snapshot['externalPlayback']==true;if(!foreground&&!externalPlayback&&!sleeping&&!advancing&&!loading)suspendPlayback();}finally{routeBusy=false;}}
  int reconnectAttempts = 0, recoveryTicket = 0;
  Duration lastGoodPosition = Duration.zero;
  bool wantsPlayback = true;
  bool preferDirect = false, compatibilityMode = false, recovering = false;
  String lastRecovery='none';
  Map<String,Object?>? beforeRecovery;
  bool get mayPreload=>foreground&&!sleeping&&!preferDirect&&!externalPlayback&&!scrubbingVideo;
  bool get directPlayback=>!widget.enableDeviceCache||preferDirect||compatibilityMode;
  Future<T> whileForeground<T>(Future<T> task) => Future.any([
    task, backgroundSignal.future.then<T>((_) => throw const _PlaybackCancelled()),
  ]);
  void startHealthTimer() {
    healthTimer?.cancel();
    healthTimer = Timer.periodic(const Duration(seconds: 1), (_) => checkProgress());
  }
  StreamSubscription<void>? airplayEvents;
  DateTime lastSaved = DateTime.fromMillisecondsSinceEpoch(0);

  @override void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
    index = widget.initialIndex.clamp(0, widget.episodes.length - 1).toInt();
    lastGoodPosition = widget.initialPosition;
    airplayEvents = AirPlayEvents.opening.listen((_) => unawaited(prepareAirPlay()));
    if (nativeVideo.enabled && !widget.isLive) {
      nativeQueueEvents = nativeVideo.queueEvents.listen(applyNativeQueueEvent);
    }
    danmakuPreference.addListener(_configureDanmaku);
    unawaited(loadSkipSettings());
    unawaited(open(index, resume: widget.initialPosition));
    startHealthTimer();
  }

  bool networkFailure(Object? error) => RegExp(r'网络|network|connection|连接|timed?\s*out|-100[159]|HTTP (?:408|429|50[234])', caseSensitive: false).hasMatch('$error');
  Future<void> disposePlayer(VideoPlayerController player) async {
    if(playerLinks.remove(player)==null)return;
    final file = hongguoFiles.remove(player);
    final queuedFiles = queuedHongguoFiles.remove(player)?.values.toList() ?? <MediaLink>[];
    final disposal = () async {
      try {
        try{await player.pause().timeout(const Duration(seconds:1));}catch(_){}
        await player.dispose();
      } finally {
        for (final media in {if (file != null) file, ...queuedFiles}) {
          await HongguoPlayback.release(media);
        }
      }
    }();
    if (nativeVideo.enabled) nativePlayerDisposal = disposal;
    await disposal;
  }
  Future<VideoPlayerController> buildForegroundWithFallback(
    int target, int request, {
    MediaLink? sourceOverride,
  }) async {
    final retries = widget.initialFallbackRetries.clamp(0, 5).toInt();
    var override = sourceOverride;
    Object? lastError;
    for (var attempt = 0; attempt <= retries; attempt++) {
      try {
        return await whileForeground(
          buildController(target, sourceOverride: override, request: request),
        );
      } catch (error) {
        if (error is _PlaybackCancelled) rethrow;
        lastError = error;
        if (attempt >= retries || widget.refresh == null) rethrow;
        // The first URL can pass the generic CDN probe but fail on the real
        // HLS/MP4 resource. Ask the source for its next URL only after the
        // player has failed to initialize, then initialize that URL directly.
        _showPhase(request, _PlaybackPhase.alternate);
        override = await whileForeground(resolveLink(target, force: true));
      }
    }
    throw lastError ?? const FormatException('没有可用的视频线路');
  }

  Future<VideoPlayerController> buildController(int target, {MediaLink? sourceOverride,int? preparation,int? request}) async {
    for (var attempt = 0; ; attempt++) {
      if(preparation!=null&&(preparation!=prepareTicket||!mayPreload))throw StateError('预载已取消');
      try { return await buildOnce(target, sourceOverride: sourceOverride,preparation:preparation,request:request); }
      catch (e) {
        if (!mounted || attempt >= 1 || !networkFailure(e)||preparation!=null&&(preparation!=prepareTicket||!mayPreload)) rethrow;
        _showPhase(request, _PlaybackPhase.reconnecting);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (!mounted) rethrow;
      }
    }
  }
  Future<MediaLink> resolveLink(int target, {bool force = false}) async {
    if (sleeping) throw const _PlaybackCancelled();
    final needsRefresh = refreshOnNextResolve.remove(target);
    force = force || needsRefresh;
    final epoch = sourceEpoch;
    final cached = links[target], savedAt = linkResolvedAt[target];
    if (!force && resolvedEpochs[target] == epoch && cached != null && savedAt != null &&
        linkFresh(cached, savedAt)) return cached;
    final pending = resolvingLinks[target];
    if (pending != null) return whileForeground(pending);
    // After a real background transition, a plain resolve may reuse a signed
    // URL from the old chapter directory. Refresh the source itself once per
    // episode in this foreground epoch, even when the 45-second cache is empty.
    final fresh = force || cached != null && savedAt != null && !linkFresh(cached,savedAt) ||
      epoch > 0 && resolvedEpochs[target] != epoch;
    Future<MediaLink> resolve(bool refresh) async {
      try {
        return await whileForeground(refresh && widget.refresh != null ? widget.refresh!(target) : widget.resolve(target));
      } on OfficialVideoEpisode catch (episode) {
        if (!HongguoPlayback.supported) rethrow;
        return HongguoEpisodeLink(episode.url, policy: episode.playbackPolicy,
          standby: episode is HongguoStandbyEpisode ? episode.resolveStandby : null,
          standbyRevision: episode is HongguoStandbyEpisode ? episode.revision : null,
          plan: episode is HongguoStandbyEpisode ? episode.plan : null);
      }
    }
    final task = () async {
      var link = await resolve(fresh);
      final expiresAt = link.expiresAt;
      if (expiresAt != null && !clockNow.isBefore(expiresAt)) {
        if (!fresh && widget.refresh != null) link = await resolve(true);
        final renewedExpiry = link.expiresAt;
        if (renewedExpiry != null && !clockNow.isBefore(renewedExpiry)) {
          throw const FormatException('播放地址已过期');
        }
      }
      return link;
    }();
    resolvingLinks[target] = task;
    try {
      final link = await task;
      if (!mounted || sleeping || epoch != sourceEpoch) throw const _PlaybackCancelled();
      if (mounted && identical(resolvingLinks[target], task) && target >= index - 1 && target <= index + 5) {
        links[target] = link; linkResolvedAt[target] = clockNow; resolvedEpochs[target] = epoch;
      }
      return link;
    } finally {
      if (identical(resolvingLinks[target], task)) resolvingLinks.remove(target);
    }
  }

  bool linkFresh(MediaLink link, DateTime at, {bool ignoreAge=false,Duration validFor=Duration.zero}) {
    return mediaLinkFresh(link, at, clockNow, ignoreAge: ignoreAge, validFor: validFor);
  }

  Duration bufferedAhead(VideoPlayerValue value) {
    for (final range in value.buffered) {
      if (range.start <= value.position + const Duration(milliseconds: 250) &&
          range.end > value.position) return range.end - value.position;
    }
    return Duration.zero;
  }

  Future<void> warmPrepared(VideoPlayerController player, int id) async {
    final started = DateTime.now();
    while (mounted && id == prepareTicket && claimedPreparation!=id &&
        DateTime.now().difference(started) < const Duration(seconds: 8)) {
      final value = player.value;
      if (value.hasError) throw StateError(value.errorDescription ?? '预加载视频失败');
      final remaining=remainingMedia(value);
      final target=widget.earlyPreload?Duration(milliseconds:(effectiveSpeed*3500).clamp(3000,5000).round()):const Duration(seconds:2);
      final needed = remaining > target ? target : remaining;
      if (needed > Duration.zero && bufferedAhead(value) >= needed) break;
      // An initialized player with no loaded ranges is not a warm player.
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  void _showPhase(int? request, _PlaybackPhase next) {
    if (request != ticket || !mounted || sleeping || phase == next) return;
    setState(() {
      phase = next;
      phaseStarted = clockNow;
    });
  }

  bool get _waitingForPlayback => loading ||
      wantsPlayback && (waitingForFrame || current?.value.isBuffering == true);

  int get _receivedBytes => widget.receivedMediaBytes?.call() ??
      (widget.enableDeviceCache && !directPlayback ? mediaCache.downloadedBytes : 0);

  void _sampleTransfer() {
    final now = clockNow, previous = _transferSampleAt;
    final bytes = _receivedBytes + _sourceBytes;
    if (previous != null) {
      final elapsed = now.difference(previous).inMilliseconds;
      if (elapsed > 0) _transferRate = math.max(0, bytes - _transferSample) * 1000 / elapsed;
    }
    _transferSampleAt = now;
    _transferSample = bytes;
  }

  double? get _playbackBytesPerSecond {
    if (_transferRate > 0) return _transferRate;
    final estimate = nativeSnapshot['observedBitrate'];
    return estimate is num && estimate.isFinite && estimate > 0 ? estimate / 8 : null;
  }

  void _observeFirstFrame(VideoPlayerController player, VideoPlayerValue value) {
    if (!waitingForFrame || !identical(player, current) || !value.isInitialized || value.isBuffering) return;
    final output = nativeSnapshot['videoOutput'];
    final ready = nativeSnapshot['firstFrameReady'];
    final frames = output is Map ? output['newVideoOutputBuffers'] : null;
    final advanced = value.isPlaying && value.position > initialFramePosition;
    if (ready == true || (ready == null && (frames is num && frames > 0 || advanced)) ||
        (externalPlayback || value.size.isEmpty) && advanced) {
      setState(() => waitingForFrame = false);
      if (startupPending) finishStartup(observedProgress: advanced);
    }
  }

  Future<VideoPlayerController> buildOnce(int target, {MediaLink? sourceOverride,int? preparation,int? request}) async {
    final epoch = sourceEpoch;
    final disposal = nativePlayerDisposal;
    if (disposal != null) {
      await disposal.timeout(const Duration(seconds: 6));
      if (!mounted || sleeping || epoch != sourceEpoch) throw const _PlaybackCancelled();
    }
    final startup = preparation == null && current == null && startupClock.isRunning;
    final phase = Stopwatch()..start();
    final MediaLink link;
    try {
      if (sourceOverride == null) {
        final refreshing = widget.refresh != null &&
            (sourceEpoch > 0 && resolvedEpochs[target] != sourceEpoch ||
              links[target] != null && linkResolvedAt[target] != null &&
                !linkFresh(links[target]!, linkResolvedAt[target]!));
        _showPhase(request, refreshing ? _PlaybackPhase.refreshing : _PlaybackPhase.resolving);
      }
      link = sourceOverride ?? await resolveLink(target);
    } on _PlaybackCancelled {
      rethrow;
    } catch (e) {
      throw _PlaybackOpenFailure('resolve', e);
    }
    if (!mounted || sleeping || epoch != sourceEpoch) throw const _PlaybackCancelled();
    lastResolvedMediaHost = link.uri.host.isNotEmpty ? link.uri.host : null;
    lastResolvedMediaEpisode = target;
    bool cancelled() => !mounted || sleeping || epoch != sourceEpoch ||
        request != null && request != ticket ||
        preparation != null && preparation != prepareTicket;
    MediaLink media = link;
    if (link is HongguoEpisodeLink) {
      try {
        _showPhase(request, _PlaybackPhase.sourceMedia);
        media = await prepareHongguoMedia(link, cancelled,
          background: preparation != null, speculative: preparation != null, request: request);
      } on HongguoPlaybackFailure catch (e) {
        if (cancelled()) throw const _PlaybackCancelled();
        throw _PlaybackOpenFailure('resolve', e);
      }
      if (cancelled()) {
        await HongguoPlayback.release(media);
        throw const _PlaybackCancelled();
      }
    }
    if (!['http', 'https', 'file'].contains(media.uri.scheme)) {
      throw const FormatException('视频地址不是 HTTP / HTTPS 链接');
    }
    lastResolvedMediaHost = media.uri.host.isNotEmpty ? media.uri.host : lastResolvedMediaHost;
    lastResolvedMediaEpisode = target;
    final useCache = media.uri.scheme != 'file' && !widget.isLive && !directPlayback;
    if (useCache) _showPhase(request, _PlaybackPhase.preparingCache);
    final playbackUri = useCache ? await mediaCache.localize(media) : media.uri;
    if (preparation == null && request == ticket) {
      lastPlaybackEndpoint = playbackEndpointKind(playbackUri);
      lastPlaybackEndpointEpisode = target;
    }
    if (cancelled()) {
      if (link is HongguoEpisodeLink) await HongguoPlayback.release(media);
      throw const _PlaybackCancelled();
    }
    if (startup) startupResolveMs = phase.elapsedMilliseconds;
    final view = useNativeSurface ? VideoViewType.platformView : VideoViewType.textureView;
    final options = VideoPlayerOptions(allowBackgroundPlayback: true);
    final player = media.uri.scheme == 'file'
      ? VideoPlayerController.file(File.fromUri(media.uri), videoPlayerOptions: options, viewType: view)
      : VideoPlayerController.networkUrl(playbackUri, videoPlayerOptions: options, viewType: view,
          httpHeaders: playbackUri == media.uri ? media.headers : const {},
          formatHint: playbackUri != media.uri ? null : switch (media.format) {
            MediaStreamFormat.hls => VideoFormat.hls,
            MediaStreamFormat.dash => VideoFormat.dash,
            MediaStreamFormat.mp4 => VideoFormat.other,
            MediaStreamFormat.unknown => null,
          });
    playerLinks[player]=link;
    playerPreviewMedia[player] = media;
    playerDanmaku[player] = media.danmakuEpisode ?? link.danmakuEpisode;
    if (link is HongguoEpisodeLink && media.uri.scheme == 'file') hongguoFiles[player] = media;
    try {
      if (request == ticket) initializingPlayer = player;
      _showPhase(request, _PlaybackPhase.initializing);
      phase.reset();
      await player.initialize().timeout(const Duration(seconds: 35));
      await nativeVideo.configure(player,next:preparation!=null);
      if (cancelled()) throw const _PlaybackCancelled();
      if (startup) startupInitializeMs = phase.elapsedMilliseconds;
      return player;
    } on _PlaybackCancelled {
      unawaited(disposePlayer(player));
      rethrow;
    } catch (e) {
      unawaited(disposePlayer(player));
      throw _PlaybackOpenFailure('initialize', e);
    } finally {
      if (identical(initializingPlayer, player)) initializingPlayer = null;
    }
  }

  Future<MediaLink> prepareHongguoMedia(HongguoEpisodeLink link,
      bool Function() cancelled, {required bool background, bool speculative = false, int? request}) {
    Future<MediaLink> primary(bool Function() stopped, void Function() progress) {
      final custom = widget.hongguoMediaPreparer;
      if (custom != null) return custom(link, stopped, background: background);
      return HongguoPlayback.prepare(link, stopped, speculative: speculative,
        onResolution: request == null ? null : (value) {
          if (!stopped() && request == ticket) hongguoResolution = value;
        },
        onStage: request == null ? null : (downloading) {
          if (stopped()) return;
          if (!downloading) progress();
          _showPhase(request, downloading ? _PlaybackPhase.downloading : _PlaybackPhase.preparingMedia);
        },
        onBytes: request == null ? null : (count) {
          if (!stopped() && request == ticket) {
            if (count > 0) progress();
            _sourceBytes += count;
          }
        });
    }
    if (background || speculative) return primary(cancelled, () {});
    final alternate = link.standby;
    final plan = link.plan;
    void report(String status) {
      if (request != ticket || cancelled()) return;
      final revision = plan?.revision ?? link.standbyRevision;
      standbyReport = {
        'available': alternate != null && (plan == null || revision != null),
        if (plan != null) 'stage': plan.stage,
        if (plan != null) 'episodeIdConfirmed': plan.ready,
        if (plan != null && plan.deferred) 'deferredFirst': true,
        if (revision != null && RegExp(r'^[a-f0-9]{64}$').hasMatch(revision))
          'revision': revision.substring(0, 12),
        'status': status,
      };
    }
    // A catalog sync can finish during the local retry countdown. Try a
    // newly installed revision once, without repeating a failed standby.
    final digest = plan?.revision ?? link.standbyRevision;
    if (_retryingEmpty && (alternate == null || digest == null || digest.length != 64 ||
        (standbyReport['revision'] == digest.substring(0, 12) &&
            standbyReport['status'] != 'ready'))) {
      return primary(cancelled, () {});
    }
    report(alternate == null ? 'unavailable' : plan != null && digest == null ? 'pendingSync' : 'ready');
    if (alternate == null) return primary(cancelled, () {});
    return firstHongguoMedia(primary: primary, standby: (stopped) async {
      report('requested');
      _showPhase(request, _PlaybackPhase.alternate);
      try {
        final media = await alternate(stopped);
        if (!stopped()) report(media is HongguoStandbyFile ? 'fileReady' : 'resolved');
        return media;
      } catch (error) {
        if (!stopped()) report(error is TimeoutException ? 'timeout' : 'unavailableForEpisode');
        rethrow;
      }
    }, prepareFile: (file, stopped) async {
      void stage(String name, String status) {
        if (stopped()) return;
        plan?.stage = name;
        report(status);
      }
      try {
        final media = await file.open(stopped, (downloading) {
          if (stopped()) return;
          stage(downloading ? 'download' : 'prepareVideo','preparing');
          _showPhase(request, downloading ? _PlaybackPhase.downloading : _PlaybackPhase.preparingMedia);
        }, (count) {
          if (!stopped() && request == ticket) _sourceBytes += count;
        });
        stage('resolved','resolved');
        return media;
      } on HongguoPlaybackFailure catch (e) {
        stage(e.code,'unavailableForEpisode');
        rethrow;
      } catch (_) {
        stage('filePreparation','unavailableForEpisode');
        rethrow;
      }
    }, onStandbyTimeout: () => report('timeout'),
      canStart: () => plan?.ready ?? true,
      cancelled: cancelled, release: HongguoPlayback.release,
      retryable: (e) {
        if (e is! HongguoPlaybackFailure) return false;
        final wait = hongguoLocalWait(e.code, e.diagnostics);
        if (wait != null && request == ticket && !cancelled()) {
          _localRetryDue = clockNow.add(wait);
          hongguoResolution = hongguoModelDiagnostic(e.diagnostics);
        }
        return recoverableHongguo(e.code, e.diagnostics);
      });

  }

  bool localHongguoCurrent(VideoPlayerController player) =>
      playerLinks[player] is HongguoEpisodeLink && hongguoFiles[player]?.uri.scheme == 'file';

  Future<void> releaseQueuedHongguo(VideoPlayerController player, int token) async {
    final files = queuedHongguoFiles[player];
    final media = files?.remove(token);
    if (files?.isEmpty == true) queuedHongguoFiles.remove(player);
    if (media != null) await HongguoPlayback.release(media);
  }

  Future<void> prepareNext() async {
    // Resolving a link stays cheap. Creating a second AVPlayer and item can
    // compete with the foreground video's decoder even when muted.
    if(nativeVideo.enabled||!canPrepareNext())return;
    final sourceIndex = index, target = index + 1;
    final existing=prepared,existingLink=existing==null?null:playerLinks[existing];
    if(preparing!=null)return;
    if(preparedIndex==target&&existing!=null&&existingLink!=null&&preparedEpoch==sourceEpoch&&
        preparedAt!=null&&linkFresh(existingLink,preparedAt!,ignoreAge:true)&&preparedHasData(existing))return;
    final id = ++prepareTicket;
    final previous = prepared;
    prepared=null;preparedIndex=-1;preparedAt=null;
    if (target >= widget.episodes.length) {
      prepared=null;preparedIndex=-1;preparedAt=null;if(previous!=null)unawaited(disposePlayer(previous));preparing=null;return;
    }
    final task = () async {
      VideoPlayerController? next;
      try {
        if(previous!=null&&!identical(previous,current))await disposePlayer(previous);
        if(id!=prepareTicket)return;
        final initialized=buildController(target,preparation:id);
        preparingPlayer=initialized;
        next = await initialized;
        if(claimedPreparation==id)return;
        if (!mounted || id != prepareTicket || index != sourceIndex || index + 1 != target) {
          unawaited(disposePlayer(next)); return;
        }
        final start = validSkipRange(next.value.duration)&&autoSkipIntro&&introSeconds>0?Duration(seconds:introSeconds):Duration.zero;
        if (start > Duration.zero && start < next.value.duration) await next.seekTo(start);
        if(claimedPreparation==id)return;
        await warmPrepared(next, id);
        if(claimedPreparation==id)return;
        if(!preparedHasData(next))throw const FormatException('下一集尚未缓冲就绪');
        if (!mounted || id != prepareTicket || index != sourceIndex || index + 1 != target) {
          unawaited(disposePlayer(next)); return;
        }
        prepared = next; preparedIndex = target; preparedAt = clockNow; preparedEpoch = sourceEpoch; prepareFailures = 0;
        if(mounted)setState(() {});
        next = null;
      } catch (_) {
        if(claimedPreparation==id)return;
        if (next != null && !identical(next, prepared)) unawaited(disposePlayer(next));
        if (mounted && id==prepareTicket&&mayPreload&&index == sourceIndex && prepareFailures++ < 3) {
          prepareRetry?.cancel(); prepareRetry = Timer(const Duration(seconds: 5), () { if (mounted && index == sourceIndex && preparing == null) {prefetchStartedFor=-1;maybeStartPrefetch();} });
        }
        // A failed prefetch must never interrupt the current video. The normal
        // transition will resolve the link again and show any error then.
      }
    }();
    preparing = task;
    await task;
    if (identical(preparing, task)) {preparing=null;preparingPlayer=null;}
  }

  Future<void> prefetchWindow(int fromIndex) async {
    if(fromIndex==index&&fromIndex+1<widget.episodes.length)await prepareNext();
  }

  Duration remainingMedia(VideoPlayerValue value){
    final tail=validSkipRange(value.duration)&&autoSkipOutro&&outroSeconds>0?Duration(seconds:outroSeconds):Duration.zero;
    return value.duration-value.position-tail;
  }

  bool validSkipRange(Duration duration){
    if(duration<=const Duration(seconds:1))return false;
    final intro=autoSkipIntro?introSeconds:0,tail=autoSkipOutro?outroSeconds:0;
    return Duration(seconds:intro+tail)<duration-const Duration(seconds:1);
  }

  bool preparedHasData(VideoPlayerController player){
    final v=player.value;
    return v.isInitialized&&!v.hasError&&v.duration>v.position&&(playerLinks[player]?.uri.scheme=='file'||
      bufferedAhead(v)>=Duration(milliseconds:(remainingMedia(v).inMilliseconds.clamp(0,1000).toInt())));
  }

  void protectCurrentPlayback(VideoPlayerValue value,{bool cancel=false}){
    if(advancing||!cancel&&(value.isCompleted||value.duration>Duration.zero&&value.position>=value.duration))return;
    if(!cancel&&current!=null&&localHongguoCurrent(current!)&&!value.isBuffering)return;
    if(!cancel&&!PlaybackPolicy.protectCurrent(bufferedAhead(value),effectiveSpeed,buffering:value.isBuffering,remaining:remainingMedia(value)))return;
    if (current case final player?) cancelNativeNext(player);
    if(prepared==null&&preparing==null)return;
    ++prepareTicket;prepareRetry?.cancel();prepared=null;preparedIndex=-1;preparedAt=null;preparing=null;preparingPlayer=null;
    prefetchStartedFor=-1;
    for(final player in playerLinks.keys.toList())if(!identical(player,current))unawaited(disposePlayer(player));
  }

  bool canPrepareNext(){
    final player=current;
    if(!skipSettingsLoaded||!mayPreload||advancing||widget.isLive||player==null||
      preloadBlockedUntil!=null&&clockNow.isBefore(preloadBlockedUntil!))return false;
    final v=player.value;
    return v.isInitialized&&v.isPlaying&&(localHongguoCurrent(player)
      ? !v.isBuffering && remainingMedia(v)>Duration.zero
      : PlaybackPolicy.mayPrepare(ahead:bufferedAhead(v),remaining:remainingMedia(v),
          buffering:v.isBuffering,bufferSeconds:preloadBufferSeconds));
  }
  void maybeStartPrefetch() {
    if (nativeVideo.enabled) {
      maybePrepareNativeNext();
      return;
    }
    if(prefetchStartedFor==index||!canPrepareNext())return;
    prefetchStartedFor=index;unawaited(prefetchWindow(index));
  }

  Duration get nativeNextStart => Duration(seconds: autoSkipIntro ? introSeconds.clamp(0,3600) : 0);
  Duration get nativeNextOutro => Duration(seconds: autoSkipOutro ? outroSeconds.clamp(0,3600) : 0);
  bool get canQueueNativeNext => nativeSnapshot['queueSupported'] == true &&
      directPlayback && !widget.isLive &&
      (nativeNextStart == Duration.zero || nativeSnapshot['queueStartSupported'] == true);

  Duration timeToNativeHandoff(VideoPlayerController player) =>
      Duration(milliseconds: (remainingMedia(player.value).inMilliseconds / effectiveSpeed).round());

  void maybePrepareNativeNext() {
    final player = current, next = nativeNext;
    if (player == null) return;
    final remaining = timeToNativeHandoff(player);
    if (next != null) {
      if (!canQueueNativeNext || !mayPreload || next.start != nativeNextStart || next.outro != nativeNextOutro ||
          !linkFresh(next.media, clockNow, ignoreAge: true, validFor: remaining)) {
        cancelNativeNext(player);
      }
      return;
    }
    final retryAt = nativeQueueRetryAt;
    if (!canQueueNativeNext || preparingNativeNext || index + 1 >= widget.episodes.length ||
        !isPlaybackActive(player.value) || !canPrepareNext() ||
        remaining <= Duration.zero ||
        !localHongguoCurrent(player) && remaining > const Duration(seconds: 45) ||
        // A timed-out channel may still own an item: bound retained local files.
        (queuedHongguoFiles[player]?.length ?? 0) >= 2 ||
        localHongguoCurrent(player) && nativeNextFailures >= 3 ||
        retryAt != null && clockNow.isBefore(retryAt)) return;
    final token = ++nativeQueueRevision;
    preparingNativeNext = true;
    nativeQueueRetryAt = clockNow.add(const Duration(seconds: 8));
    unawaited(prepareNativeNext(player, index + 1, token));
  }

  Future<void> prepareNativeNext(VideoPlayerController player, int target, int token) async {
    final start = nativeNextStart, outro = nativeNextOutro;
    bool cancelled() => !mounted || token != nativeQueueRevision || !identical(player, current) ||
        index + 1 != target || start != nativeNextStart || outro != nativeNextOutro ||
        !canQueueNativeNext || !canPrepareNext() || !isPlaybackActive(player.value);
    MediaLink? localMedia;
    var nativeOwnsFile = false;
    try {
      final link = await resolveLink(target);
      if (cancelled()) return;
      // Current Hongguo media is already local. Prepare the whole next episode,
      // including model fallback, download and remux, while it is playing.
      final media = link is HongguoEpisodeLink
          ? await prepareHongguoMedia(link, cancelled, background: true)
          : link;
      if (link is HongguoEpisodeLink && media.uri.scheme == 'file') localMedia = media;
      if (cancelled()) return;
      if (!const {'https', 'http', 'file'}.contains(media.uri.scheme) ||
          media.format == MediaStreamFormat.dash ||
          !linkFresh(media, clockNow, ignoreAge: true, validFor: timeToNativeHandoff(player))) return;
      if (localMedia != null) {
        (queuedHongguoFiles[player] ??= {})[token] = localMedia;
        nativeOwnsFile = true;
      }
      nativeNext = (token: token, index: target, link: link, media: media, start: start, outro: outro);
      final accepted = await nativeVideo.enqueueNext(player, token, media, start: start, outro: outro);
      if (nativeNext?.token != token || !mounted || !identical(player, current)) return;
      if (accepted == false) {
        if (localHongguoCurrent(player)) nativeNextFailures++;
        nativeNext = null;
        await releaseQueuedHongguo(player, token);
      } else if (accepted == null || cancelled()) {
        cancelNativeNext(player);
      }
    } catch (_) {
      if (token == nativeQueueRevision && !cancelled() && localHongguoCurrent(player)) nativeNextFailures++;
      if (nativeNext?.token == token) cancelNativeNext(player);
      // Prefetch failure never interrupts the current episode. Normal opening
      // still resolves and prepares an episode that could not be queued.
    } finally {
      if (localMedia != null && !nativeOwnsFile) await HongguoPlayback.release(localMedia);
      if (token == nativeQueueRevision) preparingNativeNext = false;
    }
  }

  void cancelNativeNext(VideoPlayerController player) {
    if (preparingNativeNext) {
      ++nativeQueueRevision;
      preparingNativeNext = false;
    }
    final next = nativeNext;
    if (next == null || nativeCancellingToken == next.token) return;
    nativeCancellingToken = next.token;
    unawaited(nativeVideo.cancelNext(player, next.token).then((removed) {
      if (nativeCancellingToken == next.token) nativeCancellingToken = null;
      // If the item has already become current, the transition event owns it.
      if (removed) {
        if (nativeNext?.token == next.token) nativeNext = null;
        unawaited(releaseQueuedHongguo(player, next.token));
      }
    }));
  }

  void resetNativeQueue() {
    ++nativeQueueRevision;
    nativeNext = null;
    nativeActiveMedia = null;
    nativeActiveToken = null;
    nativeCancellingToken = null;
    preparingNativeNext = false;
    nativeQueueRetryAt = null;
    nativeNextFailures = 0;
  }

  void applyNativeQueueEvent(NativeQueueEvent event) {
    final player = current;
    if (!mounted || player == null || !nativeVideo.ownsQueueEvent(player, event)) return;
    if (event.type == 'failed') {
      if (nativeActiveToken == event.token) {
        player.value = player.value.copyWith(errorDescription: '下一集视频加载失败');
      }
      return;
    }
    if (event.type == 'details') {
      if (nativeActiveToken != event.token) return;
      final value = player.value;
      final duration = event.duration > Duration.zero ? event.duration : value.duration;
      final size = event.size.isEmpty ? value.size : event.size;
      final rotation = event.rotation ?? value.rotationCorrection;
      if (duration != value.duration || size != value.size || rotation != value.rotationCorrection) {
        player.value = value.copyWith(duration: duration, size: size,
          rotationCorrection: rotation, isCompleted: false);
        attachDanmaku(player);
      }
      return;
    }
    if (event.type == 'dropped' && nativeActiveToken != event.token) {
      unawaited(releaseQueuedHongguo(player, event.token));
    }
    final next = nativeNext;
    if (next == null || event.token != next.token || next.index != index + 1) return;
    if (event.type == 'dropped') {
      if (!event.ended && localHongguoCurrent(player)) nativeNextFailures++;
      nativeNext = null;
      if (event.ended && !advancing && playbackActive && !sleeping) {
        unawaited(open(next.index));
      }
      return;
    }

    final previousValue = player.value;
    if (previousValue.duration > Duration.zero) {
      final position = event.previousPosition > Duration.zero ? event.previousPosition : lastGoodPosition;
      widget.onProgress?.call(index,
        position > previousValue.duration ? previousValue.duration : position,
        previousValue.duration);
    }
    final file = hongguoFiles.remove(player);
    final promotedFile = queuedHongguoFiles[player]?.remove(event.token);
    if (queuedHongguoFiles[player]?.isEmpty == true) queuedHongguoFiles.remove(player);
    if (promotedFile != null) hongguoFiles[player] = promotedFile;
    if (file != null) unawaited(HongguoPlayback.release(file));
    ++ticket;
    ++scrubRevision;
    reconnectTimer?.cancel();
    reconnectTimer = null;
    resetNativeQueue();
    nativeActiveToken = event.token;
    nativeActiveMedia = next.media;
    playerLinks[player] = next.link;
    playerDanmaku[player] = next.media.danmakuEpisode ?? next.link.danmakuEpisode;
    nativeAspectRatios[player] = null;
    portraitFrameChecks[player] = null;
    detectedPortraitRatios[player] = null;
    nativeNudged[player] = null;
    outputRefreshedAt[player] = null;
    setState(() {
      activateEpisode(next.index, event.position);
      waitingForFrame = false;
      lastHandoff = 'native-queue';
      lastHandoffMs = 0;
      pendingNativeFirstFrame = null;
      selectedQuality = null;
      qualities = [];
      advancing = false;
      loading = false;
      error = null;
      failedTarget = null;
      openFailureStage = null;
      openFailureCode = null;
      officialEpisode = null;
    });
    player.removeListener(update);
    player.value = previousValue.copyWith(
      duration: event.duration, position: event.position, size: event.size,
      caption: Caption.none, rotationCorrection: event.rotation ?? 0, buffered: event.buffered,
      isInitialized: true, isBuffering: event.buffering, isCompleted: false,
      errorDescription: null,
    );
    player.addListener(update);
    attachDanmaku(player);
    finishStartup();
    if (event.duration > Duration.zero) {
      record();
      lastSaved = DateTime.now();
    }
  }

  void attachDanmaku(VideoPlayerController player) {
    final episode = playerDanmaku[player];
    if (episode != null && danmaku.episode == null) danmakuPreference.sync();
    danmaku.attach(episode, player.value.duration);
    _configureDanmaku();
  }

  void maybeResolveNextAddress(){
    final player=current;
    if(!mayPreload||widget.isLive||player==null||advancing||index+1>=widget.episodes.length)return;
    final v=player.value;
    final remaining=remainingMedia(v);
    if(!v.isInitialized||!v.isPlaying||remaining<=Duration.zero)return;
    final soon=remaining.inMilliseconds/effectiveSpeed<=45000;
    if(!soon&&!canPrepareNext())return;
    final from=index,target=index+1,link=links[target];
    final renew=link!=null&&remaining.inMilliseconds/effectiveSpeed<=15000&&addressRenewedFor!=from&&
      !linkFresh(link,linkResolvedAt[target]??clockNow,ignoreAge:true,
        validFor:Duration(milliseconds:(remaining.inMilliseconds/effectiveSpeed).round()));
    if(addressStartedFor==from&&!renew)return;
    addressStartedFor=from;if(renew)addressRenewedFor=from;
    unawaited(resolveLink(target,force:renew).then((_) {if(mounted&&index==from)maybeStartPrefetch();}).catchError((Object _) {}));
  }

  void prepareFollowingAddress(){
    final player=current;
    if(!widget.earlyPreload||!mayPreload||advancing||widget.isLive||player==null||preparedIndex!=index+1||
       index+2>=widget.episodes.length||extraAddressFor==index)return;
    final value=player.value,remaining=remainingMedia(value);
    if(!value.isPlaying||value.isBuffering||value.duration>const Duration(seconds:90)||
       remaining<=Duration.zero||bufferedAhead(value).inMilliseconds<remaining.inMilliseconds-150)return;
    extraAddressFor=index;
    unawaited(resolveLink(index+2).then<void>((_) {},onError:(Object _) {}));
  }

  Future<void> refreshBeforeTransition() async {
    final from=index,target=index+1,previous=links[index+1];
    if(!mayPreload||refreshedFor==from||preparedIndex!=target||target>=widget.episodes.length)return;
    final ready=prepared,readyLink=ready==null?null:playerLinks[ready];
    if(ready!=null&&readyLink!=null&&preparedAt!=null&&preparedEpoch==sourceEpoch&&preparedHasData(ready)&&
        linkFresh(readyLink,preparedAt!,ignoreAge:true,validFor:Duration(milliseconds:
          ((current==null?0:remainingMedia(current!.value).inMilliseconds)/effectiveSpeed).round())))return;
    refreshedFor=from;
    try{
      final fresh=await resolveLink(target,force:true);
      if(mounted&&foreground&&index==from&&preparing==null){
        if(fresh.uri!=previous?.uri||fresh.headers.toString()!=previous?.headers.toString())await prepareNext();
        else if(preparedIndex==target)preparedAt=clockNow;
      }
    }catch(_){/* Keep the healthy prepared player if refreshing a signed URL fails. */}
  }

  late final skipSettingsPrefix = PrivacySpace.instance.storageKey(
    'qread.sequence.skip.v1.${widget.settingsKey ?? widget.title}');

  Future<void> loadSkipSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      preloadBufferSeconds = (prefs.getInt(preloadSettingKey) ?? PlaybackPolicy.defaultPreloadSeconds)
          .clamp(1, PlaybackPolicy.maxPreloadSeconds);
      introSeconds = prefs.getInt('$skipSettingsPrefix.intro') ?? 0;
      outroSeconds = prefs.getInt('$skipSettingsPrefix.outro') ?? 0;
      autoSkipIntro = prefs.getBool('$skipSettingsPrefix.autoIntro') ?? true;
      autoSkipOutro = prefs.getBool('$skipSettingsPrefix.autoOutro') ?? true;
      skipSettingsLoaded = true;
      final saved=prefs.getDouble('$skipSettingsPrefix.speed');
      if(speedRevision==0&&saved!=null&&[.5,1.0,1.5,2.0,3.0,4.0].contains(saved))speed=saved;
    });
    final player = current;
    if (player != null) {applyIntroIfNeeded(player, player.value);try{await player.setPlaybackSpeed(effectiveSpeed);}catch(_){}}
  }

  Future<void> setSpeed(double value){
    if(widget.isLive||![.5,1.0,1.5,2.0,3.0,4.0].contains(value))return Future<void>.value();
    _endSpeedHold();
    final previous=speed;
    final revision=++speedRevision;
    setState(()=>speed=value);armControls();
    speedChanges=speedChanges.then((_) async {
      if(!mounted||revision!=speedRevision)return;
      final active=current;
      if(active!=null)await active.setPlaybackSpeed(speed);
      final next=prepared;if(next!=null)await next.setPlaybackSpeed(speed);
      if(current!=null&&!identical(current,active))await current!.setPlaybackSpeed(speed);
      if(!mounted||revision!=speedRevision)return;
      final prefs=await SharedPreferences.getInstance();
      if(mounted&&revision==speedRevision)await prefs.setDouble('$skipSettingsPrefix.speed',speed);
    }).catchError((Object error){
      if(!mounted||revision!=speedRevision)return;
      setState(()=>speed=previous);
      final active=current;if(active!=null)unawaited(active.setPlaybackSpeed(previous).catchError((Object _) {}));
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('当前设备未能应用所选倍速，请重试')));
    });
    return speedChanges;
  }

  void _beginSpeedHold() {
    final player = current;
    if (player == null || widget.isLive || !foreground || externalPlayback ||
        loading || advancing || recovering || scrubbingVideo || routePopped || error != null ||
        !player.value.isPlaying || player.value.hasError) return;
    controlsTimer?.cancel();
    setState(() => _heldSpeedPlayer = player);
    _applyTemporarySpeed(player);
  }

  void _endSpeedHold({bool rearm = true}) {
    final player = _heldSpeedPlayer;
    if (player == null) return;
    setState(() => _heldSpeedPlayer = null);
    _applyTemporarySpeed(player);
    if (rearm && controlsVisible && foreground && !routePopped) armControls();
  }

  void _applyTemporarySpeed(VideoPlayerController player) {
    speedChanges = speedChanges.then((_) async {
      if (!mounted || !playerLinks.containsKey(player)) return;
      final boosted = identical(_heldSpeedPlayer, player);
      final target = boosted ? heldVideoSpeed : speed;
      if (player.value.playbackSpeed == target) return;
      try {
        await player.setPlaybackSpeed(target);
      } catch (_) {
        if (!mounted || !playerLinks.containsKey(player)) return;
        if (boosted && identical(_heldSpeedPlayer, player)) {
          setState(() => _heldSpeedPlayer = null);
          if (controlsVisible && foreground && !routePopped) armControls();
        }
        try {
          await player.setPlaybackSpeed(identical(_heldSpeedPlayer, player) ? heldVideoSpeed : speed);
        } catch (_) {}
      }
    });
  }

  void applyIntroIfNeeded(VideoPlayerController player, VideoPlayerValue value) {
    if (widget.isLive || !skipSettingsLoaded || introAppliedIndex == index || !value.isInitialized) return;
    introAppliedIndex = index;
    if (!autoSkipIntro || introSeconds <= 0 || !validSkipRange(value.duration)) return;
    final target = Duration(seconds: introSeconds);
    if (target >= value.duration) return;
    if (value.position + const Duration(milliseconds: 500) < target) {
      unawaited(player.seekTo(target).catchError((Object _) {}));
    }
  }

  bool skipOutroIfNeeded(VideoPlayerController player, VideoPlayerValue value) {
    if (widget.isLive || !autoSkipOutro || outroSeconds <= 0 || !validSkipRange(value.duration) || !value.isPlaying ||
        value.duration <= Duration(seconds: outroSeconds) || ended || advancing) return false;
    final cutoff = value.duration - Duration(seconds: outroSeconds);
    if (value.position < cutoff) return false;
    ended = true; record();
    if (index + 1 < widget.episodes.length) {
      unawaited(open(index + 1));
    } else {
      unawaited(player.seekTo(value.duration));
      unawaited(player.pause());
    }
    return true;
  }

  Future<void> skipIntroNow() async {
    final player = current;
    if (player == null || !player.value.isInitialized || introSeconds <= 0) return;
    introAppliedIndex = index;
    final target = Duration(seconds: introSeconds);
    if (target < player.value.duration) await player.seekTo(target);
    armControls();
  }

  Future<void> skipOutroNow() async {
    if (index + 1 < widget.episodes.length) {
      await open(index + 1);
    } else if (current != null) {
      await current!.seekTo(current!.value.duration);
      await current!.pause();
    }
    if (mounted && controlsVisible) armControls();
  }

  Future<void> showSkipSettings() async {
    controlsTimer?.cancel();
    final intro = TextEditingController(text: '$introSeconds');
    final outro = TextEditingController(text: '$outroSeconds');
    final preload = TextEditingController(text: '$preloadBufferSeconds');
    var skipIntro = autoSkipIntro, skipOutro = autoSkipOutro;
    final result = await showDialog<Map<String, Object>>(context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (dialogContext, refresh) => AlertDialog(
        title: const Text('播放设置'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: preload, keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '下一集预载门槛（秒）',
              helperText: '当前集缓冲达到此值时开始预载，默认 2 秒')),
          const SizedBox(height: 12),
          TextField(controller: intro, keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '片头跳过秒数', helperText: '例如 90 秒；0 表示不跳过')),
          const SizedBox(height: 12),
          SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('自动跳过片头'),
            value: skipIntro, onChanged: (v) => refresh(() => skipIntro = v)),
          TextField(controller: outro, keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '片尾跳过秒数', helperText: '例如 60 秒；0 表示不跳过')),
          const SizedBox(height: 8),
          SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('自动跳过片尾并播放下一集'),
            value: skipOutro, onChanged: (v) => refresh(() => skipOutro = v)),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () {
            final a = int.tryParse(intro.text.trim()), b = int.tryParse(outro.text.trim());
            final threshold = int.tryParse(preload.text.trim());
            if (threshold == null || threshold < 1 || threshold > PlaybackPolicy.maxPreloadSeconds) {
              ScaffoldMessenger.of(dialogContext).showSnackBar(
                const SnackBar(content: Text('预载门槛请输入 1～120 秒')));
              return;
            }
            if (a == null || b == null || a < 0 || b < 0 || a > 3600 || b > 3600) {
              ScaffoldMessenger.of(dialogContext).showSnackBar(
                const SnackBar(content: Text('请输入 0～3600 之间的整数秒数')));
              return;
            }
            Navigator.pop(dialogContext, {'intro': a, 'outro': b, 'autoIntro': skipIntro, 'autoOutro': skipOutro, 'preload': threshold});
          }, child: const Text('保存')),
        ],
      )));
    intro.dispose(); outro.dispose(); preload.dispose();
    if (result != null) {
      introSeconds = result['intro'] as int; outroSeconds = result['outro'] as int;
      autoSkipIntro = result['autoIntro'] as bool; autoSkipOutro = result['autoOutro'] as bool;
      preloadBufferSeconds = result['preload'] as int;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(preloadSettingKey, preloadBufferSeconds);
      await prefs.setInt('$skipSettingsPrefix.intro', introSeconds);
      await prefs.setInt('$skipSettingsPrefix.outro', outroSeconds);
      await prefs.setBool('$skipSettingsPrefix.autoIntro', autoSkipIntro);
      await prefs.setBool('$skipSettingsPrefix.autoOutro', autoSkipOutro);
      if (mounted) {
        setState(() {});
        introAppliedIndex = -1;
        final player = current;
        if (player != null) applyIntroIfNeeded(player, player.value);
        maybeStartPrefetch();
      }
    }
    if (mounted && controlsVisible) armControls();
  }

  void record() {
    if (routePopped) return;
    final player = current;
    if (player != null && player.value.isInitialized && !player.value.hasError) {
      widget.onProgress?.call(index, player.value.position, player.value.duration);
    }
  }

  void activateEpisode(int target, Duration position) {
    if (target != index) {
      _endSpeedHold();
      reconnectAttempts = 0;
    }
    index = target;
    ended = false;
    prefetchStartedFor = -1;
    refreshedFor = -1;
    extraAddressFor = -1;
    addressStartedFor = -1;
    addressRenewedFor = -1;
    introAppliedIndex = -1;
    prepareFailures = 0;
    prepareRetry?.cancel();
    links.removeWhere((key, _) => key < target - 1 || key > target + 5);
    linkResolvedAt.removeWhere((key, _) => key < target - 1 || key > target + 5);
    resolvedEpochs.removeWhere((key, _) => key < target - 1 || key > target + 5);
    lastGoodPosition = position;
    progressHealth.reset();
    frameHealth.reset();
    nativeSnapshot = const {'available': false};
    lastNativeProbe = null;
    scrubbingVideo = false;
  }

  Future<void> open(int target, {Duration resume = Duration.zero, MediaLink? sourceOverride, bool autoplay = true, VideoQuality? choice, bool emptyRetry = false}) async {
    if (!playbackActive || sleeping || target < 0 || target >= widget.episodes.length || advancing) return;
    _cancelEmptyRetry();
    _retryingEmpty = emptyRetry;
    _localRetryDue = null;
    if (!emptyRetry) standbyReport = const {};
    _endSpeedHold();
    final next = nativeNext, existing = current;
    if (next != null && existing != null && next.index == target &&
        next.start == nativeNextStart && next.outro == nativeNextOutro &&
        sourceOverride == null && resume == Duration.zero && autoplay && wantsPlayback &&
        !externalPlayback && !scrubbingVideo &&
        linkFresh(next.media, clockNow, ignoreAge: true)) {
      final serial = ticket;
      advancing = true;
      final transition = await nativeVideo.advanceNext(existing, next.token);
      if (!mounted || serial != ticket || !identical(existing, current)) return;
      advancing = false;
      if (transition != null) {
        applyNativeQueueEvent(transition);
        if (index == target) return;
      }
    }
    reconnectTimer?.cancel(); reconnectTimer = null;
    advancing = true;
    wantsPlayback = autoplay;
    final id = ++ticket;
    var old = current;
    final oldIndex = index;
    final wasPlaying = old?.value.isPlaying == true;
    final fastFirst = startupPending && old == null && autoplay;
    if (fastFirst) {
      startupPlayRequestMs = null;
      startupProgressMs = null;
      startupResolveMs = null;
      startupInitializeMs = null;
      startupClock..reset()..start();
    }
    if (old != null && startupPending) finishStartup();
    VideoPlayerController? candidate;
    var swapped = false, adoptedPrepared=false;
    final started=Stopwatch()..start();
    var handoff='direct';
    record();
    setState(() {
      _bufferingSince = null;
      loading = true; error = null; failedTarget = null; openFailureStage = null; openFailureCode = null; officialEpisode = null;
      phase = sourceOverride == null ? _PlaybackPhase.resolving : _PlaybackPhase.initializing;
      phaseStarted = clockNow;
      _sourceBytes = 0;
      _transferSample = _receivedBytes;
      _transferSampleAt = phaseStarted;
      _transferRate = 0;
      waitingForFrame = false;
      nativeSnapshot = const {'available': false};
      hongguoResolution = const {};
    });
    _configureDanmaku();
    try {
      if (nativeVideo.enabled) resetNativeQueue();
      if (nativeVideo.enabled && old != null) {
        final retiring = old;
        old = null;
        retiring.removeListener(update);
        setState(() => current = null);
        await disposePlayer(retiring).timeout(const Duration(seconds: 6));
        if (!mounted || id != ticket) return;
      }
      if(!widget.earlyPreload&&target==index+1&&preparing!=null&&preparedIndex!=target){
        await whileForeground(preparing!.timeout(const Duration(seconds:8),onTimeout:(){}));
      }
      final preparedLink=prepared==null?null:playerLinks[prepared];
      final preparedIsFresh = preparedEpoch==sourceEpoch && preparedLink!=null && preparedAt!=null &&
        linkFresh(preparedLink,preparedAt!,ignoreAge:true) && preparedHasData(prepared!);
      if (sourceOverride == null && preparedIndex == target && prepared != null && preparedIsFresh) {
        adoptedPrepared=true;handoff='warm';candidate = prepared!; prepared = null; preparedIndex = -1; preparedAt = null;
      } else {
        final pending=widget.earlyPreload&&sourceOverride==null&&target==index+1?preparingPlayer:null;
        if(pending!=null&&preparing!=null){
          claimedPreparation=prepareTicket;
          try {
            final next=await whileForeground(pending);
            final link=playerLinks[next];
            if(link!=null&&linkFresh(link,clockNow,ignoreAge:true)&&!next.value.hasError){
              candidate=next;handoff='promoted';
            }else if(link!=null){unawaited(disposePlayer(next));}
          } on _PlaybackCancelled {rethrow;}
          catch (_) { /* Use the normal foreground path if preparation failed. */ }
        }
        if(preparing!=null){
          ++prepareTicket;preparing=null;preparingPlayer=null;
          for(final player in playerLinks.keys.toList()){
            if(!identical(player,current)&&!identical(player,prepared)&&!identical(player,candidate))unawaited(disposePlayer(player));
          }
        }
        if (prepared != null) { unawaited(disposePlayer(prepared!)); prepared = null; preparedIndex = -1; preparedAt = null; }
        candidate ??= await buildForegroundWithFallback(target, id, sourceOverride: sourceOverride);
      }
      if (!mounted || id != ticket) { unawaited(disposePlayer(candidate)); return; }
      ++prepareTicket;preparing=null;preparingPlayer=null;
      if (prepared != null) { unawaited(disposePlayer(prepared!)); prepared = null; preparedIndex = -1; preparedAt = null; }
      if (!fastFirst || adoptedPrepared) await nativeVideo.configure(candidate,next:false);
      if (!fastFirst || speed != 1) await candidate.setPlaybackSpeed(speed);
      if (resume > Duration.zero && resume < candidate.value.duration) {
        _showPhase(id, _PlaybackPhase.resuming);
        await candidate.seekTo(resume);
      }
      if (!mounted || id != ticket) { unawaited(disposePlayer(candidate)); return; }
      if (old != null) { await old.pause(); old.removeListener(update); }
      if (!mounted || id != ticket) { unawaited(disposePlayer(candidate)); return; }
      current = candidate; swapped = true;
      activateEpisode(target, resume);
      final coldNativeStart = old == null && autoplay && useNativeSurface &&
          nativeVideo.enabled && !Platform.isAndroid && !widget.isLive;
      pendingNativeFirstFrame = coldNativeStart ? candidate.value.position : null;
      selectedQuality = choice; if (sourceOverride == null) qualities = [];
      if (fastFirst) startupPosition = candidate.value.position;
      candidate.addListener(update);
      setState(() {
        loading = false;
        error = null;
        waitingForFrame = autoplay;
        initialFramePosition = candidate!.value.position;
        phaseStarted = clockNow;
      });
      if (coldNativeStart) {
        // Schedule the platform view before starting the cold AVPlayer.
        await whileForeground(WidgetsBinding.instance.endOfFrame);
        if (!mounted || id != ticket || sleeping) throw const _PlaybackCancelled();
      }
      applyIntroIfNeeded(candidate, candidate.value);
      if (autoplay) {
        if (fastFirst) startupPlayRequestMs = startupClock.elapsedMilliseconds;
        await candidate.play();
        if (!fastFirst || speed != 1) await candidate.setPlaybackSpeed(speed);
        if (adoptedPrepared) {
          await nativeVideo.startPrepared(candidate,speed);
        } else if (fastFirst && mounted && id == ticket) {
          // AVPlayer accepts this only once at least one second is buffered.
          unawaited(nativeVideo.startPrepared(candidate,speed));
          if (startupPending) startupTimer = Timer(const Duration(seconds: 3), finishStartup);
        }
      }
      if (old != null && !identical(old, candidate)) unawaited(disposePlayer(old));
      if(target!=oldIndex){lastHandoff=handoff;lastHandoffMs=started.elapsedMilliseconds;}
      // Quality selection is intentionally not exposed in the player menu.
    } catch (e) {
      if (swapped && candidate != null) {
        candidate.removeListener(update);
        if (mounted && id == ticket) {
          current = old; index = oldIndex;
          old?.addListener(update);
          if (wasPlaying && old != null) unawaited(old.play().catchError((Object _) {}));
        } else if (old != null) { unawaited(disposePlayer(old)); }
        unawaited(disposePlayer(candidate));
      } else if (candidate != null) {
        unawaited(disposePlayer(candidate));
      }
      if (mounted && id == ticket) setState(() {
        loading = false; waitingForFrame = false; pendingNativeFirstFrame = null;
        if (e is! _PlaybackCancelled) {
          final cause = e is _PlaybackOpenFailure ? e.cause : e;
          officialEpisode = cause is OfficialVideoEpisode ? cause.url : null;
          error = officialEpisode == null ? '播放失败：$e' : '$cause';
          failedTarget = target; failedResume = resume;
          openFailureStage = e is _PlaybackOpenFailure ? e.stage : 'start';
          openFailureCode = switch (cause) {
            HongguoPlaybackFailure(:final code) => code,
            OfficialVideoEpisode() => 'official-player',
            _ when widget.onSoraniLogin!=null && '$cause'.contains('登录') => 'sorani-login',
            _ when '$cause'.contains('泰圈') && ('$cause'.contains('域名') || '$cause'.contains('跳转')) => 'taiquan-host',
            _ => _playbackFailureCode(e),
          };
          if (cause is HongguoPlaybackFailure && cause.diagnostics.isNotEmpty) {
            hongguoResolution = hongguoModelDiagnostic(cause.diagnostics);
          }
          failureJournal.record(stage: openFailureStage!, code: openFailureCode!,
            episode: target + 1, resumeMs: resume.inMilliseconds, at: clockNow,
            model: hongguoResolution);
          if (cause is HongguoPlaybackFailure) {
            refreshOnNextResolve.add(target);
            final wait = hongguoLocalWait(cause.code, cause.diagnostics);
            if (wait != null) {
              final attempted = const {'requested','timeout','unavailableForEpisode'}
                  .contains(standbyReport['status']);
              error = attempted ? '内置线路返回空内容，备用源暂未提供可用视频。'
                  : '红果内置线路暂未返回视频。';
              final terminal = switch (standbyReport['stage']) {
                'standby-authorization' || 'standby-format' || 'unsupportedFormat' ||
                'hongguo-media-http-401' || 'hongguo-media-http-402' ||
                'hongguo-media-http-403' || 'hongguo-media-http-451' =>
                    '备用线路无法在本机播放本集，可打开红果官网观看。',
                'hongguo-media-http-429' => '播放请求暂受限，请稍后重试。',
                'hongguo-media-size' => '本集可用视频超过单文件处理上限（96 MiB），可打开红果官网观看。',
                'hongguo-remux' => '本集视频未能完成本机处理，可打开红果官网观看。',
                _ => null,
              };
              if (terminal != null) {
                error = terminal;
              } else if (!emptyRetry && foreground && !sleeping && autoplay && wantsPlayback &&
                  !widget.isLive && widget.refresh != null) {
                _queueEmptyRetry(id, target, resume, wait);
              } else if (emptyRetry) {
                error = standbyReport['available'] == false && standbyReport['stage'] != null
                    ? '内置线路未返回视频，备用源尚未就绪。可打开红果官网观看本集。'
                    : '自动重试后仍未获取视频，可打开红果官网观看本集。';
              }
            }
          }
        }
      });
    } finally {
      if (id == ticket) {
        advancing = false;
        if (mounted && !loading && error == null && current != null) {
          attachDanmaku(current!);
          if (swapped) maybeStartPrefetch();
        }
      }
      if(mounted&&current?.value.hasError==true&&!loading&&error==null)update();
    }
  }

  Future<void> prepareAirPlay() async {
    preferDirect = true;
    final player=current;if(player==null||advancing)return;
    cancelNativeNext(player);
    ++prepareTicket;prepareRetry?.cancel();
    final cached=prepared;prepared=null;preparedIndex=-1;
    if(cached!=null)unawaited(disposePlayer(cached));
    final link=links[index];
    if(link!=null)await open(index,resume:player.value.position,sourceOverride:link,autoplay:player.value.isPlaying);
  }

  Future<void> readQualities(int target, int id) async {
    final link = links[target]; if (link == null) return;
    final values = await (widget.qualityLoader?.call(link) ?? loadVideoQualities(link));
    if (mounted && index == target && ticket == id) setState(() => qualities = values);
  }
  Future<void> chooseQuality(VideoQuality quality) async {
    final original = links[index], player = current;
    if (original == null || player == null || advancing) return;
    controlsTimer?.cancel();
    final uri = quality.uri ?? original.uri;
    final headers = Map<String, String>.of(original.headers);
    if (uri.scheme != 'file' && original.uri.scheme != 'file' && uri.origin != original.uri.origin) headers.removeWhere((key, _) =>
      ['cookie', 'authorization', 'proxy-authorization'].contains(key.toLowerCase()));
    await open(index, resume: player.value.position, sourceOverride: MediaLink(uri, headers,
        format: original.format, expiresAt: original.expiresAt, primeNativeFirstFrame: original.primeNativeFirstFrame,
        danmakuEpisode: playerDanmaku[player]),
      autoplay: player.value.isPlaying, choice: quality.uri == null ? null : quality);
    if (mounted && controlsVisible) armControls();
  }

  Map<String,Object?> playbackSnapshot(){
    final value=current?.value,link=current==null?links[index]:playerLinks[current];
    final path=link?.uri.path.toLowerCase()??'';
    final revision=widget.sourceRevision;
    final errorText=value?.errorDescription ?? '';
    final certificateError=openFailureCode=='tls-certificate' ||
      RegExp(r'certificate|证书|CERT_',caseSensitive:false).hasMatch(errorText);
    return {'mode':compatibilityMode?'compatibility':preferDirect?'airplay-direct':widget.enableDeviceCache&&!widget.isLive?'device-cache':'direct',
      if(widget.sourceSpace!=null)'sourceSpace':widget.sourceSpace,
      if(widget.sourceId!=null&&widget.sourceId!.isNotEmpty)'sourceId':widget.sourceId,
      if(widget.sourceFingerprint!=null&&RegExp(r'^[a-f0-9]{64}$').hasMatch(widget.sourceFingerprint!))
        'sourceFingerprint':widget.sourceFingerprint!.substring(0,12),
      'tlsCertificateError':certificateError,
      'mediaEndpoint': lastPlaybackEndpointEpisode == (failedTarget ?? index)
        ? lastPlaybackEndpoint : 'unresolved',
      if(widget.fastStartup)'firstPlayRequestMs':startupPlayRequestMs,
      if(widget.fastStartup)'firstProgressMs':startupProgressMs,
      if(widget.fastStartup)'firstResolveMs':startupResolveMs,
      if(widget.fastStartup)'firstInitializeMs':startupInitializeMs,
      if(revision!=null&&RegExp(r'^[a-f0-9]{64}$').hasMatch(revision))'sourceRevision':revision.substring(0,12),
      if(openFailureStage!=null)'openFailure':{'stage':openFailureStage,'code':openFailureCode,
        if(failedTarget case final target?)'episode':target+1},
      if (failureJournal.last != null) 'lastOpenFailure': failureJournal.last,
      'recentOpenFailures': failureJournal.events,
      if (hongguoResolution.isNotEmpty) 'hongguoModel': hongguoResolution,
      if (standbyReport.isNotEmpty) 'hongguoStandby': standbyReport,
      if (_emptySeconds > 0 || _retryingEmpty) 'emptyResponseRetry': {
        'remainingSeconds': _emptySeconds, 'attempted': _retryingEmpty,
        if (_emptySeconds > 0 && failedTarget != null) 'targetEpisode': failedTarget! + 1,
      },
      'handoff':lastHandoff,'handoffRequestMs':lastHandoffMs,'preloadAllowed':mayPreload,'preloadThresholdSeconds':preloadBufferSeconds,'preloadPrepared':prepared!=null||nativeNext!=null,'preloadInFlight':preparing!=null||preparingNativeNext,
      'nextPreparationFailures':nativeNextFailures,
      'nextPreparedLocal':nativeNext?.media.uri.scheme=='file',
      'nextRequestedStartMs':nativeNext?.start.inMilliseconds,
      'nextPreparationMode':current!=null&&localHongguoCurrent(current!)?'hongguo-full-episode':'stream',
      'lastStallKind':lastStallKind,'native':nativeSnapshot,
      'episode':index+1,'initialized':value?.isInitialized??false,'playingFlag':value?.isPlaying??false,
      'buffering':value?.isBuffering??false,'positionMs':value?.position.inMilliseconds??0,
      'durationMs':value?.duration.inMilliseconds??0,'bufferAheadMs':value==null?0:bufferedAhead(value).inMilliseconds,
      'speed':effectiveSpeed,'foreground':foreground,'requestedPlayback':wantsPlayback,'loading':loading,
      'format':switch(link?.format){MediaStreamFormat.hls=>'HLS',MediaStreamFormat.mp4=>'MP4',MediaStreamFormat.dash=>'DASH',
        _=>path.endsWith('.m3u8')?'HLS':path.endsWith('.mp4')?'MP4':'unknown'},
      'playerError':value?.hasError??false,'networkError':value?.hasError==true&&networkFailure(value?.errorDescription),
      'automaticAttempts':reconnectAttempts};
  }
  Future<void> showPlaybackDiagnostic() async {
    controlsTimer?.cancel();
    final player = current;
    if (player != null) {
      final snapshot = await nativeVideo.snapshot(player);
      if (identical(player, current)) nativeSnapshot = snapshot;
    }
    final build=await AppUpdatePlatform.currentBuild();if(!mounted)return;
    final report=const JsonEncoder.withIndent('  ').convert({'appVersion':build.version,'build':build.build,
      'platform':Platform.operatingSystem,'osVersion':Platform.operatingSystemVersion,'playback':playbackSnapshot(),'lastRecovery':lastRecovery,
      'beforeRecovery':beforeRecovery,'deviceCacheHistory':mediaCache.diagnostics,
      'nativeDirectRequestsObservable':false,'nativeAccessLogAvailable':nativeSnapshot['available']==true && !Platform.isAndroid,'nativeDecodedFrameCountAvailable':false,
      'nativeVideoOutputCopiesObservable':nativeSnapshot['videoSurface']=='texture'});
    await showDialog<void>(context:context,builder:(ctx)=>AlertDialog(title:const Text('播放诊断'),
      content:SingleChildScrollView(child:SelectableText(report,style:const TextStyle(fontSize:12))),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('关闭')),
        FilledButton(onPressed:()async{await Clipboard.setData(ClipboardData(text:report));if(ctx.mounted)Navigator.pop(ctx);},child:const Text('复制诊断'))]));
    if(mounted&&controlsVisible)armControls();
  }
  Future<void> recoverPlayback({bool manualCompatibility=false,bool freshAddress=false}) async {
    if(!mounted||advancing||!foreground||recovering)return;
    final target=manualCompatibility?(failedTarget??index):index;
    final position=manualCompatibility&&failedTarget!=null?failedResume:lastGoodPosition;
    final autoplay=wantsPlayback||manualCompatibility;
    final request=++recoveryTicket,openedAt=ticket,startIndex=index;
    final active=target==index&&current!=null?playerLinks[current]:links[target];
    final bypass=!freshAddress&&(manualCompatibility||(!widget.isLive&&widget.enableDeviceCache&&!directPlayback&&active?.uri.scheme!='file'));
    recovering=true;beforeRecovery=playbackSnapshot();lastRecovery=bypass?'same-address-without-cache-or-preload':'fresh-address';
    if(mounted)setState(() {
      loading = true;
      error = null;
      phase = _PlaybackPhase.reconnecting;
      phaseStarted = clockNow;
    });
    if (current case final player?) cancelNativeNext(player);
    mediaCache.invalidate();++prepareTicket;prepareRetry?.cancel();
    prefetchStartedFor=-1;preloadBlockedUntil=clockNow.add(const Duration(seconds:15));
    try{
      if(bypass){
        compatibilityMode=true;record();
        final players=playerLinks.keys.toList();
        for(final player in players)player.removeListener(update);
        setState((){current=null;prepared=null;preparedIndex=-1;preparedAt=null;preparing=null;preparingPlayer=null;});
        // Retire the old decoder and pending/preloaded players before opening
        // the same media with the original URL and headers.
        await Future.wait(players.map((p)=>disposePlayer(p).catchError((Object _){})))
          .timeout(const Duration(seconds:3),onTimeout:()=>[]);
      }else{
        final next=prepared;prepared=null;preparedIndex=-1;preparedAt=null;
        if(next!=null)unawaited(disposePlayer(next));
      }
      final fresh=bypass&&active!=null?active:await resolveLink(target,force:true);
      if(mounted&&request==recoveryTicket&&openedAt==ticket&&index==startIndex&&!advancing&&foreground){
        await open(target,resume:position,sourceOverride:fresh,autoplay:autoplay&&wantsPlayback);
        if(mounted&&bypass&&error==null)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('已切换兼容播放，请观察画面和声音是否恢复')));
      }
    }catch(e){if(mounted&&request==recoveryTicket&&openedAt==ticket&&index==startIndex)setState((){loading=false;failedTarget=target;failedResume=position;error='恢复本集失败，请重试或复制播放诊断';});}
    finally{if(request==recoveryTicket){recovering=false;if(mounted&&current?.value.hasError==true&&!loading&&error==null)update();}}
  }
  void scheduleRecovery({bool freshAddress=false}){
    if(advancing||recovering||reconnectTimer!=null||!foreground||!wantsPlayback||scrubbingVideo)return;
    if(reconnectAttempts>=2){setState((){loading=false;failedTarget=index;failedResume=lastGoodPosition;error='播放持续停滞，请重试或切换线路';});return;}
    reconnectAttempts++;
    setState(() {
      loading = true;
      phase = _PlaybackPhase.reconnecting;
      phaseStarted = clockNow;
    });
    late final Timer pending;
    pending=Timer(Duration(milliseconds:500*reconnectAttempts),() async {
      try{await recoverPlayback(freshAddress:freshAddress);}finally{if(identical(reconnectTimer,pending))reconnectTimer=null;}
    });
    reconnectTimer=pending;
  }
  bool isPlaybackActive(VideoPlayerValue value) =>
      playbackActive && !scrubbingVideo && wantsPlayback && !advancing && !loading &&
      !recovering && error == null && value.isInitialized && !value.hasError && !value.isCompleted;

  void checkProgress() {
    if (!mounted) return;
    if (_waitingForPlayback && error == null) {
      _sampleTransfer();
      setState(() {});
    }
    final player = initializingPlayer ?? current;
    if (player == null) return;
    if (!identical(current, player)) {
      if (nativeVideo.enabled && !nativeProbeBusy) unawaited(probeNative(player));
      return;
    }
    final value = player.value;
    final active = isPlaybackActive(value);
    if (active) protectCurrentPlayback(value);
    if (progressHealth.observe(clockNow, value.position, active: active,
        buffering: value.isBuffering, bufferAhead: bufferedAhead(value))) {
      lastStallKind = value.isBuffering && bufferedAhead(value) < const Duration(seconds: 1)
          ? 'buffer-starvation' : 'buffered-clock-stall';
      scheduleRecovery(freshAddress: directPlayback);
    }
    if (nativeVideo.enabled && !nativeProbeBusy &&
        (lastNativeProbe == null || clockNow.difference(lastNativeProbe!) >= const Duration(seconds: 2))) {
      unawaited(probeNative(player));
    }
    if (active) {
      checkPortraitFrame(player, value);
      maybeStartPrefetch();
      prepareFollowingAddress();
      if (progressHealth.healthyFor(clockNow) >= const Duration(seconds: 15)) reconnectAttempts = 0;
    }
  }

  void checkPortraitFrame(VideoPlayerController player, VideoPlayerValue value) {
    // Android's MediaMetadataRetriever uses a separate decoder and request.
    // Reserve it for manual scrub previews while ExoPlayer is running.
    if (!widget.shortDrama || !nativeVideo.enabled || Platform.isAndroid ||
        externalPlayback || !value.isPlaying || value.isBuffering ||
        (nativeAspectRatios[player] == null && value.size.isEmpty) ||
        videoAspectRatio(player, value) < 1.5 || portraitRatio(player) != null ||
        value.position < const Duration(seconds: 2) ||
        bufferedAhead(value) < const Duration(seconds: 3)) return;
    final check = portraitFrameChecks[player] ??= _PortraitFrameCheck();
    final previous = check.lastPosition;
    if (check.pending || check.attempts >= 3 ||
        previous != null && (value.position - previous).abs() < const Duration(seconds: 3)) return;
    check.pending = true;
    check.attempts++;
    check.lastPosition = value.position;
    unawaited(readPortraitFrame(player, check, value.position, ticket));
  }

  Future<void> readPortraitFrame(VideoPlayerController player, _PortraitFrameCheck check,
      Duration position, int serial) async {
    try {
      final bytes = await nativeVideo.preview(player, position);
      if (bytes == null || !mounted || !identical(current, player) || serial != ticket ||
          !foreground || scrubbingVideo) return;
      final ratio = await detectCenteredPortrait(bytes);
      if (!mounted || !identical(current, player) || serial != ticket ||
          !foreground || scrubbingVideo) return;
      final previous = check.ratio;
      if (ratio != null && previous != null && (ratio - previous).abs() <= .035) {
        setState(() => detectedPortraitRatios[player] = math.max(ratio, previous));
      }
      check.ratio = ratio;
    } catch (_) {
      // Thumbnail support varies by platform and stream format.
    } finally {
      check.pending = false;
    }
  }

  Future<void> probeNative(VideoPlayerController player) async {
    nativeProbeBusy = true;
    lastNativeProbe = clockNow;
    final serial = ticket;
    try {
      final snapshot = await nativeVideo.snapshot(player);
      if (!mounted || serial != ticket ||
          !identical(current, player) && !identical(initializingPlayer, player)) return;
      nativeSnapshot = snapshot;
      if (_waitingForPlayback) setState(() {});
      if (!identical(current, player)) return;
      _observeFirstFrame(player, player.value);
      final width = snapshot['videoWidth'];
      final height = snapshot['videoHeight'];
      if (width is num && height is num && width > 0 && height > 0) {
        final ratio = width / height;
        if (ratio.isFinite && ratio > 0 &&
            ((nativeAspectRatios[player] ?? 0) - ratio).abs() > 0.001) {
          setState(() => nativeAspectRatios[player] = ratio);
        }
      }
      externalPlayback = snapshot['externalPlayback'] == true;
      if (externalPlayback) cancelNativeNext(player);
      if (!foreground && !externalPlayback && !sleeping && !advancing && !loading) suspendPlayback();
      final value = player.value;
      final active = foreground && !externalPlayback && isPlaybackActive(value);
      final initialPosition = pendingNativeFirstFrame;
      if (active && initialPosition != null) {
        final frameReady = snapshot['firstFrameReady'];
        final progress = value.position - initialPosition;
        final expectVideo = playerLinks[player]?.primeNativeFirstFrame == true;
        if (frameReady == true || progress > const Duration(seconds: 8)) {
          pendingNativeFirstFrame = null;
        } else if (frameReady == false && value.isPlaying && !value.isBuffering &&
            snapshot['likelyToKeepUp'] == true && (expectVideo || (snapshot['videoWidth'] as num? ?? 0) > 0) &&
            progress >= const Duration(milliseconds: 550)) {
          pendingNativeFirstFrame = null;
          if (await nativeVideo.primeFirstFrame(player, expectVideo: expectVideo) && mounted && serial == ticket) {
            lastRecovery = 'native-first-frame-prime';
          }
          return;
        }
      }
      final visual = active && value.isPlaying && !value.isBuffering && !widget.isLive &&
          !useNativeSurface && !value.size.isEmpty &&
          (snapshot['likelyToKeepUp'] == true || bufferedAhead(value) >= const Duration(seconds: 2));
      if (frameHealth.observe(clockNow, snapshot, active: visual)) {
        await recoverVideoOutput(player, snapshot);
        return;
      }
      if (active) maybePrepareNativeNext();
      if (active && progressHealth.stalledFor(clockNow) >= const Duration(seconds: 5) &&
          nativeNudged[player] != true && bufferedAhead(value) >= const Duration(seconds: 2) &&
          snapshot['timeControlStatus'] == 'waiting') {
        nativeNudged[player] = true;
        if (await nativeVideo.resumeWaiting(player, effectiveSpeed) && mounted && serial == ticket) {
          lastStallKind = 'native-wait-resumed';
        }
      }
    } finally {
      nativeProbeBusy = false;
    }
  }

  Future<void> recoverVideoOutput(VideoPlayerController player, Map<String, Object?> snapshot) async {
    final link = playerLinks[player];
    if (link == null) return;
    final previous = outputRefreshedAt[player];
    if (previous != null && clockNow.difference(previous) < const Duration(seconds: 3)) return;
    final serial = ticket;
    final scrub = scrubRevision;
    bool stillCurrent() => mounted && serial == ticket && scrub == scrubRevision &&
        identical(player, current) && foreground && isPlaybackActive(player.value);
    final output = snapshot['videoOutput'];
    final frame = output is Map ? output['lastOutputTimeMs'] : null;
    final now = player.value.position;
    // Revisit the last displayed frame when it is close to the current clock.
    final visible = frame is num && frame.isFinite && frame >= 0
        ? Duration(milliseconds: frame.round()) : now;
    final resume = visible < now && now - visible <= const Duration(seconds: 25) ? visible : now;
    lastStallKind = 'video-output-stall';
    beforeRecovery = playbackSnapshot();
    protectCurrentPlayback(player.value, cancel: true);
    preloadBlockedUntil = clockNow.add(const Duration(seconds: 15));
    if (previous == null) {
      outputRefreshedAt[player] = clockNow;
      lastRecovery = 'video-output-refresh';
      final refreshed = Platform.isAndroid || await nativeVideo.refreshVideoOutput(player);
      if (!stillCurrent()) return;
      if (refreshed) {
        try {
          await player.seekTo(resume).timeout(const Duration(seconds: 4));
          if (stillCurrent()) {
            frameHealth.reset();
            progressHealth.reset();
            lastRecovery = 'video-output-seek';
          }
          return;
        } catch (_) { /* Reopen on the native surface if the seek failed. */ }
      }
    }
    if (!stillCurrent()) return;
    if (Platform.isAndroid) {
      lastGoodPosition = resume;
      scheduleRecovery(freshAddress: true);
      return;
    }
    lastRecovery = 'video-output-native-layer';
    recovering = true;
    useNativeSurface = true;
    try {
      await open(index, resume: resume, sourceOverride: link, autoplay: wantsPlayback, choice: selectedQuality);
      if (mounted && identical(player, current)) useNativeSurface = false;
    } finally {
      recovering = false;
    }
  }

  void startScrub(VideoPlayerController player) {
    if (!identical(current, player)) return;
    _endSpeedHold(rearm: false);
    pendingNativeFirstFrame = null;
    ++scrubRevision;
    controlsTimer?.cancel();
    setState(() {
      scrubbingVideo = true;
      controlsVisible = true;
    });
    progressHealth.reset(); frameHealth.reset();
    protectCurrentPlayback(player.value, cancel: true);
  }

  void finishScrub(VideoPlayerController player) {
    ++scrubRevision;
    unawaited(nativeVideo.cancelPreview(player));
    unawaited(_framePreview.cancel());
    if (!mounted || !identical(current, player)) return;
    setState(() => scrubbingVideo = false);
    progressHealth.reset(); frameHealth.reset();
    if (controlsVisible) armControls();
    if (player.value.hasError) update();
  }

  Future<void> seekFromScrubber(VideoPlayerController player, Duration target) async {
    final revision = ++scrubRevision;
    unawaited(nativeVideo.cancelPreview(player));
    unawaited(_framePreview.cancel());
    try {
      if (mounted && foreground && identical(current, player)) {
        await player.seekTo(target).timeout(const Duration(seconds: 6));
        if (mounted && identical(current, player) && revision == scrubRevision) {
          lastGoodPosition = player.value.position;
          if (waitingForFrame) initialFramePosition = player.value.position;
          record();
        }
      }
    } catch (_) {
      // The player's normal error listener handles a failed media request.
    } finally {
      if (revision == scrubRevision) finishScrub(player);
    }
  }

  void finishStartup({bool observedProgress = false}) {
    startupTimer?.cancel();
    if (!startupPending || !mounted) return;
    if (observedProgress) startupProgressMs = startupClock.elapsedMilliseconds;
    startupClock.stop();
    setState(() => startupPending = false);
  }

  void update() {
    final player = current;
    if (player == null) return;
    final value = player.value;
    if (value.hasError || value.isCompleted) _endSpeedHold();
    if (value.hasError) {
      cancelNativeNext(player);
      if (advancing || reconnectTimer != null || error != null) return;
      record();
      if (reconnectAttempts < 2) {
        scheduleRecovery();
      } else {
        setState(() { loading = false; failedTarget = index; failedResume = lastGoodPosition;
          error = networkFailure(value.errorDescription) ? '视频连接中断，请重试' : '当前视频无法播放，请重试或切换线路'; });
      }
      return;
    }
    if (!value.isInitialized || scrubbingVideo) return;
    if (value.isBuffering) {
      _bufferingSince ??= clockNow;
    } else {
      _bufferingSince = null;
    }
    _observeFirstFrame(player, value);
    if (startupPending && startupPlayRequestMs != null && value.isPlaying &&
        !value.isBuffering && value.position > startupPosition) {
      finishStartup(observedProgress: true);
    }
    if (value.isPlaying) { wantsPlayback = true; lastGoodPosition = value.position; }
    applyIntroIfNeeded(player, value);
    if (skipOutroIfNeeded(player, value)) return;
    protectCurrentPlayback(value);
    maybeResolveNextAddress();maybeStartPrefetch();
    if(!widget.isLive && value.duration>const Duration(minutes:1) && value.duration-value.position-Duration(seconds:autoSkipOutro?outroSeconds:0)<=const Duration(seconds:45))unawaited(refreshBeforeTransition());

    if (DateTime.now().difference(lastSaved).inSeconds >= 5) {
      lastSaved = DateTime.now(); record();
    }
    if (!ended && !advancing && value.duration > Duration.zero &&
        (value.isCompleted||value.position>=value.duration)&&!value.isPlaying) {
      ended = true; record();
      if (widget.isLive) { unawaited(open(index)); } else if (index + 1 < widget.episodes.length) unawaited(open(index + 1));
    }
    if(!value.isCompleted&&value.position+const Duration(seconds:1)<value.duration)ended=false;
  }

  Future<void> showEpisodes() async {
    controlsTimer?.cancel();
    final selected = await showChapterGrid(context, widget.episodes, index, compact: true);
    if (selected != null && selected != index && mounted) await open(selected);
    if (mounted && controlsVisible) armControls();
  }

  void armControls() {
    controlsTimer?.cancel();
    if (scrubbingVideo || _heldSpeedPlayer != null) return;
    controlsTimer = Timer(const Duration(seconds: 3), () { if (mounted) setState(() => controlsVisible = false); });
  }
  void toggleControls() {
    if (scrubbingVideo) return;
    setState(() => controlsVisible = !controlsVisible);
    if (controlsVisible) { armControls(); } else { controlsTimer?.cancel(); }
  }

  void togglePlayback(VideoPlayerController player) {
    if (!identical(current, player) || loading || player.value.hasError || !player.value.isInitialized) return;
    armControls();
    wantsPlayback = !player.value.isPlaying;
    if (wantsPlayback) {
      unawaited(player.play());
    } else {
      _endSpeedHold();
      cancelNativeNext(player);
      unawaited(player.pause());
    }
  }

  Future<Uint8List?> previewFrame(VideoPlayerController player, Duration position) async {
    final media = nativeActiveMedia ?? playerPreviewMedia[player];
    final revision = scrubRevision;
    final native = await nativeVideo.preview(player, position, media: media);
    if (native != null && native.isNotEmpty) return native;
    if (media == null || !mounted || !foreground || !scrubbingVideo ||
        revision != scrubRevision || !identical(player, current)) return null;
    return _framePreview.load(media, position);
  }

  void toggleFullscreen() {
    setState(() => fullscreen = !fullscreen);
    unawaited(SystemChrome.setEnabledSystemUIMode(fullscreen ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge));
    armControls();
  }

  void suspendPlayback(){if(sleeping)return;
      sleeping=true;sourceEpoch++;ticket++;backgroundSignal.complete();
      healthTimer?.cancel();healthTimer=null;controlsTimer?.cancel();
      ++prepareTicket;prepareRetry?.cancel();
      prepared=null;preparedIndex=-1;preparedAt=null;preparing=null;preparingPlayer=null;
      prefetchStartedFor=-1;refreshedFor=-1;addressStartedFor=-1;addressRenewedFor=-1;
      resolvingLinks.clear();links.removeWhere((key,_)=>key!=index);
      linkResolvedAt.clear();resolvedEpochs.clear();
      for(final player in playerLinks.keys.toList()){
        if(!identical(player,current))unawaited(disposePlayer(player));
      }
      record(); wantsPlayback = false;recoveryTicket++;
      advancing=false;
      final wasRecovering=reconnectTimer!=null||recovering;reconnectTimer?.cancel();reconnectTimer=null;recovering=false;
      if(wasRecovering&&!advancing&&mounted)setState((){loading=false;
        if(current==null){error='播放恢复已暂停，请点击重试继续';failedTarget=index;failedResume=lastGoodPosition;}
      });
      if (current != null) {
        cancelNativeNext(current!);
        unawaited(nativeVideo.cancelPreview(current!));
        unawaited(current!.pause());
      }
      scrubbingVideo = false; waitingForFrame = false; frameHealth.reset();
      unawaited(_framePreview.cancel());
      mediaCache.suspend();
      if(mounted)setState((){loading=false;controlsVisible=false;});
  }
  Future<void> backgroundPlayback()async{await updateRoute();if(!mounted||foreground)return;if(externalPlayback){record();startHealthTimer();return;}suspendPlayback();}
  @override void didChangeAppLifecycleState(AppLifecycleState state){
    foreground=state==AppLifecycleState.resumed;progressHealth.reset();frameHealth.reset();
    if (!foreground) { _endSpeedHold(rearm: false); _cancelEmptyRetry(); }
    if (foreground && danmaku.episode != null) danmakuPreference.sync();
    _configureDanmaku();
    if(foreground){if(sleeping){sleeping=false;backgroundSignal=Completer<void>();mediaCache.resume();startHealthTimer();if(mounted)setState((){});if(officialEpisode==null&&(current==null||current!.value.hasError))unawaited(recoverPlayback(freshAddress:true));}}
    else if(state==AppLifecycleState.hidden||state==AppLifecycleState.paused||state==AppLifecycleState.detached){unawaited(backgroundPlayback());}
    if (foreground) _configureDanmaku();
  }

  @override void dispose() {
    _cancelEmptyRetry();
    _heldSpeedPlayer = null;
    if(!backgroundSignal.isCompleted)backgroundSignal.complete();
    unawaited(_framePreview.cancel());
    healthTimer?.cancel();prepareRetry?.cancel();startupTimer?.cancel(); unawaited(mediaCache.close()); unawaited(airplayEvents?.cancel());
    unawaited(nativeQueueEvents?.cancel());
    resetNativeQueue();
    ticket++; prepareTicket++; record(); controlsTimer?.cancel(); reconnectTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    danmakuPreference.dispose();
    danmaku.dispose();
    current?.removeListener(update);
    for(final player in playerLinks.keys.toList())unawaited(disposePlayer(player));
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }

  double videoAspectRatio(VideoPlayerController player, VideoPlayerValue value) {
    final nativeRatio = nativeAspectRatios[player];
    if (nativeRatio != null) return nativeRatio;
    final size = value.size;
    final ratio = size.width / size.height;
    return !size.isEmpty && ratio.isFinite && ratio > 0 ? ratio : 16 / 9;
  }

  double? portraitRatio(VideoPlayerController player) => widget.shortDrama
      ? playerLinks[player]?.portraitContentRatio ?? detectedPortraitRatios[player] : null;

  Widget videoLayer(VideoPlayerController player, double top, double bottom) => Positioned.fill(
    key: ObjectKey(player),
    top: top,
    bottom: bottom,
    child: IgnorePointer(child: ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: player,
      child: VideoPlayer(player),
      builder: (_, value, video) {
        if (!value.isInitialized) return const SizedBox.shrink();
        final ratio = videoAspectRatio(player, value);
        final portrait = portraitRatio(player);
        if (portrait != null && ratio >= 1.5) {
          return Center(child: AspectRatio(
            aspectRatio: portrait,
            child: ClipRect(child: LayoutBuilder(builder: (_, bounds) {
              final width = bounds.maxHeight * ratio;
              return OverflowBox(
                minWidth: width, maxWidth: width,
                minHeight: bounds.maxHeight, maxHeight: bounds.maxHeight,
                child: video,
              );
            })),
          ));
        }
        // AVPlayerLayer aspect-fits the actual stream into its own bounds.
        if (player.viewType == VideoViewType.platformView) return video!;
        return Center(child: AspectRatio(
          aspectRatio: ratio, child: video,
        ));
      },
    )),
  );

  @override Widget build(BuildContext context) => PopScope(
    onPopInvokedWithResult: (popped, _) {
      if (popped) {
        record();
        routePopped = true;
        _endSpeedHold(rearm: false);
      }
    },
    child: ListenableBuilder(listenable: danmaku, builder: (context, _) => buildPlayer(context)),
  );

  Widget playbackStatus() {
    final loadingPhase = loading ? phase : current?.value.isBuffering == true
        ? _PlaybackPhase.buffering : _PlaybackPhase.firstFrame;
    final rate = _playbackBytesPerSecond;
    final began = loadingPhase == _PlaybackPhase.buffering ? _bufferingSince ?? clockNow : phaseStarted;
    final elapsed = math.max(0, clockNow.difference(began).inSeconds);
    return IgnorePointer(
      child: SafeArea(
        minimum: const EdgeInsets.all(12),
        child: Padding(
          // Keep the compact status below the title bar when controls are open.
          padding: EdgeInsets.only(top: controlsVisible ? 56 : 0),
          child: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 240),
              child: DecoratedBox(
                key: const ValueKey('video-load-status'),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .6),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 2),
                      child: Icon(Icons.hourglass_top, size: 14, color: Colors.white70),
                    ),
                    const SizedBox(width: 8),
                    Flexible(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(loadingPhase.label, key: const ValueKey('video-load-stage'),
                        maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 12)),
                      if (rate != null && loadingPhase != _PlaybackPhase.preparingMedia)
                        Text('加载速度 ${_dataRate(rate)}', key: const ValueKey('video-load-speed'),
                          style: const TextStyle(color: Colors.white70, fontSize: 11)),
                      if (rate == null && (loadingPhase == _PlaybackPhase.initializing ||
                          loadingPhase == _PlaybackPhase.buffering || loadingPhase == _PlaybackPhase.downloading))
                        const Text('等待传输数据', style: TextStyle(color: Colors.white70, fontSize: 11)),
                      Text('已等待 ${elapsed}s', style: const TextStyle(color: Colors.white70, fontSize: 11)),
                    ])),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget buildPlayer(BuildContext context) {
    final player = current;
    final hasDanmaku = player != null && hasCurrentDanmaku(
      preferenceReady: danmakuPreference.ready,
      items: danmaku.items,
      feedEpisode: danmaku.episode,
      playerEpisode: playerDanmaku[player],
    );
    final media = MediaQuery.of(context);
    const commentsHeight = 52.0, commentsGap = 6.0;
    return Scaffold(backgroundColor: Colors.black, body: LayoutBuilder(builder: (_, bounds) {
      final videoRatio = player == null ? 16 / 9 : videoAspectRatio(player, player.value);
      final visibleRatio = player == null || videoRatio < 1.5 ? videoRatio : portraitRatio(player) ?? videoRatio;
      final safe = media.viewPadding;
      final aboveVideo = hasDanmaku && media.orientation == Orientation.portrait &&
          bounds.maxHeight > safe.vertical + commentsHeight + commentsGap;
      final upperSpace = (bounds.maxHeight - math.min(bounds.maxHeight, bounds.maxWidth / visibleRatio)) / 2;
      // Use the letterbox first so an existing video frame stays in place.
      final useLetterbox = aboveVideo && upperSpace >= safe.top + commentsHeight + commentsGap;
      final reserveBand = aboveVideo && !useLetterbox;
      final videoTop = reserveBand ? safe.top + commentsHeight + commentsGap : 0.0;
      final videoBottom = reserveBand ? safe.bottom : 0.0;
      final stageHeight = math.max(0.0, bounds.maxHeight - videoTop - videoBottom);
      final pictureHeight = math.min(stageHeight, bounds.maxWidth / visibleRatio);
      final commentsTop = useLetterbox
          ? math.max(safe.top, upperSpace - commentsHeight - 16.0)
          : videoTop + (stageHeight - pictureHeight) / 2 - commentsHeight - commentsGap;
      return Stack(fit: StackFit.expand, children: [
      // Mount the prepared texture behind the playing one, so handoff keeps
      // the same native surface instead of constructing a new texture at EOF.
      if (prepared != null && !useNativeSurface) videoLayer(prepared!, videoTop, videoBottom),
      if (player != null) videoLayer(player, videoTop, videoBottom),
      if (hasDanmaku && danmaku.enabled && foreground && !loading && error == null && !scrubbingVideo)
        Positioned(
          left: 0, right: 0,
          top: aboveVideo ? commentsTop : 0,
          height: aboveVideo ? commentsHeight : null,
          bottom: aboveVideo ? null : 0,
          child: DanmakuLayer(key: ObjectKey(player), player: player, items: danmaku.items,
            aspectRatio: visibleRatio, aboveVideo: aboveVideo),
        ),
      Positioned.fill(child: VideoHoldGesture(
        key: const ValueKey('video-tap-surface'),
        onTap: toggleControls,
        onHold: widget.isLive ? null : _beginSpeedHold,
        onRelease: widget.isLive ? null : _endSpeedHold,
        child: const SizedBox.expand(),
      )),
      if (_heldSpeedPlayer != null)
        Positioned.fill(child: VideoSpeedHint(topPadding: controlsVisible ? 56 : 0)),
      if (widget.startupCover != null && startupPending && error == null)
        Positioned.fill(child: IgnorePointer(child: Image(image: widget.startupCover!, fit: BoxFit.contain,
          errorBuilder: (_, __, ___) => const SizedBox.shrink()))),
      if (error == null)
        if (player == null) ...[
          if (loading) playbackStatus(),
        ] else
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: player,
            builder: (_, value, __) => _waitingForPlayback && !scrubbingVideo
                ? playbackStatus() : const SizedBox.shrink(),
          ),
      if (_emptySeconds > 0)
        Center(child: IgnorePointer(child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(color: Colors.white),
          const SizedBox(height: 12),
          Text('正在加载第 ${(failedTarget ?? index) + 1} 集', style: const TextStyle(color: Colors.white)),
        ])))
      else if (error != null) Center(child: Container(color: Colors.black87, padding: const EdgeInsets.all(16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [Text(error!, style: const TextStyle(color: Colors.white)),
          Wrap(children:[
            if (openFailureCode=='sorani-login' && widget.onSoraniLogin!=null)
              FilledButton(onPressed:()async{
                final currentTicket=ticket, target=failedTarget??index, resume=failedResume;
                final signed=await widget.onSoraniLogin!(context);
                if (!mounted || currentTicket!=ticket || !signed) return;
                refreshOnNextResolve.add(target);
                await open(target,resume:resume);
              },child:const Text('登录青空')),
            if (officialEpisode == null || openFailureCode != 'official-player')
              TextButton(onPressed: () => open(failedTarget ?? index, resume: failedResume),
                child: const Text('重试')),
            if (officialEpisode case final url?)
            TextButton(onPressed: () => _openHongguoPage(url), child: const Text('在红果官网打开本集'))
          else TextButton(onPressed:()=>recoverPlayback(manualCompatibility:true),child:const Text('兼容播放')),
            TextButton(onPressed:showPlaybackDiagnostic,child:const Text('播放诊断'))])]))),
      if (controlsVisible) Positioned(top: 0, left: 0, right: 0, child: Material(color: Colors.black.withValues(alpha: .75),
        child: SafeArea(bottom: false, child: Row(children: [
          IconButton(tooltip: '返回', color: Colors.white, onPressed: () => Navigator.pop(context), icon: const Icon(Icons.arrow_back)),
          Expanded(child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white))),
          PopupMenuButton<String>(tooltip:'播放排查',icon:const Icon(Icons.tune,color:Colors.white),
            onOpened:()=>controlsTimer?.cancel(),onCanceled:armControls,
            onSelected:(value){
              if(value=='favorite'){
                final action=widget.onFavorite;
                if(action!=null)unawaited(action());
                armControls();
              }else if(value=='diagnostic'){
                unawaited(showPlaybackDiagnostic());
              }else{
                armControls();
                unawaited(recoverPlayback(manualCompatibility:true));
              }
            },
            itemBuilder:(_)=>[if(widget.onFavorite!=null)PopupMenuItem(value:'favorite',child:Text(widget.favoriteLabel)),
              PopupMenuItem(value:'compatibility',enabled:!loading,child:Text(compatibilityMode?'重新兼容播放':'兼容播放')),
              const PopupMenuItem(value:'diagnostic',child:Text('播放诊断'))]),
          const AirPlayButton(),
          if (!widget.isLive) IconButton(tooltip: '播放设置', color: Colors.white, onPressed: showSkipSettings, icon: const Icon(Icons.settings_outlined)),
          IconButton(tooltip: widget.isLive ? '频道' : '选集', color: Colors.white, onPressed: showEpisodes, icon: const Icon(Icons.playlist_play)),
        ])))),
      if (controlsVisible && player != null && error == null && !scrubbingVideo)
        Center(
          child: ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: player,
            builder: (_, value, __) => loading || !value.isInitialized || value.hasError
                ? const SizedBox.shrink()
                : Material(
                    color: Colors.black.withValues(alpha: .68), shape: const CircleBorder(),
                    child: IconButton(
                      key: const ValueKey('video-center-playback'),
                      tooltip: value.isPlaying ? '暂停' : '播放',
                      color: Colors.white, iconSize: 40,
                      padding: const EdgeInsets.all(14),
                      onPressed: () => togglePlayback(player),
                      icon: Icon(value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                    ),
                  ),
          ),
        ),
      if (player != null && (controlsVisible || !widget.isLive))
        Positioned(key: const ValueKey('video-bottom-controls'), bottom: 0, left: 0, right: 0,
        child: Material(type: MaterialType.transparency,
          child: ColoredBox(color: controlsVisible ? Colors.black.withValues(alpha: .78) : Colors.transparent,
          child: SafeArea(top: false,
          child: ValueListenableBuilder<VideoPlayerValue>(valueListenable: player, builder: (_, value, __) => Column(
            mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (controlsVisible)
                Padding(key: const ValueKey('video-controls-position'), padding: const EdgeInsets.fromLTRB(16, 8, 16, 0), child: Row(children: [
                Expanded(child: Text(widget.episodes[index], maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70))),
                Text(widget.isLive ? '直播' : '${_time(value.position)} / ${_time(value.duration)}', style: const TextStyle(color: Colors.white70, fontSize: 12))])),
              if (!widget.isLive) VideoScrubBar(
                key: ValueKey((player, index)),
                duration: value.duration,
                position: value.position,
                buffered: value.position + bufferedAhead(value),
                enabled: value.isInitialized && !value.hasError && foreground && !loading,
                compact: !controlsVisible,
                onTapCompact: toggleControls,
                onStart: () => startScrub(player),
                onCancel: () => finishScrub(player),
                onSeek: (position) => seekFromScrubber(player, position),
                preview: (position) => previewFrame(player, position)),
              if (controlsVisible)
                Wrap(key: const ValueKey('video-controls-actions'), alignment: WrapAlignment.center, crossAxisAlignment: WrapCrossAlignment.center, children: [
                if (!autoSkipIntro && introSeconds > 0 && value.position < Duration(seconds: introSeconds))
                  TextButton.icon(onPressed: skipIntroNow, icon: const Icon(Icons.fast_forward, color: Colors.white),
                    label: const Text('跳过片头', style: TextStyle(color: Colors.white))),
                if (!autoSkipOutro && outroSeconds > 0 && index + 1 < widget.episodes.length &&
                    value.duration > value.position && value.duration - value.position <= Duration(seconds: outroSeconds + 5))
                  TextButton.icon(onPressed: skipOutroNow, icon: const Icon(Icons.fast_forward, color: Colors.white),
                    label: const Text('跳过片尾', style: TextStyle(color: Colors.white))),
                IconButton(color: Colors.white, tooltip: widget.isLive ? '上一频道' : '上一集', onPressed: index > 0 && !loading ? () => open(index - 1) : null,
                  icon: const Icon(Icons.skip_previous)),
                IconButton(color: Colors.white, tooltip: widget.isLive ? '下一频道' : '下一集', onPressed: index + 1 < widget.episodes.length && !loading ? () => open(index + 1) : null,
                  icon: const Icon(Icons.skip_next)),
                if (!widget.isLive) PopupMenuButton<double>(tooltip: '播放速度', icon: const Icon(Icons.speed, color: Colors.white),
                  onOpened:()=>controlsTimer?.cancel(),onCanceled:armControls,
                  onSelected: (v) => unawaited(setSpeed(v)),
                  itemBuilder: (_) => [0.5, 1.0, 1.5, 2.0, 3.0, 4.0].map((v) => CheckedPopupMenuItem(value: v,checked:(v-speed).abs()<.001,child: Text('$v 倍速'))).toList()),
                if (hasDanmaku && !loading)
                  Semantics(toggled: danmaku.enabled, child: PopupMenuButton<bool>(
                    key: const ValueKey('danmaku-switch'),
                    tooltip: '弹幕设置',
                    onOpened: () => controlsTimer?.cancel(),
                    onCanceled: armControls,
                    onSelected: (enabled) {
                      danmakuPreference.toggle(enabled);
                      armControls();
                    },
                    itemBuilder: (_) => [
                      CheckedPopupMenuItem<bool>(
                        value: true,
                        checked: danmaku.enabled,
                        child: const Text('开启弹幕'),
                      ),
                      CheckedPopupMenuItem<bool>(
                        value: false,
                        checked: !danmaku.enabled,
                        child: const Text('关闭弹幕'),
                      ),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Text('弹幕', style: TextStyle(color: Colors.white)),
                        const SizedBox(width: 5),
                        Icon(danmaku.enabled ? Icons.check_circle_outline : Icons.visibility_off_outlined,
                          color: danmaku.enabled ? Colors.white : Colors.white54, size: 18),
                      ]),
                    ),
                  )),
                IconButton(color: Colors.white, tooltip: fullscreen ? '退出全屏' : '全屏', onPressed: toggleFullscreen,
                  icon: Icon(fullscreen ? Icons.fullscreen_exit : Icons.fullscreen)),
              ]),
            ])))))),
      ]);
    }));
  }
}

String _time(Duration value) {
  final minutes = value.inMinutes, seconds = value.inSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}



String _dataRate(double rate) => rate >= 1024 * 1024
    ? '${(rate / (1024 * 1024)).toStringAsFixed(1)} MB/s'
    : '${(rate / 1024).toStringAsFixed(0)} KB/s';

