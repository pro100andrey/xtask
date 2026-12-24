/// Everything the tool says to a person, in one place.
///
/// Values in, lines out, and nothing else: no filesystem, no processes, no
/// decisions about what runs. Everything the tool prints is arranged here, so
/// it is testable by calling it and the whitespace in a summary is not
/// load-bearing test surface somewhere else.
library;

export 'outcome.dart';
export 'report/ci.dart' show refusals, workflow;
export 'report/describe.dart'
    show commandLine, describe, keepsUnchanged, nothingToRun, quotedInside;
export 'report/graph.dart'
    show Fan, Members, MembersNotYet, NoMembers, graph, graphMembersNamed, why;
export 'report/listing.dart' show grouping, listing, validated;
export 'report/run_json.dart' show reportVersion, runReport;
export 'report/summary.dart' show asTime, starting, stopping, summary;
