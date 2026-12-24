/// The failure every verb reports with an exit code.
library;

import 'package:xtask/xtask.dart';

/// Base exception for `xtask_ship` operations, carrying the [ExitCode] a verb
/// should return when catching it.
class ShipException implements Exception {
  /// Creates a [ShipException] with an actionable [message] and an [ExitCode]
  /// (`1`, `2`, `3`, or `4`).
  const ShipException(
    this.message, {
    this.exitCode = ExitCode.taskFailed,
    this.cause,
  }) : assert(
         exitCode == ExitCode.taskFailed ||
             exitCode == ExitCode.invalidFile ||
             exitCode == ExitCode.missingTool ||
             exitCode == ExitCode.continuationFailed,
         'exitCode must be one of ExitCode 1, 2, 3, or 4',
       );

  /// Actionable diagnostic message safe for terminal and CI logs.
  final String message;

  /// Process exit code from [ExitCode] (`1`, `2`, `3`, or `4`).
  final int exitCode;

  /// Optional underlying non-sensitive cause.
  final Object? cause;

  @override
  String toString() => message;
}
