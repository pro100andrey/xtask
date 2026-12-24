import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/errors.dart';
import 'package:xtask/src/model.dart';
import 'package:xtask/src/parse.dart';
import 'package:xtask/src/primitives.dart';
import 'package:xtask/src/reading.dart';
import 'package:xtask/src/validate.dart';
import 'package:yaml/yaml.dart';

/// The documents of every package of this repository, and the two at its root.
///
/// Here rather than a copy in each package: a test cannot import another
/// package's `test/`, the engine's is the one suite that needs nothing it does
/// not already have to read a task file, and the files are read as text, so no
/// package comes to depend on another for it. What only one package promises —
/// that each of its verbs has an example, say — is tested in that package.
///
/// A Dart block of a page is code `dart analyze` has seen: the same lines as a
/// region of a file under `test/guide/` of its package, or a whole file of its
/// `example/`. A region starts at `// --- example` and ends at `// --- end` or
/// with the file; its indentation is not part of it. What a fragment needs
/// around it is outside the region, and inside one the lines from
/// `// --- hidden` to `// --- shown` are left out — the arguments a page
/// writes `// ...` for.
void main() {
  final root = findRoot(Directory.current.path)!;
  final packages =
      Directory(p.join(root, 'packages'))
          .listSync()
          .whereType<Directory>()
          .map((directory) => p.basename(directory.path))
          .where(
            (name) => File(
              p.join(root, 'packages', name, 'pubspec.yaml'),
            ).existsSync(),
          )
          .toList()
        ..sort();

  test('there are packages to read', () {
    expect(packages, hasLength(greaterThan(2)));
  });

  for (final package in packages) {
    group(package, () {
      final directory = p.join(root, 'packages', package);
      final pages = _pages(root, [
        'packages/$package/README.md',
        ..._filesUnder(directory, 'doc', '.md').map(
          (name) => 'packages/$package/$name',
        ),
      ]);
      // Followed for their links, and not guides the README has to list.
      final others = _pages(root, [
        for (final name in ['CHANGELOG.md', 'example/README.md'])
          if (File(p.join(directory, name)).existsSync())
            'packages/$package/$name',
      ]);
      final guide = [
        for (final name in _filesUnder(directory, 'test/guide', '.dart'))
          ..._regions(
            'packages/$package/$name',
            _read(p.join(directory, name)),
          ),
      ];
      final example = [
        for (final name in _filesUnder(directory, 'example', '.dart'))
          _wholeFile(
            'packages/$package/$name',
            _read(p.join(directory, name)),
          ),
      ];

      test('has a licence, a description and an entry for its version', () {
        expect(File(p.join(directory, 'LICENSE')).existsSync(), isTrue);
        final manifest =
            loadYaml(_read(p.join(directory, 'pubspec.yaml'))) as YamlMap;
        expect(
          (manifest['description'] as String).trim().length,
          inInclusiveRange(60, 180),
          reason: 'pub.dev expects a description of 60 to 180 characters',
        );
        final version = RegExp.escape('${manifest['version']}');
        expect(
          _read(p.join(directory, 'CHANGELOG.md')),
          contains(
            RegExp('^## +\\[?v?$version(?![\\w.+-])', multiLine: true),
          ),
          reason: 'CHANGELOG.md has no heading for the version of the manifest',
        );
      });

      test('links every guide from its README', () {
        final readme = pages.first.text;
        for (final page in pages.skip(1)) {
          final name = page.path.substring('packages/$package/'.length);
          expect(
            readme,
            contains('($name'),
            reason: '${pages.first.path} does not link `$name`',
          );
        }
      });

      test('has no link that leads nowhere', () {
        _expectNone(
          _linkProblems(root, 'packages/$package', [
            ...pages,
            ...others,
          ]),
        );
      });

      test('shows YAML the engine accepts', () {
        _expectNone(_yamlProblems(pages));
      });

      test('has no unbalanced quote in a shell block', () {
        _expectNone(_shellProblems(pages));
      });

      test('shows only Dart that is analyzed', () {
        _expectNone(_dartProblems(pages, [...guide, ...example]));
      });

      test('has no region of test/guide that no page shows', () {
        _expectNone(_unshown(pages, guide));
      });

      test('registers in Dart what a page has its xtask.yaml run', () {
        _expectNone(_unregistered(pages));
      });
    });
  }

  group('the pages at the root', () {
    final pages = _pages(root, ['README.md', 'CONTRIBUTING.md']);

    test('have no link that leads nowhere', () {
      _expectNone(_linkProblems(root, '', pages));
    });

    test('show YAML and shell that stand', () {
      _expectNone([
        ..._yamlProblems(pages),
        ..._shellProblems(pages),
      ]);
    });
  });

  // A check that passes says nothing if it would pass anyway, so each is
  // handed what it is there to find.
  group('a check finds', () {
    _Page page(String text) => (path: 'packages/a/README.md', text: text);
    String fenced(String language, String body) =>
        '# A heading\n\n```$language\n$body```\n';

    test('a link to a page or a heading that is not there', () {
      for (final broken in [
        '#no-such-heading',
        'doc/missing.md',
        '../../outside.md',
      ]) {
        expect(
          _linkProblems(root, 'packages/xtask', [
            (
              path: 'packages/xtask/README.md',
              text: '# A heading\n\n[x]($broken)\n',
            ),
          ]),
          [startsWith('packages/xtask/README.md:3: `$broken`')],
        );
      }
      expect(
        _linkProblems(root, '', [page('# A heading\n\n[x](#a-heading)\n')]),
        isEmpty,
      );
    });

    test('a misspelt key, on its own line, with or without a version', () {
      const tasks = 'tasks:\n  a:\n    desc: d\n    rn: [dart]\n';
      expect(_yamlProblems([page(fenced('yaml', tasks))]), [
        allOf(startsWith('packages/a/README.md:7: '), contains('rn')),
      ]);
      expect(
        _yamlProblems([
          page(fenced('yaml', 'version: 1\n$tasks')),
        ]),
        [startsWith('packages/a/README.md:8: ')],
      );
    });

    test('a fragment that is not YAML', () {
      expect(
        _yamlProblems([page(fenced('yaml', 'a: [b\n'))]),
        [startsWith('packages/a/README.md:')],
      );
    });

    test('a quote left open in a shell block', () {
      expect(_shellProblems([page(fenced('shell', "a\necho it's\n"))]), [
        startsWith('packages/a/README.md:5: '),
      ]);
      expect(
        _shellProblems([
          page(fenced('shell', 'echo "it\'s" \\\' # the file\'s\n')),
        ]),
        isEmpty,
      );
    });

    test('a Dart name that the analyzed code does not have', () {
      final guide = _regions(
        'g.dart',
        'void f() {\n  // --- example\n  one();\n  // --- hidden\n'
            '  no();\n  // --- shown\n  two();\n  // --- end\n}\n',
      );
      final right = page(fenced('dart', 'one();\ntwo();\n'));
      expect(_dartProblems([right], guide), isEmpty);
      expect(_unshown([right], guide), isEmpty);
      final wrong = page(fenced('dart', 'one();\ntwoo();\n'));
      expect(_dartProblems([wrong], guide), [
        allOf(
          startsWith('packages/a/README.md:5: '),
          contains('g.dart:7'),
        ),
      ]);
      expect(_unshown([wrong], guide), [startsWith('g.dart:3: ')]);
    });

    test('a verb a page runs and does not register', () {
      final yaml = fenced('yaml', 'tasks:\n  a:\n    do: regen\n');
      expect(
        _unregistered([page('$yaml${fenced('dart', "{'other': f}\n")}')]),
        [startsWith('packages/a/README.md:6: ')],
      );
    });

    test('nothing wrong in a page checked out with CRLF', () {
      final directory = Directory.systemTemp.createTempSync('xtask_docs_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File(p.join(directory.path, 'crlf.md'))
        ..writeAsStringSync(
          fenced('dart', 'one();\n').replaceAll('\n', '\r\n'),
        );
      expect(
        _dartProblems(
          [page(_read(file.path))],
          [_wholeFile('g.dart', 'one();\n')],
        ),
        isEmpty,
      );
    });
  });
}

/// A document, by its path from the repository root written with `/`.
typedef _Page = ({String path, String text});

/// A fenced block: its language, its lines, and the line of the page — from 1
/// — that the first of them is on.
typedef _Block = ({String language, int line, List<String> lines});

/// Code a page may show: its lines, and the line of the file each is on.
typedef _Code = ({String path, List<String> lines, List<int> at});

void _expectNone(List<String> problems) =>
    expect(problems, isEmpty, reason: problems.join('\n'));

String _read(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n');

List<_Page> _pages(String root, List<String> paths) => [
  for (final path in paths)
    (path: path, text: _read(p.joinAll([root, ...path.split('/')]))),
];

/// The files under [subdirectory] of [package] ending in [extension], by their
/// path from [package] written with `/`.
List<String> _filesUnder(
  String package,
  String subdirectory,
  String extension,
) {
  final directory = Directory(p.joinAll([package, ...subdirectory.split('/')]));
  if (!directory.existsSync()) {
    return const [];
  }
  return [
    for (final file in directory.listSync(recursive: true).whereType<File>())
      if (file.path.endsWith(extension))
        p.posix.joinAll(p.split(p.relative(file.path, from: package))),
  ]..sort();
}

List<_Block> _blocks(String markdown) {
  final blocks = <_Block>[];
  final lines = markdown.split('\n');
  for (var at = 0; at < lines.length; at++) {
    if (!lines[at].startsWith('```')) {
      continue;
    }
    var closed = at + 1;
    while (closed < lines.length && !lines[closed].startsWith('```')) {
      closed++;
    }
    blocks.add((
      language: lines[at].substring(3).trim(),
      line: at + 2,
      lines: lines.sublist(at + 1, closed),
    ));
    at = closed;
  }
  return blocks;
}

/// The lines of [markdown] outside every fenced block, each with its number, so
/// that a `#` comment in a YAML example is not read as a heading, nor a `](`
/// in Dart as a link.
Iterable<(int, String)> _prose(String markdown) sync* {
  var fenced = false;
  for (final (index, line) in markdown.split('\n').indexed) {
    if (line.startsWith('```')) {
      fenced = !fenced;
    } else if (!fenced) {
      yield (index + 1, line);
    }
  }
}

/// The anchors the headings of [markdown] make, by GitHub's rule — the one
/// pub.dev follows too: lower-case, punctuation but `-` and `_` dropped,
/// spaces hyphenated.
Set<String> _anchors(String markdown) => {
  for (final (_, line) in _prose(markdown))
    if (RegExp(r'^#+ (.+)$').firstMatch(line) case final heading?)
      heading
          .group(1)!
          .toLowerCase()
          .replaceAll(RegExp('[^a-z0-9 _-]'), '')
          .replaceAll(' ', '-'),
};

/// What is wrong with the links of [pages], which belong to [package], a path
/// from [root].
///
/// A link with a scheme is somebody else's page and is not followed. Every
/// other one is a path from the page it is written in, and must stay inside
/// the package — pub.dev resolves it against `repository:`, which names the
/// package's directory, and the archive holds nothing above it — must name a
/// file that is there, and, where it carries `#`, a heading that page has.
List<String> _linkProblems(String root, String package, List<_Page> pages) {
  final problems = <String>[];
  for (final page in pages) {
    for (final (number, line) in _prose(page.text)) {
      for (final link in RegExp(r'\]\(([^)\s]+)\)').allMatches(line)) {
        final target = link.group(1)!;
        if (RegExp('^[a-z][a-z0-9+.-]*:').hasMatch(target)) {
          continue;
        }
        void wrong(String what) =>
            problems.add('${page.path}:$number: `$target` $what');

        final hash = target.indexOf('#');
        final path = hash < 0 ? target : target.substring(0, hash);
        final anchor = hash < 0 ? '' : target.substring(hash + 1);
        final named = path.isEmpty
            ? page.path
            : p.posix.normalize(
                p.posix.join(p.posix.dirname(page.path), path),
              );
        final inside = package.isEmpty
            ? named != '..' && !named.startsWith('../')
            : p.posix.isWithin(package, named);
        if (!inside) {
          wrong('leaves the package');
          continue;
        }
        final onDisk = p.joinAll([root, ...named.split('/')]);
        if (named != page.path &&
            FileSystemEntity.typeSync(onDisk) ==
                FileSystemEntityType.notFound) {
          wrong('names `$named`, which is not there');
          continue;
        }
        if (anchor.isEmpty) {
          continue;
        }
        if (!named.endsWith('.md')) {
          wrong('has an anchor into a file of no headings');
        } else if (!_anchors(
          named == page.path ? page.text : _read(onDisk),
        ).contains(anchor)) {
          wrong('names a heading `#$anchor` that `$named` does not have');
        }
      }
    }
  }
  return problems;
}

/// What is wrong with the YAML of [pages].
///
/// Every block has to be YAML. One with `tasks:` or `version:` at its margin
/// is a task file, or the tasks of one, and has to pass what `--validate`
/// refuses: parsing says the shape is right, and the checks are what a reader
/// meets the moment they copy the block and run it. What `--validate` asks of
/// the disk is not asked: the files an example names are the reader's.
List<String> _yamlProblems(List<_Page> pages) {
  final problems = <String>[];
  for (final page in pages) {
    for (final block in _blocks(page.text)) {
      if (block.language != 'yaml' && block.language != 'yml') {
        continue;
      }
      var text = '${block.lines.join('\n')}\n';
      // What the parser counts from, against what the page does.
      var first = block.line;
      void wrong(XtaskFormatException problem) => problems.add(
        '${page.path}:${first + (problem.span?.start.line ?? 0)}: '
        '${problem.message}',
      );

      if (!RegExp('^(tasks|version):', multiLine: true).hasMatch(text)) {
        try {
          loadYamlStream(text);
        } on YamlException catch (e) {
          problems.add(
            '${page.path}:${first + (e.span?.start.line ?? 0)}: ${e.message}',
          );
        }
        continue;
      }
      if (!RegExp('^version:', multiLine: true).hasMatch(text)) {
        text = 'version: 1\n$text';
        first--;
      }
      try {
        final file = parseXtaskFile(text, sourceUrl: Uri.parse(page.path));
        validateFile(
          file,
          knownVerbs: {
            ...builtInVerbNames,
            for (final task in file.tasks.values)
              if (task.body case DoBody(:final verb)) verb,
          },
        ).problems.forEach(wrong);
      } on XtaskFormatException catch (e) {
        wrong(e);
      }
    }
  }
  return problems;
}

/// The shell blocks of [pages] that open a quote and never close it, which a
/// highlighter colours to the end of the block.
List<String> _shellProblems(List<_Page> pages) => [
  for (final page in pages)
    for (final block in _blocks(page.text))
      if (const {'shell', 'sh', 'bash'}.contains(block.language))
        if (_openQuote(block.lines) case (final quote, final line)?)
          _at(
            page.path,
            block.line + line,
            'the $quote opened here is never closed',
          ),
];

String _at(String path, int line, String what) => '$path:$line: $what';

/// The quote [lines] of shell leave open, and the index of its line; null
/// where every one is closed. A quote in a comment, inside the other quote or
/// behind a `\` opens nothing.
(String, int)? _openQuote(List<String> lines) {
  (String, int)? open;
  for (final (index, line) in lines.indexed) {
    for (var at = 0; at < line.length; at++) {
      final char = line[at];
      if (char == r'\' && open?.$1 != "'") {
        at++;
      } else if (open != null) {
        if (char == open.$1) {
          open = null;
        }
      } else if (char == "'" || char == '"') {
        open = (char, index);
      } else if (char == '#' && (at == 0 || line[at - 1] == ' ')) {
        break;
      }
    }
  }
  return open;
}

/// The regions of [source], the file at [path].
List<_Code> _regions(String path, String source) {
  final regions = <_Code>[];
  List<String>? lines;
  var at = <int>[];
  // Indentation is taken off each run of shown lines on its own, by the least
  // indented of them: what is around them is not on the page.
  var run = <(int, String)>[];
  var hidden = false;

  void endRun() {
    final indents = [
      for (final (_, line) in run)
        if (line.isNotEmpty) line.length - line.trimLeft().length,
    ]..sort();
    for (final (number, line) in run) {
      lines!.add(line.isEmpty ? line : line.substring(indents.first));
      at.add(number);
    }
    run = [];
  }

  void endRegion() {
    if (lines == null) {
      return;
    }
    endRun();
    while (lines!.isNotEmpty && lines!.last.isEmpty) {
      lines!.removeLast();
      at.removeLast();
    }
    regions.add((path: path, lines: lines!, at: at));
    lines = null;
    at = [];
  }

  for (final (index, line) in source.split('\n').indexed) {
    switch (line.trim()) {
      case '// --- example':
        endRegion();
        lines = [];
        hidden = false;
      case '// --- end':
        endRegion();
      case '// --- hidden' when lines != null:
        endRun();
        hidden = true;
      case '// --- shown' when lines != null:
        hidden = false;
      default:
        if (lines != null && !hidden) {
          run.add((index + 1, line));
        }
    }
  }
  endRegion();
  return regions;
}

_Code _wholeFile(String path, String source) {
  final lines = source.trimRight().split('\n');
  return (
    path: path,
    lines: lines,
    at: [for (var line = 1; line <= lines.length; line++) line],
  );
}

Iterable<(_Page, _Block)> _dartBlocks(List<_Page> pages) sync* {
  for (final page in pages) {
    for (final block in _blocks(page.text)) {
      if (block.language == 'dart') {
        yield (page, block);
      }
    }
  }
}

/// The Dart blocks of [pages] that are no piece of [code], each at the first
/// line
/// that differs from the code it is nearest to.
List<String> _dartProblems(List<_Page> pages, List<_Code> code) {
  final problems = <String>[];
  final known = {for (final piece in code) piece.lines.join('\n')};
  for (final (page, block) in _dartBlocks(pages)) {
    if (known.contains(block.lines.join('\n'))) {
      continue;
    }
    _Code? nearest;
    var closest = 0.0;
    for (final piece in code) {
      // Against both lengths, or the longest piece is nearest to everything.
      final likeness =
          block.lines.where(piece.lines.toSet().contains).length /
          (block.lines.length + piece.lines.length);
      if (likeness > closest) {
        nearest = piece;
        closest = likeness;
      }
    }
    if (nearest == null) {
      final where = '${page.path}:${block.line}';
      problems.add(
        '$where: no file under test/guide/ or example/ holds this block, so '
        'nothing analyzes it',
      );
      continue;
    }
    var differs = 0;
    while (differs < block.lines.length &&
        differs < nearest.lines.length &&
        block.lines[differs] == nearest.lines[differs]) {
      differs++;
    }
    final there = differs < nearest.lines.length
        ? '${nearest.path}:${nearest.at[differs]} reads '
              '`${nearest.lines[differs].trim()}`'
        : '${nearest.path} ends at line ${nearest.at.last}';
    problems.add(
      '${page.path}:${block.line + differs}: not the analyzed code: $there',
    );
  }
  return problems;
}

/// The regions of [guide] that no block of [pages] shows.
List<String> _unshown(List<_Page> pages, List<_Code> guide) {
  final shown = {
    for (final (_, block) in _dartBlocks(pages)) block.lines.join('\n'),
  };
  return [
    for (final region in guide)
      if (!shown.contains(region.lines.join('\n')))
        _at(
          region.path,
          region.at.firstOrNull ?? 1,
          'no page shows this region',
        ),
  ];
}

/// The verbs a page's task files name in `do:` that its Dart does not
/// register, for a page that has Dart at all: a reader copies from one page.
List<String> _unregistered(List<_Page> pages) {
  final problems = <String>[];
  for (final page in pages) {
    final code = [
      for (final (_, block) in _dartBlocks([page])) ...block.lines,
    ].join('\n');
    if (code.isEmpty) {
      continue;
    }
    for (final block in _blocks(page.text)) {
      if (block.language != 'yaml') {
        continue;
      }
      for (final (index, line) in block.lines.indexed) {
        final verb = RegExp(r'^    do: ([\w-]+)').firstMatch(line)?.group(1);
        if (verb != null &&
            !builtInVerbNames.contains(verb) &&
            !code.contains("'$verb':")) {
          problems.add(
            '${page.path}:${block.line + index}: `do: $verb`, and no Dart on '
            "this page registers '$verb'",
          );
        }
      }
    }
  }
  return problems;
}
