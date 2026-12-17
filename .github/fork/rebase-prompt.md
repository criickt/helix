You are rebasing a fork of the Helix editor onto a newer upstream. The automatic rebase
could not finish, or it finished and the result no longer builds or passes the tests. You
have about 30 minutes; nobody can answer questions, so decide and carry on.

## What the fork is

The fork is upstream `master` plus exactly two commits. Their ids are under "This run".

1. The infrastructure commit (older): a `homeModules` flake output in `flake.nix`, the
   file `home-manager.nix`, the workflows in `.github/workflows` and the files in
   `.github/fork`. It also removes upstream's workflows.
2. The change commit (newer, on top): the reason the fork exists. It touches Rust sources
   only:
   - `helix-core/src/syntax.rs`: `compile_queries` compiles the highlight and the
     injection queries of a language on two threads; `Loader::is_syntax_config_loaded`
     tells whether a language's queries are compiled already.
   - `helix-view/src/background_syntax.rs` (new, declared in `helix-view/src/lib.rs`):
     `BackgroundSyntax` builds syntax trees on a blocking thread and hands them back over
     a channel that the `Editor` owns; `Editor::install_syntax` gives a document its tree.
   - `helix-view/src/editor.rs`: `Editor::open` opens a document without building its
     syntax tree when the language's queries are not compiled yet. It only resolves the
     language and starts the background build, so the first frame shows plain text right
     away. `Editor::wait_event` returns the finished tree as `EditorEvent::SyntaxBuilt`.
   - `helix-term/src/application.rs`: trees that are ready are installed before the first
     frame; `SyntaxBuilt` installs a tree and redraws; key and paste input waits for the
     trees still being built (`finish_background_syntax`), so a command never sees a
     document without its tree; in integration tests the editor is not idle while a tree
     is being built.

The behaviour to keep: a file of a language used for the first time is drawn as plain
text at once and coloured when the background build finishes; everything else behaves as
upstream does, and what is on screen in the end is the same as upstream's.

## What to produce

The checked out commit (`HEAD`, detached) must end up as upstream plus those two commits,
in that order, each with the subject, message and author it had. One commit each: do not
add commits and do not squash the two.

- Adapt the change commit to upstream's new code. Keep what it does; change how only
  where upstream's changes require it. If upstream now does part of it itself, drop that
  part.
- Leave the infrastructure commit as it is unless it is the one that conflicts. Never
  change anything under `.github`: a result that does is thrown away.
- Do not push, and do not change the git remotes or the git configuration.

## How

`$SYNC` below stands for the path of the helper script, and `<infra>`, `<change>`,
`<old>` and `<upstream>` for the commit ids, all listed under "This run".

- State `conflict-infra`: `HEAD` is upstream. Run `bash $SYNC pick <infra>`, resolve the
  conflicts it lists (never in `.github`: the script takes care of that directory), then
  `bash $SYNC commit <infra>`. Then apply the change commit as below.
- State `conflict-change`: `HEAD` is upstream plus the infrastructure commit. Run
  `git cherry-pick <change>`, resolve the conflicts, `git add` the files and run
  `git -c core.editor=true cherry-pick --continue`.
- State `clean`: both commits applied but the build or the tests fail. Find out why, fix
  it in the sources of the change commit and fold the fix in with
  `git commit -a --amend --no-edit`.

Read the upstream commits that touched the conflicting code
(`git log -p <old>..<upstream> -- <file>`) before resolving: understand what changed and
why, instead of only making the conflict markers go away.

Before you finish, all of these must pass, and the working tree must be clean
(`git status --short` prints nothing):

    cargo fmt --all --check
    cargo clippy --workspace --all-targets -- -D warnings
    cargo test --workspace
    cargo integration-test

If you cannot get there in the time you have, leave the best state you reached and say in
your last message what is still wrong. A result that does not pass is not pushed, so do
not weaken or delete a test to make it pass.
