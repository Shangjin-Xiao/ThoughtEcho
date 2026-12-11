import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as path;
import '../services/media_file_service.dart';
import '../theme/theme_style.dart';
import '../utils/stream_file_selector.dart';
import '../services/large_file_manager.dart' as lfm;
import '../utils/app_logger.dart';
import '../gen_l10n/app_localizations.dart';
import 'app_snackbar.dart';

/// 统一的媒体导入对话框
///
/// 整合所有媒体类型的导入逻辑：
/// - 支持图片、视频、音频导入
/// - 优化大文件处理，防止OOM
/// - 提供多种导入方式：文件选择、拍照/录制、网址
/// - 实时进度显示和取消支持
/// - 内存保护机制
class UnifiedMediaImportDialog extends StatefulWidget {
  final String mediaType; // 'image', 'video', 'audio'
  final Function(String filePath) onMediaImported;

  /// 仅供测试验证单次导入过程中的进度通知次数受节流约束
  @visibleForTesting
  static int progressUpdateCountForTesting = 0;

  const UnifiedMediaImportDialog({
    super.key,
    required this.mediaType,
    required this.onMediaImported,
  });

  @override
  State<UnifiedMediaImportDialog> createState() =>
      _UnifiedMediaImportDialogState();
}

/// 导入进度不可变快照，供局部 ValueListenableBuilder 刷新使用
@immutable
class _ImportProgressSnapshot {
  final double progress;
  final String statusMessage;

  const _ImportProgressSnapshot({
    this.progress = 0.0,
    this.statusMessage = '',
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _ImportProgressSnapshot &&
          runtimeType == other.runtimeType &&
          progress == other.progress &&
          statusMessage == other.statusMessage;

  @override
  int get hashCode => Object.hash(progress, statusMessage);
}

class _UnifiedMediaImportDialogState extends State<UnifiedMediaImportDialog> {
  AppLocalizations get l10n => AppLocalizations.of(context);

  bool _isImporting = false;
  final ValueNotifier<_ImportProgressSnapshot> _progressNotifier =
      ValueNotifier(const _ImportProgressSnapshot());
  lfm.CancelToken? _cancelToken;
  CancelToken? _downloadCancelToken;

  // Bound decoded bytes, including gzip expansion, before any disk write.
  static const int _maxUrlDownloadBytes = 100 * 1024 * 1024;

  // 网址下载进度 UI 刷新节流间隔（60ms，约 16.7 Hz）
  static const int _downloadProgressThrottleMs = 60;

  @override
  void initState() {
    super.initState();
    UnifiedMediaImportDialog.progressUpdateCountForTesting = 0;
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    _downloadCancelToken?.cancel();
    _progressNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        l10n.unifiedMediaImportImportMedia(
          _getMediaTypeName(widget.mediaType),
        ),
      ),
      content: SizedBox(
        width: 400,
        child: _isImporting ? _buildImportProgress() : _buildImportOptions(),
      ),
      actions: _isImporting ? _buildImportingActions() : _buildNormalActions(),
    );
  }

  Widget _buildImportOptions() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 文件选择选项
        ListTile(
          leading: const Icon(Icons.folder_open),
          title: Text(_filePickTitle()),
          subtitle: Text(l10n.supportsLargeFiles),
          onTap: () => _importFromFile(),
        ),

        // 拍照/录制选项（仅移动端）
        if (_shouldShowCameraOption()) ...[
          ListTile(
            leading: Icon(_getCameraIcon()),
            title: Text(_getCameraTitle()),
            subtitle: Text(_getCameraAction()),
            onTap: () => _importFromCamera(),
          ),
        ],

        // 网址导入选项
        ListTile(
          leading: const Icon(Icons.link),
          title: Text(l10n.enterUrlHint),
          subtitle: Text(l10n.enterUrlHint),
          onTap: () => _importFromUrl(),
        ),

        const SizedBox(height: 16),

        // 提示信息
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius:
                BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 16,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    l10n.importInstructions,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: Theme.of(context).colorScheme.primary,
                        ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _getImportTips(),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildImportProgress() {
    return ValueListenableBuilder<_ImportProgressSnapshot>(
      valueListenable: _progressNotifier,
      builder: (context, snapshot, _) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 进度指示器
            LinearProgressIndicator(
              value: snapshot.progress,
              backgroundColor:
                  Theme.of(context).colorScheme.surfaceContainerLow,
              valueColor: AlwaysStoppedAnimation<Color>(
                Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),

            // 进度文本
            Text(
              '${(snapshot.progress * 100).toStringAsFixed(1)}%',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),

            // 状态消息
            if (snapshot.statusMessage.isNotEmpty) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(
                      AppShapeTokens.of(context).cardRadius),
                ),
                child: Text(
                  snapshot.statusMessage,
                  style: Theme.of(context).textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  List<Widget> _buildNormalActions() {
    return [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(l10n.cancel),
      ),
    ];
  }

  List<Widget> _buildImportingActions() {
    return [
      TextButton(onPressed: _cancelImport, child: Text(l10n.cancelImport))
    ];
  }

  /// 从文件导入
  Future<void> _importFromFile() async {
    try {
      _updateProgressState(progress: 0.0, statusMessage: l10n.selectingFile);
      setState(() {
        _isImporting = true;
        _cancelToken = lfm.LargeFileManager.createCancelToken();
      });

      // 使用内存保护的文件选择
      final FilePickerResult? result = await lfm.LargeFileManager
          .executeWithMemoryProtection<FilePickerResult?>(() async {
        switch (widget.mediaType) {
          case 'image':
            return await StreamFileSelector.selectImageFile();
          case 'video':
            return await StreamFileSelector.selectVideoFile();
          case 'audio':
            return await StreamFileSelector.selectFile(
              extensions: ['mp3', 'wav', 'aac', 'm4a', 'ogg', 'flac'],
              description: 'Audio Files',
            );
          default:
            // 未知类型保留原始值以便定位；已知类型不会进入该分支
            throw Exception(
                l10n.unsupportedMediaTypeWithName(widget.mediaType));
        }
      },
              operationName: l10n.unifiedMediaImportSelectMediaFile(
                  _getMediaTypeName(widget.mediaType)));

      if (result == null || result.files.isEmpty) {
        _resetState();
        return;
      }

      final file = result.files.first;
      if (file.path == null) {
        throw Exception(l10n.cannotGetFilePath);
      }

      // 立即验证选择的文件
      logDebug('文件选择成功，路径: ${file.path}');

      _updateProgressState(progress: 0.1, statusMessage: l10n.validatingFile);

      final filePath = file.path!; // 我们已经在上面检查过了

      // 首先检查文件是否存在
      final fileExists = await File(filePath).exists();
      if (!fileExists) {
        logDebug('文件不存在: $filePath');
        throw Exception(l10n.fileNotExistOrMoved(filePath));
      }

      // 获取文件大小
      final fileSize = await lfm.LargeFileManager.getFileSizeSecurely(filePath);
      if (fileSize == 0) {
        logDebug('文件大小为0: $filePath');
        throw Exception(l10n.selectedFileEmpty(filePath));
      }

      logDebug('文件验证通过，大小: ${(fileSize / 1024 / 1024).toStringAsFixed(2)}MB');

      // 检查文件扩展名是否支持
      final extension = filePath.split('.').last.toLowerCase();
      final supportedExtensions = _getSupportedExtensions();
      if (!supportedExtensions.contains(extension)) {
        throw Exception(
          l10n.unsupportedFileFormat(
            extension,
            supportedExtensions.join(', '),
          ),
        );
      }

      _updateProgressState(
        progress: 0.2,
        statusMessage: l10n.checkingFileCompatibility,
      );

      // 检查文件是否可以处理
      final canProcess = await lfm.LargeFileManager.canProcessFile(filePath);
      if (!canProcess) {
        logDebug('文件无法处理: $filePath');
        throw Exception(l10n.fileUnreadable);
      }

      _updateProgressState(progress: 0.3, statusMessage: l10n.importingFile);

      // 使用内存保护的文件保存（直接保存到媒体目录）
      final String? savedPath =
          await lfm.LargeFileManager.executeWithMemoryProtection<String?>(
        () async {
          switch (widget.mediaType) {
            case 'image':
              return await MediaFileService.saveImage(
                filePath,
                onProgress: _updateProgress,
                cancelToken: _cancelToken,
              );
            case 'video':
              return await MediaFileService.saveVideo(
                filePath,
                onProgress: _updateProgress,
                onStatusUpdate: _updateStatus,
                cancelToken: _cancelToken,
              );
            case 'audio':
              return await MediaFileService.saveAudio(
                filePath,
                onProgress: _updateProgress,
                cancelToken: _cancelToken,
              );
            default:
              // 未知类型保留原始值以便定位；已知类型不会进入该分支
              throw Exception(
                  l10n.unsupportedMediaTypeWithName(widget.mediaType));
          }
        },
        operationName: l10n.unifiedMediaImportSaveMediaFile(
            _getMediaTypeName(widget.mediaType)),
      );

      if (savedPath != null && mounted) {
        _updateProgressState(progress: 1.0, statusMessage: l10n.importComplete);

        _completeImport(savedPath);
      } else {
        throw Exception(l10n.fileSaveFailed);
      }
    } catch (e) {
      logDebug('文件导入失败: $e');
      if (mounted) {
        _showError('${l10n.restoreFailed}: $e');
      }
    }
  }

  /// 从相机导入
  Future<void> _importFromCamera() async {
    try {
      _updateProgressState(
        progress: 0.0,
        statusMessage: '${_getCameraAction()}...',
      );
      setState(() {
        _isImporting = true;
      });

      final ImagePicker picker = ImagePicker();
      XFile? file;

      switch (widget.mediaType) {
        case 'image':
          file = await picker.pickImage(
            source: ImageSource.camera,
            imageQuality: 85,
            maxWidth: 1920,
            maxHeight: 1920,
          );
          break;
        case 'video':
          file = await picker.pickVideo(
            source: ImageSource.camera,
            maxDuration: const Duration(minutes: 5),
          );
          break;
        default:
          throw Exception(l10n.mediaTypeNoCameraImport(widget.mediaType));
      }

      if (file == null) {
        _resetState();
        return;
      }

      _updateProgressState(
        progress: 0.5,
        statusMessage:
            l10n.processingMedia(_getMediaTypeName(widget.mediaType)),
      );

      // 保存文件（直接保存到媒体目录）
      final String? savedPath =
          await lfm.LargeFileManager.executeWithMemoryProtection<String?>(
        () async {
          switch (widget.mediaType) {
            case 'image':
              return await MediaFileService.saveImage(file!.path);
            case 'video':
              return await MediaFileService.saveVideo(file!.path);
            default:
              throw Exception(l10n.unsupportedMediaType);
          }
        },
        operationName: l10n
            .unifiedMediaImportSaveMedia(_getMediaTypeName(widget.mediaType)),
      );

      if (savedPath != null && mounted) {
        _updateProgressState(progress: 1.0, statusMessage: l10n.importComplete);

        _completeImport(savedPath);
      }
    } catch (e) {
      logDebug('相机导入失败: $e');
      if (mounted) {
        _showError('${_getCameraAction()}${l10n.failStatus}: $e');
      }
    }
  }

  /// 从网址导入
  Future<void> _importFromUrl() async {
    final TextEditingController urlController = TextEditingController();

    final String? url = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.enterMediaUrl(_getMediaTypeName(widget.mediaType))),
        content: TextField(
          controller: urlController,
          decoration: InputDecoration(
            hintText: l10n.enterMediaUrl(_getMediaTypeName(widget.mediaType)),
            border: const OutlineInputBorder(),
          ),
          keyboardType: TextInputType.url,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(urlController.text.trim()),
            child: Text(l10n.confirm),
          ),
        ],
      ),
    );

    if (!mounted || url == null || url.isEmpty) return;

    // Validate URL scheme
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context).invalidUrl)),
        );
      }
      return;
    }

    final cancelToken = lfm.LargeFileManager.createCancelToken();
    final downloadCancelToken = CancelToken();
    try {
      _updateProgressState(progress: 0.0, statusMessage: l10n.downloadingFile);
      setState(() {
        _isImporting = true;
        _cancelToken = cancelToken;
        _downloadCancelToken = downloadCancelToken;
      });

      // 使用内存保护下载文件
      final String? savedPath =
          await lfm.LargeFileManager.executeWithMemoryProtection<String?>(
        () async {
          return await _downloadMediaFromUrl(
              url, cancelToken, downloadCancelToken);
        },
        operationName: l10n.unifiedMediaImportDownloadMedia(
            _getMediaTypeName(widget.mediaType)),
      );

      if (savedPath != null && mounted && !cancelToken.isCancelled) {
        _updateProgressState(
          progress: 1.0,
          statusMessage: l10n.downloadComplete,
        );

        _completeImport(savedPath);
      }
    } catch (e) {
      if (cancelToken.isCancelled) return;
      logDebug('网址导入失败: $e');
      if (mounted) {
        _showError('${l10n.restoreFailed}: $e');
      }
    }
  }

  /// 取消导入
  void _cancelImport() {
    _cancelToken?.cancel();
    _downloadCancelToken?.cancel();
    _resetState();
  }

  /// 重置状态
  void _resetState() {
    if (mounted) {
      _progressNotifier.value = const _ImportProgressSnapshot();
      setState(() {
        _isImporting = false;
        _cancelToken = null;
        _downloadCancelToken = null;
      });
    }
  }

  /// 显示错误
  void _showError(String message) {
    _resetState();
    AppSnackBar.error(context, message);
  }

  /// 合并更新进度与状态（仅驱动局部 ValueListenableBuilder，不重建整个弹窗）
  void _updateProgressState({double? progress, String? statusMessage}) {
    if (!mounted) return;
    final current = _progressNotifier.value;
    final next = _ImportProgressSnapshot(
      progress: progress ?? current.progress,
      statusMessage: statusMessage ?? current.statusMessage,
    );
    if (next == current) return;
    UnifiedMediaImportDialog.progressUpdateCountForTesting++;
    _progressNotifier.value = next;
  }

  /// 更新进度
  void _updateProgress(double progress) {
    _updateProgressState(progress: progress);
  }

  void _completeImport(String savedPath) {
    if (!mounted) return;

    // 先写入编辑器，再关闭对话框，确保随后触发的保存包含该媒体。
    widget.onMediaImported(savedPath);
    Navigator.of(context).pop();
  }

  /// 更新状态消息
  void _updateStatus(String status) {
    _updateProgressState(statusMessage: status);
  }

  /// 获取媒体类型名称
  String _getMediaTypeName(String type) {
    switch (type) {
      case 'image':
        return l10n.mediaTypeImage;
      case 'video':
        return l10n.mediaTypeVideo;
      case 'audio':
        return l10n.mediaTypeAudio;
      default:
        return l10n.mediaTypeMedia;
    }
  }

  /// 获取支持的文件扩展名
  List<String> _getSupportedExtensions() {
    switch (widget.mediaType) {
      case 'image':
        return ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp'];
      case 'video':
        return ['mp4', 'mov', 'avi', 'mkv', 'webm', '3gp', 'm4v'];
      case 'audio':
        return ['mp3', 'wav', 'aac', 'm4a', 'ogg', 'flac'];
      default:
        return [];
    }
  }

  /// 是否显示相机选项
  bool _shouldShowCameraOption() {
    if (kIsWeb) return false;
    return widget.mediaType == 'image' || widget.mediaType == 'video';
  }

  /// 获取相机图标
  IconData _getCameraIcon() {
    switch (widget.mediaType) {
      case 'image':
        return Icons.camera_alt;
      case 'video':
        return Icons.videocam;
      default:
        return Icons.camera;
    }
  }

  /// 获取相机标题
  String _getCameraTitle() {
    switch (widget.mediaType) {
      case 'image':
        return l10n.takePhoto;
      case 'video':
        return l10n.recordVideo;
      default:
        return l10n.takePhoto;
    }
  }

  /// 获取相机动作
  String _getCameraAction() {
    switch (widget.mediaType) {
      case 'image':
        return l10n.takePhoto;
      case 'video':
        return l10n.recordVideo;
      default:
        return l10n.takePhoto;
    }
  }

  /// 获取导入提示
  String _getImportTips() {
    switch (widget.mediaType) {
      case 'image':
        return l10n.importTipsImage;
      case 'video':
        return l10n.importTipsVideo;
      case 'audio':
        return l10n.importTipsAudio;
      default:
        return l10n.importTipsDefault;
    }
  }

  /// 根据平台与类型返回更贴近系统的标题
  String _filePickTitle() {
    final typeName = _getMediaTypeName(widget.mediaType);
    if (!kIsWeb &&
        (Platform.isAndroid || Platform.isIOS) &&
        (widget.mediaType == 'image' || widget.mediaType == 'video')) {
      return l10n.selectFromGallery(typeName);
    }
    return l10n.selectFromFilesWithTypeName(typeName);
  }

  /// 从URL下载媒体文件
  Future<String?> _downloadMediaFromUrl(
    String url,
    lfm.CancelToken cancelToken,
    CancelToken downloadCancelToken,
  ) async {
    // Keep operation-local tokens: Cancel resets the dialog for a new import.
    cancelToken.throwIfCancelled();
    _updateStatus(l10n.connectingToServer);

    final fileName =
        '${DateTime.now().millisecondsSinceEpoch}_${path.basename(url)}';
    final tempFile = File(path.join(Directory.systemTemp.path, fileName));
    final dio = Dio();

    try {
      final output = await tempFile.open(mode: FileMode.write);
      try {
        final response = await dio.get<ResponseBody>(
          url,
          options: Options(responseType: ResponseType.stream),
          cancelToken: downloadCancelToken,
        );
        cancelToken.throwIfCancelled();

        // Content-Length still describes compressed bytes when HttpClient
        // automatically decodes gzip. Use it only for unencoded progress.
        final total =
            response.headers.value(Headers.contentEncodingHeader) == null
                ? int.tryParse(
                        response.headers.value(Headers.contentLengthHeader) ??
                            '') ??
                    -1
                : -1;
        var received = 0;
        var lastUiUpdateMs = 0;
        final downloadStopwatch = Stopwatch()..start();
        await for (final chunk in response.data!.stream) {
          cancelToken.throwIfCancelled();
          if (chunk.length > _maxUrlDownloadBytes - received) {
            throw Exception(
                l10n.mediaUrlTooLarge(_maxUrlDownloadBytes ~/ (1024 * 1024)));
          }
          await output.writeFrom(chunk);
          received += chunk.length;
          cancelToken.throwIfCancelled();

          // 将进度与已下载体积合并为单次节流更新，避免每网络分片触发重绘风暴
          final elapsedMs = downloadStopwatch.elapsedMilliseconds;
          if (elapsedMs - lastUiUpdateMs >= _downloadProgressThrottleMs) {
            lastUiUpdateMs = elapsedMs;
            final nextProgress = total > 0
                ? (received / total).clamp(0.0, 1.0) * 0.8
                : _progressNotifier.value.progress;
            _updateProgressState(
              progress: nextProgress,
              statusMessage:
                  '${l10n.downloadingFile} ${(received / 1024 / 1024).toStringAsFixed(1)}MB',
            );
          }
        }
        // 流下载正常完成后执行单次刷盘，保证持久化重命名前数据完整落盘
        await output.flush();
      } finally {
        await output.close();
      }

      cancelToken.throwIfCancelled();
      _updateProgressState(progress: 0.9, statusMessage: l10n.savingFile);

      final savedPath = await MediaFileService.importDownloadedMedia(
        tempFile.path,
        mediaType: widget.mediaType,
        onProgress: (progress) => _updateProgress(0.9 + progress * 0.1),
        onStatusUpdate: (status) {
          if (!cancelToken.isCancelled) _updateStatus(status);
        },
        cancelToken: cancelToken,
      );
      if (cancelToken.isCancelled && savedPath != null) {
        await File(savedPath).delete();
      }
      cancelToken.throwIfCancelled();
      return savedPath;
    } catch (e) {
      // Stop the active response even if rejection happened between chunks.
      downloadCancelToken.cancel();
      rethrow;
    } finally {
      dio.close(force: true);
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (e) {
        logDebug('清理临时文件失败: $e');
      }
    }
  }
}
