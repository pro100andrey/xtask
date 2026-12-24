/// Google Play Developer API v3 (`androidpublisher/v3`) transactional client,
/// RS256 service-account / OIDC OAuth2 authentication, resumable streaming
/// `.aab` upload, deobfuscation uploads, and `googlePlayUpload` verb.
library;

export 'google_play/auth.dart'
    show googleJwtBearerGrantType, googlePlayPublisherScope;
export 'google_play/client.dart' show GooglePlayClient;
export 'google_play/upload.dart'
    show GooglePlayUploadResult, googlePlayUpload, uploadToGooglePlay;
