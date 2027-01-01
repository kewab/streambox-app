import 'dart:convert';
import 'dart:math' as math;
import 'package:dio/dio.dart';
import '../../core/network/bounded_response.dart';
import '../../core/network/url_policy.dart';
import 'cms_xml_decoder.dart';
import 'android_spider_client.dart';
import 'builtin_spider.dart';
import '../models/site.dart';
import '../models/category.dart';
import '../models/video_list_result.dart';
import '../models/cms_video_detail.dart';

class PlayResult {
  final String url;
  final Map<String, String> headers;

  const PlayResult({required this.url, this.headers = const {}});
}

int _toInt(Object? value) => switch (value) {
  final num n => n.toInt(),
  final String s => int.tryParse(s) ?? 0,
  _ => 0,
};

/// 分类列表没有 `type_pid` 时，把已知父分类名映射到实际存在的叶子分类 ID。
/// 有显式 `type_pid` 的标准 CMS 已由上层按叶子分类展示，返回空映射。
Map<String, List<String>> flatParentChildIds(List<Category> categories) {
  if (categories.any((c) => c.typePid > 0)) return const {};
  const groups = {
    '连续剧': ['国产剧', '港澳剧', '日剧', '欧美剧', '台湾剧', '泰剧', '韩剧'],
    '电视剧': ['国产剧', '港澳剧', '日剧', '欧美剧', '台湾剧', '泰剧', '韩剧'],
    '电影': ['动作片', '喜剧片', '爱情片', '科幻片', '恐怖片', '剧情片', '战争片', '动漫电影'],
    '综艺': ['大陆综艺', '日韩综艺', '港台综艺', '欧美综艺'],
    '动漫': ['中国动漫', '日本动漫', '欧美动漫'],
    '短剧': [
      '古装仙侠',
      '现代都市',
      '穿越年代',
      '言情总裁',
      '重生民国',
      '反转爽剧',
      '脑洞悬疑',
      '擦边短剧',
      'AI漫剧',
    ],
    '体育赛事': ['足球', '篮球', '台球', '其他赛事'],
  };
  final idByName = <String, String>{};
  for (final c in categories) {
    idByName.putIfAbsent(c.name, () => c.id);
  }
  final result = <String, List<String>>{};
  for (final entry in groups.entries) {
    for (final c in categories) {
      if (c.name != entry.key) continue;
      final childIds = [
        for (final name in entry.value)
          if (idByName[name] case final id? when id != c.id) id,
      ];
      if (childIds.length >= 2) result.putIfAbsent(c.id, () => childIds);
    }
  }
  return result;
}

/// Unified data facade: portable CMS HTTP, built-in Dart spiders or
/// Android-local Spider calls.
class CmsApi {
  static const _maxCmsResponseBytes = 10 * 1024 * 1024;
  final Dio _dio;

  final AndroidSpiderClient _spider;
  final BuiltinSpiderClient _builtin;

  final Map<String, Map<String, List<String>>> _flatParentsByApi = {};

  CmsApi(this._dio, {AndroidSpiderClient? spider, BuiltinSpiderClient? builtin})
    : _spider = spider ?? AndroidSpiderClient(),
      _builtin = builtin ?? BuiltinSpiderClient(_dio);

  /// Built-in ports run in Dart everywhere; other `csp_` sites need Android.
  Future<Map<String, dynamic>> _invokeSpider(
    Site site,
    String method, {
    Map<String, dynamic> params = const {},
    CancelToken? cancelToken,
  }) => site.isBuiltinSpider
      ? _builtin.invoke(site, method, params: params, cancelToken: cancelToken)
      : _spider.invoke(site, method, params: params, cancelToken: cancelToken);

  Future<Map<String, dynamic>> _getJson(
    Site site, {
    Map<String, dynamic>? queryParameters,
    Duration sendTimeout = const Duration(seconds: 8),
    Duration receiveTimeout = const Duration(seconds: 8),
    CancelToken? cancelToken,
  }) async {
    if (site.retiredBridge) throw const FormatException('旧 JAR Bridge 已停用');
    if (site.isJar) {
      if (!site.isSupported) {
        throw const FormatException('该 JAR 片源仅支持 Android 设备');
      }
      final q = queryParameters ?? const <String, dynamic>{};
      final String method;
      final Map<String, dynamic> params;
      if (q.containsKey('wd')) {
        method = 'search';
        params = {'keyword': q['wd'], 'quick': false};
      } else if (q.containsKey('ids')) {
        method = 'detail';
        params = {
          'ids': [q['ids'].toString()],
        };
      } else if (q.containsKey('t')) {
        method = 'category';
        params = {
          'tid': q['t'].toString(),
          'page': (q['pg'] ?? 1).toString(),
          'filter': true,
          'extend': {if (q['year'] != null) 'year': q['year']},
        };
      } else {
        method = 'home';
        params = {'filter': true};
      }
      return _invokeSpider(
        site,
        method,
        params: params,
        cancelToken: cancelToken,
      );
    }
    final url = UrlPolicy.requireCmsApiUrl(site.api);
    final text = await getBoundedText(
      _dio,
      url.toString(),
      queryParameters: queryParameters,
      headers: site.headers,
      sendTimeout: sendTimeout,
      receiveTimeout: receiveTimeout,
      cancelToken: cancelToken,
      maxBytes: _maxCmsResponseBytes,
    );
    final trimmed = text.trimLeft();
    if (trimmed.startsWith('<')) return decodeCmsXml(text);
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('CMS 响应必须是 JSON 对象或 XML 文档');
    }
    return decoded;
  }

  /// 获取分类列表
  /// GET {api}?ac=class
  Future<List<Category>> fetchCategories(
    Site site, {
    CancelToken? cancelToken,
  }) async {
    final data = await _getJson(
      site,
      queryParameters: {'ac': 'class'},
      cancelToken: cancelToken,
    );
    final list = data['class'] is List ? data['class'] as List : const [];
    final categories = list
        .whereType<Map>()
        .map(
          (e) => Category.fromJson(
            Map<String, dynamic>.from(e),
            siteKey: site.key,
          ),
        )
        .toList();
    _flatParentsByApi[site.api] = flatParentChildIds(categories);
    return categories;
  }

  /// 获取分类内容列表
  /// GET {api}?ac=detail&t={categoryId}&pg={page}[&year={year}]
  Future<VideoListResult> fetchVideoList({
    required Site site,
    required String categoryId,
    int page = 1,
    String? year,
  }) async {
    final children = site.isJar || categoryId.isEmpty
        ? const <String>[]
        : (_flatParentsByApi[site.api]?[categoryId] ?? const <String>[]);
    if (children.length >= 2 && !children.contains(categoryId)) {
      return _fetchMergedVideoList(site, children, page, year);
    }
    final data = await _fetchCmsVideoPage(site, categoryId, page, year);
    return VideoListResult.fromJson(data, siteKey: site.key);
  }

  Future<Map<String, dynamic>> _fetchCmsVideoPage(
    Site site,
    String categoryId,
    int page,
    String? year,
  ) {
    final params = <String, dynamic>{
      'ac': 'detail',
      't': categoryId,
      'pg': page,
    };
    if (year != null && year.isNotEmpty) params['year'] = year;
    return _getJson(site, queryParameters: params);
  }

  // 部分站点的分类接口省略 type_pid，影片只挂在叶子分类下，父分类直接查询恒为空；
  // 而其接口 t 参数只接受单个整数，需并发取子分类对应页后合并。
  Future<VideoListResult> _fetchMergedVideoList(
    Site site,
    List<String> childIds,
    int page,
    String? year,
  ) async {
    Object? firstError;
    StackTrace? firstStack;
    final pages = await Future.wait(
      childIds.map((id) async {
        try {
          return await _fetchCmsVideoPage(site, id, page, year);
        } catch (e, st) {
          firstError ??= e;
          firstStack ??= st;
          return null;
        }
      }),
    );
    final ok = pages.whereType<Map<String, dynamic>>().toList();
    if (ok.isEmpty && firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
    final byId = <String, Map<String, dynamic>>{};
    var total = 0;
    var pageCount = 0;
    for (final json in ok) {
      total += _toInt(json['total']);
      pageCount = math.max(pageCount, _toInt(json['pagecount']));
      for (final row in (json['list'] as List? ?? const []).whereType<Map>()) {
        final item = Map<String, dynamic>.from(row);
        final key = item['vod_id']?.toString() ?? '';
        byId.putIfAbsent(key.isEmpty ? item.hashCode.toString() : key, () => item);
      }
    }
    final merged = byId.values.toList()
      ..sort((a, b) {
        final ta = (a['vod_time'] ?? a['vod_time_add'] ?? '').toString();
        final tb = (b['vod_time'] ?? b['vod_time_add'] ?? '').toString();
        return tb.compareTo(ta);
      });
    return VideoListResult.fromJson({
      'list': merged,
      'total': total,
      'pagecount': pageCount,
    }, siteKey: site.key);
  }

  /// 获取视频详情
  /// GET {api}?ac=detail&ids={id}
  Future<CmsVideoDetail?> fetchVideoDetail({
    required Site site,
    required String videoId,
    CancelToken? cancelToken,
  }) async {
    final data = await _getJson(
      site,
      queryParameters: {'ac': 'detail', 'ids': videoId},
      cancelToken: cancelToken,
    );
    final list = data['list'] is List ? data['list'] as List : const [];
    if (list.isEmpty) return null;
    final first = list.first;
    if (first is! Map) return null;
    return CmsVideoDetail.fromJson(
      Map<String, dynamic>.from(first),
      isJar: site.isJar,
    );
  }

  /// Resolve every plugin episode, even if its ID looks like an HTTP URL.
  Future<PlayResult> resolvePlayUrl({
    required Site site,
    required String flag,
    required String rawUrl,
  }) async {
    if (!site.isSupported) {
      throw const FormatException('该 JAR 片源仅支持 Android 设备');
    }
    if (!site.isJar) {
      throw ArgumentError.value(site.api, 'site', 'Not a spider source');
    }
    final data = await _invokeSpider(
      site,
      'play',
      params: {'flag': flag, 'id': rawUrl},
    );
    final parse = switch (data['parse']) {
      final num value => value.toInt(),
      final String value => int.tryParse(value) ?? 0,
      _ => 0,
    };
    if (parse != 0) {
      throw const FormatException('该线路仍需要网页解析，当前播放器无法直接播放');
    }
    final rawResolvedUrl = data['url']?.toString().trim() ?? '';
    if (rawResolvedUrl.isEmpty) {
      throw const FormatException('插件未返回有效播放地址');
    }
    final url = UrlPolicy.requirePlaybackUrl(rawResolvedUrl).toString();
    final merged = <String, String>{};
    for (final entry in site.headers.entries) {
      _putHeader(merged, entry.key, entry.value);
    }
    final rawHeader = _headerMap(data['header']);
    final rawHeaders = rawHeader.isNotEmpty ? rawHeader : _headerMap(data['headers']);
    for (final entry in rawHeaders.entries) {
      _putHeader(merged, entry.key, entry.value);
    }
    return PlayResult(url: url, headers: merged);
  }

  static Map<String, String> _headerMap(Object? raw) {
    Object? value = raw;
    if (value is String) {
      if (value.trim().isEmpty) return const {};
      try {
        value = jsonDecode(value);
      } on FormatException {
        return const {};
      }
    }
    if (value is! Map) return const {};
    return value.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  static void _putHeader(Map<String, String> dst, String rawKey, String value) {
    final trimmed = rawKey.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    const skipped = {'host', 'connection', 'content-length', 'accept-encoding'};
    if (skipped.contains(lower)) return;
    final key = lower == 'ua' || lower == 'user-agent'
        ? 'User-Agent'
        : lower == 'referer'
        ? 'Referer'
        : lower == 'cookie'
        ? 'Cookie'
        : trimmed;
    for (final existing in dst.keys.toList()) {
      if (existing.toLowerCase() == key.toLowerCase() && existing != key) {
        dst.remove(existing);
      }
    }
    dst[key] = value;
  }

  /// 搜索
  /// Request detail fields as well, so years/types can disambiguate remakes.
  /// GET {api}?ac=detail&wd={keyword}
  Future<VideoListResult> search({
    required Site site,
    required String keyword,
    CancelToken? cancelToken,
  }) async {
    final data = await _getJson(
      site,
      queryParameters: {'ac': 'detail', 'wd': keyword},
      cancelToken: cancelToken,
    );
    return VideoListResult.fromJson(data, siteKey: site.key);
  }
}
