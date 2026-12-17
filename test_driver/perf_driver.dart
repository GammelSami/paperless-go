import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
      responseDataCallback: (data) async {
        if (data == null) return;
        final outPath = Platform.environment['BENCH_OUT'] ??
            '/tmp/paperless_go_bench.json';
        final file = File(outPath);
        await file.parent.create(recursive: true);
        await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(data),
        );
        stdout.writeln('BENCH_SAVED: $outPath');
      },
    );
