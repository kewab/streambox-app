import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streambox/data/models/category.dart';
import 'package:streambox/data/models/site.dart';
import 'package:streambox/data/models/video_list_result.dart';
import 'package:streambox/data/sources/cms_api.dart';

void main() {
  const xmlSite = Site(
    key: 'xml',
    name: 'XML CMS',
    type: 0,
    api: 'https://cms.example/api.php',
  );

  test('CMS API decodes XML classes, lists and details', () async {
    final dio = Dio()..httpClientAdapter = _CmsXmlAdapter();
    final api = CmsApi(dio);

    final categories = await api.fetchCategories(xmlSite);
    expect(categories.single.id, '1');
    expect(categories.single.name, '电影');

    final page = await api.fetchVideoList(
      site: xmlSite,
      categoryId: '1',
      page: 2,
    );
    expect(page.total, 21);
    expect(page.pageCount, 3);
    expect(page.items.single.title, '测试影片');
    expect(page.items.single.year, '2026');

    final search = await api.search(site: xmlSite, keyword: '测试影片');
    expect(search.items.single.year, '2026');
    expect(search.items.single.id, '7');

    final detail = await api.fetchVideoDetail(site: xmlSite, videoId: '7');
    expect(detail, isNotNull);
    expect(detail!.vodName, '测试影片');
    expect(detail.vodContent, '简介内容');
    expect(detail.sourceNames.single, contains('1080P'));
    expect(
      detail.episodeGroups.single.single.url,
      'http://media.example/1.m3u8',
    );
  });

  test('CMS JSON coercion accepts numeric strings and scalar text fields', () {
    final category = Category.fromJson({
      'type_id': 8,
      'type_name': 2026,
      'type_pid': '7',
    }, siteKey: 'site');
    final page = VideoListResult.fromJson({
      'total': '12',
      'pagecount': '3',
      'list': [
        {'vod_id': 1, 'vod_name': 2026, 'vod_pic': 123, 'vod_year': 2026},
      ],
    }, siteKey: 'site');

    expect(category.name, '2026');
    expect(category.typePid, 7);
    expect(page.total, 12);
    expect(page.pageCount, 3);
    expect(page.items.single.title, '2026');
    expect(page.items.single.year, '2026');
  });

  test('flat categories without type_pid expand empty parents into child pages', () async {
    const site = Site(
      key: 'hn',
      name: '红牛',
      type: 3,
      api: 'https://hongniu.example/api.php/provide/vod/',
    );
    final requestedT = <String>[];
    final dio = Dio()
      ..httpClientAdapter = _FlatCmsAdapter((t) {
        if (t == null) {
          return {
            'class': [
              {'type_id': 2, 'type_name': '连续剧'},
              {'type_id': 12, 'type_name': '国产剧'},
              {'type_id': 13, 'type_name': '港澳剧'},
              {'type_id': 14, 'type_name': '日剧'},
              {'type_id': 15, 'type_name': '欧美剧'},
            ],
          };
        }
        requestedT.add(t);
        if (t == '2') {
          return {'total': 0, 'pagecount': 0, 'list': const []};
        }
        if (t == '14') throw StateError('child temporarily down');
        if (t == '15') {
          return {
            'total': 100,
            'pagecount': 5,
            'list': [
              {'vod_id': '9', 'vod_name': '欧美剧独片', 'vod_time': '2027-01-01 09:00:00'},
            ],
          };
        }
        return {
          'total': t == '12' ? 30 : 10,
          'pagecount': t == '12' ? 2 : 1,
          'list': t == '12'
              ? [
                  {'vod_id': '1', 'vod_name': '国产A', 'vod_time': '2027-01-01 12:00:00'},
                  {'vod_id': '3', 'vod_name': '国产B', 'vod_time': '2027-01-01 10:00:00'},
                ]
              : [
                  {'vod_id': '2', 'vod_name': '港澳A', 'vod_time': '2027-01-01 13:00:00'},
                  {'vod_id': '1', 'vod_name': '重复国产A', 'vod_time': '2027-01-01 12:00:00'},
                ],
        };
      });
    final api = CmsApi(dio);

    await api.fetchCategories(site);
    requestedT.clear();
    final merged = await api.fetchVideoList(site: site, categoryId: '2');
    expect(requestedT.toSet(), {'12', '13', '14', '15'});
    expect(merged.total, 140);
    expect(merged.pageCount, 5);
    expect(merged.items.map((v) => v.id), ['2', '1', '3', '9']);

    requestedT.clear();
    final leaf = await api.fetchVideoList(site: site, categoryId: '15');
    expect(requestedT, ['15']);
    expect(leaf.items.single.id, '9');
  });

  test('flatParentChildIds leaves standard hierarchical CMS untouched', () {
    final categories = [
      Category(id: '1', name: '电影', type: CategoryType.dynamic, typePid: 0),
      Category(id: '5', name: '动作片', type: CategoryType.dynamic, typePid: 1),
      Category(id: '6', name: '喜剧片', type: CategoryType.dynamic, typePid: 1),
    ];
    expect(flatParentChildIds(categories), isEmpty);
  });
}

class _FlatCmsAdapter implements HttpClientAdapter {
  final Map<String, dynamic>? Function(String? t) onQuery;

  _FlatCmsAdapter(this.onQuery);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final t = options.uri.queryParameters['t'];
    final payload = onQuery(t);
    return ResponseBody.fromString(
      jsonEncode(payload ?? {'list': const []}),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _CmsXmlAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.queryParameters.containsKey('wd')) {
      expect(
        options.uri.queryParameters['ac'],
        'detail',
        reason: '搜索需要年份等消歧字段',
      );
    }
    final body = options.uri.queryParameters['ac'] == 'class'
        ? _classesXml
        : options.uri.queryParameters.containsKey('ids')
        ? _detailXml
        : _listXml;
    return ResponseBody.fromString(
      body,
      200,
      headers: {
        Headers.contentTypeHeader: ['application/xml; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _classesXml = '''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="5.1"><class><ty id="1">电影</ty></class></rss>
''';

const _listXml = '''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="5.1"><list page="2" pagecount="3" recordcount="21">
  <video><id>7</id><name>测试影片</name><pic>https://img.example/7.jpg</pic>
  <year>2026</year><type>剧情</type><note>更新</note></video>
</list></rss>
''';

const _detailXml = r'''
<?xml version="1.0" encoding="UTF-8"?>
<rss version="5.1"><list page="1" pagecount="1" recordcount="1">
  <video><id>7</id><name>测试影片</name><pic>https://img.example/7.jpg</pic>
  <des><![CDATA[简介<br>内容]]></des><year>2026</year>
  <dl><dd flag="1080P"><![CDATA[第1集$http://media.example/1.m3u8]]></dd></dl>
  </video>
</list></rss>
''';
