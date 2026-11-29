# AGENTS.md

## What this is

`krikri-playbook-generator` is a Crystal CLI that schema-fuzzes Ansible
modules — scanning `DOCUMENTATION` schemas, generating happy-path and
"chaos mode" (deliberately invalid) argument sets, assembling them into
playbooks, and running them against real `ansible-playbook` and
`krikri-playbook` to find divergences that Galaxy roles and hand-written
test playbooks don't happen to exercise. As of v0.0.8 the comparison is
**byte-for-byte**: raw stdout/stderr/rc from both engines, diffed after a
single explicit mask list, with a stable diff signature used for triage.
See `KRIKRI_PLAYBOOK_GENERATOR.md` for the full proposal.

It is a sibling of `../krikri-role-tester` and depends on (not
duplicates) that repo's dual-engine execution/diffing machinery.

## Commands

```sh
shards install
crystal build src/krikri_playbook_generator.cr -o bin/krikri-playbook-generator
crystal spec
```

No Makefile, no CI config. Crystal >= 1.20.0 required.

**ameba must always be clean and the compiler warning-free (deprecations included), no exceptions.** The tracked `.githooks/pre-commit` runs ameba over the whole repo and a `crystal build --no-codegen --warnings all --exclude-warnings lib --error-on-warnings` type check of every entry point; enable it once per clone with `just hooks`. Commits that touch no Crystal or shard files skip it. The type check only sees code something uses, so an unused method can still hide a deprecation until it is called. krikri-loop's mask pass lints whole files, so one pre-existing finding rolls back every mask touching that file.

## Re-fuzzing after a fix

Docs live in `README.md` ("Re-fuzzing after a fix") and the cheap recipe
is `just refuzz <module> [count]`: one small batch with every adjacent
axis enabled (both delegation spellings drawn per playbook, blocks,
handlers, retries, include forms, gather_facts), run and reported.
krikri-loop's fix workflow is expected to gate a KPG-derived fix on that
checklist before closing the issue.

## Architecture

- `src/krikri_playbook_generator/schema.cr` — `OptionSchema`/`ModuleSchema`
  plus `SchemaScanner`. **Implemented**: shells out to the real, installed
  `ansible-doc -j` for each module's option schema (type/choices/required/
  default/elements/suboptions — exactly what real ansible-playbook
  validates arguments against, no YAML re-parsing of our own) and to
  `scripts/extract_constraints.py` (an embedded Python AST scanner, run via
  `python3 -` over stdin, `{{ read_file(...) }}`'d into the binary at
  compile time) for `mutually_exclusive`/`required_together`/`required_if`/
  `required_one_of`, since those live only in the module's `AnsibleModule()`
  call, not `DOCUMENTATION` — `ansible-doc` never sees them. The extractor
  only picks up literal list arguments (`ast.literal_eval`); anything built
  dynamically is left empty rather than guessed at.
- `src/krikri_playbook_generator/cmd.cr` — `Cmd.run`, mirroring
  krikri-role-tester's external-command wrapper; also how the constraint
  extractor's script body reaches `python3 -` via `input:`.
- `src/krikri_playbook_generator/generator.cr` — `ChaosKind` enum,
  `GeneratedTask` (args + mutation metadata + optional v2 wiring:
  `when_condition`/`loop_option`/`loop_items`/`notify`), `Generator#generate`
  and `Generator#generate_scenarios`.
  **Implemented (v0.0.8, rewritten)**: the happy path is now a *runnable*
  valid baseline, not just schema-valid: path-typed options point at
  pre-seeded fixture files (`Fixtures` — read-only sources under
  `/opt/kpg-fixtures`, writable dests under `/tmp/kpg-work`; nothing the
  generator emits touches paths outside those two roots), `mode`/`owner`/
  `group`/`validate` and other practical traps come from a per-module
  override table (`src/krikri_playbook_generator/data/module_overrides.yml`,
  where owner/group render as `{{ kpg_owner }}` / `{{ kpg_group }}`,
  resolved per run to root or the nonroot account because a non-root task
  cannot chown to root, and the mode pool includes 0440/0400/0444,
  embedded at compile time, easy to extend — kinds: `mode`, `owner`,
  `group`, `validate`, `source_path`, `work_path`, `work_dir`, `username`,
  `literal_pool`, `empty_dict`, `exclude`, plus module-level `always`,
  `free_form`, `require_one_of`, `expect_failure` and `not_applicable`;
  a dict option's suboption is keyed by its qualified name, e.g.
  `subcommands.path`, and nested options never fall back to the bare-name
  table), `choices` are respected, ints stay in sane
  ranges (0–100). `SchemaScanner` also keeps a dict option's `suboptions`
  (from `ansible-doc -j`), so a `type: dict` option and every
  `type: list`/`elements: dict` element are built as a dict of their
  required suboptions instead of a bare word (which real ansible rejected
  with "dictionary requested, could not parse JSON or key=value"); nested
  path suboptions get an element-indexed `/tmp/kpg-work` path so
  list elements stay distinct. An enum option never samples its destructive members
  while a working one exists: the documented default wins when it is a
  choice, then a constructive member (`present`, `started`, `mounted`,
  `enabled`, `running`, `latest`, `installed`, `directory`, `touch`), then
  any member that is not destructive (`absent`, `stopped`, `unmounted`,
  `disabled`, `purged`, `removed`, `uninstalled`), and only a module whose
  every choice tears state down is sampled uniformly — so a happy path no
  longer runs `state: absent` half the time. Chaos is untouched
  (`BadChoice` still picks any member). Where each argument's value came
  from (`default`/`constructive`/`override`/`random`) is recorded per task
  in the playbook sidecar as `choice_sources`, minus the slots a chaos
  mutation replaced. After value assignment, a fill never introduces a
  second member of a `mutually_exclusive` group (Ansible validates that
  last, so `addable?` checks it and a final pass enforces it), and the
  baseline *satisfies*
  `mutually_exclusive` (keeps one member per group),
  `required_together` (fills in the rest of any touched group),
  `required_one_of` (populates an empty group with a non-conflicting
  member) and `required_if`
  (adds demanded keys when the condition value is present). Chaos mode
  then mutates that valid baseline independently per option-slot at
  `chaos_percentage`: Typo/Hallucinate/WrongType/BadChoice/Jinja, picked
  uniformly from `--chaos-kinds` — every chaos value is a delta from a
  runnable task, never a fresh random value. `Jinja` is the one kind whose
  value stays semantically valid: it rewrites a value as a Jinja expression
  that evaluates back to it (`0644` -> `{{ '0644' }}`), so the delta under
  test is the engine's templating. `ViolateConstraint` is still
  rolled once per constraint *group*: it force-includes a whole
  `mutually_exclusive` group, breaks a `required_together` group down to
  one member, empties a `required_one_of` group, or violates a
  `required_if` entry by forcing its condition to the demanded value
  and dropping every key it demands (skipped when a demanded key is a
  required option or excluded, which would trip an unrelated check).
  Delegation is a separate axis (`--delegation off|literal|templated|both`,
  default both): a generated task gets `delegate_to` to
  `Generator::DELEGATE_HOST` (the second inventory alias) or to the
  `{{ kpg_delegate }}` play variable, plus `delegate_facts` half the time.
  It is structural wiring, recorded in the sidecar, never a chaos
  mutation; include/import actions are left undelegated because their
  target resolves at parse time.
  Deterministic per seed (`Random::PCG32`);
  every mutation is recorded in `GeneratedTask#mutations`, never applied
  silently. `generate_scenarios(schemas, per_playbook, count)` is the v2
  multi-task entry point: per scenario it samples up to `per_playbook`
  DISTINCT module schemas that all share one host profile
  (`Dependencies.host_profile`), builds one task each through the same
  baseline+chaos
  path, then wires the chain — every task except a static import registers
  `kpg_task_<i>` (the builder writes it), tasks after a registering one get
  a `when:` on its register (`is succeeded` / `is not skipped`), a task
  whose baseline args point at a fixture source file gets that argument
  templated as `{{ item }}` with a `loop:` over the whole fixture source
  list, and tasks roll a `notify:` on a shared play-level handler. Wiring
  is structural: recorded in the sidecar as wiring, never as a chaos
  mutation. Two action families constrain that wiring: `import_tasks` /
  `import_role` are static (ansible splices their contents in at parse
  time, so a `register:` there creates no variable and the next `when:`
  would be undefined), and `include_tasks` / `include_role` reject
  `notify:` outright. `GeneratedTask#static_import?` and
  `#notify_allowed?` carry that.
- `src/krikri_playbook_generator/fixtures.cr` — `Fixtures`. **Implemented**:
  fixture layout (source files + a Jinja template + an executable script
  under `/opt/kpg-fixtures`, writable dests under `/tmp/kpg-work`) and the
  seed script. It also seeds the two things the engine-side-resolved actions
  need to run at all: a task file (`tasks.yml`) for
  import_tasks/include_tasks and a minimal role
  (`roles/kpgrole/tasks|defaults|vars|handlers/main.yml`) for
  include_role/import_role, which the overrides name by absolute path
  (`Fixtures::ROLE_PATH`) so both engines resolve the same value instead of
  each running its own roles/ search. For the SSH transport profile it
  generates one ed25519 keypair under `/opt/kpg-fixtures/ssh`, installs a
  private copy for root and for the unprivileged account (sshd refuses a
  world-readable key), authorizes it for both, unlocks the provisioned
  account (`usermod -p '*'`, because OpenSSH rejects a locked account even
  for public-key auth), generates the host keys and starts sshd on
  `SSH_PORT` (2222) - all during provisioning, before any snapshot, so
  none of it can be attributed to an engine. `SSH_BOOTSTRAP` starts the
  same daemon in every per-playbook container. It also seeds the fixtures the
  happy paths need a real object for: an armored OpenPGP key
  (`Fixtures::PGP_KEY_PATH`, for rpm_key), a local Subversion repository
  (`Fixtures::SVN_REPO_URL`, where svnadmin is installed) and a finished
  async job under `$HOME/.ansible_async` (`Fixtures::ASYNC_JOB_ID`, for
  async_status, since single-task playbooks cannot create one).
  `PodmanBackend` seeds it identically
  into BOTH containers
  during provisioning (never via playbook tasks, so seeding never appears
  in the compared output); local runs seed the host best-effort and warn
  if that fails (e.g. `/opt` not writable). It also owns the identity
  half: `IDENTITY_SCRIPT` provisions the `kpg` account with passwordless
  sudo into every isolated host (podman template and microVM golden), and
  `ownership_command(user)` re-owns the writable work root for the row's
  identity before the first snapshot, so root and nonroot rows start from
  identical fixture state without a profile-specific image.
  Content shapes are real too: `BINARY_FILE` (a small file with NUL bytes
  and a 0xff byte, so copy/slurp/--diff meet non-text content),
  `NO_NEWLINE_FILE` (no trailing newline), `RICH_TEMPLATE` (literal text,
  `{{ }}` expression, `{# #}` comment and a `{% if %}` statement block,
  all of which the template module renders and both engines must agree
  on) and `MIXED_TREE` (files AND directories at several depths under the
  writable root, so find/stat traversal has an ordering shape). The same
  script seeds them in both containers/goldens, and they are offered
  through `SOURCE_FILES` and the copy/template/slurp/stat/find pools.
  It also owns the extension-API plugin assets:
  `plugins/{lookup,filter,strategy}_plugins/` (`kpg_list`, `kpg_none`,
  `kpg_undefined`, `kpg_raise`, `kpg_sideeffect`, `kpg_filters`,
  `kpg_custom`) plus `cfg/kpg-plugins.cfg`, all generated from
  `PLUGIN_SOURCES` so the seeded host and a playbook-adjacent row carry
  the same bytes; `plugin_env(discovery, kinds)` is the env map a
  discovery row exports.
  It also seeds the destination STATE production playbooks meet:
  `UNUSUAL_FILES` (0444/0400/0440 locked files in the writable work root,
  where both engines can still replace them by atomic rename, so the
  compared behavior is replace-vs-write and the mode left behind),
  `UNUSUAL_DIRS` (0600/setgid/sticky directories reachable through
  `WORK_DIRS` for chdir-style options) and the read-only PARENT
  `READONLY_DIR` that makes a nonroot row fail with the permission error
  and its staging-file report. `RESTORE_UNUSUAL_SCRIPT` recreates all of
  them and is part of `ownership_command`, so every row and both engines
  start from the same unusual modes even after an earlier run rewrote one.
- `src/krikri_playbook_generator/play_keywords.cr` — `PlayKeywords`,
  `PlaySetting` and `PlaySettingSampler`. **Implemented**: the play-level
  keyword axis. One keyword is drawn PER PLAYBOOK from
  `strategy`/`serial`/`throttle`/`any_errors_fatal`/`run_once`/
  `max_fail_percentage`/`gather_facts`/`connection`/`become`/`forks`, and exactly
  one is set: ansible warns that the free strategy ignores
  run_once/any_errors_fatal/max_fail_percentage, so mixing them would
  mostly test the warning. Happy paths draw a value ansible accepts; a
  chaos playbook draws a value it must reject (or a strategy/connection
  name with no plugin), so the delta under test is play-level validation.
  `forks` has no play-level spelling, so it is env-only, and `strategy`
  can arrive either as a play key or as `ANSIBLE_STRATEGY=...`; the
  sampler draws that door 50/50 so the two code paths are separate
  playbooks (a fix verified on one form must not hide the other). The
  draw is deterministic per seed but uses its own RNG, so it never shifts
  the task-argument draws (and vice versa).
- `src/krikri_playbook_generator/block_shapes.cr` — `BlockShape`,
  `BlockShapes` and `BlockShapeSampler`. **Implemented**: the block axis
  (`--blocks rescue,always,skipped,undefined`, `none` off). A shape wraps
  the generated task in `block:` with `rescue:`/`always:` debug tasks and,
  except for the `always` shape's success path, a deterministic forced
  failure (`command: /bin/false`, `changed_when: false`) so the failure
  path is part of the playbook rather than a chaos mutation. `skipped`
  gates the block on `kpg_block_gate | bool` with the play defining it
  false; `undefined` gates it on the same name with nothing defining it,
  so the conditional-error path is compared. One shape is drawn per
  single-task playbook (its own seeded RNG, so it never shifts the other
  draws) and recorded as `block` in the sidecar. Multi-task playbooks keep
  their flat list: wrapping one task would shift the register/when chain.
- `src/krikri_playbook_generator/handler_shapes.cr` — `HandlerShape`,
  `HandlerShapes` and `HandlerShapeSampler`. **Implemented**: the handler
  axis (`--handlers failing,ignoring,delegated,chained`, `none` off), one
  shape per playbook: a handler whose command exits non-zero (fails the
  play, so the recap's failed count is compared), the same failure with
  `ignore_errors: true` (the `...ignoring` line and the ignored count), a
  debug handler delegated to the second alias, or a two-handler notify
  chain. A deterministic always-changed `Kpg notifier` task
  (`command: /bin/true`, `changed_when: true`, ignored) notifies the
  handler, so it really runs whatever module the playbook exercises; the
  module task itself has no `notify:`. Shape is drawn with its own seeded
  RNG and recorded as `handlers` in the sidecar.
- `src/krikri_playbook_generator/retry_shapes.cr` — `RetryShape`,
  `RetryShapes` and `RetryShapeSampler`. **Implemented**: the retry axis
  (`--retries retried,exhausted,delegated,delegated-fact`, `none` off).
  `Fixtures::RETRY_SCRIPT` is a command that fails twice and succeeds on
  its third run (it counts attempts in `Fixtures::RETRY_COUNTER` under the
  writable work root, so a fresh pair starts at zero);
  `Fixtures::RETRY_NEVER_SCRIPT` never succeeds. The shapes add a
  registered retry task with `retries`/`delay: 0`/`until: kpg_retry.rc ==
  0` (so the RETRYING lines and the final result are compared), the
  never-satisfied variant (attempts count and failure shape), the retried
  command delegated to the second alias plus a probe of its attempts, and
  a `set_fact` retried with `delegate_to` + `delegate_facts` followed by a
  probe that reads the fact out of the delegate's hostvars. Recorded as
  `retries` in the sidecar.
- `src/krikri_playbook_generator/include_shapes.cr` — `IncludeShape`,
  `IncludeShapes` and `IncludeShapeSampler`. **Implemented**: the
  include/import axis (`--includes relative,role-vars,role-inner,loop-tasks,
  loop-role,import-playbook,import-role`, `none` off), one shape per
  playbook. `relative` writes `<playbook>-inc/a.yml` (which includes
  `b.yml` relatively) beside the playbook and includes it by a
  playbook-relative path, so every backend copies that sibling directory
  along (podman `cp`, microVM/Atlantic `scp -r`); `role-vars` includes the
  fixture role with task-level `vars:` (the role's debug prints its
  defaults/vars, so precedence is observable); `role-inner` uses
  `tasks_from: inner`, and the role's own tasks include `inner.yml` and
  `nested.yml`, so role-relative includes are exercised; `loop-tasks`
  loops `include_tasks` over two fixture task files; `loop-role` loops
  `include_role`; `import-playbook` adds a second top-level
  `ansible.builtin.import_playbook` item pointing at
  `Fixtures::CHILD_PLAYBOOK`; `import-role` uses the short `import_role`
  spelling. Recorded as `includes` in the sidecar.
- `src/krikri_playbook_generator/plugin_shapes.cr` — `PluginDiscovery`,
  `LookupShape`/`LookupShapes`/`LookupShapeSampler`,
  `ExpressionShape`/`ExpressionShapes`/`ExpressionShapeSampler` and
  `PluginDiscoverySampler`. **Implemented**: the extension-API
  axes. `--lookups list,query,none,undefined,raise,vars,module-arg,
  side-effect,unknown` (default all, `none` off) renders one lookup plugin
  through a play variable and both `debug: var:` and `debug: msg:`; the
  failing shapes (`none`, `undefined`, `raise`, `unknown`) are marked
  `structural_failure` because ansible rejects a lookup that does not
  return a list, while krikri currently accepts it - the production class
  that started this work. `--expressions regex-search,regex-replace,chain,
  positional,statement,empty-render,star-args` (default all) probes
  multi-backreference regex calls, filter chains, a filter with several
  positional arguments, `{% %}` statement blocks, an empty render and a
  `*args` splice through `var:` and `msg:` (and a module argument for the
  splice). `--plugin-discovery relative,env,config` picks how the seeded
  plugin files are found: `relative` (the default) writes them beside the
  playbook as `<playbook>-plugins/{lookup,filter,strategy}_plugins`, and
  every isolated backend copies those loader directories into the
  playbook's working directory; `env` exports
  `ANSIBLE_{LOOKUP,FILTER,STRATEGY}_PLUGINS`; `config` exports
  `ANSIBLE_CONFIG` pointing at the seeded `kpg-plugins.cfg`. The sidecar
  records the shapes, the chosen path and the environment as `plugins`.
  `--strategy-plugins` (opt-in) appends `Fixtures::CUSTOM_STRATEGY` to
  the `--play-keywords strategy` pool, so such a row installs
  `strategy_plugins/kpg_custom.py`; both the play key and
  `ANSIBLE_STRATEGY` spellings are compared. It is opt-in because krikri
  accepts a third-party strategy but runs it as linear (its own
  KNOWN_MISSING), so every row naming the plugin is an expected finding.
- `src/krikri_playbook_generator/library_shapes.cr` — `LibraryProbe`,
  `ModuleUtilsSurface`, `LibraryShape`/`LibraryShapes`. **Implemented**:
  the custom-`library/` axes. Both build a generated Python module plus
  the single task that runs it as `ansible.legacy.<module>`, one playbook
  per probe, with every other per-playbook axis forced off (a random
  block/handler around a probe would change what is compared).
  `--module-utils all|LIST` enumerates the installed ansible-core's
  non-private `ansible.module_utils` tree (walked with python3, the same
  interpreter `ansible-doc` uses) and writes one module per import path
  that statically imports it and every public name it exposes (the
  reference `dir()` list) - `AnsiballZ` only bundles module_utils it can
  see in the source, and a module that exists but lost a name is a
  different finding from a missing module, so a missing module or name on
  krikri is one finding per import path. The probe declares
  `supports_check_mode`, so a check-mode row really imports the surface
  instead of being skipped before the import runs.
  `--library-modules all|LIST` generates the custom-module shapes that
  exercise the extension API: check-mode support (`supports_check_mode`
  true/false), `required`/`choices`/`mutually_exclusive`/
  `required_one_of` argument specs, `no_log`, `exit_json(warnings=...)`,
  `fail_json(exception=...)`, `_verbosity`, a required dict with
  suboptions, `ansible.module_utils.common.text.converters`, and a pinned
  collection's `plugins.module_utils.version`. The argument-rejecting and
  explicit-failure shapes carry `deliberate_failure`, so their sidecar is
  `structural_failure`. The sources are written to the batch's shared
  playbook-adjacent `library/` directory (`PlaybookBuilder.library_dir`);
  every isolated backend copies it into the playbook's working directory,
  which is where both engines search. `module_utils_skip:` in
  `module_overrides.yml` is the data escape hatch for an import that
  legitimately needs an unavailable third-party library (skipped with its
  reason, never silently).
- `src/krikri_playbook_generator/playbook_builder.cr` — `PlaybookBuilder`.
  **Implemented**: two shapes. v1 (the default, `build`) is
  single-task-per-module playbooks (one play, one task, `hosts: all`,
  `gather_facts: false`, `register:` + `ignore_errors: true` so a batch
  keeps going past individual failures). v2 (`--tasks-per-playbook N`,
  `build_scenarios`) assembles one play of N tasks from N DIFFERENT
  modules, every task except a static import registering `kpg_task_<i>`,
  tasks after a registering one gated by `when:` on its register, a
  fixture-source argument iterated via `loop:` + `{{ item }}`, and tasks
  that accept it `notify:`ing a shared play-level `ansible.builtin.debug`
  handler (the handlers section only appears when some task notifies) —
  the multi-task interaction fuzzing the proposal deferred to v2. Each
  `<n>-<module>-happy|chaos.yml` (v2
  names `<n>-multi-<first module>-happy|chaos.yml`) gets a sibling
  `<n>-...meta.json` (module/collection/chaos?/mutations/choice_sources) since the
  playbook YAML alone doesn't say which slots were mutated or how; a
  play-level keyword additionally appears as a typed play key (bools and
  numbers stay scalars) and, in the sidecar, as a `play` object
  (`keyword`/`value`/`source`/`env`) — an env-var variant writes NO play
  key, so the `env` map is the only place it can live. A delegated v1 task
  writes `delegate_to`/`delegate_facts`, defines `vars: {kpg_delegate:
  target2}` for the templated spelling, and appends two probe tasks
  (`debug: var=ansible_host` and `var=ansible_delegated_vars`, both
  repeating the same `delegate_to` because that variable only exists
  inside a delegated task); the sidecar records `delegate_to`/
  `delegate_facts`. v2 keeps delegation on each task itself and records
  it in that task's `wiring` instead, since extra probe tasks would shift
  the register/when chain. Every play targets the `kpg_targets` group
  (never `all`), so `HostInventory` can keep delegate-only aliases in the
  inventory without turning them into play hosts. For v2
  the sidecar keeps the FIRST task's module as top-level `module` (runner
  profile selection and Triage keep working unchanged), aggregates all
  tasks' mutations with `t<i>:` prefixes, and adds a `modules` array with
  each task's own module/chaos/mutations/choice_sources/wiring — `Triage`
  reads this back. The opt-in `--play-shapes split,role` axis (sampled per
  playbook, `play_shapes.cr`) can split a v2 scenario across two plays
  with `meta: flush_handlers` at the boundary (a notifier guarantees the
  flush has a handler to run, and global `kpg_task_<i>` names keep the
  register chain addressable) and/or prepend a play whose `roles:` entry
  names `Fixtures::ROLE_PATH` with a role param and a play var (role param
  beats the default, play var loses to `vars/main.yml`; role-relative
  includes run too). The sidecar records
  `play_shapes` and `plays`.
  The playbook YAML is rendered by `PlaybookBuilder` itself instead of
  Crystal's `YAML::Any#to_yaml`, which puts a sequence item at the same
  column as its key (`tasks:` followed by `- name:`), something ansible-lint
  reports as `yaml[indentation]`. Scalars still come from libyaml (same
  quoting and escaping; multi-line folding only gets re-indented), and every
  play/task/handler name starts with an uppercase letter for `name[casing]`
  (`HANDLER_NAME` lives in `generator.cr` so a `notify:` target and the
  handler it names can never drift apart). Linting a generated playbook
  should therefore only report what the fuzzing itself injects
  (`args[module]` for chaos mutations) plus the safety-profile heuristics
  (`risky-file-permissions`, `risky-octal`).
  Verified live: a generated chaos playbook fails against real
  `ansible-playbook --check` with exactly the mutation the generator
  recorded (a `mutually exclusive` error matching a real
  `ViolateConstraint` mutation).
  The plugin axes add their own probe tasks and a sibling
  `<playbook>-plugins/` layout (see `plugin_shapes.cr`); the sidecar's
  `plugins` object records the lookup/expression shape, whether the custom
  strategy was drawn, the discovery path and the environment it needs, and
  `PlaybookBuilder.plugin_loader_dirs` is what every backend copies into
  the playbook's working directory (local runs export the same directories
  as `ANSIBLE_*_PLUGINS` instead, since they have no copy step).
  A generated library probe's module goes into the batch's shared
  `library/` directory (`library_dir`), recorded in the sidecar's
  `library` object (`module`/`shape`/`target`/`source`/
  `deliberate_failure`); rebuilding clears only this tool's `kpg_*.py`
  files, and a hand-written module beside the batch is left alone.
- `src/krikri_playbook_generator/host_state.cr` — `HostState`. **Implemented**:
  the state half of the oracle. `SNAPSHOT_SCRIPT` (GNU find/`sha256sum`,
  LC_ALL=C sorts, no timestamps) lists `/etc`, `/tmp/kpg-work`,
  `/var/spool/cron` and both identity homes (`/root`, `/home/kpg`) with
  type/uid/gid/mode/size plus a sha256
  for files under 1 MiB, the boot id, dpkg/rpm package versions, enabled
  systemd units and listening sockets from `/proc/net/*`; containers and
  VMs both run it as root, so no extra tooling is needed. `Snapshot.parse`
  tolerates a truncated capture; `canonical` is the deterministic stored
  form and `changes` turns a before/after pair into one sorted line per
  added/removed/changed file, hash, package, unit or port (plus
  `boot rebooted`). Only changes are compared: the real and krikri images
  start from different baselines (`/root/.ansible`, pip caches), so
  comparing absolute state would flag the images themselves.
  `EXCLUDED_PATHS` (`/etc/hostname`, `/etc/hosts`, `/etc/resolv.conf`,
  `/etc/machine-id`) are per-host files each container/VM regenerates for
  itself; excluding them is the documented blind spot, same discipline as
  `ByteDiff::MASKS` (a module that edits one is invisible to this oracle).
  Each home's `.ansible`, `.cache`, `.ssh/known_hosts`, `kpg-venv` and
  `.sudo_as_admin_successful` are excluded for the same reason: the SSH
  transport profile makes each engine write its own controller-side plugin
  cache and host-key entry, real ansible's ssh path does not create the
  same files, and the pip happy path's venv is a non-deterministic work
  artifact. Krikri's SSH ControlMaster socket
  directory (`/tmp/.krikri-playbook-ssh`) is also skipped by the temps
  scan (`TRANSPORT_TEMP_PATHS`), so transport bookkeeping never becomes a
  check-mode mutation or a leftover-temp finding.
  `check_mode_changes` applies the `--check` contract on top of the same
  snapshots: each ENGINE's own delta must be empty, so two engines that
  agree on a mutation are still both reported, and the only tolerated
  residue is `CHECK_MODE_IGNORED_PATHS` (`~/.ansible`, already pruned).
  `check_mode_signature` keys those findings by the engine that broke the
  promise. A `temps` section scans the same roots plus `/tmp` for the
  engines' staging prefixes (`TEMP_PATTERNS`) and is pruned out of the
  files/hashes scans, so `leftover_temps` reports a temp or partial write
  a failed task never cleaned up exactly once, as one `temp` change.
  Neither engine keeps a staging file on any path it controls, so
  `CHECK_MODE_IGNORED_PATHS`/`~/.ansible` stays the only tolerated
  residue.
- `src/krikri_playbook_generator/runner.cr` — `Runner`. **Implemented
  (v0.0.8, rewritten for byte parity)**: the comparison is now
  byte-for-byte — raw stdout, stderr and rc from both engines under the
  identical invocation, judged identical only when rc, timeout state and
  masked stdout/stderr all match (`PlaybookResult#masked_identical?`).
  Masks (`ByteDiff::MASKS` in `masks.cr`) are applied identically to both
  sides; the list is deliberately minimal: the discovered-Python
  interpreter WARNING line (krikri has no Python), ansible-tmp temp dir
  names, wall-clock timestamps (ISO-8601 / log format / lineinfile backup
  suffixes), and long digit runs (epoch-millis-class nonces). Nothing
  else is masked. results.jsonl stores per engine `rc`/`timed_out`/
  `recap`/raw `stdout`/`stderr`, plus `masked_identical`, `raw_identical`,
  `signature` (stable root-cause hash from the masked diff), the masked
  and unmasked diffs, and module/chaos/mutations metadata read from the
  sidecar — Triage no longer needs the sidecars. `recap_divergent?` (the
  old counter-only comparison) is kept as an extra field. `Recap` now
  also parses `ignored=N` (needed to detect happy-path failures hidden by
  `ignore_errors`). Podman and microVM runs also compare HOST STATE via
  `HostState` (`host_state.cr`): each engine's host is snapshotted before
  and after its run (file tree under `/etc`, `/tmp/kpg-work`,
  `/var/spool/cron`, `/root` and `/home/kpg` with type/uid/gid/mode/size and a
  sha256 for files under 1 MiB, boot id, package list, enabled units,
  listening ports), and the two before/after DELTAS are diffed — only
  deltas, because the real and krikri images' absolute state differs by
  construction. Each side is masked through `ByteDiff::MASKS` before it is
  diffed, so guest churn outside any engine's control (a service's transient
  wildcard UDP socket) stays out of the oracle, and a check-mode delta is
  masked the same way before its promise is judged. The one file whose raw
  bytes can never match, dnf's `versionlock.list` (it embeds `# Added lock on
  <date>`), is hashed with those comment lines stripped instead of masked, so
  a real content difference still shows. A delta mismatch is `state_divergent` with its own
  `state_signature` (`state:`-prefixed) and `state_diff`; per engine
  results.jsonl keeps `state_after`, `state_digest` and `state_changes`.
  A check-mode row also records `check_mode_mutated` and
  `check_mode_diff` (each engine's unexpected check-mode delta, engine
  labelled) and counts as divergent on its own: `--check` must not change
  the host even when both engines change it the same way. Every row also
  records `leftover_temps` when an engine left a staging file behind:
  the file plus `(task: <name>)` from `Runner.last_failed_task` (the last
  `TASK [...]` that printed a `fatal:` line, since `ignore_errors: true`
  keeps the batch going). A matched delta with a survivor on either side
  still becomes a state finding, using the leftover text as its diff.
  Local and Atlantic runs capture no state (locally the two engines share
  one live host, so a delta cannot be attributed to one engine).
  Every playbook is compared once per MODE (`RunMode::Check` and
  `RunMode::Real`): both by default on an isolated backend, check-only
  locally unless `--allow-mutation`, always real on Atlantic. On podman it
  is also compared once per requested reference ansible-core version
  (`--reference-core-version`, opt-in; default is the pinned
  `DEFAULT_ANSIBLE_CORE_VERSION` in `reference_version.cr`): each version
  gets its own cached template pair and its own row, krikri stays at its
  target version, rows record `core_version` in results.jsonl, the
  progress label names a non-default core, and `versions.txt` carries
  `reference cores:`. Triage merges rows with the same signature across
  versions into one finding carrying `core_versions` (so a finding that
  only reproduces on the production version is visible as such) and pins
  `--reference-core-version` in its repro command. The matrix is podman
  only for now; local, microVM and Atlantic keep their single baked
  version and the option is refused there. It is also
  compared once per identity, umask and host count (`--user-profile`,
  `--umask`, `--hosts`): each row gets its own fresh host/pair and records
  `user`, `umask` and `hosts` in results.jsonl, and the context is part of
  the progress/summary labels - with every axis left at its default (root,
  umask 022, one host, no limit, local connection, debian image, the
  default reference core) omitted, so a plain row logs `(check, run 1)`;
  local rows are always the invoking account
  and Atlantic rows are always root. The transport axis (`--connection
  local|ssh|both|ssh-cli|ssh-hostport|ssh-env-key|ssh-env-user`) runs the
  same playbook over the local connection and/or an sshd inside the row's
  own isolated host: the plain `ssh` variant puts connection/user/port/key
  in the inventory, `ssh-cli` passes `-u`/`--private-key`, `ssh-hostport`
  uses a `host:port` inventory entry, and the two env variants use
  `ANSIBLE_PRIVATE_KEY_FILE` / `ANSIBLE_REMOTE_USER`. `both` is local plus
  every SSH variant. Each row records `connection` in results.jsonl and
  Triage groups/repro-pins it. Second-run rows on the same pair cover the
  warm plugin-cache transport; every first run in a fresh pair is the cold
  one. The `become` play keyword is the escalate-with-no-play-level-user
  form of the same axis. The `--limit` axis (`off`/`none`/
  `one`/`group`/`unreachable`/`negative`, default off) runs each row with
  its ansible pattern on both engines; for any row of that axis the
  inventory's play group also contains `kpg_unreachable` (loopback with a
  closed port, so contact is refused instantly), which is how an
  out-of-limit host being contacted becomes observable, including during
  implicit fact gathering (`--gather-facts`). Rows record `limit` in
  results.jsonl and Triage groups and repro-pins it. The host-count axis
  (`HostInventory`, 1/2/3) writes an inventory whose `kpg_targets` group
  holds that many LOCAL aliases (`target`, `target2`, `target3`); the
  remaining aliases stay in the inventory as delegate-only hosts, so a
  delegated task resolves even on a one-host row. It is written into the
  fresh pair — podman and
  microVM rebuild it per row, Atlantic once per VM (so it takes a single
  count), and local passes a temp inventory file (a one-host row keeps the
  historical implicit `localhost,` invocation). All aliases are the same
  machine, so the axis compares per-host task execution, recap host lists
  and `included:` grouping, not a second host's state. Each
  (playbook, mode) gets its own fresh host/pair, so real-mode state can
  never leak into the check row; each row records its `mode` in
  results.jsonl, and Triage groups by module + mode + run + signature so a
  check-mode-only divergence is reported once, not twice. When the first
  run of a (playbook, mode) succeeded on BOTH engines
  (`HostState.succeeded?`), the backends run it a SECOND time on the same
  host/pair: the idempotency pass, whose comparison is its own row with
  `run: 2` so first-run findings stay attributable. `--no-second-run`
  disables it; local does the same on its shared host, while Atlantic
  skips it (playbooks share one VM per profile). `Runner.in_parallel` is
  generic over the block's result so the mode matrix can return several
  rows per playbook.
  Backends: local (`--check` by default unless
  `--allow-mutation`; engines wrapped in `timeout`; fixtures seeded
  best-effort on the host), podman (`--run-on-podman`, fresh container
  pair per playbook via committed template images; REAL by default,
  `--check` appends `--check` and every batch passes `--diff` unless
  `--no-diff`, identically on both engines) and Atlantic.net
  (`--run-on-atlantic`, one disposable VM per module profile, always
  real - it refuses `--check` - and `--diff` like the other backends).
  Every backend strips the same engine environment
  (`KrikriPlaybookGenerator::ENGINE_ENV_STRIP`: no ANSIBLE_GATHERING, no
  fact-cache plugin/connection, ANSIBLE_NOCOLOR=1) — local runs included,
  because an inherited `ANSIBLE_GATHERING=smart` plus a populated cache
  silently skips implicit gathering on the real engine and would turn a
  machine-local cache into a finding.
  A plugin row's env discovery (`ANSIBLE_*_PLUGINS` / `ANSIBLE_CONFIG`)
  comes from the sidecar's `plugins.env` and is merged with the play env
  below, so results.jsonl and the repro command carry it too.
  A playbook's env-var play keyword (ANSIBLE_STRATEGY/ANSIBLE_FORKS) is
  read from its sidecar `play.env` and exported identically for both
  engines by every backend (podman/microVM/Atlantic command construction,
  local's inner bash); results.jsonl and the repro command carry it too,
  since the playbook file cannot.
  `MetaInfo` carries `module_names` (every task's module for a v2
  multi-task playbook, falling back to just the primary one for v1
  sidecars) and `env` (the sidecar's play-level env mapping): podman picks
  the Rpm profile when ANY task needs the Rocky image (the rpm family,
  firewalld, SELinux), the
  Atlantic grouping requires a profile for EVERY task's module, the local
  supported-community check covers every task, and the podman
  dependency-union list includes every task's fqcn. results.jsonl gains a
  `modules` array for multi-task playbooks (`module` stays the primary).
  A sidecar-less playbook (a kpg issue's hand-saved `repro.yml`) gets its
  module list and profiles from its own tasks (`Runner.repro_meta`), so a
  firewalld/SELinux repro runs on the Rocky golden where the reference
  module's Python binding is installed, never on the Ubuntu one.
  `--keep-going` turns
  per-playbook failures into errored results instead of aborting the
  batch; errored results are never counted as divergent.
  `--atlantic-hosts` caps how many Atlantic VMs run concurrently.
  `--podman-parallel N` runs that many playbooks at once on the podman
  path (`Runner.in_parallel`): Cmd.run yields while podman works, so the
  fresh container pairs overlap without threads; each playbook is still
  one isolated pair, results come back in batch order, and a failure
  without `--keep-going` stops the workers from picking up more playbooks
  and is re-raised after they have all stopped, so teardown still runs.
  On this workspace 2 nearly halves the wall time of a 4-playbook debug
  batch (51s serial vs 30s, both with the template cache hit).
- `src/krikri_playbook_generator/corpus.cr` — `Corpus`. **Implemented**:
  the `--replay-corpus DIR` mode's discovery and comparison half. A case
  directory holds `playbook.yml` (or a ROLE layout:
  `tasks/main.yml`, `defaults/main.yml`, ...), `expected.out` (the exact
  normalized transcript real ansible-core 2.21.6 printed when the case was
  recorded), `NOTES.md`, and optionally `flags.txt` (extra CLI flags, one
  per line: `--check`, or `-e` followed by `name=value`) and
  `inventory.ini` (the case's own inventory, usually a `[local]` host
  pinning `ansible_python_interpreter`); `live/cases.txt` lists the cases
  that need a real package/service/crontab/pip mutation. `discover` walks
  one level (or accepts a corpus dir that is itself a case, so a single
  repro can be replayed on its own), ignores directories that are not
  case-shaped and never treats `live/` as a case, and marks a case with a
  playbook but no recording (or a recording but no playbook/role layout) as
  unusable with a `problem` rather than dropping it. `live_cases` parses
  `cases.txt` (`#` comments, blank lines, an optional note after the name);
  `flags`/`inventory` read the case's two optional input conventions.
  `build_playbook` STAGES a copy of the case's input (everything but
  `RECORDED`: `expected.out`/`NOTES.md`) into the scratch dir - a replay
  never writes into the corpus - and returns the staged
  `<stage>/playbook.yml` for a flat case (sibling `files/`, `templates/`,
  `roles/` travel with it), or synthesizes an entry play for a role layout
  (`hosts: kpg_targets`, `gather_facts: false`, `roles: [<copied case>]`
  under the staging dir), so both engines run one absolute path.
  `INVENTORY` is the FALLBACK inventory for a case with no `inventory.ini`
  (`localhost` plus the `kpg_targets` alias), and `case_entries` is every
  top-level entry of the staged case, which the podman backend copies beside
  the playbook so the tree travels whole (roles, files/templates, and a plain
  file a repro reads). The
  comparison itself is pure: `normalize` rewrites the directory the engines
  ran in to `WORK` (`<WORK>`, only as a whole path, so a lookalike sibling
  keeps its spelling), applies the same explicit MASKS plus
  CRLF/trailing-newline folding, `matches_expected?` accepts a recording
  taken as stdout only or with `2>&1` and normalizes the engine side
  against that directory, and `classify` collapses the three comparisons
  (krikri-vs-ansible, krikri-vs-recording, ansible-vs-recording) into
  `pass`/`regressed`/`drifted`/`failed-to-run` — engines disagree means
  `regressed` (a case exists because they disagreed once, so they must
  agree now), they agree but the recording no longer matches means
  `drifted` (re-record it, krikri is not at fault), all three agree means
  `pass`; an engine that could not start (rc -1), a hang, the shell's
  command-not-found (rc 127) or a missing recording is `failed-to-run`.
  The engine diff keeps Runner's `stdout:`/`stderr:` shape (and adds `rc:`
  lines only when the exit codes disagree) so a corpus finding's signature
  is computed and read exactly like a fuzz finding's.
- `src/krikri_playbook_generator/corpus_runner.cr` — `CorpusRunner`.
  **Implemented**: executes the corpus and writes the same
  `results.jsonl`/`versions.txt` a `run` batch writes, so `report`/`Triage`
  reads it unchanged. `module` is the CASE NAME (triage groups per case),
  `mode` is `replay`, and each row adds `corpus_case`/`corpus_dir`/
  `corpus_expected`/`corpus_status`/`corpus_reason`/`corpus_notes` plus
  `diff.expected` (krikri vs the recording) and `diff.drift` (ansible vs
  the recording) beside `diff.masked`/`diff.raw`. Both engines get the
  RECORDED invocation: the case's own `inventory.ini` (or `Corpus::INVENTORY`
  when it has none), its `flags.txt` (`--check` becomes the podman
  backend's check switch so it is not passed twice; other flags travel
  as-is), no `--diff`, `HOME` inside the staged case, `ENGINE_ENV_STRIP`,
  stdin closed, per-engine `timeout`, raw capture. The batch-level
  `--check`/`--modes` remain refused (Options) because it is the case, not
  the gate, that selects them; `--control` runs real ansible on both sides,
  the noise check for the harness itself. `--run-on-podman` replays each
  case in a FRESH container pair (`PodmanBackend#run_playbook` with
  `extra_paths: Corpus.case_entries`, the case's inventory and its flags, so
  the whole case tree, its `localhost`/`kpg_targets` host and its `-e` vars
  resolve exactly as locally); without it the two engines share this
  machine, so each gets its OWN pristine copy of the case (and its own HOME):
  a shared tree would let the engine that ran first leave files the second
  one sees, and a `get_url`/`copy` case would report `ok` where the
  recording says `changed`. The verdict is classified against `<WORK>` =
  the staged copy's path locally, or `/work` inside the podman container
  (each local engine's transcript is substituted against its own copy).
  Live-listed cases are
  skipped with a `needs live host` row even when their directory exists
  (the corpus list is authoritative), and a case that never ran lands in
  the report's errors section (`error` set) instead of looking like a
  divergence. `versions.txt` gains `corpus:`/`corpus cases:`/`corpus live
  cases:` (and always records `diff: false`).
  A `run --replay-corpus` exits 2 on a regression (a krikri bug), 1 on
  drift or a case that could not run, 0 when everything passed or was
  skipped.
- `src/krikri_playbook_generator/versions.cr` — `Versions`. **Implemented**:
  writes `<results_dir>/versions.txt` (called from `Runner#run`, right
  after results.jsonl) — a best-effort provenance record parsed by
  krikri-role-triager, which splits each line on the first `": "`. One
  `key: value` line each: tool version, run start (RFC3339 UTC), krikri
  binary path/mtime/`--version`/git commit (+ ` (dirty)`)/commit subject,
  ansible-playbook version, `control`, `modes:` (the mode matrix, e.g.
  `check,real`), `idempotency:` (whether the second-run pass was on),
  `diff:` (whether both engines got `--diff`) and `batch duration:`. `check: true` appears only when the batch ran check
  mode and nothing else, keeping the old contract for
  krikri-role-triager (how it tells a `--check` repro run from a real
  one) while a mixed-mode batch is no longer mislabeled. Plus, only when
  the krikri
  binary's mtime is older than the committer date of the checkout's last
  commit touching `src lib plugins scripts shard.yml shard.lock
  build.sh`, the exact line `warning: krikri binary is older than its
  checkout's last build-input commit`. Every probe is best-effort (30s
  timeout, `"unavailable"` on failure, never fails the run); the command
  runner is injectable as a `Proc` so the spec can fake it.
- `src/krikri_playbook_generator/microvm_backend.cr` — `MicrovmBackend`.
  **Implemented**: the local KVM backend for modules a plain container
  cannot host (db, docker/podman, libvirt/nsupdate,
  firewalld/SELinux). It bakes ONE golden per OS — Ubuntu 24.04 minimal
  and Rocky 10 cloud images — keyed by the dependency table's package
  union plus the profile prep (`fingerprint`), installs the pinned
  ansible-core and the collections the real engine needs (`collection_pins:`
  in `module_dependencies.yml` decides their versions, and the bake asserts
  the resolved copy matches, the same way the ansible-core version is
  asserted), then boots two
  throwaway qcow2 overlays per playbook (one VM per engine, so no state
  can leak between the engine runs) on `127.90.<slot>.1/.2` with sshd
  published on 2422 and stages the krikri binary over scp. A slot is
  reserved across processes with an `flock(2)` on
  `<microvm dir>/slots/<slot>.lock`, held for as long as the pair is up
  (`MicrovmBackend#acquire_slot`): the number used to be a per-process
  counter starting at 0, so two kpg processes (a fix-issues verification
  and the loop's own batch) both booted their first pair on 127.90.1.1 and
  the second qemu died on its hostfwd rule. A bake takes the same dir's
  `bake.lock` for the same reason - its boot and verify use one fixed
  address - and re-checks the golden's `.ok` marker once it holds it.
  The golden's prep also bakes the `kpg` account (`Fixtures::IDENTITY_SCRIPT`,
  part of the fingerprinted prep), and each playbook row's fixture ownership
  is fixed before the first snapshot; `--user-profile nonroot` starts the
  engine through `runuser -u kpg -- env HOME=/home/kpg bash -c ...`, and
  every engine command carries the row's umask and
  `-e kpg_owner=... -e kpg_group=...`. `--run-on-mixed`
  routes a batch here per playbook (`MicrovmBackend.microvm_only?`) and
  keeps everything else on podman; `--run-on-microvm` forces it for the
  whole batch. A golden without its `.ok` marker is discarded and re-baked
  (a bake that died leaves the file behind). Missing optional packages
  warn instead of failing the bake, so one bad entry cannot cost the whole
  profile; a bake whose installs leave the root at 95% or more raises a
  disk-full error instead of letting the missing pip3 surface as a cryptic
  ansible-core install failure. The Ubuntu golden's disk is grown by
  `GOLDEN_EXTRA_GB` (8G) before its first boot because Ubuntu's minimal
  image root (2.4G) cannot hold the profile (every package from gcc on
  failed with no room left); cloud-init's growpart resizes root, and the
  per-playbook overlays inherit the grown size. Rocky's 10G cloud image
  root needs no growth, and only an OS that grows keys its fingerprint on
  the size, so it keeps an already-baked golden. The golden is never
  shared with the role tester's backend (different image set, and its bake
  lock is per process).
- `src/krikri_playbook_generator/podman_backend.cr` — `PodmanBackend`.
  **Implemented (v0.0.8, rewritten for isolation)**: provisions ONE
  template pair from `docker.io/library/debian:trixie-slim`
  (`kpg-tpl-real-<ts>-<pid>`, `kpg-tpl-krikri-<ts>-<pid>`), installs
  `ansible-core` + a runtime-lib set in one, `podman cp`'s the
  `krikri-playbook` binary and its `plugins/` dir into the other, seeds
  the identical `Fixtures` tree into both, asserts the container's
  ansible-core version equals the requested one (`EXPECTED_ANSIBLE_VERSION`
  by default, 2.21.6) and that
  every pinned collection resolves to its `collection_pins:` version (the
  first copy in search order, since `~/.ansible/collections` outranks
  Debian's distro tree — fails loudly otherwise, as an argument spec ships
  with the collection version), then `podman commit`s the templates into a
  two-level content-addressed cache: `kpg-base-{real,krikri}-{debian,rpm}:<base
  fingerprint>` holds the package layer (a SHA-256 over the package sets,
  ansible-core pin, inventory and fixture seed script, deliberately not the
  krikri binary), and `kpg-img-{real,krikri}-{debian,rpm}:<fingerprint>`
  adds the binary + plugins digests. Both fingerprints include the
  reference core version, so `--reference-core-version` matrices get (and
  reuse) one cached pair per version and can never run a row against the
  wrong image. A full cache hit skips provisioning
  entirely; when only the base pair exists (every loop cycle rebuilds
  `krikri-playbook`) the pair starts from it and just the binary layer is
  committed, so a 27 MB binary change no longer costs a 3-6 minute apt
  install plus a ~600 MB commit. `--refresh-podman-templates` rebuilds from
  the base image and prunes the stale tags. Every `run_playbook` call starts a
  FRESH pair from the committed images for the playbook's OWN profile
  (`kpg-real-<n>…`, `kpg-krikri-<n>…`; the per-profile image pairs are kept
  in a map, so a mixed Debian/rpm batch never runs apt modules on Rocky),
  copies the playbook into both, and execs each
  engine with the identical invocation (`bash -c "cd /work && env -u
  ANSIBLE_GATHERING -u ANSIBLE_CACHE_PLUGIN -u
  ANSIBLE_CACHE_PLUGIN_CONNECTION ANSIBLE_NOCOLOR=1 timeout <N>
  <engine> -i inventory.ini /work/<basename> </dev/null>"` - a check-mode
  run inserts `--check` and every run `--diff` (unless `--no-diff`), right
  after the engine command on both sides, so diff output is compared
  byte-for-byte like the rest of stdout); the pair is
  `podman rm -f`'d in `ensure` immediately after. The invocation also
  carries the row's umask and `-e kpg_owner=... -e kpg_group=...`; under
  `--user-profile nonroot` it runs via `podman exec --user kpg:kpg -e
  HOME=/home/kpg`, and the writable fixture root is re-owned for that row
  before the first snapshot (so the chown never shows as a mutation). The
  template bakes the `kpg` account in, and its script is part of the base
  fingerprint, so an old cache without the account is not reused.
  `teardown` removes
  remaining containers but KEEPS the committed images (they are the
  cache the next run starts from); `PodmanBackend.leak_check`
  lists any leftover `kpg-*` containers via `podman ps -a` so Runner can
  report leaks at the end of a batch. Raises `PodmanProvisionError` up
  front if `--run-on-podman` is passed but `podman` isn't on PATH. Every
  podman/ansible/krikri invocation goes through `Cmd.run` with a timeout.
  Does **not** replicate podman-diff's dozens of per-module apt/collection
  installs (see the class's own doc comment) — modules needing something
  outside the fixed set fail identically on both engines in the common
  case, or can manufacture a false divergence if only one engine needs
  it; documented limitation, not silently papered over.
- `src/krikri_playbook_generator/triage.cr` — `Triage`. **Implemented
  (v0.0.8, rewritten)**: reads `results.jsonl` only (module/chaos/
  mutations are now embedded in each line by `Runner`, so sidecars aren't
  needed) and produces three sections. `report` groups divergent
  playbooks by `{module, mode, run, hosts, limit, signature}` — the stable root-cause hash
  `ByteDiff#signature` computes from the masked diff, keyed on the
  ansible side's first `-` line (krikri's first `+` line only when there
  is no `-` line at all, prefixed `ansible:`/`krikri:` so the two kinds
  never collide; blank `-`/`+` lines never count as "first", and a bare
  task-status `-` line — just a status word and a host — additionally
  keys on krikri's first non-blank `+` line so different krikri failures
  under an ansible success don't merge) — and each finding
  carries its count, one example playbook path and a copy-paste repro
  command (`Triage.repro_command`, backed by `run` accepting a single
  playbook file). `quality` is the generator-quality metric: per module,
  how many happy-path playbooks failed on real ansible (`ansible_failed`)
  plus the first error line — happy-path failures on the reference engine
  are wasted coverage. `happy_coverage` is the batch-level version
  (attempted/failed/succeeded/success rate), excluding chaos, errored,
  second-run rows (`run > 1`: repeatability, not runnability),
  `expect_failure` and `not_applicable` modules; `not_applicable_modules`
  reports the exclusions so they stay visible. Rows whose results line
  carries a `library` target (a custom-`library/` probe) are excluded the
  same way: the probe measures the extension API, not a module happy path,
  so a krikri failure must not lower the coverage gate - its divergence is
  still reported normally, grouped by the probe's module name. `rates`
  gives per-module
  byte-identical counts (`masked_identical`, so a state-only divergence
  does not lower the byte rate).
  `report` only groups playbooks whose OUTPUT diverged
  (`output_divergent?`, i.e. not `masked_identical`), keyed on module +
  mode + run + identity + umask + signature (so a nonroot-only finding is
  separate); `state_report`
  groups state-only ones by their `state:`-prefixed `HostState` signature,
  so a playbook that differs on both is counted once (as an output
  finding) and one root cause never appears twice. State-only findings
  list their `state_diff` lines. The CLI prints them as their own
  `== State divergences ... ==` section and they still exit 2.
  `check_mode_report` groups rows whose `--check` run changed its host,
  by their `check-mode:`-prefixed signature (engine included, paths
  generalized); a row that also diverges on output or is already a
  state-only finding is counted there once, never twice, and the CLI
  prints a `== Check-mode mutations ... ==` section that still exits 2.
  Malformed lines and legacy lines missing `module` are skipped, a
  missing `results.jsonl` raises. `ResultLine` also keeps each line's
  masked diff (from results.jsonl's `diff.masked`) and error text, plus
  the state fields (`state_divergent`, recomputed `state_signature`,
  `state_diff`) and the check-mode fields (`check_mode_mutated`,
  `check_mode_diff`, recomputed `check_mode_signature`); a legacy line
  without `masked_identical` is treated as output-divergent.
  `report_json` renders the whole report as ONE JSON object (`report
  --json`): results_dir, total/errored/divergent/state_divergent/
  check_mode_divergent counts, findings, `state_findings` and
  `check_mode_findings` in the
  same grouping/order as `report` (each with playbooks and an example
  carrying mode/run/chaos/mutations/masked_diff/state_diff/
  leftover_temps/check_mode_diff/ansible_error and a `kind` of `output`,
  `state` or `check-mode`), a `batch` object (modes,
  duration, second-run flag read back from versions.txt), errors,
  not_applicable, happy_coverage, rates. The human report starts with the
  same `== Batch ==` line, and `Triage.repro_command` pins the finding's
  `--modes`, the identity/umask (`--user-profile nonroot`, `--umask N`)
  and the host count (`--hosts N` when above 1), plus `--no-second-run`
  for a run-1 row and `--no-diff` when the batch never compared diff
  output, and prefixes a row's env-var play keyword
  (`ANSIBLE_STRATEGY=... `) so an env variant reruns the same playbook;
  that way a repro reruns exactly
  that comparison.
- `src/krikri_playbook_generator/options.cr` — CLI parsing for the four
  subcommands (`generate`, `run`, `report`, `modules`), plus `--check`
  (run only the check-mode half; conflicts with `--run-on-atlantic` and
  `--allow-mutation`), `--modes check|real|both` (the mode matrix;
  default both on isolated backends, check locally unless
  `--allow-mutation`; `Options.effective_modes` refuses real mode
  locally without `--allow-mutation` and check mode on Atlantic),
  `--user-profile root|nonroot|both` and `--umask LIST` (the identity and
  umask matrix, default root/022; `--user-profile` needs an isolated
  backend, Atlantic takes one umask), `--no-second-run` (skip the
  idempotency pass, on by default),
  `--diff`/`--no-diff` (both engines get `--diff` by default, on every
  backend, because diff output is user-visible behavior; nothing about it
  is masked),
  `--keep-going`,
  `--engine-timeout` (per-engine timeout in seconds; a hung engine is
  recorded with rc 124), `--json` (valid only with `report` or `modules`;
  error
  otherwise), `--min-happy-success PCT` (the happy-path success gate;
  valid with `report`, or a `generate` that runs a backend),
  `--podman-parallel N` (playbooks run N at a time on podman, each in its
  own container pair; default 1 = the serial batch; needs
  `--run-on-podman`) and
  `--tasks-per-playbook N` (v2 multi-task playbooks; default 1 = the v1
  single-task shape; needs at least 2 scanned modules, otherwise
  `generate` falls back to single-task with a logged warning) and a seed
  that is RANDOM by default — the default was fixed at 42, which meant
  every seedless batch replayed identical playbooks forever; the
  playbook files are the repro artifact anyway, so each one now carries
  `# krikri-playbook-generator seed=<N>` as its first line and the log
  echoes the effective seed, with `--seed N` still forcing a known one. Both
  `run <dir>` and `report <dir>` accept that
  directory as a positional argument (falling back to `--out`/
  `--results-dir` otherwise), and `run <file.yml>` accepts a single
  playbook path (the repro form Triage prints), matching the CLI sketch
  in `KRIKRI_PLAYBOOK_GENERATOR.md`. `--chaos-kinds` accepts
  `typo`, `hallucinate`, `wrong-type`, `bad-choice`, `violate-constraint`
  and `jinja`. `--hosts LIST` (1/2/3, default 1) is the host-count
  matrix; `--play-keywords LIST` selects the play-level keyword axis
  (`none` disables it); `--delegation off|literal|templated|both` is the
  delegate_to axis; `--blocks LIST` wraps single-task playbooks in a
  block shape; `--handlers LIST` picks the handler shape; `--retries LIST`
  picks the retry shape; `--includes LIST` picks the include/import form;
  `--play-shapes LIST` (`split`, `role`) changes the play layout;
  `--lookups LIST` picks the lookup-plugin shape and `--expressions LIST`
  the filter/expression shape, `--plugin-discovery LIST` where those
  plugin files are found and `--strategy-plugins` adds the custom strategy
  to the strategy pool (all generate-only). `--module-utils all|LIST` and
  `--library-modules all|LIST` are the custom-`library/` axes (also
  generate-only, single-task shape): they append one probe playbook per
  `ansible.module_utils` import path / custom-module shape to the batch.
  `--reference-core-version VERSION` (repeatable or comma-separated, podman
  only) widens the comparison to more reference ansible-core versions; the
  default is the pinned target version. `--replay-corpus DIR` (run only)
  switches that command from a fuzz batch to a corpus replay: it conflicts
  with a positional target, refuses `--check`/`--modes` (a case's own
  `flags.txt` is what selects check mode) and `--allow-mutation`
  (the recording is the invocation) and
  `--hosts`/`--umask`/`--limit` (one local host, the invoking account,
  umask 022), accepts `--run-on-podman` (fresh pair per case) and
  `--control`, and refuses the disposable-VM backends with
  `Corpus::BACKEND_HOOK`.
- `src/krikri_playbook_generator/table.cr` — `Table.render`, the Tablo table
  behind the report's batch, finding and rate tables. Cells are single-line
  by contract (paths, repro commands and diff excerpts print in the numbered
  footer under the table instead). Column widths come from the unstyled
  cells, so the green `Color` styling (`color.cr`) applies only for a
  terminal or a `KRIKRI_FORCE_COLOR=1` loop pipe, and a captured report
  stays plain text.
- `src/krikri_playbook_generator.cr` — entrypoint, dispatches on
  `Options.parse(ARGV).command`. `Command::Report` prints the full
  report: the batch line as a one-row table, divergences grouped by module +
  mode + run + identity + umask + diff signature as one table row each
  (with count, mutations, example playbook and repro command pinning
  `--user-profile`/`--umask` in the numbered footer), the state-only
  divergences (state signature, example and the changed state lines),
  the check-mode mutations (engine-labelled signature, example, repro and
  the mutated paths),
  the generator-quality
  section (batch happy-path success rate, per-module failures on real
  ansible with first error line, expected-failure and not-applicable
  exclusions), and per-module byte-identical rates as a table.
  `Command::Generate` fuses the
  whole pipeline into one call when `--run-on-podman` is passed: after
  building the playbooks (still written to `--out` for later review
  either way), it immediately runs them via `Runner` with
  `run_on_podman: true`, prints one `[DIVERGENT]`/`[ERROR] <path>`
  line per failing playbook (an identical one already shows `(ok)` in
  the runner's completion line, so it is not repeated), then the full
  report. Exit code is
  2 iff divergences exist (for `generate --run-on-podman`, `run`,
  and `report`); a `--min-happy-success` gate violation exits 1, as do
  tool errors. Plain `run` still supports
  `--run-on-podman` on its own, for re-running an already-generated
  `--out` directory; `--run-on-microvm` does the same with the local KVM
  backend, and `--run-on-mixed` splits the batch (podman unless a module
  needs a service/kernel). `Command::Modules` prints the default scope —
  ansible.builtin core plus the promoted `supported:` FQCNs, read from
  the same installed `ansible-doc` listing `scan` uses (`SchemaScanner.default_module_names`)
  — as one name per line, or one JSON array with `--json`. With
  `--scope-from-krikri` the listing also includes every module the
  `--krikri-bin` binary reports through its own `--list-modules`, filtered
  to what `ansible-doc` can actually scan; that is the scope krikri-loop
  uses, so the rotation follows the engine's registry instead of a
  hand-kept list. Modules the harness can never exercise (AWS credentials,
  macOS homebrew, krikri's internal `py_module`, and `import_playbook`,
  which is a play-level directive ansible does not accept inside a task
  list) are dropped by `SCOPE_EXCLUDED`; the bare `virt_net` alias is
  mapped to `community.libvirt.virt_net` by `SCOPE_ALIASES` so ansible-doc
  can find it.
  Exit code 0 (a failed `ansible-doc --list` is a tool error, exit 1).

Every stub is now implemented (`Options`, `Preflight`, `SchemaScanner`,
`Generator`, `PlaybookBuilder`, `Runner`, `PodmanBackend`, `Triage`) — the
full generate → run → report pipeline works end to end, locally or via
podman. See "Known gaps" below for what's deliberately left unbuilt.

## Conventions and gotchas

- Follow `krikri-role-tester`'s conventions where they apply here too:
  no comments unless explaining a non-obvious why; external commands go
  through `Cmd.run` (`src/krikri_playbook_generator/cmd.cr`), not a bare
  `Process.run` — and every podman/ansible/krikri invocation gets a
  `timeout` (either `Cmd.run`'s timeout param or an inner GNU `timeout`).
- **Collection pin discipline**: `data/module_dependencies.yml`'s
  `collection_pins:` is the one place a collection version is chosen; both
  the podman and microVM paths normalize requirements to
  `name:==version`, put the string in the image/golden fingerprint, and
  assert the resolved copy after the galaxy install. A collection that is
  not pinned stays floating and unasserted — promote it there only when
  krikri's plugins target that exact spec, never to silence a divergence.
- **Mask list discipline**: `ByteDiff::MASKS` is the single, explicit
  mask list and must stay minimal — only the discovered-Python WARNING
  line and inherently non-deterministic fields (timestamps, temp dir
  names, long epoch-class digit runs, backup file names). Every entry
  needs a justification comment. Never mask anything else; an unexplained
  difference after masking IS a finding.
- **Reference-side harness gaps**: a missing package/library on the
  reference (real ansible) side — unresolved module/action or `Failed to
  import the required Python library (<name>)` — is a harness gap, never
  a divergence: it's recorded as an error and fixed by adding the package
  to `data/module_dependencies.yml` (or promoting the module with its
  dependency entry), never masked.
- **Coverage scope**: 100% bar for `ansible.builtin` core + krikri's
  chosen community modules; zero obligation for the rest. The default
  `--modules` is core only; community modules join only when deliberately
  promoted into `data/module_dependencies.yml: supported` and requested
  with `--supported-community` (promoting one is a data-file commit, not a
  code change — matching role-tester's `SUPPORTED_COMMUNITY_MODULES` and
  the `community-module-scope-cut` convention).
- **Chaos mutations must always carry metadata** (`GeneratedTask#mutations`)
  — never inject a chaos mutation silently, or triage can't distinguish
  "found a real bug" from "found an artifact of our own fuzzing."
- **`Runner`'s local backend defaults to `--check` and must keep doing
  so** — happy-path tasks are real modules that mutate real state
  (install packages, create users, write files); running them for real
  against *this* machine without an isolated/disposable host is not
  something to do by default. Only `--allow-mutation` (explicit,
  documented as dangerous) opts out, and only for the local backend.
  The podman backend is the mirror image: real by default (it is
  disposable), and `--check` opts IN to check mode there — the check
  repro pass runs each playbook once real and once `--check` into
  separate results dirs, the check run marked by `check: true` in its
  versions.txt.
- **Podman is opt-in (`--run-on-podman`), never the default** — even
  though it's disposable and therefore safer than local mutation, it's
  slower to provision than a plain local `--check` run and needs `podman`
  installed; the person running this tool chooses when that tradeoff is
  worth it. Don't make `PodmanBackend.available?` alone flip the default.
- **Per-playbook isolation on the microVM path is a hard requirement too** —
  every playbook gets a fresh overlay per engine derived from the profile
  golden. Never reuse one VM for both engines: the first engine's files
  and services would be visible to the second, which turns an idempotent
  module into a false divergence. The goldens are keyed by the dependency
  fingerprint, so changing a module's packages or the prep rebakes exactly
  once; never bake per batch, or a six-module rotation pays minutes of
  bake per cycle.
- **Per-playbook isolation on the podman path is a hard requirement** —
  every playbook runs in a fresh container pair from the committed
  template images; never go back to reusing one container pair across a
  batch, and never seed fixtures via playbook tasks. The SSH profile's
  target is the same container's own sshd (readiness checked before the
  first snapshot), so a transport row is isolated exactly like a local
  one. The container's
  ansible-core version is asserted (2.19.11) and a mismatch fails
  provisioning loudly.
- Atlantic.net is a real backend (one disposable VM per module profile),
  but only for the modules listed in `AtlanticBackend::PROFILE_FOR_MODULE`;
  any other module is refused rather than guessed onto a VM, so a wide
  `--run-on-atlantic` batch is limited to those profiles unless a new one
  is added. Every `podman run` this backend
  issues (template pair and per-playbook pair alike) carries
  `--label krikri-owner-pid=<Process.pid>` (`OWNER_LABEL` in
  `podman_backend.cr`) so external cleanup tooling can tell a live run's
  containers from abandoned ones.

### Distro profiles

`module_overrides.yml` can mark a module `profiles: [debian, rocky]`
(module-level, parsed by `Overrides#profiles`). `Dependencies
.playbook_profiles` turns that into the sidecar's `profiles` list: a
playbook runs on ONE image, but a distro-polymorphic module is run once
per image (`package` is the current promotion), and an rpm-only module
still pins the whole playbook to Rocky. The podman and microVM paths run
each sidecar profile as its own row (`profile` in results.jsonl, in the
context label, and per-profile rates in the report); local/Atlantic run
once. `apt`/`dnf`/`yum` stay single-profile because the other image
cannot install them, and `service`/`systemd` stay Debian-only until they
get unit names that exist on both (cron vs crond).

## Known gaps

Documented deliberately, not silently:

- Corpus replay (`--replay-corpus`) has no host-state oracle and no
  idempotency pass: it compares the recorded transcript, because a repro's
  recording is a transcript. That also means a corpus case whose output
  contains inherently per-run values (a timestamp, a random id, a
  container hostname) reports as a regression until the corpus normalizes
  it away or the mask list grows an entry for it - the gate can only be as
  stable as the recording. `--diff` is never added (a recording is a plain
  real-mode transcript), so diff output is not part of what is compared.
  The local backend shares one host between the two
  engines, so a case whose transcript includes pre-existing state can
  differ legitimately between them; the podman backend gives each case its
  own fresh pair and is the one a release gate should use. The
  disposable-VM backends (Atlantic, microVM, mixed) are refused:
  `Corpus::BACKEND_HOOK` names the gap (per-case image/VM dispatch, which
  a corpus case has no module profile for).
- The SSH connection profile runs on the podman and microVM backends
  only. The local and Atlantic paths cannot own the target's sshd (local
  shares the invoking host, Atlantic reuses one VM per profile), so
  `--connection` is refused there. Krikri's transport bookkeeping
  (`/root/.cache`, `/root/.ssh/known_hosts`, its SSH ControlMaster socket
  directory) is a documented state-oracle blind spot: a finding that only
  touches those paths is invisible.
- Atlantic.net batches only cover the modules listed in
  `AtlanticBackend::PROFILE_FOR_MODULE` (rpm/db/containers/misc); an
  unlisted module is refused, not run somewhere that cannot satisfy its
  happy path, so widening that coverage means adding a profile. The local
  microVM backend (`--run-on-microvm`/`--run-on-mixed`) now hosts exactly
  those service modules for free, so Atlantic is only needed for
  infrastructure this machine cannot virtualize.
- Atlantic.net installs the pinned `collection_pins:` set on every VM
  (per-profile provisioning cannot know a playbook's module set) and
  asserts the resolved versions like the podman/microVM backends. A
  collection outside that pin list is still unpinned and unasserted, so
  adding one to a batch means adding its pin first.
- The reference-version matrix (`--reference-core-version`) is implemented
  on the podman backend only: it is the backend with cached per-version
  templates. Local (one host interpreter), microVM (one golden per OS) and
  Atlantic (one VM per profile) keep their single baked version, and
  Options refuses the flag there rather than silently collapsing the
  matrix into one row.
- `PodmanBackend` installs a UNION dependency set (base lists plus
  `Dependencies#supported`'s extras) rather than podman-diff's dozens
  of per-module installs gated on a hand-picked case list — a randomly
  fuzzed batch can't gate per case, and two images beat one per
  module. A module needing something outside the union still fails
  identically on both engines in the common case, or can manufacture a
  false divergence if only one side needs it. Promoting a module (its
  dependency entry in `module_dependencies.yml`) is the fix; modules
  the happy path genuinely cannot run (not a missing package) belong
  in `module_overrides.yml` as `not_applicable: true`, never as a
  silent exclusion.
- A lookup shape whose reference-side run fails by design (`--lookups
  none`,`undefined`,`raise`,`unknown`) is a `structural_failure` for the
  same reason: ansible rejects a lookup that returns a non-list or does
  not exist, so that failure is the comparison under test. The default
  `--plugin-discovery` is `relative` (playbook-adjacent) because both
  engines support it; `env` and `config` are opt-in, and a `config` row is
  an expected finding while krikri locates `ansible.cfg` without reading
  its INI values. Third-party strategy plugins are compared too: krikri
  accepts them but runs linear (see krikri's KNOWN_MISSING), so a row
  whose plugin prints its own markers is an expected finding.
- A playbook whose SHAPE deliberately fails (rescued forced failure,
  undefined block condition, failing/ignoring handler, never-satisfied
  retry) is marked `structural_failure` in the sidecar and excluded from
  the happy-path quality metric: that failure is the comparison under
  test, not wasted coverage. Its byte/state findings are still reported.
  A genuine module-task failure inside such a playbook is therefore not
  counted by the gate either - the divergence report is where it shows.
- The state oracle only runs on the podman and microVM backends. Local
  runs share one live host between the two engines, so a before/after
  delta cannot be attributed to one engine (and snapshotting the user's
  `$HOME` is not something a cheap `--check` batch should do); Atlantic
  reuses a per-profile VM across playbooks, so its state is not
  per-playbook attributable either. Widening it means giving those
  backends per-engine isolation first. The same limits apply to the
  check-mode read-only assertion, which is built on those snapshots and
  therefore also only runs on podman and microVM.
- A check-mode mutation is judged per engine against the `--check`
  contract, not against the other engine. A reference-ansible mutation
  (a module that ignores check mode) is therefore reported exactly like
  a krikri one, with the engine named in the finding's signature, rather
  than silently excused as "both did it".
- Leftover detection covers staging files (the engines' temp prefixes),
  not destination files. A destination one engine leaves and the other
  does not is caught by the ordinary state delta; a destination BOTH
  engines create and keep identically is treated as module output, since
  without per-task cleanup metadata the harness cannot tell a partial
  write from intended output. The `(task: ...)` owner is the last task
  that printed a `fatal:` line, so a module that fails several tasks can
  name the wrong one.
- The identity axis only exists on the podman and microVM backends: the
  shared local host runs as the invoking account (recorded as `local`)
  and Atlantic's VMs are only provisioned as root. Both identity homes are
  scanned, so a staging leftover or mode change under `/home/kpg` is a
  state finding like one under `/root`; the per-home control-side paths
  are the documented exclusions. Modules that genuinely need root
  (`user`, package installs) fail on the reference engine under the
  nonroot profile and show up as wasted coverage, not as divergences.
- The `--limit` axis proves out-of-limit contact through one pseudo-host
  with a refused loopback port; it does not model a slow network, DNS or
  authentication failure, and the per-host state oracle cannot attribute
  anything to that host (it never runs). The SSH transport profile is the
  issue that properly widens this.
- The host-count axis uses LOCAL aliases of one container/VM. It compares
  per-host task execution, recap host lists and `included:` grouping, but
  it cannot see transport, per-host state or real concurrency: all aliases
  are the same machine, serialized inside one engine process. The SSH
  transport profile is the issue that makes those real.
- Play-level keyword coverage stops at what the reference engine accepts:
  a custom `strategy_plugins/` plugin is not seeded (that is the strategy
  plugin issue), and the env variants are `ANSIBLE_STRATEGY`/`ANSIBLE_FORKS`
  only, since ansible exposes no env var for serial/throttle/
  any_errors_fatal/run_once/max_fail_percentage/gather_facts/connection.
- Multi-task interaction fuzzing (register/when chains, loops, handlers)
  is BUILT (`--tasks-per-playbook N`), and `--play-shapes split,role`
  adds two-play playbooks (flush boundary, register chain across plays)
  and a play-level `roles:` entry. A single playbook still stays on one
  host profile, and the batch-level metadata (results.jsonl `module`,
  triage grouping, podman/Atlantic profile keys beyond the any-rpm rule)
  stays keyed on the FIRST task's module. `async_status` is only testable
  at all because `Fixtures` seeds a finished job under `$HOME/.ansible_async`.

## Tests

`minitest.cr` (`ysbaddaden/minitest.cr`, ~> 1.6), run through `crystal spec`
— matches the workspace-wide migration off `crystal spec`'s built-in
`.should` matchers. `spec/spec_helper.cr` is just `require
"minitest/autorun"`; each spec file requires the source file it tests
directly rather than relying on a blanket require. Use `describe`/`it`
blocks with `assert_equal`/`assert_raises`/`assert`/`refute` (no
`.should`), and avoid `not_nil!` (ameba's `Lint/NotNil` flags it) — prefer
`x || default` or `x.as(T)` after a `refute_nil` check. One spec file per
source module, following `krikri-role-tester`'s pattern:
`options_spec.cr`, `preflight_spec.cr`, `schema_spec.cr`, `generator_spec.cr`,
`play_keywords_spec.cr`, `block_shapes_spec.cr`, `handler_shapes_spec.cr`,
`retry_shapes_spec.cr`, `include_shapes_spec.cr`, `play_shapes_spec.cr`,
`run_context_spec.cr`, `playbook_builder_spec.cr`,
`fixtures_spec.cr`, `host_state_spec.cr`, `runner_spec.cr`,
`podman_backend_spec.cr`,
`triage_spec.cr`, `versions_spec.cr` (fakes the command runner as a Proc). `schema_spec.cr` shells out to
the real, locally-installed `ansible-doc`/`python3` — no fakes, since
tracking whatever ansible-core is actually installed is the entire point —
but skips exercising unfiltered discovery (`SchemaScanner.new.scan`, no
`--modules`), which would spawn two subprocesses per one of ~9000+
installed modules; verify that path live. `generator_spec.cr` also covers the delegation axis (off/literal/
templated/both, include/import skipped, never recorded as a mutation) and
builds a
small hand-written `ModuleSchema` fixture rather than going through
`SchemaScanner`, so it stays fast and doesn't depend on any particular
module's real constraints; it also covers the v2 scenarios (distinct
modules per scenario, when-chain register naming, the fixture-source
loop wiring, determinism, and the two ArgumentError guards).
`playbook_builder_spec.cr` parses the written
YAML back with `YAML.parse` and the sidecar with `JSON.parse` rather than
string-matching the file, including the v2 shape (register names,
when/loop/notify wiring, the conditional handlers section, the sidecar's
aggregated `t<i>:` mutations and per-task `modules` array, each task's
`choice_sources`) and writes
the generator's seed as a first-line comment when one is passed (the
random-by-default seed needs the file itself to carry it). Two specs guard
the lint-clean rendering: every play/task name starts uppercase, and a
nested sequence is indented under its key (the text is matched there, since
the rule is about layout rather than meaning).
`runner_spec.cr` unit-tests `Recap`/
`PlaybookResult#divergent?` directly, plus real integration cases (a
single-task `ansible.builtin.debug` — always safe/fast/idempotent — and a
v2 debug+stat multi-task playbook) that run both real
engines end to end and check `results.jsonl`'s shape — not a fake, same
reasoning as `schema_spec.cr`; it passes `run_on_podman: false` (now the
Runner default anyway) explicitly so it stays fast even if that default
ever changes. `library_shapes_spec.cr` covers the module_utils surface
enumeration (real `python3`/ansible-core, like `schema_spec.cr`), the
overrides-driven skip list, one unique probe per import path, the shape
argument/`deliberate_failure` table and the sources that must contain the
probed imports; `playbook_builder_spec.cr` checks the shared `library/`
layout, its sidecar object and its stale-file cleanup, and
`runner_spec.cr` runs an `ansible.module_utils.basic` probe through both
engines and checks the recorded `library` target. `triage_spec.cr` keeps
library rows out of the coverage metrics, merges a finding across
reference core versions (listing them) and pins
`--reference-core-version` in the repro; `versions_spec.cr` covers the
`reference cores:` line and `podman_backend_spec.cr` proves the template
fingerprints differ per reference core. `podman_backend_spec.cr` is a real integration test too
(provisions actual containers, `skip`s itself — minitest.cr's `skip`, not
crystal-spec's `pending` — if `podman` or the `krikri-playbook` binary
isn't available rather than failing the suite on a machine without them).
`triage_spec.cr` writes hand-built
`results.jsonl` fixtures (with the new `module`/`signature`/`error`
fields) rather than running the real pipeline, so it can assert
signature grouping/dedup/sort, quality/rate/`happy_coverage` behavior and
the `not_applicable` exclusions precisely and
fast — the real pipeline is what the `generate`→`run`→`report` chain
itself exercises live (verified manually; no spec drives the full CLI
chain end to end yet). `triage_spec.cr` also covers the state-only
findings, the check-mode findings (separate section, "counted once" rule,
engine-labelled signature grouping and the JSON kind), the "counted once"
rule and legacy lines without
`masked_identical`. `host_state_spec.cr` builds hand-written snapshot
fixtures and covers parsing/canonicalization (including a truncated
capture), the change list (mode, owner-visible fields, leftover file,
hash/content, package, unit, port and reboot), delta-vs-delta diffing,
the check-mode policy (per-engine delta, control-state keeper filtering,
signature stability) and the snapshot script's roots/exclusions,
`#temps` section and staging prefixes. `runner_spec.cr` covers the
leftover policy (the surviving file, the task the log blames, the
matched-delta fallback), `last_failed_task` itself, the umask matrix
rows + their `user`/`umask`/`limit` results fields, a real two-host row (both
engine outputs name `target2`, the recap has the host, the row records
`hosts: 2`) and an env-var play keyword reaching the engine (bogus
`ANSIBLE_STRATEGY` fails on real ansible, proving the export happened)
and landing in results.jsonl. `fixtures_spec.cr` covers the
role/HTTP fixtures plus `IDENTITY_SCRIPT`, `ownership_command`, the
unusual-mode destinations/directories, `RESTORE_UNUSUAL_SCRIPT`'s
idempotency, the retry fixtures' attempt counting, the include/import
fixtures and the content fixtures (binary NUL bytes, missing trailing
newline, rich template syntax, nested tree). `play_keywords_spec.cr` covers the kind list, valid vs
chaos value pools, determinism, env-only `forks` and the 50/50 env door;
`block_shapes_spec.cr`, `handler_shapes_spec.cr` and
`retry_shapes_spec.cr` and `include_shapes_spec.cr` cover the shape
lists, parsing and the seeded samplers, and `playbook_builder_spec.cr`
covers each shape's YAML (handler failure/ignoring/delegation/chain, the
notifier task, the v2 application, and no handlers when off)
(forced failure, rescue/always bodies, the block gate and its play var,
and the flat list when the axis is off);
`run_context_spec.cr` covers `HostInventory`'s aliases, the
`kpg_targets` group, delegate-only hosts and the unreachable host added
only for limit rows. `overrides_spec.cr` also covers the `profiles` list and
`dependencies_spec.cr` the playbook-profile expansion (both images for a
polymorphic module, one for everything else); `playbook_builder_spec.cr`
records the sidecar list, `runner_spec.cr` maps it to the microVM OS and
records the row's profile, and `triage_spec.cr` groups and rates per
profile. `corpus_spec.cr` builds small synthetic corpus directories (no dependency on
krikri's checkout) and covers discovery (flat case, role layout, unusable
case, ignored non-case dir, a corpus dir that is itself a case, missing
dir), `live/cases.txt` parsing, the role-layout entry playbook, the staged
flat path (the case tree copied, the recorded result left behind), the
case's `flags.txt`/`inventory.ini` conventions, and the whole three-way
classification matrix
(pass/regressed/drifted/failed-to-run, rc-only divergence with a usable
signature, masked and CRLF/trailing-newline normalization, a `2>&1`
recording, `<WORK>` substitution and its whole-path-only boundary).
`corpus_runner_spec.cr` is an integration spec: it replays a
synthetic corpus through the real engines (recorded transcript written from
the first replay's ansible output, then passing on the second), asserts the
failed-to-run/no-recording row, the live skip (including a live-listed case
whose directory exists), the results.jsonl row shape, `versions.txt`'s
corpus lines and that Triage keeps replay rows out of coverage/rates; it
also replays a `<WORK>` + `flags.txt` `--check`/`-e` + `inventory.ini`
case that only passes when all three conventions are read (recorded from
the first replay, then passing), covers an engine that cannot be launched
(failed-to-run, not a
divergence) and, tagged `:slow`, one real podman replay (skips itself when
`podman` or the krikri binary is absent). `triage_spec.cr` covers
`corpus_report`'s counts, signature grouping/sharing, the drift signature
coming from the recording diff, and a replay results dir's JSON `corpus`
object.
`options_spec.cr` covers the identity/umask defaults, parsing,
normalization and target restrictions, the `--hosts` matrix/validation
(and Atlantic's single value), `--limit`'s symbols/patterns (and
Atlantic's single value), `--gather-facts`, and `--play-keywords`
(`none`, unknown values, generate-only); `triage_spec.cr` groups by
identity, umask and host count and pins them in the repro, and prefixes
an env-var keyword there. `podman_backend_spec.cr`
runs a real playbook as the provisioned nonroot account under umask 077
and asserts the observed file mode.
`masks_spec.cr` unit-tests the mask list, the
LCS diff and signature stability. `generator_spec.cr` also covers the
Jinja kind (the templated value must be equivalent to the baseline
value), the `empty_dict` override, the dict/list-of-dict suboption builds
(required keys present, per-element nested paths distinct),
`schema_spec.cr` the real `suboptions` parse (skipped when
community.general is absent), the mutually-exclusive-safe fills, and
the enum choice preference (documented default, then constructive, never
destructive while something else exists, plus the recorded
`choice_sources`).
`podman_backend_spec.cr` provisions BOTH profiles in its regression case
and asserts a Debian playbook still runs on the Debian image after the rpm
template was provisioned last (apt-get exists only there).
`overrides_spec.cr` covers `not_applicable` parsing. All temp-dir specs use `File.tempname`,
cleaned up in `ensure`.

`ameba` (1.7.0) is a dev dependency; run `crystal build lib/ameba/src/cli.cr
-o bin/ameba && ./bin/ameba` after `shards install` (no prebuilt binary is
shipped). It must always be clean, no exceptions (see the top of this file) —
`crystal tool format .` and `bin/ameba --fix` handle most findings.
