import 'package:source_span/source_span.dart';
import 'package:yaml/yaml.dart';

import 'boundary.dart';
import 'coherence.dart';
import 'errors.dart';
import 'model.dart';
import 'readable.dart';

/// Reads `xtask.yaml` into the types of [XtaskFile].
///
/// Refuses anything that does not fit those types, at the line that did not
/// fit. It does **not** check that a name refers to something real, does not
/// look for cycles and does not touch the filesystem: those are `validate`,
/// `graph` and `sets`, and keeping them out of here is what stops this
/// function from quietly becoming the whole engine.
XtaskFile parseXtaskFile(String source, {Uri? sourceUrl}) {
  // Ahead of both readers, so that the scan and the parser are looking at the
  // same string — a mark left in for one of them is a span the other cannot
  // place.
  final text = withoutByteOrderMark(source);

  // Before the parser, because afterwards there is nothing left to see: by the
  // time an [XtaskFile] exists, `package:yaml` has already expanded every
  // alias into a copy and the evidence is gone. This is a scan of
  // the raw text for exactly that reason, and this is the only function that
  // ever holds the raw text.
  refuseUnreadableSyntax(text, sourceUrl);

  final YamlNode document;
  try {
    document = loadYamlNode(text, sourceUrl: sourceUrl);
  } on YamlException catch (e) {
    // The underlying parser's own complaint, kept with its span rather than
    // re-worded: it knows better than this layer what it could not read.
    throw XtaskFormatException(e.message, e.span);
  }

  if (document is YamlScalar && document.value == null) {
    throw XtaskFormatException('the file is empty');
  }

  // **After the parser, because this is what the parser can show and the text
  // cannot.** An alias arrives as the same node reached twice; a merge key
  // arrives as a key called `<<`; a scalar arrives knowing whether it was
  // written in quotes. Derived from the raw text instead, each of those was a
  // rule about YAML's grammar re-stated beside a parser that already had it.
  refuseUnreadableDocument(document);

  final root = _asMap(document, 'the file');

  // Version first, and the order is not cosmetic. A key this engine does not
  // know may be a perfectly ordinary key of the version the file declares, so
  // refusing it before reading the version would answer the wrong question —
  // and would answer it in the terms of a dialect nobody claimed to be
  // writing. An unknown version is a hard refusal; it therefore has to
  // be the first refusal.
  final version = _version(root);
  _refuseUnknownKeys(root, topLevelKeys, 'top-level key');

  final entry = root.nodes['entry'];
  final fileEnv = root.nodes['env'];
  // Read for its shape and for the one rule that needs the tasks, and not
  // kept: which values are hidden is `secrets.dart`'s, read from the document
  // before this function has run — a run is masked from its first line, and
  // that can be a refusal of this very file.
  final secrets = _envNames(root, 'secret-env', null).toSet();
  final fileEnvMap = Map<String, String>.unmodifiable(
    _env(root, null, secrets),
  );
  return XtaskFile(
    version: version,
    entry: entry == null ? null : _entry(entry),
    entrySpan: entry?.span,
    env: fileEnvMap,
    envSpan: fileEnv?.span,
    gates: Map.unmodifiable(_gates(root)),
    // Unmodifiable, and the order of `tasks` is why: its ORDER is load-bearing
    // — a gate set runs its tasks in the order they appear — and a map anybody
    // downstream can reorder is an order nobody can rely on.
    sets: Map.unmodifiable(_sets(root)),
    tasks: Map.unmodifiable(_tasks(root, secrets, fileEnvMap.keys)),
  );
}

// ── top level ───────────────────────────────────────────────────────────────

/// `entry:`, refused here when it is no path to an entry point: the rule is
/// about the string, so a file that breaks it is refused by every command,
/// as a misspelled key is, rather than by the hand-over alone.
String _entry(YamlNode node) {
  final entry = _string(node, '`entry:`');
  if (entryProblem(entry) case final problem?) {
    throw XtaskFormatException(problem, node.span);
  }
  return entry;
}

int _version(YamlMap root) {
  final node = root.nodes['version'];
  if (node == null) {
    throw XtaskFormatException(
      '`version:` is required — an engine that guesses which dialect it is '
      'reading is one that reads the next dialect wrong',
      // A point at the top of the file, not the file. `SourceSpan.message`
      // reprints everything its span covers, so handing it the root mapping
      // answers "which line?" with all of them — on the README's example,
      // ninety.
      root.span.start.pointSpan(),
    );
  }
  final value = node.value;
  if (value is! int) {
    throw XtaskFormatException('`version:` must be an integer', node.span);
  }
  if (value != supportedVersion) {
    throw XtaskFormatException(
      'unknown `version: $value` — this engine reads version '
      '$supportedVersion, and an unknown version is refused rather than read '
      'as best it can be',
      node.span,
    );
  }
  return value;
}

/// The declared gate sets, in the order written, each with its own line.
///
/// **A list of names and nothing else.** A gate set is not a task: it has no
/// description, no body and nothing to run of its own — it is the name of who
/// runs a list, and the list is whichever tasks say they are in it. Giving it a
/// description here would invite a second one on the composite that gathers it,
/// and two descriptions of one thing is the defect this tool exists to remove.
Map<String, SourceSpan?> _gates(YamlMap root) {
  final node = root.nodes['gates'];
  if (node == null) {
    return const {};
  }
  if (node is! YamlList) {
    throw XtaskFormatException(
      '`gates:` is a list of names — `gates: [check, release]`. Names only: '
      'a gate set is not a task and has nothing to describe',
      node.span,
    );
  }
  if (node.nodes.isEmpty) {
    throw XtaskFormatException(
      '`gates:` is written with no names. Leave it out rather than declare '
      'nothing: an empty list says a file has gate sets and then names none',
      node.span,
    );
  }

  final gates = <String, SourceSpan?>{};
  for (final item in node.nodes) {
    final name = _name(item, 'a gate name');
    if (gates.containsKey(name)) {
      throw XtaskFormatException(
        'gate set `$name` is declared twice. The order of this list is the '
        'order a report groups by, and a name in it twice has two places',
        item.span,
      );
    }
    gates[name] = item.span;
  }
  return gates;
}

Map<String, NamedSet> _sets(YamlMap root) {
  final node = root.nodes['sets'];
  if (node == null) {
    return const {};
  }

  final map = _asMap(node, '`sets:`');
  final sets = <String, NamedSet>{};
  for (final key in _keyNodes(map)) {
    final name = _name(key, 'a set name');
    sets[name] = _namedSet(map.nodes[name]!, name, key.span);
  }
  return sets;
}

NamedSet _namedSet(YamlNode node, String name, SourceSpan keySpan) {
  if (node is YamlList) {
    return ListSet(_members(node, 'set `$name`'), span: keySpan);
  }
  if (node is YamlMap) {
    if (node.nodes.containsKey('values')) {
      _refuseUnknownKeys(node, valueSetKeys, 'key in value set `$name`');
      return ValueSet(
        _members(node.nodes['values']!, '`values:` of set `$name`'),
        span: keySpan,
      );
    }
    _refuseUnknownKeys(node, globSetKeys, 'key in glob set `$name`');
    final include = node.nodes['include'];
    if (include == null) {
      throw XtaskFormatException(
        'set `$name` is a glob and so needs `include:`',
        keySpan,
      );
    }
    final exclude = node.nodes['exclude'];
    final containing = node.nodes['containing'];
    final producer = node.nodes['produced-by'];
    return GlobSet(
      include: _members(include, '`include:` of set `$name`'),
      exclude: exclude == null
          ? const []
          : _stringList(exclude, '`exclude:` of set `$name`'),
      // Written empty, it would keep every member — which is what leaving it
      // out says, so the second spelling is refused at its own line.
      containing: containing == null
          ? const []
          : _members(containing, '`containing:` of set `$name`'),
      producedBy: producer == null
          ? null
          : _nonEmpty(
              _string(producer, '`produced-by:` of set `$name`'),
              producer,
              '`produced-by:` of set `$name`',
            ),
      span: keySpan,
    );
  }
  throw XtaskFormatException(
    'set `$name` must be a list of paths, a mapping with `include:` and '
    'optionally `exclude:`, or a mapping with `values:` for members that are '
    'not paths at all',
    keySpan,
  );
}

Map<String, Task> _tasks(
  YamlMap root,
  Set<String> secrets,
  Iterable<String> fileEnvKeys,
) {
  final node = root.nodes['tasks'];
  if (node == null) {
    return const {};
  }

  final map = _asMap(node, '`tasks:`');
  // Insertion order is document order, and the gate order leans on it: a gate
  // set runs its tasks in the order they appear, so that cheap gates come
  // before slow ones. A test pins this rather than trusting it — the YAML
  // specification does not promise a mapping keeps its order, every
  // implementation does, and the gap between those two sentences is exactly
  // where a gate would silently reorder.
  final tasks = <String, Task>{};
  for (final key in _keyNodes(map)) {
    final name = _name(key, 'a task name');
    tasks[name] = _task(map.nodes[name]!, name, key.span, secrets, fileEnvKeys);
  }
  return tasks;
}

// ── one task ────────────────────────────────────────────────────────────────

Task _task(
  YamlNode node,
  String name,
  SourceSpan keySpan,
  Set<String> secrets,
  Iterable<String> fileEnvKeys,
) {
  final map = _asMap(node, 'task `$name`');
  _refuseUnknownKeys(map, taskKeys, 'key in task `$name`');

  final desc = map.nodes['desc'];
  if (desc == null) {
    throw XtaskFormatException(
      'task `$name` has no `desc:` — every task says in one line what it is '
      'for, which is what makes `--list` worth reading',
      // The task's own key, not its whole block: pointing at `analyze:` is an
      // answer, reprinting everything under it is a shrug.
      keySpan,
    );
  }

  final body = _body(map, name);

  final task = Task(
    name: name,
    span: keySpan,
    desc: _description(desc, name),
    body: body,
    timeout: _timeout(map, name),
    args: List.unmodifiable(_optionalStringList(map, 'args', name)),
    all: _optionalString(map, 'all', name),
    each: _optionalString(map, 'each', name),
    workingDirectory: _optionalString(map, 'in', name),
    env: Map.unmodifiable(_env(map, name, secrets)),
    envPaths: Map.unmodifiable(_env(map, name, secrets, key: 'env-paths')),
    envRequired: _envNames(map, 'env-required', name),
    envUnset: _envNames(map, 'env-unset', name),
    needs: _names(map, 'needs', name),
    then: _names(map, 'then', name),
    gate: _names(map, 'gate', name),
    serial: _flag(map, 'serial', 'task `$name`'),
    interruptible: _flag(map, 'interruptible', 'task `$name`'),
    exclusive: _names(map, 'exclusive', name),
    alone: _flag(map, 'alone', 'task `$name`'),
    interactive: _flag(map, 'interactive', 'task `$name`'),
    platforms: _platforms(map, name),
    unchanged: _optionalString(map, 'unchanged', name),
  );
  // The document is here and nowhere else, so this is where a rule whose
  // subject is a key can be told where that key is written.
  _refuseIncoherent(
    task,
    (key) => map.nodes[key]?.span,
    fileEnvKeys: fileEnvKeys,
  );
  return task;
}

/// Refuses a task whose keys contradict each other — **all of them at once**.
///
/// The rules are `coherence.dart`'s, and they answer with a list; the policy is
/// this module's, and it is to refuse. A file with three marker mistakes used
/// to cost three rounds of fix-and-rerun, because the first `throw` hid the
/// other two — the very loop `validate.dart` argues against.
///
/// This stays the only gate. A run does not validate first, and
/// `BodyResolver._withMember` throws a `StateError` on a member that is not
/// there, on the strength of the file having been refused here.
void _refuseIncoherent(
  Task task,
  SourceSpan? Function(String key) keySpan, {
  Iterable<String> fileEnvKeys = const [],
}) {
  final wrong = incoherences(
    task,
    keySpan: keySpan,
    fileEnvKeys: fileEnvKeys,
  );
  if (wrong.isEmpty) {
    return;
  }
  if (wrong.length == 1) {
    throw wrong.single;
  }
  // One caret, because every one of these is about the same task, and a span
  // per paragraph would reprint the block once per mistake.
  throw XtaskFormatException(
    wrong.map((problem) => problem.message).join('\n\n'),
    task.span,
  );
}

/// A boolean key, refused rather than coerced.
///
/// `serial: yes` is a string in YAML 1.2 and would be truthy in a language
/// that guessed. This file does not guess.
///
/// It knows nothing about which key it is reading. Whether a body can honour
/// an `interruptible:` is `coherence.dart`'s question, because it is this key
/// read against another one.
bool _flag(YamlMap map, String key, String owner) {
  final node = map.nodes[key];
  if (node == null) {
    return false;
  }
  final value = node.value;
  if (value is bool) {
    return value;
  }
  throw XtaskFormatException(
    '`$key:` of $owner is `$value`, and it is a yes or no — write `true` or '
    '`false`',
    node.span,
  );
}

/// `timeout:` in seconds — the number itself.
///
/// Which body may carry one is `coherence.dart`'s question, asked with the
/// rest of them: it reads `timeout:` against `do:`, which is a key against a
/// key, and this module answers about types.
int? _timeout(YamlMap map, String taskName) {
  final node = map.nodes['timeout'];
  if (node == null) {
    return null;
  }
  final value = node.value;
  if (value is! int) {
    throw XtaskFormatException(
      '`timeout:` of task `$taskName` must be a whole number of seconds',
      node.span,
    );
  }
  if (value <= 0) {
    // Zero would mean "kill it before it starts", which nobody means; a
    // negative is a typo. Neither is a limit.
    throw XtaskFormatException(
      '`timeout:` of task `$taskName` is $value, which is not a length of '
      'time. Leave it out to run without a limit',
      node.span,
    );
  }
  return value;
}

Body? _body(YamlMap map, String taskName) {
  // In the order they appear in the FILE, not in the order `bodyKeys` happens
  // to list them: the message names them and the caret points at one of them,
  // and the two saying different things is a message that argues with itself.
  final declared = [
    for (final key in _keyNodes(map))
      if (key.value is String && bodyKeys.contains(key.value))
        key.value as String,
  ];
  if (declared.length > 1) {
    throw XtaskFormatException(
      'task `$taskName` declares two bodies, `${declared[0]}:` and '
      '`${declared[1]}:` — a task has exactly one, or none and is a composite',
      map.nodes[declared[1]]!.span,
    );
  }
  if (declared.isEmpty) {
    return null;
  }

  final key = declared.single;
  final node = map.nodes[key]!;
  if (key == 'do') {
    return DoBody(
      _nonEmpty(
        _string(node, '`do:` of task `$taskName`'),
        node,
        'a verb name',
      ),
    );
  }

  final argv = _stringList(node, '`run:` of task `$taskName`');
  if (argv.isEmpty) {
    throw XtaskFormatException(
      '`run:` of task `$taskName` is empty — its first element is the '
      'executable, so there is nothing here to start',
      node.span,
    );
  }
  // Only the first. An empty ARGUMENT is ordinary — `dart test --name ''` —
  // but an empty executable resolves to nothing and would surface as a missing
  // tool (code 3) when the defect is in the file (code 2).
  _nonEmpty(argv.first, node, 'the executable of `run:`');
  return RunBody(List.unmodifiable(argv));
}

/// `desc:` — required, and one line (a task's keys).
String _description(YamlNode node, String taskName) {
  final desc = _nonEmpty(
    _string(node, '`desc:` of task `$taskName`'),
    node,
    '`desc:` of task `$taskName`',
  );
  if (desc.contains('\n')) {
    throw XtaskFormatException(
      '`desc:` of task `$taskName` runs to more than one line. It is what '
      '`--list` prints beside the task name, so it is one line by contract, '
      'not by convention',
      node.span,
    );
  }
  return desc;
}

/// A list of names, each of which has to name something.
List<String> _names(YamlMap map, String key, String taskName) {
  final node = map.nodes[key];
  if (node == null) {
    return const [];
  }
  final values = _stringList(node, '`$key:` of task `$taskName`');
  for (final value in values) {
    _nonEmpty(value, node, 'an entry of `$key:` in task `$taskName`');
  }
  return List.unmodifiable(values);
}

/// `platforms:`, read as the operating systems it names.
///
/// **Every refusal here is a task that would otherwise never run.** A name
/// that is none of the three matches no machine, and an empty list matches
/// none either, so each would be a task skipped everywhere with every run
/// green about it — the silent green this key exists to say out loud. A name
/// written twice says nothing the first did not, and is most often a second
/// platform mistyped as the first.
List<OperatingSystem> _platforms(YamlMap map, String taskName) {
  final node = map.nodes['platforms'];
  if (node == null) {
    return const [];
  }
  final written = _stringList(node, '`platforms:` of task `$taskName`');
  if (written.isEmpty) {
    throw XtaskFormatException(
      '`platforms:` of task `$taskName` is empty, so no machine would ever '
      'run it — name the ones it is for, or leave the key out for every one',
      node.span,
    );
  }
  final platforms = <OperatingSystem>[];
  for (final (at, name) in written.indexed) {
    final span = (node as YamlList).nodes[at].span;
    final platform = OperatingSystem.named(name);
    if (platform == null) {
      throw XtaskFormatException(
        '`$name` in `platforms:` of task `$taskName` is not a platform this '
        'engine knows — it is one of '
        '${OperatingSystem.values.map((os) => os.name).join(', ')}',
        span,
      );
    }
    if (platforms.contains(platform)) {
      throw XtaskFormatException(
        '`platforms:` of task `$taskName` names `$name` twice',
        span,
      );
    }
    platforms.add(platform);
  }
  return List.unmodifiable(platforms);
}

/// [value], or a refusal naming [what].
///
/// An empty string parses fine and means nothing, so without this a file defect
/// travels on as a runtime one: an empty verb name reaches the registry as "no
/// such verb", an empty executable reaches the resolver as a missing tool (code
/// 3) when the file was wrong (code 2).
String _nonEmpty(String value, YamlNode node, String what) {
  if (value.trim().isNotEmpty) {
    return value;
  }
  throw XtaskFormatException('$what is empty', node.span);
}

final _topLevelMarker = RegExp(r'\$(?:all|each)(?![A-Za-z0-9_])');

/// The map under [key] — `env:` or `env-paths:`, which hold the same names and
/// the same text, read by one function so that the two cannot disagree about
/// either.
///
/// A value of `env-paths:` is a path from the root besides, and one that
/// leaves it is refused here, where the file is read: what it names is known
/// before anything runs, and a run that found out only on reaching the task
/// would have run everything before it first.
Map<String, String> _env(
  YamlMap map,
  String? taskName,
  Set<String> secrets, {
  String key = 'env',
}) {
  final node = map.nodes[key];
  if (node == null) {
    return const {};
  }

  final of = taskName == null ? '' : ' of task `$taskName`';
  final envMap = _asMap(node, '`$key:`$of');
  final env = <String, String>{};
  final seen = <String, String>{};
  for (final keyNode in _keyNodes(envMap)) {
    final name = _name(keyNode, 'an environment variable name');
    if (name.contains('=')) {
      // `=` is what separates a name from its value in the environment the
      // child is handed, so a name holding one reaches it as `A=B=x`.
      throw XtaskFormatException(
        '`$name` in `$key:`$of has an `=` in it, and an '
        'environment variable name cannot: it is what separates the name '
        'from the value',
        keyNode.span,
      );
    }
    if (taskName == null) {
      if (_topLevelMarker.firstMatch(name) case final match?) {
        throw XtaskFormatException(
          '`$name` in top-level `env:` writes `${match.group(0)}`, and '
          'a variable name there is looked for as written',
          keyNode.span,
        );
      }
      final upper = name.toUpperCase();
      if (seen[upper] case final first?) {
        throw XtaskFormatException(
          'top-level `env:` names one variable twice — `$first` and `$name`, '
          'which Windows reads as one. Keep one (names are compared without '
          'case, because Windows reads them that way)',
          keyNode.span,
        );
      }
      seen[upper] = name;
    }
    final valueNode = envMap.nodes[name]!;
    final value = valueNode.value;
    if (value is! String) {
      // Deliberately not coerced. An environment variable is text, and YAML
      // has already decided what an unquoted `1.10` means before this code
      // sees it — the double 1.1, which prints back as "1.1" with a digit
      // gone. Refusing costs a pair of quotes; coercing costs a wrong value
      // that looks right.
      throw XtaskFormatException(
        '`$name` in `$key:`$of is not a string — quote it. '
        'An environment variable is text, and YAML reads an unquoted `1.10` '
        'as the number 1.1, which is not what was written',
        valueNode.span,
      );
    }
    if (taskName == null) {
      if (_topLevelMarker.firstMatch(value) case final match?) {
        throw XtaskFormatException(
          '`$name` in top-level `env:` writes `${match.group(0)}`, and '
          'there is no set or member at the top level for it to stand for',
          valueNode.span,
        );
      }
    } else if (value.endsWith(eachMarker) &&
        secrets.any((s) => s.toUpperCase() == name.toUpperCase())) {
      // Compared without case, as `env-unset:` against `env:` is: a file
      // that passes here and means one variable on the Windows runner is
      // the one that gets checked in.
      throw XtaskFormatException(
        '`$name` in `$key:` of task `$taskName` is in `secret-env:`, and its '
        'value is made from `$eachMarker` — a member, which every line about '
        'the task prints. A secret that differs per member belongs in the '
        "environment the run is given, or in a verb's own lookup",
        valueNode.span,
      );
    }
    if (key == 'env-paths' && leavesRoot(value)) {
      throw XtaskFormatException(
        envPathLeavesRoot(task: taskName!, name: name, written: value),
        valueNode.span,
      );
    }
    env[name] = value;
  }
  return env;
}

/// A list of environment variable names, held to what an `env:` key is.
///
/// **Read by the same function, because it is the same kind of name.** An
/// empty one removes nothing anybody can point at, one running past a line is
/// one no report can print, and one holding `=` is not a name the environment
/// can have — and a second set of rules for names in a list would be the
/// schema and the parser disagreeing about one of them.
///
/// [taskName] is the task the list is a key of, or null for the top level.
List<String> _envNames(YamlMap map, String key, String? taskName) {
  final node = map.nodes[key];
  if (node == null) {
    return const [];
  }
  final of = taskName == null ? '' : ' of task `$taskName`';
  if (node is! YamlList) {
    throw XtaskFormatException('`$key:`$of must be a list', node.span);
  }
  final names = <String>[];
  for (final entry in node.nodes) {
    final name = _name(entry, 'an environment variable name');
    if (name.contains('=')) {
      throw XtaskFormatException(
        '`$name` in `$key:`$of has an `=` in it, and an '
        'environment variable name cannot: it is what separates the name '
        'from the value',
        entry.span,
      );
    }
    names.add(name);
  }
  return List.unmodifiable(names);
}

// ── shapes ──────────────────────────────────────────────────────────────────

YamlMap _asMap(YamlNode node, String what) {
  if (node is YamlMap) {
    return node;
  }
  throw XtaskFormatException('$what must be a mapping', node.span);
}

String _string(YamlNode node, String what) {
  final value = node.value;
  if (value is String) {
    return value;
  }
  throw XtaskFormatException('$what must be a string', node.span);
}

List<String> _stringList(YamlNode node, String what) {
  if (node is! YamlList) {
    throw XtaskFormatException('$what must be a list', node.span);
  }
  return [
    for (final item in node.nodes) _string(item, 'every entry of $what'),
  ];
}

/// [key] read as a name, refusing anything that is not one.
///
/// **Including the empty one, and here rather than at one caller.** The gate
/// list refused `"":` with a sentence about `--list` printing a heading with
/// nothing after it; tasks, sets and environment variables took the same key
/// and kept it. A file with an empty task name validated clean and printed a
/// blank name column, and nothing could name it in a `needs:` — the argument
/// the gate refusal makes, applying verbatim to three keys that did not make
/// it.
String _name(YamlNode key, String what) {
  final value = key.value;
  if (value is! String) {
    throw XtaskFormatException('$what must be a string', key.span);
  }
  // Blank counts as empty, as the schema has always said: `"  ":` is a task
  // `--list` prints as nothing and no `needs:` can write.
  if (value.trim().isEmpty) {
    throw XtaskFormatException(
      'the file has $what that is empty. A name is what a report prints and '
      'what something else writes to reach it, and neither works with nothing '
      'there',
      key.span,
    );
  }
  if (value.contains('\n') || value.contains('\r')) {
    // **The same rule `desc:` is held to, on the other half of the same
    // line.** A description is refused for running past one line because
    // `--list` prints it beside the name; the name was not, so
    // `"a\nb": {…}` parsed. `--gate-members` writes one name per line and
    // `--list` pads a column with it, and a `::group::` is a workflow command
    // GitHub reads to the end of ITS line — so the fold opened on `a` and
    // the runner printed `b` as a stray line of output.
    throw XtaskFormatException(
      'the file has $what that runs to more than one line. A name is printed '
      'on one and typed on one — `--list` pads a column with it and a CI host '
      'reads a section marker to the end of the line — so it is one line by '
      'contract, exactly as the `desc:` beside it is',
      key.span,
    );
  }
  return value;
}

String? _optionalString(YamlMap map, String key, String taskName) {
  final node = map.nodes[key];
  if (node == null) {
    return null;
  }
  final what = '`$key:` of task `$taskName`';
  return _nonEmpty(_string(node, what), node, what);
}

/// [node] as the members of a set, of which there has to be at least one.
///
/// An empty set is refused wherever it is read, and a list written with no
/// members can be refused here, at its own line, before anything runs.
List<String> _members(YamlNode node, String what) {
  final members = _stringList(node, what);
  if (members.isEmpty) {
    throw XtaskFormatException(
      '$what is written with no members. Leave it out rather than declare '
      'nothing: an empty set is refused wherever it is read, because a task '
      'given nothing checks nothing',
      node.span,
    );
  }
  return members;
}

List<String> _optionalStringList(YamlMap map, String key, String taskName) {
  final node = map.nodes[key];
  if (node == null) {
    return const [];
  }
  return _stringList(node, '`$key:` of task `$taskName`');
}

// ── keys ────────────────────────────────────────────────────────────────────

/// The key nodes of [map], typed.
///
/// `YamlMap.nodes` is a `Map<dynamic, YamlNode>` whose keys are in fact
/// [YamlNode]s carrying their own spans — the static type loses that, and the
/// spans are what let an unknown key be reported at the line it was written
/// on rather than at the top of the file.
Iterable<YamlNode> _keyNodes(YamlMap map) =>
    map.nodes.keys.whereType<YamlNode>();

void _refuseUnknownKeys(YamlMap map, Set<String> known, String what) {
  for (final key in _keyNodes(map)) {
    final name = key.value;
    if (name is String && known.contains(name)) {
      continue;
    }
    throw XtaskFormatException(
      'unknown $what: `$name`. Known: ${(known.toList()..sort()).join(', ')}',
      key.span,
    );
  }
}
