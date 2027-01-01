import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:streambox/data/sources/source_parser.dart';
import 'package:streambox/features/home/providers/categories_provider.dart';
import 'package:streambox/features/source/providers/source_provider.dart';

void main() {
  test(
    'warehouse detection and single-source parsing share one download',
    () async {
      var requests = 0;
      final dio = Dio()
        ..httpClientAdapter = _StringAdapter((options) {
          requests += 1;
          return '''{"sites":[{"key":"cms","name":"CMS","type":3,"api":"https://cms.example/api.php"}]}''';
        });
      final container = ProviderContainer(
        overrides: [
          dioProvider.overrideWithValue(dio),
          selectedSourceUrlProvider.overrideWith(
            (ref) => 'https://config.example/box.json',
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(await container.read(warehouseListProvider.future), isEmpty);
      expect(
        (await container.read(sourceConfigProvider.future))!.sites,
        hasLength(1),
      );
      expect(requests, 1);
    },
  );

  test('parses IDN HTTP image-hidden config split across binary chunks', () async {
    String? requestedUrl;
    const jsonText = '''
{
  "spider": "https://cdn.example/spider.jar;md5;0123456789abcdef0123456789abcdef",
  // 饭太硬注释
  "sites": [
    {"key":"jar","name":"玩偶","type":3,"api":"csp_WoGGGuard",},
    {"key":"cms","name":"普通源","type":3,"api":"https://cms.example/api.php"},
  ]
}
''';
    final tail = ascii.encode('MltRdYhp**${base64.encode(utf8.encode(jsonText))}');
    final bytes = Uint8List.fromList([
      0xFF, 0xD8, 0xFF, 0xE0, 0x80, 0xFE, 0xC3, 0x28,
      0xFF, 0xD9,
      ...tail,
    ]);
    final split = bytes.length ~/ 2;
    final dio = Dio()
      ..httpClientAdapter = _BytesAdapter((options) {
        requestedUrl = options.uri.toString();
        return [
          bytes.sublist(0, split),
          bytes.sublist(split),
        ];
      });

    final document = await SourceParser(
      dio,
    ).parseDocument('http://www.饭太硬.net/tv');

    expect(requestedUrl, 'http://www.xn--sss604efuw.net/tv');
    final config = document.config!;
    expect(config.configUrl, 'http://www.xn--sss604efuw.net/tv');
    expect(config.sites, hasLength(2));
    expect(config.sites[0].isJar, isTrue);
    expect(config.sites[0].name, '玩偶');
    expect(config.cmsSites.map((s) => s.key), ['cms']);
  });

  test('parses plain base64 encoded config', () async {
    final payload = base64.encode(
      utf8.encode(
        '{"sites":[{"key":"cms","name":"CMS","type":3,"api":"https://cms.example/api.php"}]}',
      ),
    );
    final dio = Dio()
      ..httpClientAdapter = _BytesAdapter((options) {
        return [ascii.encode('  $payload\n')];
      });

    final config = await SourceParser(
      dio,
    ).parse('https://config.example/box.txt');

    expect(config.sites, hasLength(1));
    expect(config.sites.single.key, 'cms');
  });

  test('image config ignores marker lookalikes before valid payload', () async {
    final good = ascii.encode(
      'Abcd1234**${base64.encode(utf8.encode('{"sites":[{"key":"ok","name":"OK","type":3,"api":"https://cms.example/api.php"}]}'))}',
    );
    final bytes = Uint8List.fromList([
      ...ascii.encode('Zzxy9876**not-base64!!!'),
      ...good,
    ]);
    final dio = Dio()
      ..httpClientAdapter = _BytesAdapter((options) => [bytes]);

    final config = await SourceParser(
      dio,
    ).parse('https://config.example/box.jpg');

    expect(config.sites.single.key, 'ok');
  });

  test('rejects undecodable binary body with readable message', () async {
    final dio = Dio()
      ..httpClientAdapter = _BytesAdapter((options) {
        return [
          Uint8List.fromList([0xFF, 0xD8, 0x80, 0xFE, 0xFF, 0xD9, 0x00, 0x01]),
        ];
      });

    await expectLater(
      SourceParser(dio).parse('https://config.example/bad.bin'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('配置内容无效'),
        ),
      ),
    );
  });

  test('default redirect validator allows HTTP but blocks non-HTTP schemes', () async {
    final redirecting = Dio()
      ..httpClientAdapter = _RedirectOnceAdapter(
        'http://other.example:8080/config',
      );
    final redirected = await SourceParser(
      redirecting,
    ).parse('https://config.example/start');
    expect(redirected.sites, hasLength(1));

    final toFtp = Dio()
      ..httpClientAdapter = _RedirectOnceAdapter('ftp://other.example/config');
    await expectLater(
      SourceParser(toFtp).parse('https://config.example/start'),
      throwsA(isA<FormatException>()),
    );
  });
}

class _StringAdapter implements HttpClientAdapter {
  final String Function(RequestOptions options) body;

  _StringAdapter(this.body);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      body(options),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _RedirectOnceAdapter implements HttpClientAdapter {
  final String location;

  _RedirectOnceAdapter(this.location);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final isFirst = options.uri.host == 'config.example';
    return ResponseBody(
      Stream.fromIterable([
        Uint8List.fromList(
          utf8.encode('{"sites":[{"key":"ok","name":"OK","type":3,"api":"https://cms.example/api.php"}]}'),
        ),
      ]),
      isFirst ? 302 : 200,
      headers: {if (isFirst) 'location': [location]},
    );
  }

  @override
  void close({bool force = false}) {}
}

class _BytesAdapter implements HttpClientAdapter {
  final List<List<int>> Function(RequestOptions options) chunks;

  _BytesAdapter(this.chunks);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody(
      Stream.fromIterable(chunks(options).map(Uint8List.fromList)),
      200,
    );
  }

  @override
  void close({bool force = false}) {}
}
