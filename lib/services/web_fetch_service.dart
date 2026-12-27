import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:html2md/html2md.dart' as html2md;
import 'package:http/http.dart' as http;

import '../utils/app_logger.dart';

/// 网页抓取超时异常
class WebFetchTimeoutException implements Exception {
  final String message;
  final Duration timeout;

  WebFetchTimeoutException(this.message, this.timeout);

  @override
  String toString() => message;
}

/// Web 抓取服务
///
/// 抓取网页 HTML 并转换为 Markdown，保留标题、链接、列表等结构，
/// 便于 LLM 理解和处理。
class WebFetchService {
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  static const Duration _timeout = Duration(seconds: 15);
  static const int _maxSizeBytes = 2 * 1024 * 1024; // 2MB
  static const int _maxCacheEntries = 4;
  static const Duration _cacheTtl = Duration(minutes: 2);

  final Map<String, ({String text, DateTime cachedAt})> _textCache = {};

  /// 需要移除的 HTML 噪声标签组合选择器（导航、广告、脚本等无用元素）
  static const String _stripSelector =
      'script, style, noscript, nav, footer, header, iframe';

  static final RegExp _multiNewlineRegex = RegExp(r'\n{3,}');
  static final RegExp _multiSpaceRegex = RegExp(r' +');

  /// 抓取网页并转换为 Markdown 格式
  ///
  /// Markdown 保留了标题、链接、列表等结构信息，
  /// 对 LLM 理解网页内容比纯文本更友好。
  Future<String> fetchText(String url) async {
    try {
      await validateUrlSafety(url);
      final cached = _getCachedText(url);
      if (cached != null) {
        return cached;
      }

      final fetched = await _fetchRawBytes(url, alreadyValidated: true);
      if (fetched.bytes.isEmpty) {
        logDebug('WebFetchService: 转换完成（0 字符）');
        return '';
      }

      final isPlainOrMarkdown = _isPlainOrMarkdownResponse(
        url,
        fetched.contentType,
      );

      final result = await compute(_processWebResponseInIsolate, (
        data: TransferableTypedData.fromList([fetched.bytes]),
        statusCode: fetched.statusCode,
        headers: fetched.headers,
        contentType: fetched.contentType,
        isPlainOrMarkdown: isPlainOrMarkdown,
      ));

      if (result.isNotEmpty) {
        _putCachedText(url, result);
      }
      logDebug('WebFetchService: 转换完成（${result.length} 字符）');
      return result;
    } catch (e, stack) {
      logError(
        'WebFetchService.fetchText 失败: $url',
        error: e,
        stackTrace: stack,
        source: 'WebFetchService',
      );
      rethrow;
    }
  }

  /// 提取网页元数据（标题、描述、图片）
  Future<Map<String, String?>> extractMetadata(String url) async {
    try {
      final fetched = await _fetchRawBytes(url);
      if (fetched.bytes.isEmpty) {
        return {
          'title': null,
          'description': null,
          'image': null,
          'url': url,
        };
      }

      return await compute(_extractMetadataInIsolate, (
        data: TransferableTypedData.fromList([fetched.bytes]),
        statusCode: fetched.statusCode,
        headers: fetched.headers,
        contentType: fetched.contentType,
        url: url,
      ));
    } catch (e, stack) {
      logError(
        '元数据提取异常',
        error: e,
        stackTrace: stack,
        source: 'WebFetchService',
      );
      rethrow;
    }
  }

  /// 验证 URL 是否可访问
  Future<bool> isUrlAccessible(String url) async {
    try {
      await validateUrlSafety(url);
      final client = http.Client();
      try {
        final response = await client.head(Uri.parse(url),
            headers: {'User-Agent': _userAgent}).timeout(_timeout);
        return response.statusCode == 200;
      } finally {
        client.close();
      }
    } catch (e, stack) {
      logError(
        'URL 验证异常',
        error: e,
        stackTrace: stack,
        source: 'WebFetchService',
      );
      return false;
    }
  }

  /// 获取网页标题
  Future<String?> getPageTitle(String url) async {
    final metadata = await extractMetadata(url);
    return metadata['title'];
  }

  // ── 内部方法 ──

  /// 验证 URL 安全性以防御 SSRF
  static Future<void> validateUrlSafety(String url) async {
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      throw Exception('URL 格式无效，必须以 http:// 或 https:// 开头: $url');
    }

    final uri = Uri.tryParse(url);
    if (uri == null) {
      throw Exception('URL 无法解析: $url');
    }

    final host = uri.host.toLowerCase().trim();
    if (host.isEmpty) {
      throw Exception('URL 主机名为空: $url');
    }

    var blocked = isPrivateOrLocalHost(host);
    if (!blocked) {
      try {
        final resolved = await InternetAddress.lookup(host);
        blocked = resolved.any(
          (address) => isPrivateOrLocalHost(address.address),
        );
      } catch (_) {
        blocked = true;
      }
    }

    if (blocked) {
      throw Exception('安全限制：不允许访问本地或私有网络地址: $url');
    }
  }

  /// 检查主机名或 IP 是否为私有或本地地址
  static bool isPrivateOrLocalHost(String host) {
    if (host == 'localhost') return true;
    final ip = InternetAddress.tryParse(host);
    if (ip == null) {
      return false;
    }
    if (ip.isLoopback || ip.isLinkLocal || ip.isMulticast) return true;
    if (ip.type == InternetAddressType.IPv4) {
      final bytes = ip.rawAddress;
      if (bytes[0] == 0) return true;
      // 100.64.0.0/10 (CGNAT)
      if (bytes[0] == 100 && (bytes[1] >= 64 && bytes[1] <= 127)) {
        return true;
      }
      // 10.0.0.0/8
      if (bytes[0] == 10) return true;
      // 172.16.0.0/12
      if (bytes[0] == 172 && (bytes[1] >= 16 && bytes[1] <= 31)) return true;
      // 169.254.0.0/16
      if (bytes[0] == 169 && bytes[1] == 254) return true;
      // 192.168.0.0/16
      if (bytes[0] == 192 && bytes[1] == 168) return true;
    } else if (ip.type == InternetAddressType.IPv6) {
      final bytes = ip.rawAddress;
      if (bytes.every((byte) => byte == 0)) return true;
      if (bytes.isNotEmpty && (bytes[0] & 0xfe) == 0xfc) return true;
      if (_isIpv4MappedIpv6(bytes)) {
        return isPrivateOrLocalHost(
          '${bytes[12]}.${bytes[13]}.${bytes[14]}.${bytes[15]}',
        );
      }
    }
    return false;
  }

  static bool _isIpv4MappedIpv6(List<int> bytes) {
    if (bytes.length != 16) return false;
    for (var i = 0; i < 10; i++) {
      if (bytes[i] != 0) return false;
    }
    return bytes[10] == 0xff && bytes[11] == 0xff;
  }

  String? _getCachedText(String url) {
    final now = DateTime.now();
    _textCache.removeWhere(
      (_, entry) => now.difference(entry.cachedAt) > _cacheTtl,
    );
    return _textCache[url]?.text;
  }

  void _putCachedText(String url, String text) {
    final now = DateTime.now();
    _textCache.removeWhere(
      (_, entry) => now.difference(entry.cachedAt) > _cacheTtl,
    );
    if (_textCache.length >= _maxCacheEntries && !_textCache.containsKey(url)) {
      final oldestKey = _textCache.entries
          .reduce(
            (a, b) => a.value.cachedAt.isBefore(b.value.cachedAt) ? a : b,
          )
          .key;
      _textCache.remove(oldestKey);
    }
    _textCache[url] = (text: text, cachedAt: now);
  }

  static bool _isPlainOrMarkdownResponse(String url, String contentType) {
    final normalizedType = contentType.toLowerCase();
    if (normalizedType.contains('text/markdown') ||
        normalizedType.contains('text/plain')) {
      return true;
    }
    if (normalizedType.contains('text/html') ||
        normalizedType.contains('application/xhtml')) {
      return false;
    }
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.md') ||
        path.endsWith('.markdown') ||
        path.endsWith('.txt');
  }

  /// 抓取网页原始响应字节与可跨 Isolate 传输的元信息
  Future<
      ({
        Uint8List bytes,
        int statusCode,
        Map<String, String> headers,
        String contentType,
      })> _fetchRawBytes(
    String url, {
    bool alreadyValidated = false,
  }) async {
    if (!alreadyValidated) {
      await validateUrlSafety(url);
    }

    logDebug('WebFetchService: 开始抓取 $url');
    final client = http.Client();
    try {
      final response = await _sendSafeRequest(client, Uri.parse(url));

      if (response.statusCode != 200) {
        throw Exception('网页请求失败: 状态码 ${response.statusCode}');
      }

      final contentLength = response.contentLength;
      if (contentLength != null && contentLength > _maxSizeBytes) {
        throw Exception('网页内容超出大小限制 (最大 2MB)');
      }

      final bytesBuilder = BytesBuilder(copy: false);
      int totalBytes = 0;
      await (() async {
        await for (final chunk in response.stream) {
          totalBytes += chunk.length;
          if (totalBytes > _maxSizeBytes) {
            throw Exception('网页内容超出大小限制 (最大 2MB)');
          }
          bytesBuilder.add(chunk);
        }
      })()
          .timeout(
        _timeout,
        onTimeout: () => throw WebFetchTimeoutException(
          '网页抓取超时（${_timeout.inSeconds}秒）',
          _timeout,
        ),
      );

      final headers = Map<String, String>.from(response.headers);
      final contentType = headers['content-type'] ?? '';
      return (
        bytes: bytesBuilder.takeBytes(),
        statusCode: response.statusCode,
        headers: headers,
        contentType: contentType,
      );
    } finally {
      client.close();
    }
  }

  Future<http.StreamedResponse> _sendSafeRequest(
    http.Client client,
    Uri initialUri,
  ) async {
    var uri = initialUri;
    for (var redirectCount = 0; redirectCount <= 5; redirectCount++) {
      await validateUrlSafety(uri.toString());
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': _userAgent,
          'Accept':
              'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        });

      final response = await client.send(request).timeout(
            _timeout,
            onTimeout: () => throw WebFetchTimeoutException(
              '网页抓取超时（${_timeout.inSeconds}秒）',
              _timeout,
            ),
          );

      if (!_isRedirectStatus(response.statusCode)) {
        return response;
      }

      // 重定向无需读取响应体；立即取消，避免自动 gzip 解码消耗无界资源。
      await response.stream.listen(null).cancel();
      final location = response.headers['location'];
      if (location == null || location.trim().isEmpty) {
        throw Exception('网页重定向缺少 Location 响应头');
      }
      uri = uri.resolve(location.trim());
    }
    throw Exception('网页重定向次数过多');
  }

  bool _isRedirectStatus(int statusCode) {
    return statusCode == 301 ||
        statusCode == 302 ||
        statusCode == 303 ||
        statusCode == 307 ||
        statusCode == 308;
  }

  /// 在后台 Isolate 中解码响应字节并转换为规范化 Markdown
  ///
  /// 必须是 static：避免闭包捕获 `this` 导致跨 Isolate 发送失败。
  static String _processWebResponseInIsolate(
    ({
      TransferableTypedData data,
      int statusCode,
      Map<String, String> headers,
      String contentType,
      bool isPlainOrMarkdown,
    }) payload,
  ) {
    final bytes = payload.data.materialize().asUint8List();
    final body = _decodeBytes(
      bytes,
      payload.statusCode,
      payload.headers,
      payload.contentType,
    );
    if (payload.isPlainOrMarkdown) {
      return _normalizeMarkdown(body);
    }

    final document = html_parser.parse(body);
    for (final element in document.querySelectorAll(_stripSelector)) {
      element.remove();
    }
    final root = document.documentElement;
    if (root == null) {
      return '';
    }
    final markdown = html2md.convert(
      root,
      styleOptions: const {'headingStyle': 'atx'},
      ignore: const ['img'],
    );
    return _normalizeWhitespace(markdown);
  }

  /// 在后台 Isolate 中解码响应字节并提取 HTML 元数据
  ///
  /// 必须是 static：避免闭包捕获 `this` 导致跨 Isolate 发送失败。
  static Map<String, String?> _extractMetadataInIsolate(
    ({
      TransferableTypedData data,
      int statusCode,
      Map<String, String> headers,
      String contentType,
      String url,
    }) payload,
  ) {
    final bytes = payload.data.materialize().asUint8List();
    final html = _decodeBytes(
      bytes,
      payload.statusCode,
      payload.headers,
      payload.contentType,
    );
    final document = html_parser.parse(html);

    final title = document.querySelector('title')?.text ??
        document
            .querySelector('meta[property="og:title"]')
            ?.attributes['content'];
    final description = document
            .querySelector('meta[name="description"]')
            ?.attributes['content'] ??
        document
            .querySelector('meta[property="og:description"]')
            ?.attributes['content'];
    final image = document
        .querySelector('meta[property="og:image"]')
        ?.attributes['content'];

    return {
      'title': title,
      'description': description,
      'image': image,
      'url': payload.url,
    };
  }

  static String _decodeBytes(
    Uint8List bytes,
    int statusCode,
    Map<String, String> headers,
    String contentType,
  ) {
    final hasCharset = contentType.toLowerCase().contains('charset=');
    return hasCharset
        ? http.Response.bytes(
            bytes,
            statusCode,
            headers: headers,
          ).body
        : utf8.decode(bytes, allowMalformed: true);
  }

  /// 规范化纯文本/Markdown（保留缩进与代码块换行）
  static String _normalizeMarkdown(String text) {
    return text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(_multiNewlineRegex, '\n\n')
        .trim();
  }

  /// 规范化空白字符
  static String _normalizeWhitespace(String text) {
    return text
        .replaceAll(_multiNewlineRegex, '\n\n')
        .replaceAll(_multiSpaceRegex, ' ')
        .trim();
  }
}
