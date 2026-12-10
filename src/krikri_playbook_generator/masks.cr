require "digest"

module KrikriPlaybookGenerator
  # Byte-comparison support: a single, explicit MASKS list applied
  # identically to BOTH engines' raw output before diffing, plus a
  # LCS-based line diff and a stable diff signature for triage.
  module ByteDiff
    # Each mask is {regex, replacement, justification}. Applied to both
    # engines identically. Nothing else is masked - if output differs
    # beyond these, that IS the divergence being hunted.
    MASKS = [
      {
        Regex.new("(Warning: Permanently added ')\\[[^\\]]+\\](?::\\d+)?(' \\([A-Z0-9]+\\) to the list of known hosts)"),
        "\\1<HOST>\\2",
        "each engine connects to its own host (one VM or container per engine), so the " \
        "known_hosts warning can never print the same address on both sides; only the " \
        "bracketed address and its port are masked, the warning text and key type must " \
        "still match",
      },
      {
        Regex.new("^\\[WARNING\\][^\\n]*discovered Python interpreter[^\\n]*\\n?", Regex::Options::MULTILINE),
        "",
        "real ansible warns that the host uses the discovered Python interpreter; " \
        "krikri has no Python interpreter and can never emit this line",
      },
      {
        Regex.new(
          "^[^\\n]*: CryptographyDeprecationWarning: DSA is deprecated[^\\n]*\\n" \
          "\\s*from cryptography\\.hazmat\\.primitives\\.asymmetric\\.dsa import[^\\n]*\\n?",
          Regex::Options::MULTILINE),
        "",
        "real ansible's own Python emits this pyca/cryptography import-time warning " \
        "(ansible/_internal/_ssh/_ssh_agent.py imports the DSA primitive) on stderr " \
        "before the playbook is even parsed; krikri has no Python interpreter and can " \
        "never emit it, so the two engines can never agree on it (issue #2189). Its " \
        "presence and text are a property of the image's installed cryptography version " \
        "and of the interpreter's site-packages path, not of the playbook - no playbook " \
        "output, state or exit code can observe or depend on it; same class as the " \
        "discovered-Python warning above. Only a line carrying this exact warning " \
        "category and message plus its `import` source line is dropped - any other " \
        "warning, another cryptography message (e.g. a Blowfish one), or this category " \
        "without its source line stays raw",
      },
      {
        Regex.new("\"ansible_facts\": \\{\"discovered_interpreter_python\": \"[^\"]*\"\\}, "),
        "",
        "real ansible attaches the Python interpreter it discovered to a failed task's " \
        "result (ansible_facts.discovered_interpreter_python, shown in the fatal: JSON " \
        "dump); same class as the interpreter-discovery warning above - krikri has no " \
        "Python interpreter and can never emit it. Only that lone key is masked",
      },
      {
        Regex.new("\\b[0-9A-F]{16}(:error:[0-9A-F]{8}:)"),
        "<OPENSSL-THREAD-ID>\\1",
        "OpenSSL's ERR_print_errors prefixes each queued error line with the hex id of the " \
        "thread that raised it (crypto/err/err_prn.c: `CRYPTO_THREAD_get_current_id()`), a " \
        "per-process value that differs on every run and between the two engines' containers; " \
        "the rest of the line (error code, library, function, reason, source file:line) must " \
        "still match, so only the 16-hex-digit prefix before `:error:<8 hex>:` is masked",
      },
      {
        Regex.new("(value of fstype must be one of: )[^\\n]*?(, got: )"),
        "\\1<FSTYPE-SET-ORDER>\\2",
        "community.general.filesystem builds its fstype choices from a Python set of " \
        "strings (filesystem.py: `fstypes = set(FILESYSTEMS.keys()) - " \
        "set(friendly_names.values()) | set(friendly_names.keys())`, then " \
        "`choices=list(fstypes)`), so the list's order changes per process (string hash " \
        "randomization) - five consecutive real ansible-playbook runs with the same bad " \
        "fstype each printed a different order; the membership is fixed and covered by " \
        "krikri's own specs. Anchored so only the list is masked - the surrounding text " \
        "and the `got: <value>` tail must still match",
      },
      {
        Regex.new("\"delta\": \"\\d+:\\d{2}:\\d{2}(?:\\.\\d+)?\""),
        "\"delta\": \"<DELTA>\"",
        "command/shell results carry the run's duration (delta), different on every " \
        "execution by construction; the key itself must still match",
      },
      {
        Regex.new("(on )[0-9a-f]{12}('s Python)"),
        "\\1<CONTAINER-HOSTNAME>\\2",
        "missing_required_lib() embeds platform.node() - the podman container's own " \
        "random 12-hex hostname - and the two engines run in two different containers, " \
        "so the hostname can never match by construction; the rest of the message " \
        "(library name, interpreter path) must still match",
      },
      {
        Regex.new("^(-hostname = )[0-9a-f]{12}$", Regex::Options::MULTILINE),
        "\\1<CONTAINER-HOSTNAME>",
        "ansible.builtin.hostname prints the strategy's CURRENT hostname on the diff's " \
        "before side, so each engine reports its own container's hostname - the random " \
        "12-hex id podman names it after - and the two can never match by construction " \
        "(the same class as the known_hosts address and missing_required_lib masks " \
        "above; two runs of real ansible in two containers disagree the same way). Only " \
        "that 12-hex value on the `-` line is masked: the diff header, the `+` requested " \
        "name and any other hostname value must still match",
      },
      {
        Regex.new("ansible-tmp-\\d+(?:[.\\-]\\d+)*"),
        "ansible-tmp-N",
        "ansible's per-task temp directory embeds an epoch timestamp and a random " \
        "suffix; the name can never match between runs, let alone engines",
      },
      {
        Regex.new("ansible-local-[a-z0-9_]+/tmp_?[a-z0-9_]{6,9}(?=/|$)", Regex::Options::MULTILINE),
        "ansible-local-<RND>/tmp<RND>",
        "copy/template diff headers name the file the engine staged for the diff " \
        "(`+++ after: <local tmp>/.../template.j2`): ansible and krikri each stage " \
        "into their own per-run local temp directory (`ansible-local-<random>` then " \
        "a `tmp<random>`/`tmp_<random>` component), the same non-deterministic " \
        "class as ansible-tmp-N. assemble's diff header names the mkstemp file " \
        "itself, with no path component after it (issue #2062: two real ansible " \
        "runs differ identically), so the staging name is matched at a component " \
        "boundary - a following `/` or end of line - rather than requiring the " \
        "trailing slash. Only those two components are masked - the diff body, " \
        "the dest path and the source file name must still match",
      },
      {
        Regex.new("\\.\\d+\\.\\d{4}-\\d{2}-\\d{2}@\\d{2}:\\d{2}:\\d{2}(?:\\.\\d+)?~"),
        ".N.<TIMESTAMP>~",
        "copy/lineinfile backup file names embed a pid-like random number plus a " \
        "timestamp; the name differs on every run by construction (matched before " \
        "the generic timestamp mask, which would eat the date and leave the " \
        "random number behind)",
      },
      {
        Regex.new("\\d{4}-\\d{2}-\\d{2}[T@ ]\\d{2}:\\d{2}:\\d{2}(?:[.,]\\d+)?(?:Z|[+-]\\d{2}:?\\d{2})?"),
        "<TIMESTAMP>",
        "wall-clock timestamps (ISO-8601, ansible's log format, and lineinfile-style " \
        "backup suffixes) differ on every run by construction",
      },
      {
        Regex.new("(ansible\\.)[a-z0-9_]{8}([^'\"]*)(')"),
        "\\1<RND>\\2\\3",
        "tempfile's failure message quotes the name Python's mkstemp/mkdtemp would have " \
        "picked: the module's default `ansible.` prefix, 8 random characters ([a-z0-9_]) " \
        "and the suffix. Those 8 characters are random per run on both engines and can " \
        "never match; only that run is masked (anchored on the prefix and exactly 8 " \
        "characters, up to the closing quote)",
      },
      {
        Regex.new("(\\[Errno \\d+\\] [^:]+: '[^']*/[^'/]*)[a-z0-9_]{8}((?:\\.|[^a-z0-9_'/])[^'/]*)?'"),
        "\\1<RND>\\2'",
        "the same mkstemp name as above but with a CUSTOM prefix (`prefix:` given): the " \
        "prefix and suffix are deterministic, the 8 characters between them are random per " \
        "run on both engines. Anchored on an Errno message's single-quoted path: the last " \
        "8 [a-z0-9_] characters of the last path component, before its suffix (which " \
        "starts with a non-[a-z0-9_] character such as `.`) or the closing quote",
      },
      {
        Regex.new("(/)ansible\\.([a-z0-9_]{8})(?=\\.[a-z0-9]+(?:\\t|\\n|\\z))"),
        "\\1ansible.<RND>",
        "the same tempfile mkstemp random characters, seen by the STATE oracle instead " \
        "of in an error message: the module leaves the file on disk, and the host-state " \
        "change line names it by absolute path (the file-then-hash added pair for " \
        "`/tmp/kpg-work/ansible.<8 chars>.tmp`), so two engines' runs " \
        "can never agree on the name. A control run of real ansible against two fresh " \
        "containers diverged on exactly that file+hash pair (issue #2125, signature " \
        "9b6901ec1080; the same class as #2081's async job name). Only the 8 random " \
        "characters of a path component named `ansible.` that carries a suffix are " \
        "masked: the directory, the `ansible.` prefix, the suffix and every other field " \
        "(type/mode/size/sha) stay raw, so a file the other engine did not create, " \
        "another prefix or suffix, or a missing suffix is still a gap",
      },
      {
        Regex.new("(/(?:tmp_|kpg\\.))[a-z0-9_]{8}(?=(?:\\.[a-z0-9]+)?(?:\\t|\\n|\\z))"),
        "\\1<RND>",
        "the same tempfile mkstemp random characters as the state mask above, but with " \
        "one of the generator's CUSTOM prefixes: module_overrides.yml draws tempfile's " \
        "`prefix:` from [`kpg.`, `tmp_`] and its `suffix:` from [`.txt`, `.tmp`], so the " \
        "file the module leaves is named `/tmp/kpg-work/kpg.<8 random chars>.txt` or " \
        "`/tmp/kpg-work/tmp_<8 random chars>.tmp` - prefix and suffix are deterministic " \
        "and identical on both engines, only the 8 [a-z0-9_] characters mkstemp picks " \
        "are random per run. A control run of real ansible on two fresh containers " \
        "diverged on exactly that `file`+`hash` added pair while size, mode and sha256 " \
        "matched (issue #2230, signature 9b6901ec1080; same class as #2125's default " \
        "`ansible.` prefix). The suffix is optional because a playbook that draws the " \
        "prefix without the suffix leaves `/tmp/kpg-work/kpg.<8 random chars>` (issue " \
        "#2357: a control run of real ansible on both sides diverged on exactly that " \
        "`file`+`hash` pair, empty 0600 on every run). Only those 8 characters are " \
        "masked: the directory, the prefix, the suffix, every file field " \
        "(type/owner/mode/size) and the sha256 stay raw, so a one-sided file, another " \
        "prefix or suffix or a content difference is still a gap (a name whose random " \
        "run is not exactly 8 characters, such as `kpg.txt`, stays raw too). Documented " \
        "blind spot: a module that names its own file after one of those two prefixes " \
        "with 8 [a-z0-9_] characters is invisible to this mask",
      },
      {
        Regex.new("(\"date\": \")(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \\d\\d (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \\d{4} \\d\\d:\\d\\d:\\d\\d GMT\""),
        "\\1<TIME>\"",
        "uri's result echoes the HTTP response's Date header, stamped by the server at " \
        "request time; the two engines run seconds apart, so the value can never match " \
        "by construction (the header's presence must still match). Same class as " \
        "krikri-role-tester's http-date mask",
      },
      {
        Regex.new("^(?:file|hash)\\t(?:added|removed)\\t[^\\n]*?/\\.ansible_async/j\\d+(?:\\.\\d+)*$\\n?", Regex::Options::MULTILINE),
        "",
        "gather_facts' parallel path drops one async job bookkeeping file under " \
        "`$HOME/.ansible_async` per run - a `j<epoch>.<pid>` name holding that " \
        "task's fact JSON - so its path, size and sha256 are per-run values no " \
        "engine can repeat: a control run of real ansible on two fresh containers " \
        "diverged on exactly this `file`+`hash` added pair (issue #2081, " \
        "signature 9b6901ec1080), and the same class is already pruned from the " \
        "snapshot as `$HOME/.ansible`. The whole change line is dropped because " \
        "every field of it derives from the random name. Only a `file`/`hash` " \
        "added/removed change whose path ENDS in `/.ansible_async/j<digits>" \
        "[.<digits>]` is dropped - another file, another name shape, another " \
        "directory, or a `changed` entry stays raw, and results.jsonl's " \
        "`state_changes` keeps the unmasked evidence. Documented blind spot: a " \
        "one-sided leftover under that exact name shape is masked too",
      },
      {
        Regex.new("\\b[0-9a-f]{64}(?=  \\S*/\\.svn/wc\\.db(?:\\t|\\n|\\z))"),
        "<SVN-WC-DB-HASH>",
        "subversion's working-copy database `.svn/wc.db` embeds the repository UUID, and " \
        "the fixture repo is created separately in each engine image (`svnadmin create` " \
        "picks a random UUID), so the file's sha256 can never match across the two " \
        "engines even though the checkout itself is identical: two checkouts of ONE " \
        "repo in a container hash equal, two repos with different UUIDs do not (issue " \
        "#2124, signature 732c83c06a30; a control run of real ansible on both sides is " \
        "clean because both start from the same seeded image). Only the 64-hex digest " \
        "immediately before a `  <path>/.svn/wc.db` path is masked: the `file` line " \
        "(type/mode/size), the `hash\\tadded|removed|changed` marker and the path keep " \
        "their meaning, and wc.db-journal or any other file stays raw. Documented blind " \
        "spot: a real wc.db content difference at this path is invisible - the " \
        "checkout's user-visible result is still compared through stdout and recap",
      },
      {
        Regex.new("\\b\\d{13,}\\b"),
        "N",
        "long digit runs are epoch-millis/nonce-class values (task IDs, temp suffixes) " \
        "that differ per run; short numbers (rcs, counters, ports) stay unmasked",
      },
      {
        Regex.new("(\x22src\x22: \x22[^\x22]*/tmp)[a-z0-9_]{8}(\x22)"),
        "\\1<RND>\\2",
        "get_url's failure result echoes the staged download's path as `src`, and " \
        "staging is Python tempfile.mkstemp(dir=tmp_dest) with no prefix/suffix: " \
        "tmp + 8 random [a-z0-9_] characters - random per run on both engines " \
        "and never matchable; the rest of the fatal JSON (checksums, dest, msg) " \
        "must still match. Anchored on the `src` JSON key and a bare `tmp` + 8 " \
        "component (the no-prefix mkstemp shape), so other src values stay raw",
      },
      {
        Regex.new("Last metadata expiration check: [^\\n]*? ago on [^\\n]*"),
        "Last metadata expiration check: <DNF-CACHE-AGE> ago on <DNF-CACHE-TIME>",
        "dnf prints the age of its metadata cache and the wall-clock time it was " \
        "refreshed as each dnf/dnf5 run starts - the two engines' containers refresh " \
        "at different moments, so both numbers can never match; the rest of dnf's " \
        "stdout (the actual package lines) must still match",
      },
      {
        Regex.new("(rsync error: )(?:unexplained error \\(code 255\\)|error in rsync protocol data stream \\(code 12\\))"),
        "\\1<RSYNC-SSH-RACE>",
        "ansible.posix.synchronize runs rsync against an unresolvable ssh host; its " \
        "child ssh exits at once, and whether rsync reports the child's exit " \
        "(`unexplained error (code 255)`) or its own protocol-stream break " \
        "(`error in rsync protocol data stream (code 12)`) depends on which it " \
        "notices first - a race inside rsync, not an engine difference. A control " \
        "run of real ansible against two fresh containers diverged on exactly this " \
        "line. Only that reason-and-code pair is masked: the `at io.c(285) " \
        "[sender=<version>]` tail stays raw, so a different rsync message or version " \
        "is still a gap",
      },
      {
        Regex.new("(rsync error: <RSYNC-SSH-RACE> at io\\.c\\(\\d+\\) \\[sender=[0-9.]+\\]\\\\n\", \"rc\": )(?:255|12)"),
        "\\1<RSYNC-SSH-RACE>",
        "the same rsync ssh-resolve race: a failed loop item's JSON result echoes the " \
        "race-dependent message inside `msg` and its matching `rc`, the latter left " \
        "unmasked by the entry above. Anchored on the masked rsync message plus the " \
        "unchanged sender tail, so only that `rc` is masked - an `rc` on any other " \
        "result, or a mismatch between the message's code and the result's rc, stays " \
        "raw",
      },
      {
        Regex.new(
          "(^\\[ERROR\\]: Task failed: Module failed: ssh: Could not resolve hostname [^\\n]*\\n" \
          "rsync: connection unexpectedly closed \\(0 bytes received so far\\) \\[sender\\]\\n" \
          "rsync error: <RSYNC-SSH-RACE> at io\\.c\\(\\d+\\) \\[sender=[0-9.]+\\]\\n" \
          "\\n" \
          "Origin: [^\\n]*\\n" \
          "\\n" \
          "(?:[^\\n]*\\n)*?" \
          "[^\\n]*\\^ column \\d+\\n" \
          "\\n)" \
          "((?:(?!\\[ERROR\\]: Task failed)[\\s\\S])*?)\\1",
          Regex::Options::MULTILINE),
        "\\1\\2",
        "the same rsync ssh-resolve race, one level up: ansible prints a `[ERROR]: " \
        "Task failed:` summary block once per DISTINCT error message in a task, and " \
        "the race above makes the rsync message flip between its two codes for " \
        "arbitrary loop items, so the number of summary blocks and where they sit " \
        "relative to the per-item `failed:` lines vary per execution (a control run " \
        "of real ansible on two fresh hosts printed 6 blocks on one and 5 on the " \
        "other; a check-mode pair printed 4 and 3). Runs after the two entries " \
        "above so the block text is already canonical; a later byte-identical copy " \
        "of that exact summary block is dropped, while the first is kept and the " \
        "intervening per-item results are still compared. Anchored on the " \
        "ssh-resolve/rsync dial text and the origin block, so any other `[ERROR]` " \
        "summary, another rsync message or version, or a missing first block stays a " \
        "gap",
      },
      {
        Regex.new("^port\\t(?:added|removed)\\t/proc/net/udp\\t00000000:[89A-F][0-9A-F]{3}\\n?", Regex::Options::MULTILINE),
        "",
        "the host-state oracle lists the guest's own bound sockets (/proc/net/udp), " \
        "and systemd's timesyncd SNTP client and the resolver open and close " \
        "wildcard-bound ephemeral sockets between the two snapshots: each side " \
        "catches a different four-hex port at the same moment (a control run of real " \
        "ansible on both hosts diverges on exactly that line), and no engine can own " \
        "it. Only UDP, only the wildcard address, and only the ephemeral upper half " \
        "(>= 0x8000). Documented blind spot: a game or VPN daemon that listens on an " \
        "ephemeral-range wildcard UDP port (WireGuard's 51820, mosh's 60000-61000) " \
        "and that only one engine leaves running would be masked too - none of the " \
        "rows that filed this mask were a listener, they were all transient client " \
        "sockets. The results' own `state_changes` stays raw, so a suspicious mask " \
        "can still be diagnosed from the evidence",
      },
      {
        Regex.new("(\"(?:atime|mtime)\": )\\d{10}\\.\\d*[1-9]\\d*"),
        "\\1<EPOCH-FLOAT>",
        "ansible's file/stat `--diff` prints atime/mtime as float epoch seconds read " \
        "straight from os.stat, and the two engines touch the file at different " \
        "wall-clock moments on their own fresh containers, so the value can never " \
        "match by construction (a control run of real ansible on both sides diverges " \
        "on exactly these lines). Only the float VALUE is masked, anchored on its key: " \
        "a whole-second value - what an explicit modification_time leaves behind - stays " \
        "raw, so an engine that fails to apply it is still a gap, and the key itself " \
        "must still be present on both sides",
      },
      {
        Regex.new("^(-\\s*\"(?:atime|mtime)\": )\\d{10}\\.0+(?=,?$)", Regex::Options::MULTILINE),
        "\\1<EPOCH-FLOAT>",
        "the same raw os.stat values as the float mask above, but whole-second: a file " \
        "nobody has read since it was written at a whole second reports an atime/mtime " \
        "whose fraction is zero, and the before side of a file/touch diff then prints a " \
        "whole-second float. A control run of real ansible on both fresh containers " \
        "diverges on exactly that before-line (issue #2048, signature d74228a86413), so " \
        "no engine can match it. Masked only on the diff's before (`-`) lines - a " \
        "whole-second value on the `+` side is what an explicit modification_time " \
        "leaves behind, and stays raw so a failed application is still a gap",
      },
      {
        Regex.new("^(-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI)[A-Za-z0-9+/]{43}( kpg)$", Regex::Options::MULTILINE),
        "\\1<RND-KEY>\\2",
        "the fixture seed script (Fixtures::SSH_SCRIPT) generates the SSH profile's " \
        "keypair with `ssh-keygen -t ed25519 -C kpg` SEPARATELY inside each engine's " \
        "template container, and each image bakes its own key into " \
        "`/root/.ssh/authorized_keys`, so the two engines' fresh hosts can never share " \
        "that key (issue #2135: the check-mode authorized_key exclusive diff's before " \
        "side printed each container's own seeded key, e.g. `...IMjzuViF...` vs " \
        "`...IGrqzZHk...`, both comment `kpg`). Only the 43 random base64 characters " \
        "are masked: the `ssh-ed25519` type, the fixed key-header prefix and the " \
        "fixture's ` kpg` comment stay raw, and the mask is anchored on the diff's " \
        "before (`-`) line so the written key on the `+` side is still compared (a " \
        "differing written key, comment or key type is still a gap). Documented blind " \
        "spot: a difference only in the REMOVAL set (one engine fails to remove the " \
        "seeded line while the other removes it) is masked too, because the removed " \
        "key material is exactly what is random here",
      },
      {
        Regex.new("(object at )0x[0-9a-fA-F]+"),
        "\\1<ADDR>",
        "urllib3's NameResolutionError quotes the failing connection object's repr, " \
        "which embeds CPython's id() - the object's address in the process heap: a " \
        "per-process value that differs on every execution of the SAME engine (issue " \
        "#2138: community.docker.docker_volume's connect failure printed " \
        "`<urllib3.connection.HTTPConnection object at 0x742d8a80f6b0>` on one real " \
        "ansible run and `... at 0x78baba5c8d70>` on the next). Only the hex address " \
        "after `object at ` is masked: the object's module/class repr, the connection " \
        "text, the host, the URL and the errno must still match",
      },
      {
        Regex.new("(^hash\\t(?:added|changed)\\t)[0-9a-f]{64}(?=  /tmp/kpg-work/out[0-9]+\\.(?:cfg|txt)$)", Regex::Options::MULTILINE),
        "\\1<GZIP-HASH>",
        "community.general.archive defaults to `format: gz`, and a gzip stream's header " \
        "carries the wall-clock time it was written (RFC 1952 MTIME) plus a deflate " \
        "block whose framing depends on the compressor run, so the bytes of the archive " \
        "it leaves at the dest can never be identical between two executions - a control " \
        "run of real ansible on two fresh containers diverged on exactly the " \
        "`hash\t added\t <sha>  /tmp/kpg-work/out3.cfg` pair, with the `file added` line " \
        "(type/mode/size) identical on both sides (issue #2141, signature " \
        "7de12c8a2735). Only the 64-hex digest of a `hash added|changed` line whose path " \
        "is one of the generator's own `out<N>.cfg`/`out<N>.txt` destinations is masked: " \
        "the `file` line, the `hash` verb and the path stay raw, every other " \
        "destination keeps its hash compared. The `.txt` names are included because " \
        "archive's `dest` is a generic `work_path` drawn from `Fixtures::DEST_PATHS`, " \
        "which holds `out1.txt`/`out2.txt`, so an archive really does land there: the " \
        "control run of issue #2520 diverged on exactly the " \
        "`hash added <sha>  /tmp/kpg-work/out1.txt` pair, with the `file added` line " \
        "(0644, 184 bytes) identical on both sides (that issue's real gap is the SIZE of " \
        "that line - real ansible left 184 bytes, krikri 106 - which this mask does not " \
        "touch). Documented blind spot: a real content difference in an archive at one " \
        "of those names is invisible unless it also changes the file's size or mode, " \
        "and so is a COPY to `out1.txt`/`out2.txt` (the only non-archive writers of " \
        "those names) whose content changes while size, mode and owner stay the same - " \
        "copy's other destinations keep their hash compared, and its own result/diff " \
        "output is still compared",
      },
      {
        Regex.new("(\"public_key\": \"-----BEGIN [A-Z0-9 ]+-----)(?:\\\\n[A-Za-z0-9+/=]+)+(\\\\n-----END [A-Z0-9 ]+-----)"),
        "\\1<KEY-BODY>\\2",
        "community.crypto.openssl_privatekey GENERATES a fresh random key whenever the " \
        "file is missing or has to change, and the module's diff prints that key's public " \
        "half: the base64 body of the `public_key` value is a different random key on " \
        "every execution of the SAME engine (issue #2362: a control run of real ansible on " \
        "two fresh containers diverged on exactly this line, with every other diff line - " \
        "`can_parse_key`, `key_is_consistent`, `public_data`, `type` - matching). Only the " \
        "body between the PEM header and footer is masked: the `public_key` key, the PEM " \
        "type on both markers and every other field stay raw, so a missing or extra key, " \
        "another key type or a differently shaped block is still a gap",
      },
      {
        Regex.new("(\\s*\"sha256\": \")(?:[0-9a-f]{2}:){31}[0-9a-f]{2}(\")"),
        "\\1<FINGERPRINT>\\2",
        "the same generated key's `public_key_fingerprints.sha256` value, printed in the " \
        "module's diff: the fingerprint is derived from the random key material above, so " \
        "it differs on every execution of the same engine (issue #2362's control run " \
        "diverged on exactly this line too). Anchored on the `sha256` key and the 32 " \
        "colon-separated byte pairs openssl prints - a short or differently shaped digest " \
        "value stays raw, and the key, the surrounding JSON and every other field must " \
        "still match. Documented blind spot: a fingerprint of a DETERMINISTIC key or " \
        "certificate (the fixture PEMs) is masked too, so an engine that computes it " \
        "wrongly is invisible here - that row's other result fields still compare",
      },
      {
        Regex.new("^(hash\tchanged\t[0-9a-f]{64}  (/tmp/kpg-work/[^\t\n]+)\t)[0-9a-f]{64}(?=  \\2$)", Regex::Options::MULTILINE),
        "\\1<NEW-DIGEST>",
        "the host-state oracle hashes the key file the module just rewrote in place, and " \
        "the bytes of a generated private key are random per run, so the file's post-run " \
        "sha256 can never match between two executions (issue #2362: a control run of real " \
        "ansible on two fresh containers diverged on exactly this `hash changed` line, " \
        "while the `file changed` line - 0444/19 bytes to 0600/3326 bytes - matched). Only " \
        "the NEW digest of an in-place rewrite inside the generator's writable work root " \
        "is masked: the pre-run digest, the path, the `file` line (type/owner/mode/size) " \
        "and every change outside /tmp/kpg-work stay raw, and the old and new paths must " \
        "be the same. Documented blind spot: a same-size in-place content difference under " \
        "/tmp/kpg-work is invisible to this hash scan; the module's own result and diff " \
        "output still compares that content",
      },
    ]

    def self.mask(text : String) : String
      masked = MASKS.reduce(text) do |acc, mask|
        acc.gsub(mask[0], mask[1])
      end
      # include_role/import_role list several invalid options in Python
      # set-iteration order, which is random per real process (string hash
      # randomization), so compare the list sorted on both sides. Only the
      # order is normalized; the membership must still match.
      masked = masked.gsub(/(Invalid options for [\w.]+: )([\w,]+)/) do |_, match|
        "#{match[1]}#{match[2].split(',').sort!.join(',')}"
      end
      # convert_bool's error text lists the frozenset BOOLEANS in
      # set-iteration order, which changes per process (string hash
      # randomization) - two real ansible runs already disagree byte-for-byte.
      # Only the order is normalized: the members and their quoting must still
      # match, so a wrong or missing member surfaces as a divergence instead of
      # being masked away with the order. Only the repr'd members are captured,
      # so a JSON fatal line's closing `"}` stays outside the sort.
      masked = masked.gsub(/(Valid booleans include: )((?:'[^']*'|True|False|\d+(?:\.\d+)?)(?:, (?:'[^']*'|True|False|\d+(?:\.\d+)?))*)(?=\n|"|\z)/) do |_, match|
        "#{match[1]}#{match[2].to_s.split(", ").sort!.join(", ")}"
      end
      # mount_facts lists a repeat-mount source's mount points in the order its
      # own container's mount table has them, and podman bind-mounts
      # /etc/resolv.conf, /etc/hostname and /etc/hosts in a different order on
      # every container it starts (a Go map iteration in its spec generation;
      # six consecutive `podman run` starts of one image each printed a
      # different order, one repeating /etc/hosts). The two engines run in two
      # separate containers, so the list's order can never match by
      # construction, and two runs of real ansible there disagree the same way
      # (issue #2255). Only the order is normalized: the members and every
      # other part of the warning must still match, so a missing, extra or
      # renamed mount point stays a divergence instead of hiding in the order.
      masked = masked.gsub(/(mount_facts: ignoring repeat mounts in the following sources:[^\n]*)/) do |_, match|
        match[1].gsub(/\[([^\[\]\n]*)\]/) do |_, list|
          "[#{list[1].to_s.split(", ").sort!.join(", ")}]"
        end
      end
      # With several wrong-typed string options (defaults_from, handlers_from,
      # tasks_from, vars_from) real reports whichever its set iteration hits
      # first: random per process (verified: the same playbook alternates
      # between tasks_from and vars_from). The option name is masked; the
      # message text and type still have to match.
      masked.gsub(/Expected a string for (?:defaults_from|handlers_from|tasks_from|vars_from) but got/, "Expected a string for <OPT> but got")
    end

    # Minimal LCS-based line diff. Output is a list of lines prefixed
    # with "-", "+" or " " (no hunks - the results are stored whole and
    # signatures only look at the changed lines).
    def self.unified(a : String, b : String) : String
      a_lines = a.lines
      b_lines = b.lines
      return "" if a_lines == b_lines

      n = a_lines.size
      m = b_lines.size
      lcs = Array.new(n + 1) { Array(Int32).new(m + 1, 0) }
      (n - 1).downto(0) do |i|
        (m - 1).downto(0) do |j|
          lcs[i][j] = a_lines[i] == b_lines[j] ? lcs[i + 1][j + 1] + 1 : Math.max(lcs[i + 1][j], lcs[i][j + 1])
        end
      end

      String.build do |str|
        i = 0
        j = 0
        while i < n && j < m
          if a_lines[i] == b_lines[j]
            str << " #{a_lines[i]}\n"
            i += 1
            j += 1
          elsif lcs[i + 1][j] >= lcs[i][j + 1]
            str << "-#{a_lines[i]}\n"
            i += 1
          else
            str << "+#{b_lines[j]}\n"
            j += 1
          end
        end
        a_lines[i..].each { |line| str << "-#{line}\n" }
        b_lines[j..].each { |line| str << "+#{line}\n" }
      end
    end

    # A stable root-cause signature for triage: the diff's changed lines
    # with digits, paths and quoted values generalized away, hashed. Two
    # playbooks diverging from the same bug produce the same signature
    # even when the concrete values differ. Keyed on the ANSIBLE side:
    # the first `-` line (the reference engine's first unexpected-from-
    # krikri output line) when there is one, so krikri-side variation
    # (e.g. `changed:` vs `ok:` status lines, or krikri lacking the
    # origin block real prints) does not split one root cause into
    # several signatures; the first `+` line is used only when there is
    # no `-` line at all (krikri printed extra output). Blank changed
    # lines (a lone `-`/`+`, or only whitespace after the sign) never
    # count as "first". When the first `-` line is a bare task-status
    # line (just a status word and a host - e.g. ansible printed `ok:`
    # while krikri failed), the key also carries krikri's first non-blank
    # `+` line, so different krikri failures under an ansible success
    # don't merge into one signature. The "ansible:"/"krikri:" prefixes
    # keep the two kinds from ever colliding.
    private BARE_STATUS_LINE   = /\A-(?:ok|changed|skipping|failed|fatal)?:? ?\[[^\]]*\]\s*\z/
    private BLANK_CHANGED_LINE = /\A[-+]\s*\z/

    def self.signature(masked_diff : String) : String?
      changed = masked_diff.lines.select do |line|
        (line.starts_with?('-') || line.starts_with?('+')) && line !~ BLANK_CHANGED_LINE
      end
      return if changed.empty?

      first = changed.first
      shaped = shape(normalize_unsupported_params(first[1..]))
      if first.starts_with?('-') && BARE_STATUS_LINE.matches?("-#{shaped}")
        key = "ansible:#{shaped}"
        if plus = changed.find(&.starts_with?('+'))
          key += "|krikri:#{shape(normalize_unsupported_params(plus[1..]))}"
        end
        return Digest::SHA256.hexdigest(key)[0, 12]
      end

      prefix = first.starts_with?('-') ? "ansible:" : "krikri:"
      Digest::SHA256.hexdigest(prefix + shaped)[0, 12]
    end

    # Chaos playbooks inject made-up option names, so ansible's
    # "Unsupported parameters for (mod) module: <names>. Supported
    # parameters include: <list>." error lists different names per playbook
    # while being one root cause. Normalized for the SIGNATURE only - the
    # masked diff keeps the real text. The truncation form (no "Supported
    # parameters include" suffix, e.g. a truncated "msg": "..." JSON line)
    # runs the names to the end of the message (next `.` or `"`).
    private def self.normalize_unsupported_params(line : String) : String
      return line unless line.includes?("Unsupported parameter")

      if line.includes?(". Supported parameters include: ")
        line.gsub(/(Unsupported parameters? for (?:\([^)]*\) )?module: )[^\n]*?(\. Supported parameters include: )[^\n]*?([."])/) do |_, match|
          "#{match[1]}<names>#{match[2]}<list>#{match[3]}"
        end
      else
        line.gsub(/(Unsupported parameters? for (?:\([^)]*\) )?module: )[^\n]*?([."]|$)/) do |_, match|
          "#{match[1]}<names>#{match[2]}"
        end
      end
    end

    private def self.shape(line : String) : String
      line.gsub(/\/[\w.~\/$%@+-]+/, "P")
        .gsub(/\d+/, "N")
        .gsub(/'[^']*'/, "'S'")
        .gsub(/"[^"]*"/, "\"S\"")
        .strip
    end
  end
end
