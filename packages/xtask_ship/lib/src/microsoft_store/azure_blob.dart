/// The upload of a submission package to the Azure Blob a SAS URL names.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/http_transport.dart';
import 'client.dart';
import 'errors.dart';

const maxAzureBlockCount = 50000;

/// Streams [archiveFile] to the SAS URL [sasUrl], as
/// [MicrosoftStoreClient.uploadPackageBlob] says.
Future<void> putPackageBlob(
  VerbContext context,
  Uri sasUrl,
  File archiveFile, {
  required ShipHttpTransport transport,
  required int chunkThresholdBytes,
  required int chunkSizeBytes,
  required int maxAttempts,
  required Future<void> Function(Duration delay)? sleep,
  required DateTime Function() now,
  required List<String> knownSecrets,
}) async {
  if (chunkThresholdBytes <= 0) {
    throw ArgumentError.value(
      chunkThresholdBytes,
      'chunkThresholdBytes',
      'must be positive',
    );
  }
  if (chunkSizeBytes <= 0) {
    throw ArgumentError.value(
      chunkSizeBytes,
      'chunkSizeBytes',
      'must be positive',
    );
  }
  if (sasUrl.scheme != 'https' || sasUrl.host.isEmpty) {
    throw const ShipException(
      'refusing to upload Microsoft Store package to non-HTTPS SAS URL',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!archiveFile.existsSync()) {
    throw ShipException(
      'package archive to upload does not exist: `${archiveFile.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final normalizedSasUrl = normalizeAzureSasUri(sasUrl);
  final length = archiveFile.lengthSync();
  final sasSecrets = _collectSasSecrets(normalizedSasUrl, sasUrl, knownSecrets);

  if (length <= chunkThresholdBytes) {
    final response = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: 'PUT',
        uri: normalizedSasUrl,
        headers: const {
          'x-ms-blob-type': 'BlockBlob',
          'Content-Type': 'application/zip',
        },
        bodyStream: archiveFile.openRead(),
        contentLength: length,
      ),
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: now,
    );

    if (!response.isSuccess) {
      throw buildError(
        service: 'Azure Blob package upload',
        method: 'PUT',
        uri: normalizedSasUrl,
        response: response,
        secrets: sasSecrets,
      );
    }
    return;
  }

  final blockCount = (length + chunkSizeBytes - 1) ~/ chunkSizeBytes;
  if (blockCount > maxAzureBlockCount) {
    throw ShipException(
      'package archive `${archiveFile.path}` ($length bytes) requires '
      '$blockCount Azure Blob blocks at chunk size $chunkSizeBytes, '
      'exceeding Azure limit of $maxAzureBlockCount blocks',
      exitCode: ExitCode.invalidFile,
    );
  }

  final blockIds = <String>[];
  for (var blockIndex = 0; blockIndex < blockCount; blockIndex++) {
    final offset = blockIndex * chunkSizeBytes;
    final end = offset + chunkSizeBytes > length
        ? length
        : offset + chunkSizeBytes;
    final blockLen = end - offset;
    // Fixed 8-byte ASCII ID -> padded 12-char Base64 (all blocks must share
    // identical pre-encoding length per Azure Blob Storage requirements).
    final blockId = base64.encode(
      utf8.encode(blockIndex.toString().padLeft(8, '0')),
    );
    blockIds.add(blockId);

    final blockUri = appendQueryParams(
      normalizedSasUrl,
      'comp=block&blockid=${Uri.encodeQueryComponent(blockId)}',
    );
    final response = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: 'PUT',
        uri: blockUri,
        headers: const {'Content-Type': 'application/octet-stream'},
        bodyStream: archiveFile.openRead(offset, end),
        contentLength: blockLen,
      ),
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: now,
    );

    if (!response.isSuccess) {
      throw buildError(
        service: 'Azure Blob Put Block ($blockIndex/$blockCount)',
        method: 'PUT',
        uri: blockUri,
        response: response,
        secrets: sasSecrets,
      );
    }
  }

  final xmlBuf = StringBuffer()
    ..write('<?xml version="1.0" encoding="utf-8"?><BlockList>');
  for (final id in blockIds) {
    xmlBuf.write('<Latest>$id</Latest>');
  }
  xmlBuf.write('</BlockList>');
  final xmlBytes = Uint8List.fromList(utf8.encode(xmlBuf.toString()));

  final blockListUri = appendQueryParams(normalizedSasUrl, 'comp=blocklist');
  final commitResponse = await sendWithRetry(
    context,
    transport,
    () => ShipHttpRequest(
      method: 'PUT',
      uri: blockListUri,
      headers: const {
        'Content-Type': 'application/xml; charset=utf-8',
        'x-ms-blob-content-type': 'application/zip',
      },
      bodyBytes: xmlBytes,
    ),
    maxAttempts: maxAttempts,
    sleep: sleep,
    now: now,
  );

  if (!commitResponse.isSuccess) {
    throw buildError(
      service: 'Azure Blob Put Block List',
      method: 'PUT',
      uri: blockListUri,
      response: commitResponse,
      secrets: sasSecrets,
    );
  }
}

/// What a message about the blob upload must not show: [knownSecrets] and the
/// parts of the SAS query.
List<String> _collectSasSecrets(
  Uri normalizedUri,
  Uri originalUri,
  List<String> knownSecrets,
) {
  final secrets = <String>[...knownSecrets];
  for (final uri in [normalizedUri, originalUri]) {
    if (uri.hasQuery && uri.query.isNotEmpty) {
      secrets.add(uri.query);
      for (final part in uri.query.split('&')) {
        final eq = part.indexOf('=');
        if (eq >= 0 && eq + 1 < part.length) {
          secrets.add(part.substring(eq + 1));
        }
      }
      for (final value in uri.queryParameters.values) {
        if (value.isNotEmpty) {
          secrets.add(value);
        }
      }
    }
  }
  return secrets;
}

Uri normalizeAzureSasUri(Uri uri) {
  if (!uri.hasQuery || !uri.query.contains('+')) {
    return uri;
  }
  return uri.replace(query: uri.query.replaceAll('+', '%2B'));
}

Uri appendQueryParams(Uri uri, String extraQuery) {
  final existing = uri.query;
  final combined = existing.isEmpty ? extraQuery : '$existing&$extraQuery';
  return uri.replace(query: combined);
}
