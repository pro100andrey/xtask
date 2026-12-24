import 'dart:math';

const _passwordAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

/// Generates a cryptographically secure alphanumeric password of [length].
///
/// The alphabet contains only ASCII letters and digits so generated passwords
/// are URL-safe and free of POSIX shell or Windows batch metacharacters
/// (`& | % ^ $ ! " ' \ /`).
String generateSecurePassword({int length = 32, Random? random}) {
  if (length < 1) {
    throw ArgumentError.value(length, 'length', 'must be at least 1');
  }
  final rng = random ?? Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < length; i++) {
    buf.write(_passwordAlphabet[rng.nextInt(_passwordAlphabet.length)]);
  }
  return buf.toString();
}
