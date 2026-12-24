/// The markers `$all` and `$each`: how one is found in what was written, and
/// what it is replaced with.
library;

import 'model.dart';

/// The one word that stands for every member of an `all:` set.
///
/// **One definition, because two modules answer for it.** The parser
/// decides which files are legal and the resolver decides what a legal one
/// expands to; they had a private copy each, which is the contract and its
/// enforcement free to drift. They did: one counted the marker in the
/// executable slot and the other never substituted there, so a set could be
/// declared, pass every check, and reach nothing.
const allMarker = r'$all';

/// The one word that stands for the member an `each:` body is running for.
///
/// It may stand as a whole argument or END one, and nothing may follow it.
///
/// A prefix is what lets a set hold the part that cannot be derived — the bare
/// name — with the path composed where it is needed. A suffix would make
/// `$each.dart` a path computed FROM a value rather than one composed around
/// it, and computing wants a modifier, and a modifier wants a language.
const eachMarker = r'$each';

/// [written] with a trailing `$each` standing for [member].
///
/// Only at the end, which the parser has already refused anything else for.
/// The prefix survives, and that is the whole of what it buys: a set may hold
/// the bare name a path cannot be derived from — `lake_cli` — and the path is
/// composed where it is used, `in: packages/$each`.
String withMember(String written, String member) => written.endsWith(eachMarker)
    ? written.substring(0, written.length - eachMarker.length) + member
    : written;

/// Every string [written] can come to, with the markers standing for what
/// they name.
///
/// **The one substitution rule.** The resolver asks it for a run, with the
/// one member `$each` stands for; the validator asks it for a file, with
/// every member a `values:` set holds, so that a path composed around a
/// member is checked before anything runs. Two readings of one rule is how
/// `--validate` came to call clean a file the run refused.
///
/// `$all` as a whole word is every member of [all]; a word ending in `$each`
/// is that word with a member of [each] on the end, once per member.
List<String> substituted(
  Iterable<String> written, {
  required List<String> all,
  required List<String> each,
}) => [
  for (final word in written)
    if (word == allMarker)
      ...all
    else if (word.endsWith(eachMarker) && each.isNotEmpty)
      for (final member in each) withMember(word, member)
    else
      word,
];

/// [name] as a word of its own, rather than the start of a longer name.
///
/// **One boundary for every reader.** The parser decides by it which files are
/// legal and `secrets.dart` which values are masked, and a copy that differed
/// would mask by another reading than the one the file was parsed with.
RegExp _asAWord(String name) => RegExp('\\\$$name(?![A-Za-z0-9_])');

/// Either marker as a word of its own.
final RegExp anyMarker = _asAWord('(?:all|each)');

/// [allMarker] as a word of its own.
final RegExp bareAll = _asAWord('all');

/// [eachMarker] as a word of its own.
final RegExp bareEach = _asAWord('each');

/// Why [task] would hand a member its glob FOUND to [program] as an option,
/// or null.
///
/// Found, not written: a repository may hold a file called `-n.dart`, and a
/// glob handing it over bare gives the program `-n`. A `values:` or list set
/// is the opposite — `--enable-asserts` is there because somebody wrote it —
/// so this asks where the member came from, not what it looks like.
///
/// And it asks about the ARGUMENT: `--flavor=$each` is one word the author
/// composed, so only a marker standing alone becomes a word this engine chose.
///
/// Refused rather than fixed, because inserting `--` would change the argv a
/// task wrote.
///
/// **Here rather than on the resolver**, because two readers ask it and only
/// one could: the run and `--dry-run` reached it, `--validate` did not, and it
/// already expands every set — so a file it called clean died at exit 2 the
/// moment anybody ran the task.
String? foundMemberReadAsOption({
  required Task task,
  required String program,
  required List<String> written,
  required List<String> members,
  required NamedSet? from,
}) {
  if (from is! GlobSet) {
    return null;
  }
  // **`args:` is argv too**, which the schema says in as many words:
  // `run: [dart, format]` with `args: [$all]` hands a repository file called
  // `-n.dart` to the child as an option, and this is where that is caught.
  final bare = written.indexWhere(
    (word) => word == allMarker || word == eachMarker,
  );
  if (bare == -1) {
    // The member reaches `in:` or `env:` and never argv. Saying it would be
    // read as an option would be false, and the advice — a `--` before a
    // marker that is not there — impossible to follow.
    return null;
  }
  if (written.take(bare).contains('--')) {
    return null;
  }
  final found = members.where((member) => member.startsWith('-'));
  if (found.isEmpty) {
    return null;
  }
  return 'task `${task.name}` would hand `${found.first}` to `$program` as '
      'an argument, and a word beginning with `-` is an option to almost every '
      'program. This one was matched by a glob rather than written, so write '
      '`--` before the marker, which is where a command line says its operands '
      'begin';
}
