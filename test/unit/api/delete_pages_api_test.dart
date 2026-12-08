import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_go/core/api/paperless_api.dart';

class _RecordingAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString('', 200);
  }

  @override
  void close({bool force = false}) {}
}

PaperlessApi _makeApi(_RecordingAdapter adapter) {
  final dio = Dio(
    BaseOptions(
      baseUrl: 'https://paperless.example.com/',
      headers: {'Authorization': 'Token test-token'},
      validateStatus: (status) => status != null && status >= 200 && status < 300,
    ),
  );
  dio.httpClientAdapter = adapter;
  return PaperlessApi(dio);
}

void main() {
  group('PaperlessApi.deletePages', () {
    test('POSTs to api/documents/bulk_edit/ with delete_pages and 1-indexed pages', () async {
      final adapter = _RecordingAdapter();
      final api = _makeApi(adapter);

      await api.deletePages(5, [2]);

      expect(adapter.requests, hasLength(1));
      final request = adapter.requests.first;
      expect(request.method, equals('POST'));
      expect(request.path, equals('api/documents/bulk_edit/'));
      expect(
        request.data,
        equals({
          'documents': [5],
          'method': 'delete_pages',
          'parameters': {'pages': [2]},
        }),
      );
    });
  });
}
