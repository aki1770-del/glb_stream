/// Events emitted by [GlbStreamParser.parse] as a GLB byte stream is consumed.
sealed class GlbEvent {
  const GlbEvent();
}

/// The 12-byte GLB header parsed from the start of the stream.
///
/// Per the Khronos GLB specification:
/// - The first 4 bytes are the magic value `glTF` (`0x46546C67` little-endian).
/// - The next 4 bytes are the container `version` (currently always `2`).
/// - The final 4 bytes are the total `length` in bytes including the header.
final class GlbHeader extends GlbEvent {
  const GlbHeader({required this.version, required this.length});

  /// The glTF container version. Always `2` for valid glTF 2.0 GLB files.
  final int version;

  /// The total length of the GLB in bytes (header + chunks).
  final int length;

  @override
  String toString() => 'GlbHeader(version: $version, length: $length)';
}

/// The decoded JSON chunk — the glTF document.
///
/// The JSON chunk is the first chunk after the header. It contains the
/// structured glTF 2.0 document describing scenes, nodes, meshes, etc.
final class GlbJsonChunk extends GlbEvent {
  const GlbJsonChunk(this.document);

  /// The glTF document decoded from UTF-8 JSON.
  ///
  /// The document is NOT further validated against the glTF 2.0 schema.
  /// Use a downstream loader (e.g. `gltf_loader`) for schema validation.
  final Map<String, dynamic> document;

  @override
  String toString() => 'GlbJsonChunk(keys: ${document.keys.toList()})';
}

/// A slice of the binary chunk emitted as bytes arrive on the input stream.
///
/// The binary chunk follows the JSON chunk and contains raw buffer data
/// (vertex attributes, indices, texture bytes, etc.). For very large GLBs,
/// multiple [GlbBinaryChunkData] events are emitted as the stream progresses.
final class GlbBinaryChunkData extends GlbEvent {
  const GlbBinaryChunkData({
    required this.bytes,
    required this.offset,
    required this.totalLength,
  });

  /// A contiguous slice of binary-chunk bytes, in stream order.
  final List<int> bytes;

  /// The byte offset of [bytes] within the full binary chunk.
  final int offset;

  /// The total length of the binary chunk in bytes (from the chunk header).
  final int totalLength;

  /// Whether this slice completes the binary chunk.
  bool get isFinal => offset + bytes.length >= totalLength;

  @override
  String toString() =>
      'GlbBinaryChunkData(offset: $offset, bytes: ${bytes.length}, '
      'totalLength: $totalLength, final: $isFinal)';
}

/// Thrown when the input stream is not a valid GLB.
class GlbParseException implements Exception {
  const GlbParseException(this.message);
  final String message;
  @override
  String toString() => 'GlbParseException: $message';
}
