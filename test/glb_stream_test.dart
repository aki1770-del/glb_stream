import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:glb_stream/glb_stream.dart';
import 'package:test/test.dart';

/// Builds a minimal valid GLB byte stream with the given JSON document and
/// optional binary chunk, applying GLB 4-byte padding rules.
Uint8List buildGlb(Map<String, dynamic> document, [List<int>? bin]) {
  final jsonBytes = utf8.encode(jsonEncode(document));
  final jsonPaddedLen = ((jsonBytes.length + 3) ~/ 4) * 4;
  final jsonPad = jsonPaddedLen - jsonBytes.length;

  final binBytes = bin ?? const <int>[];
  final binPaddedLen = ((binBytes.length + 3) ~/ 4) * 4;
  final binPad = binPaddedLen - binBytes.length;

  // Total: 12 (header) + 8 (json chunk header) + jsonPaddedLen
  //      + (bin == null ? 0 : 8 + binPaddedLen)
  final hasBin = bin != null;
  final totalLen = 12 +
      8 +
      jsonPaddedLen +
      (hasBin ? 8 + binPaddedLen : 0);

  final out = BytesBuilder();
  // Header
  out.add(_u32le(0x46546C67)); // magic 'glTF'
  out.add(_u32le(2)); // version
  out.add(_u32le(totalLen));
  // JSON chunk
  out.add(_u32le(jsonPaddedLen));
  out.add(_u32le(0x4E4F534A)); // 'JSON'
  out.add(jsonBytes);
  out.add(List<int>.filled(jsonPad, 0x20)); // space padding
  // BIN chunk (optional)
  if (hasBin) {
    out.add(_u32le(binPaddedLen));
    out.add(_u32le(0x004E4942)); // 'BIN\0'
    out.add(binBytes);
    out.add(List<int>.filled(binPad, 0x00));
  }
  return out.toBytes();
}

List<int> _u32le(int v) {
  final b = ByteData(4)..setUint32(0, v, Endian.little);
  return b.buffer.asUint8List();
}

/// Chunks a byte buffer into a Stream<List<int>> with the given slice size,
/// simulating an HTTP byte stream or staged file read.
Stream<List<int>> _chunkStream(Uint8List bytes, int chunkSize) async* {
  for (var i = 0; i < bytes.length; i += chunkSize) {
    final end = (i + chunkSize < bytes.length) ? i + chunkSize : bytes.length;
    yield bytes.sublist(i, end);
  }
}

void main() {
  group('GlbStreamParser', () {
    test('parses a minimal JSON-only GLB', () async {
      final glb = buildGlb({'asset': {'version': '2.0'}});
      final parser = GlbStreamParser();
      final events = await parser.parse(_chunkStream(glb, 64)).toList();

      expect(events, hasLength(2));
      final header = events[0] as GlbHeader;
      expect(header.version, 2);
      expect(header.length, glb.length);
      final json = events[1] as GlbJsonChunk;
      expect(json.document['asset'], isA<Map<String, dynamic>>());
      expect((json.document['asset'] as Map<String, dynamic>)['version'], '2.0');
    });

    test('parses a GLB with a binary chunk', () async {
      final binBytes = List<int>.generate(100, (i) => i);
      final glb = buildGlb({'asset': {'version': '2.0'}}, binBytes);
      final parser = GlbStreamParser();
      final events = await parser.parse(_chunkStream(glb, 32)).toList();

      expect(events.first, isA<GlbHeader>());
      expect(events[1], isA<GlbJsonChunk>());

      // All remaining events should be binary chunk slices summing to 100 bytes.
      final binEvents = events.whereType<GlbBinaryChunkData>().toList();
      expect(binEvents, isNotEmpty);
      final reassembled = <int>[];
      for (final ev in binEvents) {
        expect(ev.totalLength, 100);
        expect(ev.offset, reassembled.length);
        reassembled.addAll(ev.bytes);
      }
      expect(reassembled, binBytes);
      expect(binEvents.last.isFinal, isTrue);
    });

    test('emits binary chunk progressively across many small reads', () async {
      // 4 KB binary chunk delivered 17 bytes at a time forces many slices.
      final binBytes = List<int>.generate(4096, (i) => i & 0xFF);
      final glb = buildGlb({'asset': {'version': '2.0'}}, binBytes);
      final parser = GlbStreamParser();
      final events = await parser.parse(_chunkStream(glb, 17)).toList();

      final binEvents = events.whereType<GlbBinaryChunkData>().toList();
      expect(
        binEvents.length,
        greaterThan(10),
        reason: 'parser should emit multiple slices, not buffer the whole BIN',
      );

      final reassembled = <int>[];
      for (final ev in binEvents) {
        reassembled.addAll(ev.bytes);
      }
      expect(reassembled, binBytes);
    });

    test('rejects non-GLB magic', () async {
      final bad = Uint8List.fromList(List<int>.filled(64, 0xAA));
      final parser = GlbStreamParser();
      await expectLater(
        parser.parse(_chunkStream(bad, 32)).toList(),
        throwsA(isA<GlbParseException>()),
      );
    });

    test('rejects truncated header', () async {
      final tooShort = Uint8List.fromList([0x67, 0x6C, 0x54, 0x46]); // 'glTF' only
      final parser = GlbStreamParser();
      await expectLater(
        parser.parse(_chunkStream(tooShort, 4)).toList(),
        throwsA(isA<GlbParseException>()),
      );
    });

    test('parses Khronos Box.glb sample asset progressively', () async {
      // Real-world fixture from the Khronos glTF-Sample-Assets repository
      // (CC0 public domain). Box.glb is a minimal valid GLB containing a
      // single textured cube — well below the size threshold where streaming
      // matters, but provides a sanity-check that the parser handles real
      // glTF documents from the canonical conformance source.
      final file = File('test/fixtures/Box.glb');
      if (!file.existsSync()) {
        markTestSkipped('test/fixtures/Box.glb not present; download from '
            'https://github.com/KhronosGroup/glTF-Sample-Assets');
        return;
      }
      final bytes = await file.readAsBytes();
      // Slice into 200-byte chunks to exercise the streaming path on a real GLB.
      final parser = GlbStreamParser();
      final events = await parser.parse(_chunkStream(bytes, 200)).toList();

      final header = events.first as GlbHeader;
      expect(header.version, 2);
      expect(header.length, bytes.length);

      final json = events[1] as GlbJsonChunk;
      expect(json.document.containsKey('asset'), isTrue);
      expect(json.document.containsKey('scenes'), isTrue);
      expect(json.document.containsKey('meshes'), isTrue);

      // Box.glb has a non-trivial BIN chunk (mesh data); reassemble + verify.
      final binEvents = events.whereType<GlbBinaryChunkData>().toList();
      expect(binEvents, isNotEmpty);
      final reassembled = BytesBuilder()
        ..add(binEvents.expand((e) => e.bytes).toList());
      expect(reassembled.length, binEvents.first.totalLength);
    });

    test('rejects wrong JSON chunk type', () async {
      // Build a header + a chunk with wrong type tag.
      final out = BytesBuilder()
        ..add(_u32le(0x46546C67))
        ..add(_u32le(2))
        ..add(_u32le(28)) // total length = header(12) + chunkHeader(8) + 8 bytes body
        ..add(_u32le(8)) // chunk length
        ..add(_u32le(0xDEADBEEF)) // wrong type
        ..add(List<int>.filled(8, 0));
      final parser = GlbStreamParser();
      await expectLater(
        parser.parse(_chunkStream(out.toBytes(), 16)).toList(),
        throwsA(isA<GlbParseException>()),
      );
    });
  });
}
