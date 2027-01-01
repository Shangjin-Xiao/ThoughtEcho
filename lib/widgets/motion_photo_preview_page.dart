import 'dart:async';
import 'dart:io' show File;

import 'package:chewie/chewie.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:video_player/video_player.dart';

import '../gen_l10n/app_localizations.dart';
import '../utils/app_logger.dart';
import '../utils/delta_media_extractor.dart';
import '../utils/feature_guide_helper.dart';
import '../utils/local_video_controller.dart';
import '../utils/motion_photo_utils.dart';
import '../utils/optimized_image_loader.dart';
import 'app_snackbar.dart';

bool shouldAutoReturnToStillImage(VideoPlayerValue value) {
  if (!value.isInitialized || value.isPlaying) {
    return false;
  }

  final duration = value.duration;
  if (duration <= Duration.zero) {
    return false;
  }

  return value.position >= duration;
}

({List<PreviewMediaItem> items, int initialIndex}) _normalizePreviewSelection({
  String? imageUrl,
  List<String>? imageUrls,
  List<PreviewMediaItem>? items,
  required int initialIndex,
}) {
  final rawList = (items != null && items.isNotEmpty)
      ? items
      : (imageUrls != null && imageUrls.isNotEmpty)
          ? imageUrls.map(PreviewMediaItem.image).toList(growable: false)
          : (imageUrl == null
              ? const <PreviewMediaItem>[]
              : <PreviewMediaItem>[PreviewMediaItem.image(imageUrl)]);
  final normalized = <PreviewMediaItem>[];
  var keptBefore = 0;
  for (var i = 0; i < rawList.length; i++) {
    final item = rawList[i];
    if (item.kind == DeltaMediaKind.audio) {
      continue;
    }
    final trimmed = item.source.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    if (i < initialIndex) {
      keptBefore++;
    }
    normalized.add(PreviewMediaItem(kind: item.kind, source: trimmed));
  }
  if (normalized.isEmpty && imageUrl != null && imageUrl.trim().isNotEmpty) {
    normalized.add(PreviewMediaItem.image(imageUrl.trim()));
    return (
      items: List<PreviewMediaItem>.unmodifiable(normalized),
      initialIndex: 0,
    );
  }
  final remappedIndex =
      normalized.isEmpty ? 0 : keptBefore.clamp(0, normalized.length - 1);
  return (
    items: List<PreviewMediaItem>.unmodifiable(normalized),
    initialIndex: remappedIndex,
  );
}

class MotionPhotoPreviewPage extends StatefulWidget {
  MotionPhotoPreviewPage({
    Key? key,
    String? imageUrl,
    List<String>? imageUrls,
    List<PreviewMediaItem>? items,
    int initialIndex = 0,
    MotionPhotoUtils? motionPhotoUtils,
    VideoPlayerController Function(String filePath)? videoControllerBuilder,
    Widget Function(ChewieController controller)? videoViewBuilder,
  }) : this._internal(
          key: key,
          selection: _normalizePreviewSelection(
            imageUrl: imageUrl,
            imageUrls: imageUrls,
            items: items,
            initialIndex: initialIndex,
          ),
          motionPhotoUtils: motionPhotoUtils,
          videoControllerBuilder: videoControllerBuilder,
          videoViewBuilder: videoViewBuilder,
        );

  MotionPhotoPreviewPage._internal({
    super.key,
    required ({List<PreviewMediaItem> items, int initialIndex}) selection,
    MotionPhotoUtils? motionPhotoUtils,
    VideoPlayerController Function(String filePath)? videoControllerBuilder,
    this.videoViewBuilder,
  })  : items = selection.items,
        imageUrls = List<String>.unmodifiable(
          selection.items.map((item) => item.source),
        ),
        initialIndex = selection.initialIndex,
        motionPhotoUtils = motionPhotoUtils ?? createMotionPhotoUtils(),
        _hasCustomVideoControllerBuilder = videoControllerBuilder != null,
        videoControllerBuilder =
            videoControllerBuilder ?? createLocalVideoPlayerController;

  static const Key pageIndicatorKey = ValueKey(
    'motion_photo_preview.page_indicator',
  );

  /// 图片相对适应屏幕尺寸（contained）的最大放大倍率，防止无限缩放或超长图过度放大。
  static const double maxImageScaleFactor = 4.0;

  final List<PreviewMediaItem> items;
  final List<String> imageUrls;
  final int initialIndex;
  final MotionPhotoUtils motionPhotoUtils;
  final bool _hasCustomVideoControllerBuilder;
  final VideoPlayerController Function(String filePath) videoControllerBuilder;
  final Widget Function(ChewieController controller)? videoViewBuilder;

  /// 当前初始媒体地址（向后兼容单图访问）。
  String get imageUrl => imageUrls[initialIndex];

  @override
  State<MotionPhotoPreviewPage> createState() => _MotionPhotoPreviewPageState();
}

class _MotionPhotoPreviewPageState extends State<MotionPhotoPreviewPage> {
  late final PageController _pageController;
  late int _currentIndex;

  /// 单调递增代际号：切页或销毁时递增，丢弃所有过期的异步检测/视频准备结果。
  int _activeGeneration = 0;

  /// 当前预览会话内按页索引缓存动态照片检测结果，左右回滑不重复扫盘。
  final Map<int, MotionPhotoInfo?> _motionInfoCache = <int, MotionPhotoInfo?>{};

  MotionPhotoInfo? _motionInfo;
  String? _localFilePath;
  String? _extractedVideoPath;
  ChewieController? _chewieController;
  VideoPlayerController? _videoController;
  VideoPlayerController? _initializingVideoController;
  VoidCallback? _videoPlaybackListener;
  Future<void>? _pendingDisposal;
  bool _checkingMotionPhoto = false;
  bool _preparingVideo = false;
  bool _showVideo = false;
  String? _videoErrorMessage;
  bool _guideScheduled = false;

  bool get _shouldShowMediaPreviewGuide =>
      widget.items.length > 1 || widget.items.any((item) => item.isVideo);

  PreviewMediaItem? get _currentItem =>
      widget.items.isEmpty ? null : widget.items[_currentIndex];

  String get _currentImageUrl => _currentItem?.source ?? '';

  bool get _hasMultipleImages => widget.items.length > 1;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.items.isEmpty
        ? 0
        : widget.initialIndex.clamp(0, widget.items.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    final currentItem = _currentItem;
    if (currentItem == null) {
      return;
    }
    _localFilePath =
        currentItem.isImage ? _resolveLocalFilePath(currentItem.source) : null;
    final initialGeneration = _activeGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final activeItem = _currentItem;
      if (!mounted ||
          activeItem == null ||
          initialGeneration != _activeGeneration) {
        return;
      }
      if (activeItem.isVideo) {
        unawaited(
          _openStandaloneVideo(
            pageIndex: _currentIndex,
            generation: initialGeneration,
          ),
        );
      } else {
        unawaited(
          _checkMotionPhotoAvailability(
            pageIndex: _currentIndex,
            generation: initialGeneration,
          ),
        );
      }
      if (_shouldShowMediaPreviewGuide && !_guideScheduled) {
        _guideScheduled = true;
        unawaited(
          FeatureGuideHelper.show(
            context: context,
            guideId: 'media_preview_gestures',
            targetKey: null,
            autoDismissDuration: const Duration(milliseconds: 3000),
            shouldShow: () =>
                mounted && (ModalRoute.of(context)?.isCurrent ?? true),
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _activeGeneration++;
    _pageController.dispose();
    unawaited(_disposeResources());
    super.dispose();
  }

  bool _canCheckMotionPhotoFor(String? localFilePath) =>
      defaultTargetPlatform == TargetPlatform.android && localFilePath != null;

  void _handlePageChanged(int index) {
    if (index == _currentIndex || index < 0 || index >= widget.items.length) {
      return;
    }

    final nextGeneration = ++_activeGeneration;
    final nextItem = widget.items[index];
    final nextLocalPath =
        nextItem.isImage ? _resolveLocalFilePath(nextItem.source) : null;
    final hasCachedInfo =
        nextItem.isImage && _motionInfoCache.containsKey(index);
    final cachedInfo = hasCachedInfo ? _motionInfoCache[index] : null;

    unawaited(_disposeResources());

    setState(() {
      _currentIndex = index;
      _localFilePath = nextLocalPath;
      _motionInfo = cachedInfo;
      _checkingMotionPhoto = false;
      _preparingVideo = false;
      _showVideo = false;
      _videoErrorMessage = null;
    });

    if (nextItem.isVideo) {
      unawaited(
        _openStandaloneVideo(pageIndex: index, generation: nextGeneration),
      );
      return;
    }

    if (!hasCachedInfo) {
      unawaited(
        _checkMotionPhotoAvailability(
          pageIndex: index,
          generation: nextGeneration,
        ),
      );
    }
  }

  Future<void> _openStandaloneVideo({
    required int pageIndex,
    required int generation,
  }) async {
    if (!mounted ||
        generation != _activeGeneration ||
        pageIndex != _currentIndex) {
      return;
    }

    final item = widget.items[pageIndex];
    if (!item.isVideo) {
      return;
    }

    final l10n = AppLocalizations.of(context);
    final primaryColor = Theme.of(context).colorScheme.primary;
    setState(() {
      _preparingVideo = true;
      _videoErrorMessage = null;
    });

    VideoPlayerController? videoController;
    ChewieController? chewieController;

    try {
      final pendingDisposal = _pendingDisposal;
      if (pendingDisposal != null) {
        await pendingDisposal;
      }
      if (!mounted ||
          generation != _activeGeneration ||
          pageIndex != _currentIndex) {
        return;
      }

      await _disposeVideoControllers();
      if (!mounted ||
          generation != _activeGeneration ||
          pageIndex != _currentIndex) {
        return;
      }

      final localPath = _resolveLocalFilePath(item.source);
      if (widget._hasCustomVideoControllerBuilder) {
        videoController = widget.videoControllerBuilder(
          localPath ?? item.source,
        );
      } else if (localPath != null) {
        final file = File(localPath);
        if (!await file.exists()) {
          if (mounted &&
              generation == _activeGeneration &&
              pageIndex == _currentIndex) {
            setState(() {
              _videoErrorMessage = l10n.videoFileNotFound;
            });
          }
          return;
        }
        videoController = widget.videoControllerBuilder(localPath);
      } else {
        final uri = Uri.tryParse(item.source);
        if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
          videoController = VideoPlayerController.networkUrl(uri);
        } else {
          if (mounted &&
              generation == _activeGeneration &&
              pageIndex == _currentIndex) {
            setState(() {
              _videoErrorMessage = l10n.videoFileNotFound;
            });
          }
          return;
        }
      }

      _initializingVideoController = videoController;
      await videoController.initialize();
      if (!mounted ||
          generation != _activeGeneration ||
          pageIndex != _currentIndex ||
          !identical(_initializingVideoController, videoController)) {
        if (identical(_initializingVideoController, videoController)) {
          _initializingVideoController = null;
          await videoController.dispose();
        }
        return;
      }

      chewieController = ChewieController(
        videoPlayerController: videoController,
        autoPlay: true,
        autoInitialize: true,
        looping: false,
        showControls: true,
        allowFullScreen: true,
        allowMuting: true,
        allowPlaybackSpeedChanging: true,
        materialProgressColors: ChewieProgressColors(
          playedColor: primaryColor,
          handleColor: primaryColor,
          bufferedColor: Colors.white38, // ignore: repo_lint
          backgroundColor: Colors.white24, // ignore: repo_lint
        ),
      );

      if (!mounted ||
          generation != _activeGeneration ||
          pageIndex != _currentIndex ||
          !identical(_initializingVideoController, videoController)) {
        chewieController.dispose();
        if (identical(_initializingVideoController, videoController)) {
          _initializingVideoController = null;
          await videoController.dispose();
        }
        return;
      }

      _initializingVideoController = null;
      setState(() {
        _videoController = videoController;
        _chewieController = chewieController;
        _videoErrorMessage = null;
      });
    } catch (error, stackTrace) {
      if (chewieController != null && chewieController != _chewieController) {
        chewieController.dispose();
      }
      final stillOwnsInitializing = videoController != null &&
          identical(_initializingVideoController, videoController);
      if (stillOwnsInitializing) {
        _initializingVideoController = null;
        await videoController.dispose();
      }
      if (!mounted ||
          generation != _activeGeneration ||
          pageIndex != _currentIndex) {
        return;
      }
      logError(
        '播放视频预览失败: ${item.source}',
        error: error,
        stackTrace: stackTrace,
        source: 'MotionPhotoPreviewPage',
      );
      setState(() {
        _videoErrorMessage = l10n.videoLoadFailed;
      });
    } finally {
      if (mounted &&
          generation == _activeGeneration &&
          pageIndex == _currentIndex) {
        setState(() {
          _preparingVideo = false;
        });
      }
    }
  }

  Future<void> _checkMotionPhotoAvailability({
    required int pageIndex,
    required int generation,
  }) async {
    if (!widget.items[pageIndex].isImage) {
      return;
    }
    final localFilePath = _resolveLocalFilePath(widget.items[pageIndex].source);
    if (!mounted ||
        generation != _activeGeneration ||
        !_canCheckMotionPhotoFor(localFilePath)) {
      return;
    }

    setState(() {
      _checkingMotionPhoto = true;
    });

    try {
      final info = await widget.motionPhotoUtils.detect(localFilePath!);
      if (!mounted) {
        return;
      }
      _motionInfoCache[pageIndex] = info;
      if (generation != _activeGeneration || pageIndex != _currentIndex) {
        return;
      }
      setState(() {
        _motionInfo = info;
      });
    } catch (error, stackTrace) {
      if (!mounted) {
        return;
      }
      logError(
        '检测动态照片失败: ${widget.imageUrls[pageIndex]}',
        error: error,
        stackTrace: stackTrace,
        source: 'MotionPhotoPreviewPage',
      );
    } finally {
      if (mounted &&
          generation == _activeGeneration &&
          pageIndex == _currentIndex) {
        setState(() {
          _checkingMotionPhoto = false;
        });
      }
    }
  }

  Future<void> _playMotionPhoto() async {
    final localFilePath = _localFilePath;
    final motionInfo = _motionInfo;
    if (localFilePath == null || motionInfo == null || _preparingVideo) {
      return;
    }

    final playGeneration = _activeGeneration;
    final imageUrl = _currentImageUrl;
    final l10n = AppLocalizations.of(context);
    final primaryColor = Theme.of(context).colorScheme.primary;
    setState(() {
      _preparingVideo = true;
    });

    String? extractedPath;
    VideoPlayerController? videoController;
    ChewieController? chewieController;

    try {
      final pendingDisposal = _pendingDisposal;
      if (pendingDisposal != null) {
        await pendingDisposal;
      }
      if (!mounted || playGeneration != _activeGeneration) {
        return;
      }

      extractedPath = _extractedVideoPath ??
          await widget.motionPhotoUtils.extractVideoToTemporaryFile(
            localFilePath,
            info: motionInfo,
          );

      if (!mounted || playGeneration != _activeGeneration) {
        if (extractedPath != _extractedVideoPath) {
          await widget.motionPhotoUtils.deleteTemporaryVideo(extractedPath);
        }
        return;
      }
      _extractedVideoPath = extractedPath;

      await _disposeVideoControllers();
      if (!mounted || playGeneration != _activeGeneration) {
        return;
      }

      videoController = widget.videoControllerBuilder(extractedPath);
      _initializingVideoController = videoController;
      await videoController.initialize();
      if (!mounted ||
          playGeneration != _activeGeneration ||
          !identical(_initializingVideoController, videoController)) {
        if (identical(_initializingVideoController, videoController)) {
          _initializingVideoController = null;
          await videoController.dispose();
        }
        return;
      }
      await videoController.setLooping(false);

      final activeController = videoController;
      void playbackListener() {
        if (!mounted || !_showVideo || playGeneration != _activeGeneration) {
          return;
        }
        if (shouldAutoReturnToStillImage(activeController.value)) {
          unawaited(_showImage(resetToStart: true));
        }
      }

      chewieController = ChewieController(
        videoPlayerController: videoController,
        autoPlay: true,
        autoInitialize: true,
        looping: false,
        showControls: false,
        allowFullScreen: false,
        allowPlaybackSpeedChanging: false,
        allowMuting: false,
        materialProgressColors: ChewieProgressColors(
          playedColor: primaryColor,
          handleColor: primaryColor,
          bufferedColor: Colors.white38,
          backgroundColor: Colors.white24,
        ),
      );

      if (!mounted ||
          playGeneration != _activeGeneration ||
          !identical(_initializingVideoController, videoController)) {
        chewieController.dispose();
        if (identical(_initializingVideoController, videoController)) {
          _initializingVideoController = null;
          await videoController.dispose();
        }
        return;
      }

      _initializingVideoController = null;
      _videoPlaybackListener = playbackListener;
      videoController.addListener(playbackListener);

      setState(() {
        _videoController = videoController;
        _chewieController = chewieController;
        _showVideo = true;
      });
    } catch (error, stackTrace) {
      if (chewieController != null && chewieController != _chewieController) {
        chewieController.dispose();
      }
      final stillOwnsInitializing = videoController != null &&
          identical(_initializingVideoController, videoController);
      if (stillOwnsInitializing) {
        _initializingVideoController = null;
        await videoController.dispose();
      }
      if (!mounted || playGeneration != _activeGeneration) {
        return;
      }
      logError(
        '播放动态照片失败: $imageUrl',
        error: error,
        stackTrace: stackTrace,
        source: 'MotionPhotoPreviewPage',
      );
      AppSnackBar.error(context, l10n.motionPhotoPlayFailed);
    } finally {
      if (mounted && playGeneration == _activeGeneration) {
        setState(() {
          _preparingVideo = false;
        });
      }
    }
  }

  Future<void> _showImage({bool resetToStart = false}) async {
    final videoController = _videoController;
    if (videoController != null) {
      await videoController.pause();
      if (resetToStart && videoController.value.isInitialized) {
        await videoController.seekTo(Duration.zero);
      }
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _showVideo = false;
    });
  }

  Future<void> _disposeResources() {
    final previousDisposal = _pendingDisposal;
    final extractedVideoPath = _extractedVideoPath;
    _extractedVideoPath = null;
    final videoDisposal = _disposeVideoControllers();

    late final Future<void> current;
    Future<void> run() async {
      try {
        if (previousDisposal != null) {
          await previousDisposal;
        }
        try {
          await videoDisposal;
        } catch (error, stackTrace) {
          logError(
            '释放动态照片播放器失败',
            error: error,
            stackTrace: stackTrace,
            source: 'MotionPhotoPreviewPage',
          );
        }
        if (extractedVideoPath != null) {
          try {
            await widget.motionPhotoUtils.deleteTemporaryVideo(
              extractedVideoPath,
            );
          } catch (error, stackTrace) {
            logError(
              '删除动态照片临时视频失败: $extractedVideoPath',
              error: error,
              stackTrace: stackTrace,
              source: 'MotionPhotoPreviewPage',
            );
          }
        }
      } finally {
        if (identical(_pendingDisposal, current)) {
          _pendingDisposal = null;
        }
      }
    }

    current = run();
    _pendingDisposal = current;
    return current;
  }

  Future<void> _disposeVideoControllers() async {
    final chewieController = _chewieController;
    final videoController = _videoController;
    final initializingController = _initializingVideoController;
    final playbackListener = _videoPlaybackListener;
    _chewieController = null;
    _videoController = null;
    _initializingVideoController = null;
    _videoPlaybackListener = null;
    if (chewieController != null) {
      chewieController.dispose();
    }
    if (videoController != null) {
      if (playbackListener != null) {
        videoController.removeListener(playbackListener);
      }
      await videoController.dispose();
    }
    if (initializingController != null &&
        !identical(initializingController, videoController)) {
      await initializingController.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final theme = Theme.of(context);
    final scrimColor = theme.colorScheme.scrim;
    const overlayForeground = Colors.white; // ignore: repo_lint
    return Scaffold(
      backgroundColor: scrimColor,
      body: Stack(
        children: [
          Positioned.fill(
            child: Offstage(
              offstage: _showVideo,
              child: widget.items.isEmpty
                  ? const Center(
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: Colors.white70, // ignore: repo_lint
                        size: 40,
                      ),
                    )
                  : _buildGalleryContent(),
            ),
          ),
          if (_showVideo) Positioned.fill(child: _buildVideoContent()),
          if (_hasMultipleImages)
            Positioned(
              top: mediaQuery.padding.top + 14,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    key: MotionPhotoPreviewPage.pageIndicatorKey,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: scrimColor.withValues(alpha: 0.54),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: overlayForeground.withValues(alpha: 0.14),
                        width: 0.5,
                      ),
                    ),
                    child: Text(
                      '${_currentIndex + 1} / ${widget.items.length}',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: overlayForeground,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Positioned(
            top: mediaQuery.padding.top + 10,
            right: 10,
            child: _CircleIconButton(
              icon: Icons.close,
              tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
          if ((_currentItem?.isImage ?? false) && _motionInfo != null)
            Positioned(
              right: 16,
              bottom: mediaQuery.padding.bottom + 16,
              child: FilledButton.tonalIcon(
                onPressed: _preparingVideo
                    ? null
                    : (_showVideo ? _showImage : _playMotionPhoto),
                icon: _preparingVideo
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(_showVideo ? Icons.photo : Icons.motion_photos_on),
                label: Text(
                  _showVideo
                      ? AppLocalizations.of(context).viewPhoto
                      : AppLocalizations.of(context).motionPhoto,
                ),
              ),
            ),
          if (_checkingMotionPhoto)
            Positioned(
              left: 16,
              bottom: mediaQuery.padding.bottom + 20,
              child: const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildGalleryContent() {
    // 预览**不按原图解码**：一张 12MP 照片解出来约 48MB，一次预览就足以把 64MB 的
    // imageCache 挤空，回到记录页时每张缩略图都得重新解码。
    // 按屏幕尺寸的 previewZoomHeadroom 倍封顶，捏合放大仍有余量。
    final logicalSize = MediaQuery.sizeOf(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final cacheWidth = previewDecodeSizeFor(logicalSize.width, pixelRatio);
    final cacheHeight = previewDecodeSizeFor(logicalSize.height, pixelRatio);

    final scrimColor = Theme.of(context).colorScheme.scrim;

    return PhotoViewGestureDetectorScope(
      axis: Axis.horizontal,
      child: PageView.builder(
        controller: _pageController,
        itemCount: widget.items.length,
        onPageChanged: _handlePageChanged,
        physics: const BouncingScrollPhysics(),
        itemBuilder: (context, index) {
          final item = widget.items[index];
          if (item.isVideo) {
            return _buildStandaloneVideoPage(index);
          }

          final provider = createOptimizedImageProvider(
            item.source,
            // 两个维度都给：`ResizeImage` 因此走 fit 策略等比缩进框内，横图竖图都不变形，
            // 单张解码上界也就被这个框钉死了。
            cacheWidth: cacheWidth,
            cacheHeight: cacheHeight,
          );
          if (provider == null) {
            return const Center(
              child: Icon(
                Icons.broken_image_outlined,
                color: Colors.white70, // ignore: repo_lint
                size: 40,
              ),
            );
          }

          return PhotoView(
            key: ObjectKey(index),
            imageProvider: provider,
            backgroundDecoration: BoxDecoration(color: scrimColor),
            initialScale: PhotoViewComputedScale.contained,
            minScale: PhotoViewComputedScale.contained,
            maxScale: PhotoViewComputedScale.contained *
                MotionPhotoPreviewPage.maxImageScaleFactor,
            strictScale: true,
            loadingBuilder: (context, event) =>
                const Center(child: CircularProgressIndicator()),
            errorBuilder: (context, error, stackTrace) => const Center(
              child: Icon(
                Icons.broken_image_outlined,
                color: Colors.white70, // ignore: repo_lint
                size: 40,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildStandaloneVideoPage(int index) {
    if (index != _currentIndex || _preparingVideo) {
      return const Center(child: CircularProgressIndicator());
    }
    final errorMessage = _videoErrorMessage;
    if (errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.videocam_off_outlined,
                color: Colors.white70, // ignore: repo_lint
                size: 44,
              ),
              const SizedBox(height: 12),
              Text(
                errorMessage,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Colors.white70, // ignore: repo_lint
                    ),
              ),
            ],
          ),
        ),
      );
    }
    if (_chewieController == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return _buildVideoContent();
  }

  Widget _buildVideoContent() {
    if (_preparingVideo || _chewieController == null) {
      return const Center(child: CircularProgressIndicator());
    }

    return Center(
      child: AspectRatio(
        aspectRatio: _videoController?.value.aspectRatio == 0
            ? 16 / 9
            : (_videoController?.value.aspectRatio ?? 16 / 9),
        child: widget.videoViewBuilder?.call(_chewieController!) ??
            Chewie(controller: _chewieController!),
      ),
    );
  }
}

class _CircleIconButton extends StatelessWidget {
  const _CircleIconButton({
    required this.icon,
    required this.onPressed,
    this.tooltip,
  });

  final IconData icon;
  final VoidCallback onPressed;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.54),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        icon: Icon(icon, color: Colors.white), // ignore: repo_lint
        tooltip: tooltip,
        onPressed: onPressed,
      ),
    );
  }
}

String? _resolveLocalFilePath(String source) =>
    resolveMotionPhotoLocalFilePath(source);

final RegExp _windowsDrivePathPattern = RegExp(r'^[a-zA-Z]:[\\/]');

String? resolveMotionPhotoLocalFilePath(String source) {
  if (source.isEmpty ||
      source.startsWith('assets/') ||
      (source.length >= 5 && source.substring(0, 5).toLowerCase() == 'data:')) {
    return null;
  }

  // Windows 盘符绝对路径（如 C:\... 或 D:/...）会被 Uri.tryParse 误判为单字母 scheme。
  if (_windowsDrivePathPattern.hasMatch(source)) {
    return source;
  }

  final uri = Uri.tryParse(source);
  if (uri != null && uri.hasScheme) {
    if (uri.scheme == 'file') {
      try {
        return uri.toFilePath();
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  return source;
}
