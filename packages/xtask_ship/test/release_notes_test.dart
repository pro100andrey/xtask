import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/release_notes.dart';
import 'package:xtask_ship/src/secret.dart';

void main() {
  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_notes_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext() => VerbContext(
    args: const [],
    env: const {},
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
    start: (_, {workingDirectory}) async => ExitCode.success,
  );

  void writeFile(String relPath, String content) {
    File(p.join(root.path, relPath))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  group('loadReleaseNotes', () {
    test('loads ChangelogReleaseNotes via xtask_kit changelogEntry', () async {
      writeFile('CHANGELOG.md', '''
# Changelog

## 1.2.3

- Added dark mode.
- Fixed crash on launch.

## 1.2.2

- Old release.
''');
      final ctx = makeContext();

      final notes = await loadReleaseNotes(
        ctx,
        const ChangelogReleaseNotes(),
        version: '1.2.3',
      );
      expect(
        notes,
        LocalizedNotes(const {
          'en-US': '- Added dark mode.\n- Fixed crash on launch.',
        }),
      );

      // Falls back to stripping `+build` when changelog omits build number,
      // and trims surrounding whitespace from locale.
      final withBuild = await loadReleaseNotes(
        ctx,
        const ChangelogReleaseNotes(locale: ' en-GB '),
        version: '1.2.3+45',
      );
      expect(
        withBuild['en-GB'],
        '- Added dark mode.\n- Fixed crash on launch.',
      );
      expect(withBuild.byLocale.keys.single, 'en-GB');

      await expectLater(
        loadReleaseNotes(
          ctx,
          const ChangelogReleaseNotes(),
          version: '9.9.9',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test('loads DirectoryReleaseNotes in flat and Fastlane layouts', () async {
      writeFile('notes/en-US.txt', '\uFEFF  Hello English  \n');
      writeFile('notes/de-DE/release_notes.txt', 'Hallo Deutsch\n');
      writeFile('notes/ja/release_notes.txt', '日本語ノート');
      writeFile('notes/.DS_Store', 'ignored');
      writeFile('notes/.hidden/release_notes.txt', 'ignored');

      final ctx = makeContext();
      final notes = await loadReleaseNotes(
        ctx,
        const DirectoryReleaseNotes('notes'),
        version: '1.0.0',
      );
      expect(notes.byLocale, {
        'de-DE': 'Hallo Deutsch',
        'en-US': 'Hello English',
        'ja': '日本語ノート',
      });
    });

    test('refuses duplicate locales, empty dir, and invalid paths', () async {
      writeFile('dup/en-US.txt', 'flat');
      writeFile('dup/en-US/release_notes.txt', 'nested');
      Directory(p.join(root.path, 'empty')).createSync();

      final ctx = makeContext();
      await expectLater(
        loadReleaseNotes(
          ctx,
          const DirectoryReleaseNotes('dup'),
          version: '1.0.0',
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains('duplicate')),
        ),
      );

      await expectLater(
        loadReleaseNotes(
          ctx,
          const DirectoryReleaseNotes('empty'),
          version: '1.0.0',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      await expectLater(
        loadReleaseNotes(
          ctx,
          const DirectoryReleaseNotes('../outside'),
          version: '1.0.0',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      await expectLater(
        loadReleaseNotes(
          ctx,
          const DirectoryReleaseNotes('dup', fileName: '../bad.txt'),
          version: '1.0.0',
        ),
        throwsArgumentError,
      );

      await expectLater(
        loadReleaseNotes(
          ctx,
          const DirectoryReleaseNotes('dup', fileName: 'bad\nname.txt'),
          version: '1.0.0',
        ),
        throwsArgumentError,
      );

      if (!Platform.isWindows) {
        final outside = Directory.systemTemp.createTempSync(
          'xtask_notes_out_',
        );
        addTearDown(() => outside.deleteSync(recursive: true));
        final secretNote = File(p.join(outside.path, 'secret.txt'))
          ..writeAsStringSync('outside-secret');

        final linkFileDir = Directory(p.join(root.path, 'link_file'))
          ..createSync();
        Link(p.join(linkFileDir.path, 'en-US.txt')).createSync(secretNote.path);
        await expectLater(
          loadReleaseNotes(
            ctx,
            const DirectoryReleaseNotes('link_file'),
            version: '1.0.0',
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'message', contains('symbolic link')),
          ),
        );

        final linkSubDir = Directory(p.join(root.path, 'link_dir'))
          ..createSync();
        Link(p.join(linkSubDir.path, 'en-US')).createSync(outside.path);
        await expectLater(
          loadReleaseNotes(
            ctx,
            const DirectoryReleaseNotes('link_dir'),
            version: '1.0.0',
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'message', contains('symbolic link')),
          ),
        );
      }
    });

    test('loads InlineReleaseNotes and trims values', () async {
      final ctx = makeContext();
      final notes = await loadReleaseNotes(
        ctx,
        const InlineReleaseNotes({'en-US': '  Bug fixes  ', 'fr-FR': 'Fixes'}),
        version: '1.0.0',
      );
      expect(notes.byLocale, {'en-US': 'Bug fixes', 'fr-FR': 'Fixes'});
    });
  });

  group('validateReleaseNotes', () {
    test('enforces store limits for Google Play, App Store, and Microsoft '
        'Store', () {
      final playOk = LocalizedNotes({
        'en-US': 'a' * googlePlayReleaseNotesMaxChars,
      });
      expect(
        validateReleaseNotes(
          playOk,
          maxChars: googlePlayReleaseNotesMaxChars,
          storeName: 'Google Play',
        ),
        isEmpty,
      );

      final playOver = LocalizedNotes({
        'en-US': 'a' * (googlePlayReleaseNotesMaxChars + 1),
      });
      final playIssues = validateReleaseNotes(
        playOver,
        maxChars: googlePlayReleaseNotesMaxChars,
        storeName: 'Google Play',
      );
      expect(playIssues, hasLength(1));
      expect(playIssues.single, contains('Google Play:'));
      expect(playIssues.single, contains('501 > 500'));

      expect(
        () => assertValidReleaseNotes(
          playOver,
          maxChars: googlePlayReleaseNotesMaxChars,
          storeName: 'Google Play',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      expect(
        validateReleaseNotes(
          LocalizedNotes({'en-US': 'x' * appStoreReleaseNotesMaxChars}),
          maxChars: appStoreReleaseNotesMaxChars,
        ),
        isEmpty,
      );
      expect(
        validateReleaseNotes(
          LocalizedNotes({
            'en-US': 'x' * (microsoftStoreReleaseNotesMaxChars + 1),
          }),
          maxChars: microsoftStoreReleaseNotesMaxChars,
          storeName: 'Microsoft Store',
        ).single,
        contains('1501 > 1500'),
      );
    });

    test('reports empty maps, empty locale keys, and blank notes', () {
      expect(
        validateReleaseNotes(LocalizedNotes(const {}), maxChars: 500),
        isNotEmpty,
      );
      expect(
        validateReleaseNotes(
          LocalizedNotes(const {}),
          maxChars: 500,
          requireNonEmpty: false,
        ),
        isEmpty,
      );

      final issues = validateReleaseNotes(
        LocalizedNotes(const {'': 'text', 'en-US': '   '}),
        maxChars: 500,
      );
      expect(issues, hasLength(2));
    });
  });
}
