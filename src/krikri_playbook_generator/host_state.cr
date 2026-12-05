require "digest"
require "./cmd"
require "./masks"

module KrikriPlaybookGenerator
  # The host-state half of the oracle: what each engine actually left on its
  # host, not just what it printed. A task can report success and still
  # write a different file mode, leave a temp file behind, install a
  # package or start a service; stdout alone cannot see that.
  #
  # Only the DELTA between two snapshots of the same host is compared.
  # The two engine hosts start from different images (the real container
  # carries ansible and its pip cache, the krikri one does not), so their
  # absolute state can never be equal - comparing it would report the
  # images' own difference as a finding.
  module HostState
    SECTIONS = %w[boot files hashes temps packages units ports]
    # Both accounts the identity axis can run under: the state half of the
    # oracle must see what a non-root run wrote, not only root's home.
    HOME_ROOTS = %w[/root /home/kpg]
    ROOTS      = %w[/etc /tmp/kpg-work /var/spool/cron] + HOME_ROOTS

    # Heads a failing task leaves behind if its cleanup never ran: krikri's
    # own staging files (`${dest}/.krikri-playbook-copy-<hex>.tmp`,
    # `${TMPDIR}/.krikri-playbook-<module>-<hex>`) and real ansible's
    # atomic_move temp in the destination directory (`.ansible_tmp<rand>`)
    # plus its remote module tmp directory (`ansible-moduletmp-<epoch>-`).
    # These are listed in their own `#temps` section (and pruned from the
    # files/hashes scans) so one leftover is reported once, as `temp`,
    # instead of twice as a guessed-at file.
    #
    # Neither engine keeps a staging file on any success or failure path
    # it controls, so there is nothing legitimate to ignore: the only
    # keeper is `~/.ansible` (already in EXCLUDED_PATHS). A module that
    # deliberately names a file after one of these prefixes is invisible to
    # this oracle, the same documented blind spot as EXCLUDED_PATHS.
    TEMP_PATTERNS = %w[.krikri-playbook-* .ansible_tmp* ansible-moduletmp-* ansible-tmp-*]

    TEMP_PREDICATE = TEMP_PATTERNS.map { |pattern| "-name '#{pattern}'" }.join(" -o ")

    # `/tmp` is where krikri stages copy/apt_key/rpm_key work and where a
    # remote module tmp could land, so leftovers there are scanned even
    # though the rest of /tmp is unrelated engine/host churn.
    TEMP_ROOTS = ROOTS + %w[/tmp]

    # Files every host (container or VM) regenerates for itself: hostname,
    # resolver, machine id. The two engines' hosts are distinct machines, so
    # these can never agree; snapshotting them would make every playbook
    # look state-divergent. Each home's control-side paths are the engine's
    # own bookkeeping (its collections/tmp staging root, caches, the SSH
    # client's known_hosts, and sudo's lecture marker): real ansible creates
    # its tmp root lazily and every --diff run leaves it behind, while
    # krikri stages elsewhere, so it says nothing about what the module did.
    #
    # The pip happy path's tilde-prefixed virtualenv (`~/kpg-venv`) is
    # named by the overrides data, so it lands under whichever account runs
    # the row. Two separately created venvs differ in compiled-bytecode
    # metadata, which would make every pip row a state finding without
    # saying anything about the module; the venv is a work artifact, and
    # the module's own result is still compared through stdout/recap.
    #
    # A module that edits one of these is invisible to this oracle - the
    # deliberate, documented gap (same discipline as ByteDiff::MASKS).
    HOME_EXCLUDED = HOME_ROOTS.flat_map do |home|
      ["#{home}/.ansible", "#{home}/.cache", "#{home}/.ssh/known_hosts",
       "#{home}/kpg-venv", "#{home}/.sudo_as_admin_successful"]
    end

    EXCLUDED_PATHS = %w[/etc/hostname /etc/hosts /etc/resolv.conf /etc/machine-id] + HOME_EXCLUDED

    # The one file whose raw bytes can never match across runs: dnf's versionlock
    # plugin writes the wall-clock time into it (`# Added lock on <date>`) as well as
    # the lock itself, so it is hashed with those comment lines stripped (see
    # SNAPSHOT_TEMPLATE) instead of by the generic scan.
    VERSIONLOCK = "/etc/dnf/plugins/versionlock.list"

    # The second file class whose raw bytes can never match across runs: the
    # crontab spool. Debian's `crontab <file>` (cron package) prefixes the spool
    # file it installs with `# (<temp file> installed on <date>)`, naming the
    # module's own mkstemp temp file and the install moment, so the spool's
    # sha256 differs between two runs of the SAME engine at identical job
    # content (issue #2159: a control run of real ansible on both sides
    # diverged on exactly that hash line while the `file` line - type, owner,
    # mode, size - matched). Spool files are hashed with only that install
    # header stripped (see SNAPSHOT_TEMPLATE), so the job content a module
    # wrote is still compared.
    CRONTAB_ROOT = "/var/spool/cron"

    # Transport bookkeeping the SSH connection profile makes each engine
    # write on its own controller: krikri's SSH ControlMaster socket dir
    # under /tmp (matched by `.krikri-playbook-*` in TEMP_PATTERNS but not
    # a failed task's leftover) and its per-host plugin cache. They say
    # nothing about what the module did, and real ansible's ssh path does
    # not create the same files.
    TRANSPORT_TEMP_PATHS = %w[/tmp/.krikri-playbook-ssh]

    EXCLUDE_PREDICATE = EXCLUDED_PATHS.map { |path| "-path #{path}" }.join(" -o ")

    # A `--check` run promises to change nothing, so each engine's own
    # before/after delta is judged against that promise instead of against
    # the other engine's delta: two engines agreeing on the same mutation
    # still both broke check mode, which the delta-vs-delta comparison
    # cannot see.
    #
    # The only tolerated residue is engine control-side state: real ansible
    # creates `~/.ansible` (its collections and staging root) lazily and
    # keeps it after the run. It is already pruned from the snapshot by
    # EXCLUDED_PATHS; keeping it here too means a change to that list cannot
    # silently turn a legitimate keeper into a check-mode finding.
    CHECK_MODE_IGNORED_PATHS = HOME_EXCLUDED

    # Runs on the host after (and before) an engine run. Every line is
    # deterministic so two snapshots of the same untouched host are
    # byte-identical: GNU find's -printf, LC_ALL=C sorts, no timestamps.
    # Quoted heredoc: the shell sees these backslashes and ${...} verbatim.
    # KPG_ROOTS/EXCLUDE_PREDICATE are substituted into SNAPSHOT_SCRIPT below.
    SNAPSHOT_TEMPLATE = <<-'SH'
      printf '#boot\n'
      cat /proc/sys/kernel/random/boot_id 2>/dev/null
      printf '#files\n'
      for root in KPG_ROOTS; do
        [ -e "$root" ] || continue
        find "$root" -xdev \( EXCLUDE_PREDICATE \) -prune -o \
          \( TEMP_PREDICATE \) -prune -o \
          -printf '%y\t%U\t%G\t%m\t%s\t%p\n' 2>/dev/null
      done | LC_ALL=C sort
      printf '#hashes\n'
      {
        for root in KPG_ROOTS; do
          [ -e "$root" ] || continue
          find "$root" -xdev \( EXCLUDE_PREDICATE \) -prune -o \
            \( TEMP_PREDICATE \) -prune -o \
            -path KPG_VERSIONLOCK -prune -o \
            -path KPG_CRONTAB_ROOT -prune -o \
            -type f -size -1048576c -exec sha256sum {} + 2>/dev/null
        done
        # dnf's versionlock plugin stamps WHEN it locked each package into the file
        # itself as a comment (`# Added lock on <date>`), so its raw sha256 differs
        # on every run at identical content; hash it with every comment line stripped
        # instead (dnf and dnf5 spell the stamp differently), so a real content
        # difference - the wrong package locked - still shows up. This is the one
        # path the generic hash scan above skips.
        if [ -f KPG_VERSIONLOCK ]; then
          printf '%s  %s\n' "$(sed '/^[[:space:]]*#/d' KPG_VERSIONLOCK | sha256sum | cut -d' ' -f1)" KPG_VERSIONLOCK
        fi
        # `crontab <file>` installs the spool file with a `# (<temp file>
        # installed on <date>)` header, so its raw sha256 carries a random
        # temp name and an install timestamp and differs between runs at
        # identical content; hash the spool with only that header line
        # stripped, so the job/variable lines a module wrote are still
        # compared. Second path class the generic hash scan above skips.
        if [ -d KPG_CRONTAB_ROOT ]; then
          find KPG_CRONTAB_ROOT -xdev -type f -size -1048576c 2>/dev/null |
            while IFS= read -r kpg_crontab; do
              printf '%s  %s\n' "$(sed '/^# (.* installed on .*)$/d' "$kpg_crontab" | sha256sum | cut -d' ' -f1)" "$kpg_crontab"
            done
        fi
      } | LC_ALL=C sort
      printf '#temps\n'
      for root in KPG_TEMP_ROOTS; do
        [ -e "$root" ] || continue
        find "$root" -xdev \( EXCLUDE_PREDICATE \) -prune -o \
          \( TEMP_PREDICATE \) -printf '%y\t%p\n' 2>/dev/null
      done | LC_ALL=C sort -u
      printf '#packages\n'
      { dpkg-query -W -f='${Package}\t${Version}\n' 2>/dev/null ||
        rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\n' 2>/dev/null; } | LC_ALL=C sort
      printf '#units\n'
      systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null |
        awk '{print $1}' | LC_ALL=C sort
      printf '#ports\n'
      awk 'NR>1 && ($4=="0A" || $4=="07") {print FILENAME"\t"$2}' \
        /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6 2>/dev/null | LC_ALL=C sort -u
      SH

    SNAPSHOT_SCRIPT = SNAPSHOT_TEMPLATE
      .gsub("KPG_ROOTS", ROOTS.join(" "))
      .gsub("KPG_TEMP_ROOTS", TEMP_ROOTS.join(" "))
      .gsub("KPG_VERSIONLOCK", VERSIONLOCK)
      .gsub("KPG_CRONTAB_ROOT", CRONTAB_ROOT)
      .gsub("EXCLUDE_PREDICATE", EXCLUDE_PREDICATE)
      .gsub("TEMP_PREDICATE", TEMP_PREDICATE)

    # One engine run's command result plus the state around it; nil before
    # or after means the snapshot could not be taken (the playbook is still
    # compared on stdout/stderr, just without the state oracle).
    record Observation, result : Cmd::Result, before : Snapshot? = nil, after : Snapshot? = nil

    # One comparison pass: each engine's run on its own isolated host (or
    # the same pair again, for the second-run idempotency pass).
    alias Comparison = NamedTuple(ansible: Observation, krikri: Observation)

    class Snapshot
      getter sections : Hash(String, Array(String))

      def initialize(@sections : Hash(String, Array(String)))
      end

      # A run killed mid-write can truncate a section; every section that
      # did arrive is still usable, so a partial snapshot parses.
      def self.parse(text : String) : Snapshot?
        sections = {} of String => Array(String)
        current : String? = nil
        text.each_line do |raw|
          line = raw.strip
          if name = HostState.section_name(line)
            current = name
            sections[name] ||= [] of String
          elsif name = current
            sections[name] << line unless line.empty?
          end
        end
        return if sections.empty?

        Snapshot.new(sections)
      end

      def [](name : String) : Array(String)
        @sections[name]? || [] of String
      end

      # Deterministic text form: fixed section order, sorted lines. This is
      # what gets stored as `state_after` and what a snapshot's digest
      # hashes.
      def canonical : String
        String.build do |str|
          HostState::SECTIONS.each do |name|
            str << '#' << name << '\n'
            self[name].sort.each { |line| str << line << '\n' }
          end
        end
      end

      def digest : String
        Digest::SHA256.hexdigest(canonical)[0, 16]
      end
    end

    # Visible for the specs: the section a `#name` line opens, if any.
    def self.section_name(line : String) : String?
      return unless line.starts_with?('#')

      name = line[1..]
      name if SECTIONS.includes?(name)
    end

    # Whether an engine run completed without failing. `ignore_errors`
    # keeps rc at 0 and turns a failure into a fatal line plus an ignored
    # counter, so all three signals matter.
    def self.succeeded?(observation : Observation) : Bool
      result = observation.result
      return false if !result.rc.zero? || result.timed_out

      result.stdout.includes?("fatal:") || result.stderr.includes?("fatal:") ? false : true
    end

    # What one engine changed between the two snapshots, one canonical line
    # per change (sorted). Two engines' change lists are then diffed like
    # output, so an identical mutation is not a finding.
    def self.changes(before : Snapshot, after : Snapshot) : Array(String)
      lines = [] of String
      lines << "boot\trebooted" if before["boot"] != after["boot"]
      compare(before["files"], after["files"], "file", lines, ->(line : String) { file_path(line) })
      compare(before["hashes"], after["hashes"], "hash", lines, ->(line : String) { hash_path(line) })
      before_temps = before["temps"].reject { |line| TRANSPORT_TEMP_PATHS.includes?(temp_path(line)) }
      after_temps = after["temps"].reject { |line| TRANSPORT_TEMP_PATHS.includes?(temp_path(line)) }
      compare(before_temps, after_temps, "temp", lines, ->(line : String) { temp_path(line) })
      compare(before["packages"], after["packages"], "package", lines, ->(line : String) { line.split('\t', 2).first })
      compare(before["units"], after["units"], "unit", lines, ->(line : String) { line })
      compare(before["ports"], after["ports"], "port", lines, ->(line : String) { line })
      lines.sort!
    end

    # A per-kind change list: added/removed/changed entries keyed by path,
    # package name or the line itself.
    private def self.compare(before : Array(String), after : Array(String), kind : String,
                             lines : Array(String), key : Proc(String, String)) : Nil
      old = build_map(before, key)
      new = build_map(after, key)
      (old.keys | new.keys).each do |entry|
        old_line = old[entry]?
        new_line = new[entry]?
        if old_line.nil? && (line = new_line)
          lines << "#{kind}\tadded\t#{line}"
        elsif (line = old_line) && new_line.nil?
          lines << "#{kind}\tremoved\t#{line}"
        elsif (from = old_line) && (to = new_line) && from != to
          lines << "#{kind}\tchanged\t#{from}\t#{to}"
        end
      end
    end

    private def self.build_map(lines : Array(String), key : Proc(String, String)) : Hash(String, String)
      map = {} of String => String
      lines.each { |line| map[key.call(line)] = line }
      map
    end

    # `type uid gid mode size path`
    def self.file_path(line : String) : String
      line.split('\t', 6).last
    end

    # `sha256<two spaces>path`
    def self.hash_path(line : String) : String
      line.split("  ", 2).last
    end

    # `type<TAB>path`
    def self.temp_path(line : String) : String
      line.split('\t', 2).last
    end

    # Staging files present now but not before the run: a temp or partial
    # write a failed task never cleaned up. Full `<type>\t<path>` lines so
    # the caller can name what kind of entry survived.
    def self.leftover_temps(before : Snapshot?, after : Snapshot?) : Array(String)?
      return unless before && after

      old = before["temps"].map { |line| temp_path(line) }
      leftovers = after["temps"].reject do |line|
        path = temp_path(line)
        old.includes?(path) || TRANSPORT_TEMP_PATHS.includes?(path)
      end
      leftovers.sort!
    end

    # Unified diff of the two engines' change lists ("" when identical). Each
    # side is masked with the same explicit list the printed output uses: a state
    # line the list clears is run-to-run churn the two hosts cannot share (a
    # guest service's transient socket, a timestamp a tool writes into a file),
    # never a krikri gap. This used to bypass ByteDiff.mask, so such a line had no
    # way to be masked at all and each one came back as a fresh issue.
    def self.diff(ansible_changes : Array(String), krikri_changes : Array(String)) : String
      ByteDiff.unified(masked_change_text(ansible_changes), masked_change_text(krikri_changes))
    end

    # One engine's change list as masked text. `changes` is sorted on its RAW
    # text, so two sides whose only difference is the digest inside a masked
    # line (issue #2356: each engine image seeds its own svn repo, so the
    # checkout's `.svn/wc.db` sha256 differs and sorts into a different slot)
    # come out with the same lines at different positions, which the diff then
    # reports as a removal plus an addition. Re-sorting after masking removes
    # only that ordering artifact: it never makes two different lines equal.
    def self.masked_change_text(changes : Array(String)) : String
      return "" if changes.empty?

      masked = ByteDiff.mask(change_text(changes))
      change_text(masked.split('\n').reject(&.empty?).sort!)
    end

    # The same list after masking, as a list: what the check-mode oracle compares
    # and what a state signature is built from.
    def self.masked_changes(changes : Array(String)) : Array(String)
      masked_change_text(changes).split('\n').reject(&.empty?)
    end

    # One engine's check-mode delta minus the documented control-side
    # keepers. nil when a snapshot was not captured: "cannot tell" must
    # never turn into "changed nothing".
    def self.check_mode_changes(before : Snapshot?, after : Snapshot?) : Array(String)?
      return unless before && after

      changes(before, after).reject { |line| check_mode_ignored?(line) }
    end

    def self.check_mode_ignored?(line : String) : Bool
      CHECK_MODE_IGNORED_PATHS.any? do |path|
        line.matches?(/(?:^|[\t ])#{Regex.escape(path)}(?=[\t \/]|$)/)
      end
    end

    # A check-mode mutation's root cause: which engine broke the promise
    # and what it changed, with digits and paths generalized the same way
    # as every other signature.
    def self.check_mode_signature(diff : String) : String?
      ByteDiff.signature(diff).try { |signature| "check-mode:#{signature}" }
    end

    def self.change_text(changes : Array(String)) : String
      changes.empty? ? "" : changes.join('\n') + "\n"
    end

    # Prefixed so a state signature can never collide with an
    # stdout/stderr one in triage's grouping.
    def self.signature(diff : String) : String?
      ByteDiff.signature(diff).try { |signature| "state:#{signature}" }
    end
  end
end
