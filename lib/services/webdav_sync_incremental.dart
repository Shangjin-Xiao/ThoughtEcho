part of 'webdav_sync_service.dart';

/// 后台 Isolate 执行的 ZIP 打包与自检参数。
class _PackZipRequest {
  const _PackZipRequest({
    required this.jsonBytes,
    this.deterministic = false,
  });

  final Uint8List jsonBytes;
  final bool deterministic;
}

/// 在后台 Isolate 中将 JSON 字节打包为 `backup_data.json` ZIP 并执行 32 MiB 上限与条目自检。
Uint8List _packAndVerifySyncJsonBytesInIsolate(_PackZipRequest request) {
  final jsonBytes = request.jsonBytes;
  if (jsonBytes.length > WebDAVSyncService._maxRemoteSyncBytes) {
    throw _RemoteSyncSizeLimitException(
      '本地同步数据超过 32 MiB 上限，已中止上传以防损坏云端备份',
    );
  }
  final archiveFile = ArchiveFile(
    'backup_data.json',
    jsonBytes.length,
    jsonBytes,
  );
  if (request.deterministic) {
    archiveFile
      ..lastModTime = 0
      ..mode = WebDAVSyncService._deterministicArchiveFileMode;
  }
  final archive = Archive()..addFile(archiveFile);
  final encoded = ZipEncoder().encode(archive);
  final zipBytes = Uint8List.fromList(encoded);
  if (zipBytes.length > WebDAVSyncService._maxRemoteSyncBytes) {
    throw _RemoteSyncSizeLimitException(
      '本地同步压缩包超过 32 MiB 上限，已中止上传',
    );
  }
  // 解压结构自检，防止损坏包流出到云端
  WebDAVSyncService._validateZipHasBoundedBackupData(zipBytes);
  return zipBytes;
}

/// 在后台 Isolate 中解压并校验任意增量包或单域基线分片（独立执行 32 MiB 上限）。
Map<String, dynamic> _decodeAndValidateFlexibleSyncZipInIsolate(
  List<int> bytes,
) {
  final jsonBytes = WebDAVSyncService._decompressSyncZipJsonBytes(bytes);
  final Object? decoded;
  try {
    decoded = json.decode(utf8.decode(jsonBytes));
  } catch (e) {
    throw _CorruptedRemoteSyncFileException('同步包不是有效 JSON ($e)');
  }
  if (decoded is! Map<String, dynamic>) {
    throw const _CorruptedRemoteSyncFileException('同步包根节点不是 JSON 对象');
  }
  WebDAVSyncService._validateFlexibleSyncPayload(decoded);
  return decoded;
}

extension _WebDAVIncrementalSync on WebDAVSyncService {
  static const String _manifestScopeKey = 'webdav_manifest_scope';
  static const String _manifestEtagKey = 'webdav_manifest_etag';
  static const String _manifestIdKey = 'webdav_manifest_id';
  static const String _manifestRevisionKey = 'webdav_manifest_revision';
  static const String _lastManifestJsonKey = 'webdav_last_manifest_json';
  static const String _appliedDeltaIdsKey = 'webdav_applied_delta_ids';
  static const String _appliedBaselineFilesKey =
      'webdav_applied_baseline_files';
  static const String _syncedNotesSeqKey = 'webdav_synced_seq_notes';
  static const String _syncedChatSeqKey = 'webdav_synced_seq_chat';
  static const String _syncedMemorySeqKey = 'webdav_synced_seq_memory';
  static const String _verifiedDirsUrlKey = 'webdav_verified_dirs_url';
  static const String _hasPendingMediaKey = 'webdav_has_pending_media';
  static const String _stagedDeltaMetaKey = 'webdav_staged_delta_meta';
  static const String _deviceIdKey = 'webdav_device_id';
  static const String _stagedSyncDirName = 'webdav_staged_sync';

  static const int _defaultCompactionDeltaCount = 20;
  static const int _defaultCompactionDeltaBytes = 4 * 1024 * 1024;
  static const int _defaultBaselineMaxShardJsonBytes = 8 * 1024 * 1024;

  String _currentRemoteScopeKey() {
    return MediaFingerprintCache.buildRemoteScope(
          serverUrl: _url,
          username: _username,
        ) ??
        '$_url|$_username';
  }

  Future<String> _getOrCreateDeviceId() async {
    final existing = _mmkv.getString(_deviceIdKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final created = const Uuid().v4();
    await _mmkv.setString(_deviceIdKey, created);
    return created;
  }

  ThreeDomainWatermarks _loadSyncedWatermarks() {
    return ThreeDomainWatermarks(
      notesSeq: _mmkv.getInt(_syncedNotesSeqKey) ?? 0,
      chatSeq: _mmkv.getInt(_syncedChatSeqKey) ?? 0,
      memorySeq: _mmkv.getInt(_syncedMemorySeqKey) ?? 0,
    );
  }

  Future<void> _saveSyncedWatermarks(ThreeDomainWatermarks watermarks) async {
    await _mmkv.setInt(_syncedNotesSeqKey, watermarks.notesSeq);
    await _mmkv.setInt(_syncedChatSeqKey, watermarks.chatSeq);
    await _mmkv.setInt(_syncedMemorySeqKey, watermarks.memorySeq);
  }

  Set<String> _loadStringSet(String key) {
    final raw = _mmkv.getString(key);
    if (raw == null || raw.isEmpty) return <String>{};
    try {
      final decoded = json.decode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toSet();
      }
    } catch (_) {}
    return <String>{};
  }

  Future<void> _saveStringSet(String key, Set<String> values) async {
    await _mmkv.setString(key, json.encode(values.toList(growable: false)));
  }

  Future<ThreeDomainWatermarks> _readCurrentLocalWatermarks(
    Database localDb,
  ) async {
    final notesSeq =
        await SyncChangeLogService.getCurrentNotesWatermark(localDb);
    final chatSeq =
        await _assistantDataSync?.getCurrentChatSyncWatermark() ?? 0;
    final memorySeq =
        await _assistantDataSync?.getCurrentMemorySyncWatermark() ?? 0;
    return ThreeDomainWatermarks(
      notesSeq: notesSeq,
      chatSeq: chatSeq,
      memorySeq: memorySeq,
    );
  }

  Future<void> _resetIncrementalSyncStateForScope(String scopeKey) async {
    await _clearStagedDelta();
    await _mmkv.setString(_manifestScopeKey, scopeKey);
    await _mmkv.remove(_manifestEtagKey);
    await _mmkv.remove(_manifestIdKey);
    await _mmkv.remove(_manifestRevisionKey);
    await _mmkv.remove(_lastManifestJsonKey);
    await _mmkv.remove(_appliedDeltaIdsKey);
    await _mmkv.remove(_appliedBaselineFilesKey);
    await _mmkv.remove(_syncedNotesSeqKey);
    await _mmkv.remove(_syncedChatSeqKey);
    await _mmkv.remove(_syncedMemorySeqKey);
    await _mmkv.remove(_verifiedDirsUrlKey);
    await _mmkv.remove(_hasPendingMediaKey);
  }

  Future<Directory> _ensureStagedSyncDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, _stagedSyncDirName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<WebDAVStagedDeltaMeta?> _loadValidStagedDelta(String scopeKey) async {
    final meta = WebDAVStagedDeltaMeta.tryParseJson(
      _mmkv.getString(_stagedDeltaMetaKey),
    );
    if (meta == null) return null;
    if (meta.scopeKey != scopeKey) {
      await _clearStagedDelta();
      return null;
    }
    final zipFile = File(meta.localZipPath);
    if (!await zipFile.exists()) {
      await _mmkv.remove(_stagedDeltaMetaKey);
      return null;
    }
    try {
      final actualSha = (await sha256.bind(zipFile.openRead()).first)
          .toString()
          .toLowerCase();
      if (actualSha != meta.sha256) {
        await _clearStagedDelta();
        return null;
      }
      return meta;
    } catch (_) {
      await _clearStagedDelta();
      return null;
    }
  }

  Future<void> _clearStagedDelta() async {
    final meta = WebDAVStagedDeltaMeta.tryParseJson(
      _mmkv.getString(_stagedDeltaMetaKey),
    );
    await _mmkv.remove(_stagedDeltaMetaKey);
    if (meta != null) {
      try {
        final file = File(meta.localZipPath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  bool get _hasPendingStagedUpload =>
      WebDAVStagedDeltaMeta.tryParseJson(
          _mmkv.getString(_stagedDeltaMetaKey)) !=
      null;

  Future<void> _ensureIncrementalRemoteDirectories(Dio dio) async {
    if (_mmkv.getString(_verifiedDirsUrlKey) == _url) {
      return;
    }
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/baselines/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/deltas/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/media/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/media/images/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/media/videos/');
    await _ensureDirectoryExists(dio, '${_url}thoughtecho/media/audios/');
    await _mmkv.setString(_verifiedDirsUrlKey, _url);
  }

  Future<void> _persistAlignedManifestState({
    required String scopeKey,
    required WebDAVSyncManifest manifest,
    required String? etag,
    required Set<String> appliedBaselineFiles,
    required Set<String> appliedDeltaIds,
    required ThreeDomainWatermarks watermarks,
  }) async {
    await _mmkv.setString(_manifestScopeKey, scopeKey);
    if (etag != null && etag.isNotEmpty) {
      await _mmkv.setString(_manifestEtagKey, etag);
    } else {
      await _mmkv.remove(_manifestEtagKey);
    }
    await _mmkv.setString(_manifestIdKey, manifest.manifestId);
    await _mmkv.setInt(_manifestRevisionKey, manifest.revision);
    await _mmkv.setString(_lastManifestJsonKey, manifest.encodeJson());
    await _saveStringSet(_appliedBaselineFilesKey, appliedBaselineFiles);
    await _saveStringSet(_appliedDeltaIdsKey, appliedDeltaIds);
    await _saveSyncedWatermarks(watermarks);
  }

  /// 上传清单文件并执行前置条件锁与弱 ETag 二次归属校验。
  ///
  /// 返回上传后最新可用的远端 ETag；若遇 HTTP 409 / 412 冲突则返回 `null`（调用方需拉取重对齐）。
  Future<({bool conflict, String? etag})> _putManifestWithCondition(
    Dio dio,
    String manifestUrl,
    WebDAVSyncManifest manifest, {
    required _RemoteSyncFileMetadata currentRemoteMeta,
  }) async {
    final encoded = utf8.encode(manifest.encodeJson());
    final expectedSha = sha256.convert(encoded).toString().toLowerCase();
    final headers = <String, Object>{
      Headers.contentTypeHeader: 'application/json; charset=utf-8',
      Headers.contentLengthHeader: encoded.length,
    };
    if (currentRemoteMeta.exists) {
      if (currentRemoteMeta.etag != null &&
          currentRemoteMeta.etag!.isNotEmpty) {
        headers['If-Match'] = currentRemoteMeta.etag!;
      } else if (currentRemoteMeta.lastModified != null &&
          currentRemoteMeta.lastModified!.isNotEmpty) {
        headers['If-Unmodified-Since'] = currentRemoteMeta.lastModified!;
      }
    } else {
      headers['If-None-Match'] = '*';
    }

    try {
      final response = await dio.put<void>(
        manifestUrl,
        data: Stream<List<int>>.fromIterable(<List<int>>[encoded]),
        options: Options(headers: headers),
      );
      var nextEtag = response.headers.value('etag')?.trim();
      final isStrongEtag =
          MediaFingerprintCache.cleanStrongEtag(nextEtag) != null;
      if (!isStrongEtag) {
        // 弱 ETag 或缺失 ETag 服务：执行上传后长度与 SHA-256 二次归属核验，防止并发写丢更新
        final verifyRes = await dio.get<List<int>>(
          manifestUrl,
          options: Options(responseType: ResponseType.bytes),
        );
        final verifyBytes = verifyRes.data;
        if (verifyRes.statusCode != 200 || verifyBytes == null) {
          return (conflict: true, etag: null);
        }
        if (verifyBytes.length != encoded.length) {
          return (conflict: true, etag: null);
        }
        final actualSha = sha256.convert(verifyBytes).toString().toLowerCase();
        if (actualSha != expectedSha) {
          return (conflict: true, etag: null);
        }
        final verifiedEtag = verifyRes.headers.value('etag')?.trim();
        if (verifiedEtag != null && verifiedEtag.isNotEmpty) {
          nextEtag = verifiedEtag;
        } else {
          final probed = await _getRemoteSyncFileMetadata(dio, manifestUrl);
          nextEtag = probed.etag;
        }
      }
      return (
        conflict: false,
        etag: (nextEtag != null && nextEtag.isNotEmpty) ? nextEtag : null,
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 409 || code == 412) {
        return (conflict: true, etag: null);
      }
      rethrow;
    }
  }

  Future<WebDAVSyncManifest> _downloadManifest(
    Dio dio,
    String manifestUrl,
  ) async {
    final res = await dio.get<List<int>>(
      manifestUrl,
      options: Options(responseType: ResponseType.bytes),
    );
    if (res.statusCode != 200 || res.data == null) {
      throw StateError('下载云端同步清单失败 (${res.statusCode})');
    }
    final bytes = res.data!;
    if (bytes.length > WebDAVSyncService._maxRemoteSyncBytes) {
      throw _RemoteSyncSizeLimitException('云端同步清单超过体积限制');
    }
    return WebDAVSyncManifest.parseJson(utf8.decode(bytes));
  }

  Future<Map<String, dynamic>> _downloadAndDecodePackage(
    Dio dio,
    String packageUrl, {
    required String expectedSha256,
  }) async {
    final cancelToken = CancelToken();
    final res = await dio.get<List<int>>(
      packageUrl,
      cancelToken: cancelToken,
      options: Options(responseType: ResponseType.bytes),
      onReceiveProgress: (received, total) {
        if (received > WebDAVSyncService._maxRemoteSyncBytes ||
            total > WebDAVSyncService._maxRemoteSyncBytes) {
          cancelToken.cancel('WebDAV package exceeds 32 MiB limit');
        }
      },
    );
    if (res.statusCode != 200 || res.data == null) {
      throw StateError('下载云端同步分片/增量包失败 (${res.statusCode})');
    }
    final bytes = res.data!;
    if (bytes.length > WebDAVSyncService._maxRemoteSyncBytes) {
      throw _RemoteSyncSizeLimitException();
    }
    final expectedLen = _contentLengthFromHeaders(res.headers);
    if (expectedLen != null && expectedLen != bytes.length) {
      throw StateError('云端同步包下载不完整，期望 $expectedLen 字节，实际 ${bytes.length} 字节');
    }
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (actualSha != expectedSha256.toLowerCase()) {
      throw StateError('云端同步包 SHA-256 校验不一致');
    }
    return compute(_decodeAndValidateFlexibleSyncZipInIsolate, bytes);
  }

  Future<Map<String, List<WebDAVBaselineShardRef>>>
      _buildAndUploadShardedBaselines(
    Dio dio, {
    required Database uploadDb,
    required Directory workDir,
    Map<String, dynamic>? preservedRemoteAgentMemory,
    List<WebDAVBaselineShardRef>? preservedRemoteMemoryShards,
  }) async {
    final maxShardJsonBytes =
        WebDAVSyncService.baselineMaxShardJsonBytesForTesting ??
            _defaultBaselineMaxShardJsonBytes;
    final baselinesDirUrl = '${_url}thoughtecho/baselines/';
    await _ensureDirectoryExists(dio, baselinesDirUrl);

    final notesRefs = <WebDAVBaselineShardRef>[];
    final notesExport =
        await SyncChangeLogService.exportNotesBaselineShardJsonFiles(
      uploadDb,
      workDir,
      maxShardJsonBytes: maxShardJsonBytes,
    );
    for (var i = 0; i < notesExport.files.length; i++) {
      final rawFile = notesExport.files[i];
      try {
        final rawBytes = await rawFile.readAsBytes();
        final zipBytes = await compute(
          _packAndVerifySyncJsonBytesInIsolate,
          _PackZipRequest(jsonBytes: rawBytes, deterministic: true),
        );
        final shaHex = sha256.convert(zipBytes).toString().toLowerCase();
        final fileName = 'notes_shard_$shaHex.zip';
        await dio.put<void>(
          '$baselinesDirUrl$fileName',
          data: Stream<List<int>>.fromIterable(<List<int>>[zipBytes]),
          options: Options(
            headers: <String, Object>{
              Headers.contentTypeHeader: 'application/zip',
              Headers.contentLengthHeader: zipBytes.length,
            },
          ),
        );
        notesRefs.add(
          WebDAVBaselineShardRef(
            domain: WebDAVSyncManifest.domainNotes,
            file: fileName,
            sha256: shaHex,
            compressedBytes: zipBytes.length,
            uncompressedBytes: rawBytes.length,
            shardIndex: i,
          ),
        );
      } finally {
        if (await rawFile.exists()) {
          await rawFile.delete();
        }
      }
    }

    final chatRefs = <WebDAVBaselineShardRef>[];
    final assistantSync = _assistantDataSync;
    if (assistantSync != null) {
      // 1) 会话元信息与墓碑头片（不含内联消息，确保小巧）
      final chatHeaderFile =
          File(p.join(workDir.path, 'chat_baseline_head.json'));
      final headerSink = chatHeaderFile.openWrite(encoding: utf8);
      try {
        headerSink.write('{"chat":');
        await assistantSync.exportChatSectionStreaming(
          headerSink,
          includeInlineMessages: false,
        );
        headerSink.write('}');
        await headerSink.flush();
      } finally {
        await headerSink.close();
      }
      try {
        final headBytes = await chatHeaderFile.readAsBytes();
        final headZip = await compute(
          _packAndVerifySyncJsonBytesInIsolate,
          _PackZipRequest(jsonBytes: headBytes, deterministic: true),
        );
        final headSha = sha256.convert(headZip).toString().toLowerCase();
        final headName = 'chat_shard_$headSha.zip';
        await dio.put<void>(
          '$baselinesDirUrl$headName',
          data: Stream<List<int>>.fromIterable(<List<int>>[headZip]),
          options: Options(
            headers: <String, Object>{
              Headers.contentTypeHeader: 'application/zip',
              Headers.contentLengthHeader: headZip.length,
            },
          ),
        );
        chatRefs.add(
          WebDAVBaselineShardRef(
            domain: WebDAVSyncManifest.domainChat,
            file: headName,
            sha256: headSha,
            compressedBytes: headZip.length,
            uncompressedBytes: headBytes.length,
            shardIndex: 0,
          ),
        );
      } finally {
        if (await chatHeaderFile.exists()) {
          await chatHeaderFile.delete();
        }
      }

      // 2) 对话消息按游标切分的受预算分片
      final msgShardFiles = await assistantSync.exportChatMessageShardJsonFiles(
        workDir,
        maxShardJsonBytes: maxShardJsonBytes,
      );
      for (var i = 0; i < msgShardFiles.length; i++) {
        final rawFile = msgShardFiles[i];
        try {
          final rawStr = await rawFile.readAsString();
          final wrappedBytes = Uint8List.fromList(
            utf8.encode('{"chat":$rawStr}'),
          );
          final zipBytes = await compute(
            _packAndVerifySyncJsonBytesInIsolate,
            _PackZipRequest(jsonBytes: wrappedBytes, deterministic: true),
          );
          final shaHex = sha256.convert(zipBytes).toString().toLowerCase();
          final fileName = 'chat_shard_$shaHex.zip';
          await dio.put<void>(
            '$baselinesDirUrl$fileName',
            data: Stream<List<int>>.fromIterable(<List<int>>[zipBytes]),
            options: Options(
              headers: <String, Object>{
                Headers.contentTypeHeader: 'application/zip',
                Headers.contentLengthHeader: zipBytes.length,
              },
            ),
          );
          chatRefs.add(
            WebDAVBaselineShardRef(
              domain: WebDAVSyncManifest.domainChat,
              file: fileName,
              sha256: shaHex,
              compressedBytes: zipBytes.length,
              uncompressedBytes: wrappedBytes.length,
              shardIndex: i + 1,
            ),
          );
        } finally {
          if (await rawFile.exists()) {
            await rawFile.delete();
          }
        }
      }
    }

    final memoryRefs = <WebDAVBaselineShardRef>[];
    if (assistantSync != null && assistantSync.isMemoryEnabled) {
      final encodedMemory = await assistantSync.encodeMemorySectionIfEnabled();
      if (encodedMemory != null && encodedMemory.isNotEmpty) {
        final wrappedBytes = Uint8List.fromList(
          utf8.encode('{"agent_memory":$encodedMemory}'),
        );
        final zipBytes = await compute(
          _packAndVerifySyncJsonBytesInIsolate,
          _PackZipRequest(jsonBytes: wrappedBytes, deterministic: true),
        );
        final shaHex = sha256.convert(zipBytes).toString().toLowerCase();
        final fileName = 'memory_shard_$shaHex.zip';
        await dio.put<void>(
          '$baselinesDirUrl$fileName',
          data: Stream<List<int>>.fromIterable(<List<int>>[zipBytes]),
          options: Options(
            headers: <String, Object>{
              Headers.contentTypeHeader: 'application/zip',
              Headers.contentLengthHeader: zipBytes.length,
            },
          ),
        );
        memoryRefs.add(
          WebDAVBaselineShardRef(
            domain: WebDAVSyncManifest.domainMemory,
            file: fileName,
            sha256: shaHex,
            compressedBytes: zipBytes.length,
            uncompressedBytes: wrappedBytes.length,
            shardIndex: 0,
          ),
        );
      }
    } else if (preservedRemoteMemoryShards != null &&
        preservedRemoteMemoryShards.isNotEmpty) {
      // 本机关闭长期记忆时无损保留云端既有记忆基线分片引用
      memoryRefs.addAll(preservedRemoteMemoryShards);
    } else if (preservedRemoteAgentMemory != null) {
      final wrappedBytes = Uint8List.fromList(
        utf8.encode(
          json.encode(<String, dynamic>{
            'agent_memory': preservedRemoteAgentMemory,
          }),
        ),
      );
      final zipBytes = await compute(
        _packAndVerifySyncJsonBytesInIsolate,
        _PackZipRequest(jsonBytes: wrappedBytes, deterministic: true),
      );
      final shaHex = sha256.convert(zipBytes).toString().toLowerCase();
      final fileName = 'memory_shard_$shaHex.zip';
      await dio.put<void>(
        '$baselinesDirUrl$fileName',
        data: Stream<List<int>>.fromIterable(<List<int>>[zipBytes]),
        options: Options(
          headers: <String, Object>{
            Headers.contentTypeHeader: 'application/zip',
            Headers.contentLengthHeader: zipBytes.length,
          },
        ),
      );
      memoryRefs.add(
        WebDAVBaselineShardRef(
          domain: WebDAVSyncManifest.domainMemory,
          file: fileName,
          sha256: shaHex,
          compressedBytes: zipBytes.length,
          uncompressedBytes: wrappedBytes.length,
          shardIndex: 0,
        ),
      );
    }

    return <String, List<WebDAVBaselineShardRef>>{
      WebDAVSyncManifest.domainNotes: notesRefs,
      WebDAVSyncManifest.domainChat: chatRefs,
      WebDAVSyncManifest.domainMemory: memoryRefs,
    };
  }

  Future<({bool anyNotesChanged, int conflictCount})> _mergeDownloadedPayloads({
    required DatabaseService dbService,
    required List<Map<String, dynamic>> notesPayloads,
    required List<Map<String, dynamic>> chatPayloads,
    required List<Map<String, dynamic>> memoryPayloads,
  }) async {
    var anyNotesChanged = false;
    var totalConflicts = 0;

    // 1. 笔记域（含冲突检测与 LWW 合并）
    for (final payload in notesPayloads) {
      if (_lastSyncTime.isNotEmpty) {
        totalConflicts += await _detectAndCloneConflicts(
          dbService,
          payload,
          _lastSyncTime,
        );
      }
      final report = await dbService.importDataWithLWWMerge(
        payload,
        sourceDevice: 'WebDAV_Cloud',
      );
      if (report.hasErrors) {
        throw StateError('云端笔记增量合并失败: ${report.errors.join('; ')}');
      }
      if (report.hasAnyNoteDomainChanges) {
        anyNotesChanged = true;
      }
    }
    if (anyNotesChanged || totalConflicts > 0) {
      dbService.refreshQuotes();
    }

    // 2. 对话域
    if (_assistantDataSync != null) {
      for (final payload in chatPayloads) {
        await _assistantDataSync!.mergeSections(
          <String, dynamic>{'chat': payload['chat']},
          throwOnError: true,
        );
      }

      // 3. 长期记忆域（本机关闭记忆时由 AssistantDataSyncService 跳过且不触碰记忆库）
      if (_assistantDataSync!.isMemoryEnabled) {
        for (final payload in memoryPayloads) {
          await _assistantDataSync!.mergeSections(
            <String, dynamic>{'agent_memory': payload['agent_memory']},
            throwOnError: true,
          );
        }
      }
    }

    return (anyNotesChanged: anyNotesChanged, conflictCount: totalConflicts);
  }

  /// 增量清单同步主流程（支持零流量短路、暂存直传续传、旧版只读引导、分片基线与滚动归并）。
  Future<void> _executeIncrementalManifestSync({
    required DatabaseService dbService,
    required Database localDb,
    required Dio dio,
    required bool skipMedia,
    required Future<Directory> Function() ensureWorkDir,
  }) async {
    final scopeKey = _currentRemoteScopeKey();
    final savedScope = _mmkv.getString(_manifestScopeKey);
    if (savedScope != null && savedScope != scopeKey) {
      await _resetIncrementalSyncStateForScope(scopeKey);
    }

    final deviceId = await _getOrCreateDeviceId();
    final manifestUrl =
        '${_url}thoughtecho/${WebDAVSyncManifest.remoteFileName}';
    final baselinesDirUrl = '${_url}thoughtecho/baselines/';
    final deltasDirUrl = '${_url}thoughtecho/deltas/';

    final preSyncWatermarks = await _readCurrentLocalWatermarks(localDb);
    final syncedWatermarks = _loadSyncedWatermarks();
    final savedManifestEtag = _mmkv.getString(_manifestEtagKey);
    final savedManifestId = _mmkv.getString(_manifestIdKey);
    final hasPendingMedia = _mmkv.getBool(_hasPendingMediaKey) ?? false;
    var stagedMeta = await _loadValidStagedDelta(scopeKey);

    // 1. 单次清单元数据探测
    var manifestMeta = await _getRemoteSyncFileMetadata(dio, manifestUrl);

    // 2. 零流量短路：云端清单 ETag 未变 + 本机三域水位无推进 + 无暂存包 + 无待重试媒体
    final hasLocalAdvance =
        preSyncWatermarks.hasAnyAdvanceBeyond(syncedWatermarks);
    if (manifestMeta.exists &&
        savedManifestEtag != null &&
        savedManifestEtag.isNotEmpty &&
        manifestMeta.etag != null &&
        manifestMeta.etag == savedManifestEtag &&
        stagedMeta == null &&
        !hasLocalAdvance &&
        !hasPendingMedia) {
      logDebug('WebDAV 清单 ETag 与三域水位完全一致，执行零流量短路返回',
          source: 'WebDAVSyncService');
      _syncStatus = WebDAVSyncStatus.success;
      _lastSyncError = '';
      _pendingSyncRetryCount = 0;
      await _mmkv.setString('webdav_sync_status', 'success');
      await _mmkv.setString('webdav_last_sync_error', '');
      return;
    }

    // 3. 暂存包免重导直传续传：后台 HTTP 5xx 切回前台后，若云端清单版本未变则直接续传暂存包
    if (stagedMeta != null &&
        manifestMeta.exists &&
        stagedMeta.expectedManifestEtag != null &&
        manifestMeta.etag != null &&
        manifestMeta.etag == stagedMeta.expectedManifestEtag) {
      final cachedManifestRaw = _mmkv.getString(_lastManifestJsonKey);
      if (cachedManifestRaw != null && cachedManifestRaw.isNotEmpty) {
        try {
          final cachedManifest =
              WebDAVSyncManifest.parseJson(cachedManifestRaw);
          if (cachedManifest.manifestId == stagedMeta.expectedManifestId &&
              cachedManifest.revision == stagedMeta.expectedManifestRevision) {
            logInfo('检测到已校验暂存增量包且云端清单未变，直接免重导续传', source: 'WebDAVSyncService');
            final stagedFile = File(stagedMeta.localZipPath);
            final stagedLen = await stagedFile.length();
            await dio.put<void>(
              '$deltasDirUrl${stagedMeta.fileName}',
              data: stagedFile.openRead(),
              options: Options(
                headers: <String, Object>{
                  Headers.contentTypeHeader: 'application/zip',
                  Headers.contentLengthHeader: stagedLen,
                },
              ),
            );
            final updatedManifest = cachedManifest.copyWith(
              revision: cachedManifest.revision + 1,
              updatedAt: DateTime.now().toUtc().toIso8601String(),
              updatedByDevice: deviceId,
              deltas: <WebDAVDeltaEntry>[
                ...cachedManifest.deltas,
                stagedMeta.toDeltaEntry(deviceId),
              ],
            );
            final putResult = await _putManifestWithCondition(
              dio,
              manifestUrl,
              updatedManifest,
              currentRemoteMeta: manifestMeta,
            );
            if (!putResult.conflict) {
              final appliedBaselineFiles =
                  _loadStringSet(_appliedBaselineFilesKey);
              final appliedDeltaIds = _loadStringSet(_appliedDeltaIdsKey)
                ..add(stagedMeta.deltaId);
              await _clearStagedDelta();
              await _persistAlignedManifestState(
                scopeKey: scopeKey,
                manifest: updatedManifest,
                etag: putResult.etag,
                appliedBaselineFiles: appliedBaselineFiles,
                appliedDeltaIds: appliedDeltaIds,
                watermarks: stagedMeta.targetWatermarks,
              );
              if (preSyncWatermarks
                  .hasAnyAdvanceBeyond(stagedMeta.targetWatermarks)) {
                _hasPendingSync = true;
              }
              await _finalizeSyncSuccess(
                mediaFailureCount: 0,
                skipMedia: skipMedia,
              );
              return;
            }
            // 若清单出现 409/412 并发冲突，则回落到下方增量拉取与重对齐分支
            manifestMeta = await _getRemoteSyncFileMetadata(dio, manifestUrl);
          }
        } catch (e) {
          if (e is DioException) {
            rethrow;
          }
          logDebug('暂存直传前置状态不匹配，回退至增量重对齐: $e', source: 'WebDAVSyncService');
        }
      }
    }

    await _ensureIncrementalRemoteDirectories(dio);

    // 4. 旧版平滑引导路径：云端尚无 sync_manifest.json
    if (!manifestMeta.exists) {
      await _bootstrapManifestFromLegacyOrLocal(
        dio: dio,
        dbService: dbService,
        localDb: localDb,
        scopeKey: scopeKey,
        deviceId: deviceId,
        manifestUrl: manifestUrl,
        skipMedia: skipMedia,
        ensureWorkDir: ensureWorkDir,
      );
      return;
    }

    // 5. 常规增量同步：拉取清单 → 拉取未应用的基线分片与增量包 → 三域顺序合并 → 仅导出并推送本地脏域增量
    var remoteManifest = await _downloadManifest(dio, manifestUrl);
    var appliedBaselineFiles = _loadStringSet(_appliedBaselineFilesKey);
    var appliedDeltaIds = _loadStringSet(_appliedDeltaIdsKey);
    if (savedManifestId != remoteManifest.manifestId) {
      appliedBaselineFiles = <String>{};
      appliedDeltaIds = <String>{};
    }

    // 合并前快照本地脏实体，防止合并远端变更触发本地触发器后误把远端数据再次回推
    final preMergeNotesDirty =
        preSyncWatermarks.notesSeq > syncedWatermarks.notesSeq
            ? await SyncChangeLogService.collectDirtyNotesEntitiesSince(
                localDb,
                syncedWatermarks.notesSeq,
              )
            : null;
    final hadLocalNotesDirty = preMergeNotesDirty != null &&
        (preMergeNotesDirty.quoteIds.isNotEmpty ||
            preMergeNotesDirty.categoryIds.isNotEmpty ||
            preMergeNotesDirty.tombstoneIds.isNotEmpty);
    final hadLocalChatDirty =
        preSyncWatermarks.chatSeq > syncedWatermarks.chatSeq;
    final hadLocalMemoryDirty =
        preSyncWatermarks.memorySeq > syncedWatermarks.memorySeq &&
            (_assistantDataSync?.isMemoryEnabled ?? false);

    // 收集并下载未应用的基线分片与增量包（写入任何本地库前完成 SHA-256 与 32 MiB 校验）
    final notesPayloads = <Map<String, dynamic>>[];
    final chatPayloads = <Map<String, dynamic>>[];
    final memoryPayloads = <Map<String, dynamic>>[];
    final newlyAppliedBaselines = <String>{};
    final newlyAppliedDeltas = <String>{};

    for (final shard
        in remoteManifest.shardsForDomain(WebDAVSyncManifest.domainNotes)) {
      if (appliedBaselineFiles.contains(shard.file)) continue;
      final payload = await _downloadAndDecodePackage(
        dio,
        '$baselinesDirUrl${shard.file}',
        expectedSha256: shard.sha256,
      );
      notesPayloads.add(payload);
      newlyAppliedBaselines.add(shard.file);
    }
    for (final shard
        in remoteManifest.shardsForDomain(WebDAVSyncManifest.domainChat)) {
      if (appliedBaselineFiles.contains(shard.file)) continue;
      final payload = await _downloadAndDecodePackage(
        dio,
        '$baselinesDirUrl${shard.file}',
        expectedSha256: shard.sha256,
      );
      chatPayloads.add(payload);
      newlyAppliedBaselines.add(shard.file);
    }
    if (_assistantDataSync?.isMemoryEnabled ?? false) {
      for (final shard
          in remoteManifest.shardsForDomain(WebDAVSyncManifest.domainMemory)) {
        if (appliedBaselineFiles.contains(shard.file)) continue;
        final payload = await _downloadAndDecodePackage(
          dio,
          '$baselinesDirUrl${shard.file}',
          expectedSha256: shard.sha256,
        );
        memoryPayloads.add(payload);
        newlyAppliedBaselines.add(shard.file);
      }
    }

    for (final delta in remoteManifest.deltas) {
      if (appliedDeltaIds.contains(delta.id)) continue;
      final payload = await _downloadAndDecodePackage(
        dio,
        '$deltasDirUrl${delta.file}',
        expectedSha256: delta.sha256,
      );
      if (delta.domains.contains(WebDAVSyncManifest.domainNotes)) {
        notesPayloads.add(payload);
      }
      if (delta.domains.contains(WebDAVSyncManifest.domainChat)) {
        chatPayloads.add(payload);
      }
      if (delta.domains.contains(WebDAVSyncManifest.domainMemory) &&
          (_assistantDataSync?.isMemoryEnabled ?? false)) {
        memoryPayloads.add(payload);
      }
      newlyAppliedDeltas.add(delta.id);
    }

    // 固定顺序合并：笔记 → 对话 → 长期记忆
    final mergeResult = await _mergeDownloadedPayloads(
      dbService: dbService,
      notesPayloads: notesPayloads,
      chatPayloads: chatPayloads,
      memoryPayloads: memoryPayloads,
    );
    _lastConflictCount = mergeResult.conflictCount;

    appliedBaselineFiles.addAll(newlyAppliedBaselines);
    appliedDeltaIds.addAll(newlyAppliedDeltas);

    // 同步媒体附件（若移动数据仅同步笔记则跳过）
    var mediaFailureCount = 0;
    if (!skipMedia &&
        (newlyAppliedBaselines.isNotEmpty ||
            newlyAppliedDeltas.isNotEmpty ||
            hadLocalNotesDirty ||
            hasPendingMedia)) {
      mediaFailureCount = await _syncMediaFiles(dio);
    }

    // 6. 判断是否需要构建并推送本地增量包
    final uploadDb = localDb.isOpen ? localDb : await dbService.safeDatabase;
    final postMergeWatermarks = await _readCurrentLocalWatermarks(uploadDb);
    final needPushNotes = hadLocalNotesDirty || mergeResult.conflictCount > 0;
    final needPushChat = hadLocalChatDirty;
    final needPushMemory = hadLocalMemoryDirty;

    WebDAVStagedDeltaMeta? activeStaged;
    if (stagedMeta != null &&
        !preSyncWatermarks.hasAnyAdvanceBeyond(stagedMeta.targetWatermarks) &&
        mergeResult.conflictCount == 0) {
      activeStaged = stagedMeta;
    } else if (needPushNotes || needPushChat || needPushMemory) {
      // 仅导出有变更的域，未变更域零扫描、零序列化
      final deltaPayload = <String, dynamic>{};
      final deltaDomains = <String>[];

      if (needPushNotes) {
        final notesDelta = await SyncChangeLogService.exportNotesDeltaSince(
          uploadDb,
          syncedWatermarks.notesSeq,
          extraQuoteIds: preMergeNotesDirty?.quoteIds ?? const <String>{},
          extraCategoryIds: preMergeNotesDirty?.categoryIds ?? const <String>{},
          extraTombstoneIds:
              preMergeNotesDirty?.tombstoneIds ?? const <String>{},
        );
        if (notesDelta != null) {
          deltaPayload.addAll(notesDelta.payload);
          deltaDomains.add(WebDAVSyncManifest.domainNotes);
        }
      }
      if (needPushChat && _assistantDataSync != null) {
        final chatDelta = await _assistantDataSync!
            .exportChatDeltaSince(syncedWatermarks.chatSeq);
        if (chatDelta != null) {
          deltaPayload['chat'] = chatDelta.section;
          deltaDomains.add(WebDAVSyncManifest.domainChat);
        }
      }
      if (needPushMemory && _assistantDataSync != null) {
        final memoryDelta = await _assistantDataSync!
            .exportMemoryDeltaSince(syncedWatermarks.memorySeq);
        if (memoryDelta != null) {
          deltaPayload['agent_memory'] = memoryDelta.section;
          deltaDomains.add(WebDAVSyncManifest.domainMemory);
        }
      }

      if (deltaDomains.isNotEmpty) {
        final jsonBytes = Uint8List.fromList(
          utf8.encode(json.encode(deltaPayload)),
        );
        final zipBytes = await compute(
          _packAndVerifySyncJsonBytesInIsolate,
          _PackZipRequest(jsonBytes: jsonBytes, deterministic: false),
        );
        final shaHex = sha256.convert(zipBytes).toString().toLowerCase();
        final deltaId = const Uuid().v4();
        final fileName = 'delta_$deltaId.zip';
        final stagedDir = await _ensureStagedSyncDirectory();
        final stagedPath = p.join(stagedDir.path, fileName);
        await File(stagedPath).writeAsBytes(zipBytes, flush: true);

        // 先落盘暂存元数据，确保随后网络上传遇 HTTP 5xx 时切回前台可直接免重导续传
        activeStaged = WebDAVStagedDeltaMeta(
          scopeKey: scopeKey,
          deltaId: deltaId,
          fileName: fileName,
          localZipPath: stagedPath,
          sha256: shaHex,
          compressedBytes: zipBytes.length,
          uncompressedBytes: jsonBytes.length,
          domains: deltaDomains,
          createdAt: DateTime.now().toUtc().toIso8601String(),
          targetWatermarks: postMergeWatermarks,
          expectedManifestEtag: manifestMeta.etag,
          expectedManifestId: remoteManifest.manifestId,
          expectedManifestRevision: remoteManifest.revision,
        );
        await _mmkv.setString(
          _stagedDeltaMetaKey,
          json.encode(activeStaged.toJson()),
        );
      }
    }

    var alignedManifest = remoteManifest;
    var alignedEtag = manifestMeta.etag;

    if (activeStaged != null) {
      final stagedFile = File(activeStaged.localZipPath);
      final stagedLen = await stagedFile.length();
      // 上传增量包（遇 HTTP 5xx 时直接抛出并保留暂存包）
      await dio.put<void>(
        '$deltasDirUrl${activeStaged.fileName}',
        data: stagedFile.openRead(),
        options: Options(
          headers: <String, Object>{
            Headers.contentTypeHeader: 'application/zip',
            Headers.contentLengthHeader: stagedLen,
          },
        ),
      );

      // 原子推进云端清单，遇 HTTP 409/412 时拉取新增增量重对齐后重试（最多 2 次）
      var committed = false;
      var currentRemoteMeta = manifestMeta;
      var currentManifest = remoteManifest;
      for (var attempt = 0; attempt < 3; attempt++) {
        final nextManifest = currentManifest.copyWith(
          revision: currentManifest.revision + 1,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
          updatedByDevice: deviceId,
          deltas: <WebDAVDeltaEntry>[
            ...currentManifest.deltas,
            activeStaged.toDeltaEntry(deviceId),
          ],
        );
        final putResult = await _putManifestWithCondition(
          dio,
          manifestUrl,
          nextManifest,
          currentRemoteMeta: currentRemoteMeta,
        );
        if (!putResult.conflict) {
          alignedManifest = nextManifest;
          alignedEtag = putResult.etag;
          appliedDeltaIds.add(activeStaged.deltaId);
          await _clearStagedDelta();
          committed = true;
          break;
        }

        // HTTP 409 / 412：绝不强行覆盖，拉取最新清单并合并并发新增增量
        logInfo('云端同步清单发生并发更新 (409/412)，拉取最新差量重对齐...',
            source: 'WebDAVSyncService');
        currentRemoteMeta = await _getRemoteSyncFileMetadata(dio, manifestUrl);
        if (!currentRemoteMeta.exists) {
          break;
        }
        currentManifest = await _downloadManifest(dio, manifestUrl);
        final extraNotes = <Map<String, dynamic>>[];
        final extraChat = <Map<String, dynamic>>[];
        final extraMemory = <Map<String, dynamic>>[];
        for (final d in currentManifest.deltas) {
          if (appliedDeltaIds.contains(d.id) || d.id == activeStaged.deltaId) {
            continue;
          }
          final pld = await _downloadAndDecodePackage(
            dio,
            '$deltasDirUrl${d.file}',
            expectedSha256: d.sha256,
          );
          if (d.domains.contains(WebDAVSyncManifest.domainNotes)) {
            extraNotes.add(pld);
          }
          if (d.domains.contains(WebDAVSyncManifest.domainChat)) {
            extraChat.add(pld);
          }
          if (d.domains.contains(WebDAVSyncManifest.domainMemory) &&
              (_assistantDataSync?.isMemoryEnabled ?? false)) {
            extraMemory.add(pld);
          }
          appliedDeltaIds.add(d.id);
        }
        if (extraNotes.isNotEmpty ||
            extraChat.isNotEmpty ||
            extraMemory.isNotEmpty) {
          await _mergeDownloadedPayloads(
            dbService: dbService,
            notesPayloads: extraNotes,
            chatPayloads: extraChat,
            memoryPayloads: extraMemory,
          );
        }
      }

      if (!committed) {
        _hasPendingSync = true;
        throw StateError('云端同步清单并发冲突，已保留本地暂存增量包待下次同步重试');
      }
    }

    // 7. 滚动基线归并：未归并增量数或累计字节超过阈值时，生成受单包上限约束的新分片基线
    final compactCountThreshold =
        WebDAVSyncService.compactionDeltaCountThresholdForTesting ??
            _defaultCompactionDeltaCount;
    final compactBytesThreshold =
        WebDAVSyncService.compactionDeltaBytesThresholdForTesting ??
            _defaultCompactionDeltaBytes;
    if (alignedManifest.deltas.length >= compactCountThreshold ||
        alignedManifest.totalDeltaCompressedBytes >= compactBytesThreshold) {
      try {
        final workDir = await ensureWorkDir();
        final newBaselines = await _buildAndUploadShardedBaselines(
          dio,
          uploadDb: uploadDb,
          workDir: workDir,
          preservedRemoteMemoryShards:
              alignedManifest.shardsForDomain(WebDAVSyncManifest.domainMemory),
        );
        final compactedManifest = WebDAVSyncManifest(
          protocolVersion: WebDAVSyncManifest.currentProtocolVersion,
          minProtocolVersion: WebDAVSyncManifest.minSupportedProtocolVersion,
          manifestId: const Uuid().v4(),
          revision: alignedManifest.revision + 1,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
          updatedByDevice: deviceId,
          legacySnapshotPreserved: alignedManifest.legacySnapshotPreserved,
          baselines: newBaselines,
          deltas: const <WebDAVDeltaEntry>[],
        );
        final compactPut = await _putManifestWithCondition(
          dio,
          manifestUrl,
          compactedManifest,
          currentRemoteMeta: _RemoteSyncFileMetadata(
            exists: true,
            etag: alignedEtag,
          ),
        );
        if (!compactPut.conflict) {
          alignedManifest = compactedManifest;
          alignedEtag = compactPut.etag;
          appliedBaselineFiles = <String>{
            for (final list in newBaselines.values)
              for (final shard in list) shard.file,
          };
          appliedDeltaIds = <String>{};
          logInfo('已完成云端分片基线滚动归并', source: 'WebDAVSyncService');
        }
      } catch (e) {
        // 归并失败不影响本轮已提交的数据一致性
        logWarning('云端分片基线滚动归并跳过，将在下轮重试: $e', source: 'WebDAVSyncService');
      }
    }

    final finalWatermarks = await _readCurrentLocalWatermarks(uploadDb);
    await _persistAlignedManifestState(
      scopeKey: scopeKey,
      manifest: alignedManifest,
      etag: alignedEtag,
      appliedBaselineFiles: appliedBaselineFiles,
      appliedDeltaIds: appliedDeltaIds,
      watermarks: finalWatermarks,
    );

    await _finalizeSyncSuccess(
      mediaFailureCount: mediaFailureCount,
      skipMedia: skipMedia,
    );
  }

  /// 从旧版 `thoughtecho_sync.zip`（含 `chat_shards`）或纯本地库平滑引导初始分片基线与清单，
  /// 并无损保留旧版 `thoughtecho_sync.zip` 为只读兜底快照。
  Future<void> _bootstrapManifestFromLegacyOrLocal({
    required Dio dio,
    required DatabaseService dbService,
    required Database localDb,
    required String scopeKey,
    required String deviceId,
    required String manifestUrl,
    required bool skipMedia,
    required Future<Directory> Function() ensureWorkDir,
  }) async {
    final remoteSyncZipUrl = '${_url}thoughtecho/thoughtecho_sync.zip';
    final legacyMeta = await _getRemoteSyncFileMetadata(dio, remoteSyncZipUrl);
    Map<String, dynamic>? preservedRemoteAgentMemory;

    if (legacyMeta.exists) {
      logInfo('检测到旧版云端快照 thoughtecho_sync.zip，开始平滑引导至增量清单架构...',
          source: 'WebDAVSyncService');
      final downloadRes = await dio.get<List<int>>(
        remoteSyncZipUrl,
        options: Options(responseType: ResponseType.bytes),
      );
      if (downloadRes.statusCode == 200 && downloadRes.data != null) {
        final bytes = downloadRes.data!;
        final expectedLength = legacyMeta.contentLength ??
            _contentLengthFromHeaders(downloadRes.headers);
        if (expectedLength != null && expectedLength != bytes.length) {
          throw StateError(
            '云端旧版快照下载不完整，期望 $expectedLength 字节，实际 ${bytes.length} 字节',
          );
        }
        Map<String, dynamic>? remoteData;
        try {
          remoteData = await compute(
            WebDAVSyncService._decodeAndValidateRemoteSyncZip,
            bytes,
          );
        } on _CorruptedRemoteSyncFileException catch (e) {
          logWarning(
            '旧版云端快照损坏（${e.reason}），将直接以本地数据初始化同步清单',
            source: 'WebDAVSyncService',
          );
          remoteData = null;
        }

        if (remoteData != null) {
          final remoteChatShards =
              WebDAVSyncService._extractRemoteChatShards(remoteData);
          final verifiedShardPaths = <String>[];
          if (remoteChatShards.isNotEmpty && _assistantDataSync != null) {
            final workDir = await ensureWorkDir();
            for (var i = 0; i < remoteChatShards.length; i++) {
              verifiedShardPaths.add(
                await _downloadAndVerifyChatShard(
                  dio,
                  shard: remoteChatShards[i],
                  workDir: workDir,
                  index: i,
                ),
              );
            }
          }

          if (_lastSyncTime.isNotEmpty) {
            _lastConflictCount = await _detectAndCloneConflicts(
              dbService,
              remoteData,
              _lastSyncTime,
            );
          }

          final mergeReport = await dbService.importDataWithLWWMerge(
            remoteData,
            sourceDevice: 'WebDAV_Cloud',
          );
          if (mergeReport.hasErrors) {
            throw StateError('旧版快照笔记合并失败: ${mergeReport.errors.join('; ')}');
          }
          if (mergeReport.hasAnyNoteDomainChanges || _lastConflictCount > 0) {
            dbService.refreshQuotes();
          }

          if (_assistantDataSync != null) {
            await _assistantDataSync!.mergeSections(
              remoteData,
              throwOnError: true,
              chatMessageShardPaths: verifiedShardPaths,
            );
          }

          final rawRemoteMemory = remoteData['agent_memory'];
          if (rawRemoteMemory is Map) {
            preservedRemoteAgentMemory = rawRemoteMemory is Map<String, dynamic>
                ? rawRemoteMemory
                : rawRemoteMemory.map((k, v) => MapEntry(k.toString(), v));
          }
        }
      }
    }

    var mediaFailureCount = 0;
    if (!skipMedia) {
      mediaFailureCount = await _syncMediaFiles(dio);
    }

    final uploadDb = localDb.isOpen ? localDb : await dbService.safeDatabase;
    final workDir = await ensureWorkDir();
    final baselines = await _buildAndUploadShardedBaselines(
      dio,
      uploadDb: uploadDb,
      workDir: workDir,
      preservedRemoteAgentMemory: preservedRemoteAgentMemory,
    );

    final initialManifest = WebDAVSyncManifest(
      protocolVersion: WebDAVSyncManifest.currentProtocolVersion,
      minProtocolVersion: WebDAVSyncManifest.minSupportedProtocolVersion,
      manifestId: const Uuid().v4(),
      revision: 1,
      updatedAt: DateTime.now().toUtc().toIso8601String(),
      updatedByDevice: deviceId,
      legacySnapshotPreserved: legacyMeta.exists,
      baselines: baselines,
      deltas: const <WebDAVDeltaEntry>[],
    );

    final putResult = await _putManifestWithCondition(
      dio,
      manifestUrl,
      initialManifest,
      currentRemoteMeta: const _RemoteSyncFileMetadata(exists: false),
    );
    if (putResult.conflict) {
      _hasPendingSync = true;
      throw StateError('云端同步清单已被其他设备并发初始化，将重新拉取对齐');
    }

    final appliedBaselines = <String>{
      for (final list in baselines.values)
        for (final shard in list) shard.file,
    };
    final watermarks = await _readCurrentLocalWatermarks(uploadDb);
    await _persistAlignedManifestState(
      scopeKey: scopeKey,
      manifest: initialManifest,
      etag: putResult.etag,
      appliedBaselineFiles: appliedBaselines,
      appliedDeltaIds: <String>{},
      watermarks: watermarks,
    );

    await _finalizeSyncSuccess(
      mediaFailureCount: mediaFailureCount,
      skipMedia: skipMedia,
    );
  }

  Future<void> _finalizeSyncSuccess({
    required int mediaFailureCount,
    required bool skipMedia,
  }) async {
    await _mmkv.setBool(
      _hasPendingMediaKey,
      mediaFailureCount > 0 || skipMedia,
    );
    _lastSyncTime = DateTime.now().toUtc().toIso8601String();
    await _mmkv.setString('webdav_last_sync_time', _lastSyncTime);
    if (mediaFailureCount > 0) {
      _syncStatus = WebDAVSyncStatus.failed;
      _lastSyncError = '笔记数据已同步，但 $mediaFailureCount 个媒体附件传输失败，将在下次同步自动重试';
      await _mmkv.setString('webdav_sync_status', 'failed');
      await _mmkv.setString('webdav_last_sync_error', _lastSyncError);
    } else {
      _syncStatus = WebDAVSyncStatus.success;
      _lastSyncError = '';
      _pendingSyncRetryCount = 0;
      _hasPausedBackgroundRetry = false;
      await _mmkv.setString('webdav_sync_status', 'success');
      await _mmkv.setString('webdav_last_sync_error', '');
    }
  }
}
