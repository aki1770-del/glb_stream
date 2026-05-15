import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'events.dart';

/// GLB chunk-type tag for the JSON chunk: `JSON` in little-endian ASCII.
const int _chunkTypeJson = 0x4E4F534A;

/// GLB chunk-type tag for the binary chunk: `BIN\0` in little-endian ASCII.
const int _chunkTypeBin = 0x004E4942;

/// GLB magic value: `glTF` in little-endian ASCII.
const int _glbMagic = 0x46546C67;

/// The fixed size of the GLB header in bytes.
const int _headerSize = 12;

/// The fixed size of a chunk header (length + type) in bytes.
const int _chunkHeaderSize = 8;

/// Streaming parser for the glTF 2.0 binary container (.glb) format.
///
/// Emits [GlbHeader], [GlbJsonChunk], and zero or more [GlbBinaryChunkData]
/// events progressively as bytes arrive on the input stream.
///
/// The parser holds a small internal buffer for header + JSON chunk
/// (typically a few KB to a few MB depending on the glTF document size),
/// but does NOT buffer the binary chunk — those bytes are emitted as
/// [GlbBinaryChunkData] slices in stream order.
class GlbStreamParser {
  /// Parses `byteStream` as a GLB and emits events progressively.
  ///
  /// Throws [GlbParseException] on malformed input.
  Stream<GlbEvent> parse(Stream<List<int>> byteStream) async* {
    final reader = _ChunkReader(byteStream);
    try {
      // 1. Header (12 bytes)
      final headerBytes = await reader.readExactly(_headerSize);
      final headerData = ByteData.sublistView(headerBytes);
      final magic = headerData.getUint32(0, Endian.little);
      if (magic != _glbMagic) {
        throw GlbParseException(
          'Invalid GLB magic: expected 0x${_glbMagic.toRadixString(16)}, '
          'got 0x${magic.toRadixString(16)}',
        );
      }
      final version = headerData.getUint32(4, Endian.little);
      final totalLength = headerData.getUint32(8, Endian.little);
      yield GlbHeader(version: version, length: totalLength);

      // 2. JSON chunk header (8 bytes) + body
      final jsonHeader = await reader.readExactly(_chunkHeaderSize);
      final jsonHeaderData = ByteData.sublistView(jsonHeader);
      final jsonLen = jsonHeaderData.getUint32(0, Endian.little);
      final jsonType = jsonHeaderData.getUint32(4, Endian.little);
      if (jsonType != _chunkTypeJson) {
        throw GlbParseException(
          'Expected JSON chunk type 0x${_chunkTypeJson.toRadixString(16)} '
          'but got 0x${jsonType.toRadixString(16)}',
        );
      }
      final jsonBytes = await reader.readExactly(jsonLen);
      final jsonString = utf8.decode(_trimPadding(jsonBytes, 0x20));
      final document = jsonDecode(jsonString) as Map<String, dynamic>;
      yield GlbJsonChunk(document);

      // 3. Optional BIN chunk header (8 bytes) + body streamed in slices
      if (await reader.hasMore()) {
        final binHeader = await reader.readExactly(_chunkHeaderSize);
        final binHeaderData = ByteData.sublistView(binHeader);
        final binLen = binHeaderData.getUint32(0, Endian.little);
        final binType = binHeaderData.getUint32(4, Endian.little);
        if (binType != _chunkTypeBin) {
          throw GlbParseException(
            'Expected BIN chunk type 0x${_chunkTypeBin.toRadixString(16)} '
            'but got 0x${binType.toRadixString(16)}',
          );
        }

        var emitted = 0;
        while (emitted < binLen) {
          final slice = await reader.readSomeUpTo(binLen - emitted);
          if (slice.isEmpty) {
            throw GlbParseException(
              'Unexpected end of stream in BIN chunk at offset '
              '$emitted of $binLen',
            );
          }
          yield GlbBinaryChunkData(
            bytes: slice,
            offset: emitted,
            totalLength: binLen,
          );
          emitted += slice.length;
        }
      }
    } finally {
      await reader.close();
    }
  }

  /// Strips trailing padding bytes (`0x20` for JSON; `0x00` for BIN) per the
  /// GLB specification's 4-byte chunk alignment rule.
  List<int> _trimPadding(List<int> bytes, int paddingByte) {
    var end = bytes.length;
    while (end > 0 && bytes[end - 1] == paddingByte) {
      end--;
    }
    return bytes.sublist(0, end);
  }
}

/// Pulls a Stream<List<int>> into a small internal buffer and serves
/// exactly-N reads (for headers) and up-to-N reads (for streaming).
class _ChunkReader {
  _ChunkReader(Stream<List<int>> source) : _iter = StreamIterator(source);

  final StreamIterator<List<int>> _iter;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  bool _drained = false;

  /// Returns true if more bytes are available; actively refills the buffer
  /// once if needed, so this is truthful after the source ends.
  Future<bool> hasMore() async {
    if (_buf.length > 0) return true;
    return _refill();
  }

  Future<bool> _refill() async {
    if (_drained) return false;
    final next = await _iter.moveNext();
    if (!next) {
      _drained = true;
      return false;
    }
    _buf.add(_iter.current);
    return true;
  }

  /// Reads exactly `n` bytes from the stream, blocking until enough arrive.
  Future<Uint8List> readExactly(int n) async {
    while (_buf.length < n) {
      final more = await _refill();
      if (!more) {
        throw GlbParseException(
          'Unexpected end of stream: expected $n bytes, '
          'have ${_buf.length}',
        );
      }
    }
    final all = _buf.takeBytes();
    final head = Uint8List.fromList(all.sublist(0, n));
    if (all.length > n) {
      _buf.add(all.sublist(n));
    }
    return head;
  }

  /// Reads up to `max` bytes; returns whatever is currently available, or
  /// pulls one more chunk from the source if the buffer is empty.
  Future<List<int>> readSomeUpTo(int max) async {
    if (_buf.length == 0) {
      final more = await _refill();
      if (!more && _buf.length == 0) return const <int>[];
    }
    final all = _buf.takeBytes();
    if (all.length <= max) {
      return all;
    }
    _buf.add(all.sublist(max));
    return all.sublist(0, max);
  }

  Future<void> close() async {
    await _iter.cancel();
  }
}
