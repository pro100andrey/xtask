# The command line

Every flag of `xtask`, and what each exit code means. The keys of
`xtask.yaml`, what each is refused for and the editor's schema are in the
[reference](reference.md).

## The command

```shell
xtask <task>                 run a task and everything it needs
xtask <task> -- <args>       and pass those arguments to its body
xtask <task> --keep-going    report every failure, not just the first —
                             across tasks and across an `each:`
xtask <task> -j <n>          run n at once — which costs seeing their
                             output as it arrives. `-j auto` picks one
xtask <task> --only <set>=<pattern>,…
                             only the members of that set a pattern
                             matches, wherever an `each:` or `all:`
                             names it; with --dry-run too
xtask <task> --report <file> write what each task came to there, as
                             JSON — as it goes, and on a failure
xtask --list                 every task, grouped under its gate set,
                             in the order `gates:` declares
xtask --list --gate <name>   only the tasks in that gate set
xtask --gate-members <name>  the tasks in that gate set, one per line
xtask --why <task>           what puts that task in a plan, and by which
                             `needs:` or `then:`
xtask --graph [<name>]       what that gate set or task pulls in, as
                             a tree; with no name, every gate set
xtask --validate             parse and check the file; run nothing
xtask --check-ci             does the CI file still run the gate sets?
xtask --dry-run <task>       print the resolved plan; run nothing
xtask --emit-schema          print the JSON Schema for this file format
xtask --check-schema <path>  does that file match --emit-schema?
xtask --names                every gate set, task and set, one per line
                             and tab-separated — what completion reads
xtask --completion <shell>   a completion script for bash, zsh or fish
xtask --version              print which engine this is
```

That is what `xtask` prints with no arguments, and each line has a section
below: [a run](#xtask-task), [`--`](#arguments-after---),
[`--keep-going`](#--keep-going), [`-j`](#-j), [`--only`](#--only),
[`--report`](#--report), [`--list`](#--list-and---gate),
[`--gate-members`](#--gate-members), [`--why`](#--why), [`--graph`](#--graph),
[`--validate`](#--validate), [`--check-ci`](#--check-ci),
[`--dry-run`](#--dry-run), [`--emit-schema`](#--emit-schema-and---check-schema),
[`--names`](#--names-and---completion), [`--version`](#--version-and---help).

`xtask` is whichever spelling you arrived at: the installed command, `dart run
xtask:xtask`, or `dart run :xtask`. The flags are the same in all three. A
mode that takes a name takes it as the next word or after `=`: `--why test` and
`--why=test` are one request. Two modes at once, an option `xtask` has not got,
and a mode given a name it does not take are refused with `2`, and the usage is
printed after the problem.

### `xtask <task>`

Runs the task and everything it needs, each once, in plan order. A gate set's
name runs its members.

```shell
xtask check
```

The file is looked for from the current directory **upwards**, so the command
works from a subdirectory, and every path in the file stays relative to the
root. Refused with `2`: no name, two names, and a name that is neither a task
nor a gate set, with the nearest names where one is a likely typo.

### Arguments after `--`

Everything after `--` reaches the body of the **named** task, after its `args:`
and its expanded `all:`. Nothing else in the plan sees it.

```shell
xtask test -- -n "one test"
```

That narrows the tests without also handing `-n` to the formatter. Refused with
`2`: `--` on a task with no body of its own, on a gate set, with no task named,
and beside a mode other than `--dry-run`.

### `--keep-going`

Reports every failure instead of stopping at the first, across tasks and
across the members of an `each:`.

```shell
xtask check --keep-going
```

Independent tasks still run; a task whose requirement failed is skipped and
said to be. With more than one failure the code is the first failure's. It is
off by default, because a pipeline wants the earliest possible red. Refused
with `2` beside a mode. [Reading a run](running.md#reading-a-run) shows the
summary it ends with.

### `-j`

Runs tasks that do not depend on each other at once, and the members of one
`each:`. `-j auto` is this machine's processors, at most 8.

```shell
xtask check -j auto
```

Also written `-j4`, `--jobs 4` and `--jobs=4`. Each task's output is collected
and printed whole when it ends, which is the cost. Refused with `2`: no number,
a number under 1, anything that is not a number or `auto`, and `-j` beside a
mode. What it costs and what the file can say back, with
[`serial:`](reference.md#serial), [`exclusive:`](reference.md#exclusive),
[`alone:`](reference.md#alone), [`interactive:`](reference.md#interactive) and
[`interruptible:`](reference.md#interruptible), is in
[Reading a run](running.md#reading-a-run).

### `--only`

Narrows a set for one run, without editing the file: two packages of seventeen
while working on those two.

```shell
xtask pkg-test --only packages=packages/ui,packages/ui_kit
```

Every `each:` and `all:` in the plan that names the set gets only the members
a pattern matches, in the set's order. A pattern is a glob, read against the
member as text: `packages/ui` keeps that one and not `packages/ui_kit`, and
`packages/ui*` keeps both, as does `packages/{ui,ui_kit}`, where the comma is
the pattern's and not a separator — as it is inside `[...]` and after a `\`.
Written again for the same set, the patterns add up. `--dry-run` prints the
narrowed plan, and the summary says how much of the set ran: `2 of 17 members`
on the task's row.

Refused with `2`: no `=`, no set name, an empty pattern, a pattern that is not
a glob, a set the file has not got, a set nothing in the plan expands, a
pattern that matches no member (found when the set is read), and `--only`
beside a mode other than `--dry-run`. `--check-ci` reports a step that narrows
a gate set: the job reads as the gate, and runs part of it.

### `--report`

Writes the run as JSON to a file, as it goes and on a failure.

```shell
xtask publish --report out/run.json
```

Refused with `2`: no path, a file that cannot be written, and `--report`
beside a mode, `--dry-run` included. A refused command line still writes the
report it asked for, saying why. Under `--only`, the row of each narrowed task
carries `narrowed`: `{"kept": 2, "of": 17}`, how many members of its set the
patterns kept and how many the set has. No other row carries it. The fields are
in
[A run as JSON](running.md#a-run-as-json).

### `--list` and `--gate`

Prints every task with its description, grouped under its gate set in the
order `gates:` declares, and then the tasks no gate set holds under `ungated`.
`--gate <name>` narrows it to one gate set.

```shell
xtask --list --gate check
```

Refused with `2`: a task name after `--list`, and `--gate` without `--list`.

### `--gate-members`

Prints the tasks of one gate set, one per line, in run order: for a shell loop
or a script.

```shell
xtask --gate-members check
```

Refused with `2`: no name, and a gate set the file does not declare. An entry
point can ask the same in-process with `gateMembers`; see
[Dart verbs](dart-verbs.md#your-own-entry-point).

### `--why`

Names each entry point that reaches a task, and the route there, edge by edge.

```shell
xtask --why test
```

Refused with `2`: no name, more than one, a gate set's name, and a task that is
not there. [Seeing what will happen](running.md#seeing-what-will-happen) shows
the answer.

### `--graph`

Draws what a gate set or task pulls in, as a tree, without resolving a body.
With no name, every gate set, and then the tasks none of them reaches.

```shell
xtask --graph publish
```

Refused with `2`: more than one name, and a name a run would refuse.
[Seeing what will happen](running.md#seeing-what-will-happen) explains the
drawing.

### `--validate`

Parses the file and checks everything a refusal can find without running
anything, and reports every problem rather than the first.

```shell
xtask --validate
```

Answers `0` or `2`. It takes no name. The checks are listed key by key in the
reference, and [When the file is checked](reference.md#when-the-file-is-checked)
says which are its own. Put it in the gate a person runs.

### `--check-ci`

Checks that every `run:` step under `.github/workflows` is one invocation of
one gate set, and says which gate sets and tasks no job runs.

```shell
xtask --check-ci
```

Answers `0`, or `2` for a step that runs anything else. It takes no name.
[Gate sets, and CI](ci-integration.md) is the whole of it, the exemption marker
included.

### `--dry-run`

Prints the resolved plan and runs nothing: sets expanded, `$each`
substituted, programs found on this machine, and what `do: remove` would
delete.

```shell
xtask --dry-run check
```

It stops where a run would stop, with the same message and code: `3` for a
program that is not installed, `2` for a refused set. It takes `--` and
`--only`, and refuses `-j`, `--keep-going` and `--report` with `2`.
[Seeing what will happen](running.md#seeing-what-will-happen) shows one.

### `--emit-schema` and `--check-schema`

`--emit-schema` prints the JSON Schema of the file format. `--check-schema
<path>` answers `0` when that file is the schema this engine emits, and `2`
when it is not, is missing, or cannot be read.

```shell
xtask --emit-schema > xtask.schema.json
xtask --check-schema xtask.schema.json
```

Neither reads `xtask.yaml`. The path is read from where the command runs, and
line endings and a trailing newline are not differences.
[Editor support](reference.md#editor-support) says how to use them.

### `--names` and `--completion`

`--names` prints every gate set, task and set, one per line and tab-separated:
what a completion script reads. `--completion <shell>` prints a completion
script for `bash`, `zsh` or `fish`.

```shell
source <(xtask --completion bash)    # in ~/.bashrc
source <(xtask --completion zsh)     # in ~/.zshrc, after compinit
xtask --completion fish | source     # or save it under completions/
```

The script reads names from the file each time TAB is pressed, so nothing is
regenerated after the file changes. It completes the command `xtask`, and each
TAB starts it, so it is the installed or compiled one that makes this
pleasant: `dart run` spends half a second starting. Refused with `2`: a shell
it does not write for.

### `--version` and `--help`

`--version` prints `xtask` and the engine's version. `--help` and `-h` print
the usage and answer `0`.

```shell
xtask --version
```

## Exit codes

An exit code is not a success flag; it is the shortest possible bug report.

| code | meaning |
| --- | --- |
| `0` | everything asked for ran and passed |
| `1` | a task ran and failed |
| `2` | the request was refused — a bad document, an unknown key, a cycle, a dangling reference, a set that expands to nothing; and a command line the parser turns down, or a `--check-ci` that found something |
| `3` | a task's executable was not found — or, for a run handed to the project's entry point, `dart` |
| `4` | a task's body succeeded and one of its `then:` continuations failed |
| `128`+N | the run was stopped by signal N — `130` for Ctrl-C, `143` for `SIGTERM` |

A `4` stops the run exactly as a `1` does: what has not started does not
start, what is running is left alone, and the summary names the rest. The code
says which ending happened, not how much of the plan was abandoned; that is
what `--keep-going` answers. What a `4` prints names the two tasks, ``
`publish` finished, and `announce` failing after it does not undo that ``, and
nothing about what they were, since that is the project's to say.

With `--keep-going` and more than one failure, the code is the **first**
failure's. A code is a report about one failure; the summary is where the
others are.

A **verb**'s exit code is what the run answers with. It is your Dart, written
against this table, whose constants the package exports as `ExitCode` so a
verb can name the reason rather than the digit. The built-in `remove` answers
`2` for a path outside the repository, because that means *the file is
wrong*. A verb may answer `4` itself, when its own body has an irreversible
half and a check after it. Alone it is the run's answer, and beside an
ordinary failure the ordinary failure wins.
A program started by `run:` has never heard of this table, so its code goes in
the message and the run answers `1`.

A run handed to the project's own entry point answers with that run's code.
Before it starts, the installed `xtask` adds two of its own: `1` where the
`dart pub get` it runs to resolve the entry point's package fails, and `2` for
a hand-over loop or a command line a batch-file `dart` cannot carry. After it
starts, an entry point that does not compile answers what `dart run` does,
`254` or `255`, passed through as it is.

Why `3` is separate: "Dart is not installed on this machine" and "the code is
broken" are repaired by different people, and one code sends both to the same
one. Why `4` exists: a publish followed by a verification has **three**
endings, not two: nothing was published, everything passed, or the upload
happened and the check after it is red. Collapsing the third into `1` tells a
pipeline the publish failed, which is false and unrecoverable in the wrong
direction: the registry will not accept that version again.
