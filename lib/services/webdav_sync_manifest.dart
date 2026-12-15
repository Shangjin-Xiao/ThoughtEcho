import 'dart:convert';

import 'sync_change_log_service.dart';

/// WebDAV 云端基线分片引用元数据（内容寻址，受单包体积预算约束）。
class WebDAVBaselineShardRef {
  const WebDAVBaselineShardRef({
    required this.domain,
    required this.file,
    required this.sha256,
    required this.compressedBytes,
    required this.uncompressedBytes,
    this.itemCount = 0,
    this.shardIndex = 0,
  });

  final String domain;
  final String file;
  final String sha256;
  final int compressedBytes;
  final int uncompressedBytes;
  final int itemCount;
  final int shardIndex;

  static final RegExp validFileNamePattern = RegExp(
    r'^(notes|chat|memory)_shard_[0-9a-f]{64}\.zip$',
  );
  static final RegExp validSha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  Map<String, dynamic> toJson() => <String, dynamic>{
        'domain': domain,
        'file': file,
        'sha256': sha256,
        'compressed_bytes': compressedBytes,
        'uncompressed_bytes': uncompressedBytes,
        'item_count': itemCount,
        'shard_index': shardIndex,
      };

  static WebDAVBaselineShardRef fromJson(Map<String, dynamic> map) {
    final domain = map['domain']?.toString() ?? '';
    final file = map['file']?.toString() ?? '';
    final sha256 = (map['sha256']?.toString() ?? '').toLowerCase();
    if (!WebDAVSyncManifest.supportedDomains.contains(domain)) {
      throw FormatException('非法的基线分片域名称: $domain');
    }
    if (!validFileNamePattern.hasMatch(file) ||
        !file.startsWith('${domain}_shard_')) {
      throw FormatException('非法的基线分片文件名: $file');
    }
    if (!validSha256Pattern.hasMatch(sha256)) {
      throw FormatException('非法的基线分片 SHA-256 摘要: $sha256');
    }
    return WebDAVBaselineShardRef(
      domain: domain,
      file: file,
      sha256: sha256,
      compressedBytes: (map['compressed_bytes'] as num?)?.toInt() ?? 0,
      uncompressedBytes: (map['uncompressed_bytes'] as num?)?.toInt() ?? 0,
      itemCount: (map['item_count'] as num?)?.toInt() ?? 0,
      shardIndex: (map['shard_index'] as num?)?.toInt() ?? 0,
    );
  }
}

/// WebDAV 云端追加式增量包清单条目。
class WebDAVDeltaEntry {
  const WebDAVDeltaEntry({
    required this.id,
    required this.file,
    required this.sha256,
    required this.compressedBytes,
    required this.uncompressedBytes,
    required this.domains,
    required this.createdAt,
    required this.deviceId,
  });

  final String id;
  final String file;
  final String sha256;
  final int compressedBytes;
  final int uncompressedBytes;
  final List<String> domains;
  final String createdAt;
  final String deviceId;

  static final RegExp validFileNamePattern = RegExp(
    r'^delta_[A-Za-z0-9_\-]{6,128}\.zip$',
  );
  static final RegExp validSha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'file': file,
        'sha256': sha256,
        'compressed_bytes': compressedBytes,
        'uncompressed_bytes': uncompressedBytes,
        'domains': domains,
        'created_at': createdAt,
        'device_id': deviceId,
      };

  static WebDAVDeltaEntry fromJson(Map<String, dynamic> map) {
    final id = map['id']?.toString() ?? '';
    final file = map['file']?.toString() ?? '';
    final sha256 = (map['sha256']?.toString() ?? '').toLowerCase();
    final createdAt = map['created_at']?.toString() ?? '';
    final deviceId = map['device_id']?.toString() ?? '';
    if (id.isEmpty) {
      throw const FormatException('增量包清单条目缺少 id');
    }
    if (!validFileNamePattern.hasMatch(file)) {
      throw FormatException('非法的增量包文件名: $file');
    }
    if (!validSha256Pattern.hasMatch(sha256)) {
      throw FormatException('非法的增量包 SHA-256 摘要: $sha256');
    }
    final rawDomains = map['domains'];
    final domains = <String>[];
    if (rawDomains is List) {
      for (final d in rawDomains) {
        final name = d?.toString() ?? '';
        if (WebDAVSyncManifest.supportedDomains.contains(name) &&
            !domains.contains(name)) {
          domains.add(name);
        }
      }
    }
    if (domains.isEmpty) {
      throw const FormatException('增量包清单条目缺少有效域列表');
    }
    return WebDAVDeltaEntry(
      id: id,
      file: file,
      sha256: sha256,
      compressedBytes: (map['compressed_bytes'] as num?)?.toInt() ?? 0,
      uncompressedBytes: (map['uncompressed_bytes'] as num?)?.toInt() ?? 0,
      domains: List<String>.unmodifiable(domains),
      createdAt: createdAt,
      deviceId: deviceId,
    );
  }
}

/// WebDAV 云端轻量同步清单（`sync_manifest.json`）。
class WebDAVSyncManifest {
  const WebDAVSyncManifest({
    this.protocolVersion = currentProtocolVersion,
    this.minProtocolVersion = minSupportedProtocolVersion,
    required this.manifestId,
    required this.revision,
    required this.updatedAt,
    required this.updatedByDevice,
    this.legacySnapshotPreserved = false,
    required this.baselines,
    required this.deltas,
  });

  static const int currentProtocolVersion = 1;
  static const int minSupportedProtocolVersion = 1;
  static const String remoteFileName = 'sync_manifest.json';
  static const String domainNotes = 'notes';
  static const String domainChat = 'chat';
  static const String domainMemory = 'memory';
  static const Set<String> supportedDomains = <String>{
    domainNotes,
    domainChat,
    domainMemory,
  };

  final int protocolVersion;
  final int minProtocolVersion;
  final String manifestId;
  final int revision;
  final String updatedAt;
  final String updatedByDevice;
  final bool legacySnapshotPreserved;
  final Map<String, List<WebDAVBaselineShardRef>> baselines;
  final List<WebDAVDeltaEntry> deltas;

  List<WebDAVBaselineShardRef> shardsForDomain(String domain) =>
      baselines[domain] ?? const <WebDAVBaselineShardRef>[];

  int get totalDeltaCompressedBytes =>
      deltas.fold<int>(0, (sum, entry) => sum + entry.compressedBytes);

  WebDAVSyncManifest copyWith({
    int? protocolVersion,
    int? minProtocolVersion,
    String? manifestId,
    int? revision,
    String? updatedAt,
    String? updatedByDevice,
    bool? legacySnapshotPreserved,
    Map<String, List<WebDAVBaselineShardRef>>? baselines,
    List<WebDAVDeltaEntry>? deltas,
  }) {
    return WebDAVSyncManifest(
      protocolVersion: protocolVersion ?? this.protocolVersion,
      minProtocolVersion: minProtocolVersion ?? this.minProtocolVersion,
      manifestId: manifestId ?? this.manifestId,
      revision: revision ?? this.revision,
      updatedAt: updatedAt ?? this.updatedAt,
      updatedByDevice: updatedByDevice ?? this.updatedByDevice,
      legacySnapshotPreserved:
          legacySnapshotPreserved ?? this.legacySnapshotPreserved,
      baselines: baselines ?? this.baselines,
      deltas: deltas ?? this.deltas,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'protocol_version': protocolVersion,
        'min_protocol_version': minProtocolVersion,
        'manifest_id': manifestId,
        'revision': revision,
        'updated_at': updatedAt,
        'updated_by_device': updatedByDevice,
        'legacy_snapshot_preserved': legacySnapshotPreserved,
        'baselines': <String, dynamic>{
          for (final domain in const [domainNotes, domainChat, domainMemory])
            domain: (baselines[domain] ?? const <WebDAVBaselineShardRef>[])
                .map((shard) => shard.toJson())
                .toList(growable: false),
        },
        'deltas': deltas.map((delta) => delta.toJson()).toList(growable: false),
      };

  String encodeJson() => json.encode(toJson());

  static WebDAVSyncManifest fromJson(Map<String, dynamic> map) {
    final protocolVersion = (map['protocol_version'] as num?)?.toInt() ?? 0;
    final minProtocolVersion =
        (map['min_protocol_version'] as num?)?.toInt() ?? 1;
    if (protocolVersion < 1) {
      throw FormatException('无效的同步清单协议版本: $protocolVersion');
    }
    if (minProtocolVersion > currentProtocolVersion) {
      throw StateError(
        '云端同步清单需要更高客户端协议版本（最低支持 v$minProtocolVersion，当前 v$currentProtocolVersion），请升级应用后再同步',
      );
    }
    final manifestId = map['manifest_id']?.toString() ?? '';
    if (manifestId.isEmpty) {
      throw const FormatException('同步清单缺少 manifest_id');
    }
    final revision = (map['revision'] as num?)?.toInt() ?? 0;
    final updatedAt = map['updated_at']?.toString() ?? '';
    final updatedByDevice = map['updated_by_device']?.toString() ?? '';
    final legacySnapshotPreserved = map['legacy_snapshot_preserved'] == true;

    final baselines = <String, List<WebDAVBaselineShardRef>>{
      domainNotes: <WebDAVBaselineShardRef>[],
      domainChat: <WebDAVBaselineShardRef>[],
      domainMemory: <WebDAVBaselineShardRef>[],
    };
    final rawBaselines = map['baselines'];
    if (rawBaselines is Map) {
      for (final domain in const [domainNotes, domainChat, domainMemory]) {
        final rawList = rawBaselines[domain];
        if (rawList is List) {
          final parsed = <WebDAVBaselineShardRef>[];
          for (final item in rawList) {
            if (item is! Map) {
              throw const FormatException('基线分片列表包含非对象项');
            }
            parsed.add(
              WebDAVBaselineShardRef.fromJson(
                item is Map<String, dynamic>
                    ? item
                    : item.map((k, v) => MapEntry(k.toString(), v)),
              ),
            );
          }
          baselines[domain] = List<WebDAVBaselineShardRef>.unmodifiable(parsed);
        }
      }
    }

    final deltas = <WebDAVDeltaEntry>[];
    final rawDeltas = map['deltas'];
    if (rawDeltas is List) {
      for (final item in rawDeltas) {
        if (item is! Map) {
          throw const FormatException('增量包列表包含非对象项');
        }
        deltas.add(
          WebDAVDeltaEntry.fromJson(
            item is Map<String, dynamic>
                ? item
                : item.map((k, v) => MapEntry(k.toString(), v)),
          ),
        );
      }
    }

    return WebDAVSyncManifest(
      protocolVersion: protocolVersion,
      minProtocolVersion: minProtocolVersion,
      manifestId: manifestId,
      revision: revision,
      updatedAt: updatedAt,
      updatedByDevice: updatedByDevice,
      legacySnapshotPreserved: legacySnapshotPreserved,
      baselines: Map<String, List<WebDAVBaselineShardRef>>.unmodifiable(
        baselines,
      ),
      deltas: List<WebDAVDeltaEntry>.unmodifiable(deltas),
    );
  }

  static WebDAVSyncManifest parseJson(String raw) {
    final decoded = json.decode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('同步清单根节点不是 JSON 对象');
    }
    return fromJson(decoded);
  }
}

/// 本地已校验的待续传增量包元数据，用于后台 HTTP 5xx / 瞬断后切回前台免重导直传。
class WebDAVStagedDeltaMeta {
  const WebDAVStagedDeltaMeta({
    required this.scopeKey,
    required this.deltaId,
    required this.fileName,
    required this.localZipPath,
    required this.sha256,
    required this.compressedBytes,
    required this.uncompressedBytes,
    required this.domains,
    required this.createdAt,
    required this.targetWatermarks,
    this.expectedManifestEtag,
    this.expectedManifestId,
    this.expectedManifestRevision,
  });

  final String scopeKey;
  final String deltaId;
  final String fileName;
  final String localZipPath;
  final String sha256;
  final int compressedBytes;
  final int uncompressedBytes;
  final List<String> domains;
  final String createdAt;
  final ThreeDomainWatermarks targetWatermarks;
  final String? expectedManifestEtag;
  final String? expectedManifestId;
  final int? expectedManifestRevision;

  WebDAVDeltaEntry toDeltaEntry(String deviceId) => WebDAVDeltaEntry(
        id: deltaId,
        file: fileName,
        sha256: sha256,
        compressedBytes: compressedBytes,
        uncompressedBytes: uncompressedBytes,
        domains: domains,
        createdAt: createdAt,
        deviceId: deviceId,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'scope_key': scopeKey,
        'delta_id': deltaId,
        'file_name': fileName,
        'local_zip_path': localZipPath,
        'sha256': sha256,
        'compressed_bytes': compressedBytes,
        'uncompressed_bytes': uncompressedBytes,
        'domains': domains,
        'created_at': createdAt,
        'target_watermarks': targetWatermarks.toJson(),
        if (expectedManifestEtag != null)
          'expected_manifest_etag': expectedManifestEtag,
        if (expectedManifestId != null)
          'expected_manifest_id': expectedManifestId,
        if (expectedManifestRevision != null)
          'expected_manifest_revision': expectedManifestRevision,
      };

  static WebDAVStagedDeltaMeta? tryParseJson(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = json.decode(raw);
      if (decoded is! Map) return null;
      final map = decoded is Map<String, dynamic>
          ? decoded
          : decoded.map((k, v) => MapEntry(k.toString(), v));
      final scopeKey = map['scope_key']?.toString() ?? '';
      final deltaId = map['delta_id']?.toString() ?? '';
      final fileName = map['file_name']?.toString() ?? '';
      final localZipPath = map['local_zip_path']?.toString() ?? '';
      final sha256 = (map['sha256']?.toString() ?? '').toLowerCase();
      if (scopeKey.isEmpty ||
          deltaId.isEmpty ||
          fileName.isEmpty ||
          localZipPath.isEmpty ||
          !WebDAVDeltaEntry.validSha256Pattern.hasMatch(sha256)) {
        return null;
      }
      final rawDomains = map['domains'];
      final domains = rawDomains is List
          ? rawDomains
              .map((e) => e.toString())
              .where(WebDAVSyncManifest.supportedDomains.contains)
              .toList(growable: false)
          : const <String>[];
      if (domains.isEmpty) return null;
      return WebDAVStagedDeltaMeta(
        scopeKey: scopeKey,
        deltaId: deltaId,
        fileName: fileName,
        localZipPath: localZipPath,
        sha256: sha256,
        compressedBytes: (map['compressed_bytes'] as num?)?.toInt() ?? 0,
        uncompressedBytes: (map['uncompressed_bytes'] as num?)?.toInt() ?? 0,
        domains: domains,
        createdAt: map['created_at']?.toString() ?? '',
        targetWatermarks: ThreeDomainWatermarks.fromJson(
          map['target_watermarks'] is Map
              ? Map<String, dynamic>.from(map['target_watermarks'] as Map)
              : const <String, dynamic>{},
        ),
        expectedManifestEtag: map['expected_manifest_etag']?.toString(),
        expectedManifestId: map['expected_manifest_id']?.toString(),
        expectedManifestRevision:
            (map['expected_manifest_revision'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}
