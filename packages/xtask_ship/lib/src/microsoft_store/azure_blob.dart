/// The SAS URL of the Azure Blob a submission package is uploaded to.
library;

const maxAzureBlockCount = 50000;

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
