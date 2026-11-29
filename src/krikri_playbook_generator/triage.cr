require "./reference_version"
require "json"
require "./masks"
require "./host_state"
require "./run_mode"
require "./run_context"
require "./microvm_backend"
require "./overrides"

module KrikriPlaybookGenerator
  class TriageError < Exception
  end

  # Reads `results.jsonl` (Runner's output) and produces three report
  # sections:
  #
  # - `report`: divergences grouped by module + diff SIGNATURE. The
  #   signature (ByteDiff#signature - changed lines with digits/paths/
  #   random names generalized, hashed) is the root-cause key: N playbooks
  #   whose masked diffs shape to the same hash are one bug to fix, not N.
  #   Each finding carries its count, one example playbook path and a
  #   copy-paste repro command for it.
  # - `quality`: generator-quality metric - per module, how many
  #   happy-path playbooks FAILED on real ansible (wasted coverage: real
  #   ansible is the reference engine, so if the reference can't even run
  #   the generated task, comparing engines tells you nothing) and the
  #   first error line explaining why. Modules whose whole purpose is to
  #   fail (`fail`) carry an `expect_failure` override and are left out -
  #   see `expected_failures`.
  # - `rates`: per-module byte-identical rate over all compared playbooks.
  class Triage
    record MutationEntry, option : String, kind : String
    record ResultLine, playbook : String, module_name : String, mode : String, run : Int32,
      user : String, umask : String, hosts : Int32, limit : String, profile : String,
      connection : String, env : Hash(String, String),
      chaos : Bool, divergent : Bool, signature : String?, ansible_failed : Bool,
      ansible_error : String?, mutations : Array(MutationEntry), error : String?,
      masked_diff : String, masked_identical : Bool, state_divergent : Bool,
      state_signature : String?, state_diff : String, check_mode_mutated : Bool,
      check_mode_diff : String, check_mode_signature : String?,
      leftover_temps : String, library_target : String?, library_source : String?,
      core_version : String, corpus_status : String?, corpus_reason : String?,
      corpus_dir : String, corpus_drift_diff : String do
      def errored? : Bool
        !error.nil?
      end

      # A `run --replay-corpus` row: its `module` is a corpus CASE NAME, not
      # a scanned module, so the generator-quality metrics must not read it.
      def corpus? : Bool
        !corpus_status.nil?
      end

      # The playbook differs on printed output (the byte-for-byte engine
      # comparison), not just on host state.
      def output_divergent? : Bool
        divergent && !masked_identical
      end

      # A `--check` run left the host changed: its own finding kind, since
      # a delta-vs-delta comparison cannot see two engines agreeing on the
      # same mutation.
      def check_mode_divergent? : Bool
        divergent && check_mode_mutated
      end
    end
    record Finding, module_name : String, signature : String?, playbooks : Array(String),
      example_mutations : Array(MutationEntry), example : ResultLine,
      core_versions : Array(String) do
      def count : Int32
        playbooks.size
      end
    end
    record Quality, module_name : String, failed : Int32, total : Int32, example_error : String
    record Rate, module_name : String, profile : String, identical : Int32, total : Int32 do
      # "package [rocky]" when a module spans more than one image.
      def label : String
        "#{module_name} [#{profile}]"
      end
    end

    # Batch-level happy-path runnability: how many generated happy-path
    # playbooks the REFERENCE engine could actually run. A failed one is
    # wasted coverage - there is no success-path comparison to make - so
    # this is the metric `--min-happy-success` gates on.
    record HappyCoverage, attempted : Int32, failed : Int32 do
      def succeeded : Int32
        attempted - failed
      end

      def success_rate : Float64
        return 100.0 if attempted.zero?

        succeeded.to_f / attempted * 100.0
      end
    end

    # The `--replay-corpus` gate's view of a results dir: one row per replayed
    # case, counted by status, with the failures grouped by case name + diff
    # signature like a fuzz finding (a status's rows share a root cause when
    # their signatures match). Kept apart from the sections above because a
    # replay row's "module" is a corpus case name and its gate status (did a
    # fix regress? did the recording drift?) is not a fuzz finding.
    record CorpusReport, rows : Array(ResultLine) do
      REGRESSED_STATUS = "regressed"

      def total : Int32
        rows.size
      end

      def count(status : String) : Int32
        rows.count { |row| row.corpus_status == status }
      end

      def passed : Int32
        count("pass")
      end

      def regressed : Int32
        count(REGRESSED_STATUS)
      end

      def drifted : Int32
        count("drifted")
      end

      def failed : Int32
        count("failed-to-run")
      end

      def skipped : Int32
        count("skipped")
      end

      # Every row with this status, in case-name order.
      def rows_with(status : String) : Array(ResultLine)
        rows.select { |row| row.corpus_status == status }.sort_by!(&.module_name)
      end

      # The diff that decided a row's status: the engine-vs-engine diff for a
      # regression, the ansible-vs-recording diff for drift. Its signature is
      # what groups two cases into one root cause.
      def status_diff(row : ResultLine) : String
        return row.masked_diff if row.corpus_status == REGRESSED_STATUS
        return row.corpus_drift_diff if row.corpus_status == "drifted"

        ""
      end

      def signature(row : ResultLine) : String?
        ByteDiff.signature(status_diff(row))
      end

      # The other cases sharing this row's signature - "N cases, one root
      # cause" instead of N separate findings.
      def shared_cases(row : ResultLine) : Array(String)
        signature = signature(row)
        return [] of String unless signature

        rows_with(row.corpus_status || "")
          .select { |other| signature(other) == signature && other.module_name != row.module_name }
          .map(&.module_name)
      end
    end

    def initialize(@results_dir : String, @overrides : Overrides = Overrides.load)
    end

    def report : Array(Finding)
      findings_from(result_lines)
    end

    # State-only findings: the engines printed the same thing but left the
    # host in a different state. Kept apart from the stdout findings so a
    # playbook that differs on both is counted once (in `report`), not
    # twice.
    def state_report : Array(Finding)
      state_findings_from(result_lines)
    end

    # Check-mode findings: the engines printed the same thing (or at least
    # nothing that differs), yet a `--check` run changed its host. Kept
    # apart from both sections above so a playbook is still counted once.
    def check_mode_report : Array(Finding)
      check_mode_findings_from(result_lines)
    end

    # The replay gate's summary; nil for a fuzz results dir (no
    # `corpus_status` rows), so `report` on an ordinary batch prints exactly
    # what it did before.
    def corpus_report : CorpusReport?
      corpus_report_from(result_lines)
    end

    private def corpus_report_from(lines : Array(ResultLine)) : CorpusReport?
      rows = lines.select(&.corpus?)
      return if rows.empty?

      CorpusReport.new(rows)
    end

    def findings_from(lines : Array(ResultLine)) : Array(Finding)
      groups = {} of {String, String, Int32, String, String, Int32, String, String, String, String?} => Array(ResultLine)

      lines.each do |line|
        next unless line.output_divergent?

        key = {line.module_name, line.mode, line.run, line.user, line.umask, line.hosts, line.limit, line.profile, line.connection, line.signature}
        (groups[key] ||= [] of ResultLine) << line
      end

      groups.map do |(module_name, _mode, _run, _user, _umask, _hosts, _limit, _profile, _connection, signature), entries|
        playbooks = entries.map(&.playbook).uniq!
        Finding.new(module_name, signature, playbooks, entries.first.mutations, entries.first,
          entries.map(&.core_version).uniq!.sort!)
      end.sort_by! { |finding| -finding.count }
    end

    def state_findings_from(lines : Array(ResultLine)) : Array(Finding)
      groups = {} of {String, String, Int32, String, String, Int32, String, String, String, String?} => Array(ResultLine)

      lines.each do |line|
        next unless line.state_divergent
        next if line.output_divergent? || line.errored?
        # A check-mode mutation is its own finding; keeping it out here is
        # the "one root cause never appears twice" rule.
        next if line.check_mode_mutated

        key = {line.module_name, line.mode, line.run, line.user, line.umask, line.hosts, line.limit, line.profile, line.connection, line.state_signature}
        (groups[key] ||= [] of ResultLine) << line
      end

      groups.map do |(module_name, _mode, _run, _user, _umask, _hosts, _limit, _profile, _connection, signature), entries|
        playbooks = entries.map(&.playbook).uniq!
        Finding.new(module_name, signature, playbooks, entries.first.mutations, entries.first,
          entries.map(&.core_version).uniq!.sort!)
      end.sort_by! { |finding| -finding.count }
    end

    def check_mode_findings_from(lines : Array(ResultLine)) : Array(Finding)
      groups = {} of {String, String, Int32, String, String, Int32, String, String, String, String?} => Array(ResultLine)

      lines.each do |line|
        next unless line.check_mode_divergent?
        next if line.errored? || line.output_divergent?

        key = {line.module_name, line.mode, line.run, line.user, line.umask, line.hosts, line.limit, line.profile, line.connection, line.check_mode_signature}
        (groups[key] ||= [] of ResultLine) << line
      end

      groups.map do |(module_name, _mode, _run, _user, _umask, _hosts, _limit, _profile, _connection, signature), entries|
        playbooks = entries.map(&.playbook).uniq!
        Finding.new(module_name, signature, playbooks, entries.first.mutations, entries.first,
          entries.map(&.core_version).uniq!.sort!)
      end.sort_by! { |finding| -finding.count }
    end

    # Single-object JSON rendering of the whole report for machine
    # consumption (`report --json`); one JSON object on stdout, warnings on
    # stderr, exit code unchanged.
    def report_json : String
      lines = result_lines

      JSON.build do |json|
        json.object do
          json.field "results_dir", Path[@results_dir].expand.to_s
          json.field "total", lines.size
          json.field "errored", lines.count(&.errored?)
          json.field "divergent", lines.count(&.divergent)
          json.field "state_divergent", lines.count(&.state_divergent)
          json.field "check_mode_divergent", lines.count(&.check_mode_mutated)
          info = batch_info
          json.field "batch" do
            json.object do
              json.field "modes", info[:modes]
              json.field "duration", info[:duration]
              json.field "second_run", info[:second_run]
              json.field "diff", info[:diff]
              json.field "reference_cores", info[:cores]
              json.field "connections", info[:connections]
            end
          end
          json.field "findings" do
            json.array do
              findings_from(lines).each { |finding| finding_json(json, finding) }
            end
          end
          json.field "state_findings" do
            json.array do
              state_findings_from(lines).each { |finding| finding_json(json, finding) }
            end
          end
          json.field "check_mode_findings" do
            json.array do
              check_mode_findings_from(lines).each { |finding| finding_json(json, finding) }
            end
          end
          json.field "errors" do
            json.array do
              lines.select(&.errored?).each { |line| error_json(json, line) }
            end
          end
          json.field "not_applicable" do
            json.array do
              lines.map(&.module_name).uniq!.select { |name| @overrides.not_applicable?(name) }.sort!.each { |name| json.string(name) }
            end
          end
          coverage = happy_coverage_from(lines)
          json.field "happy_coverage" do
            json.object do
              json.field "attempted", coverage.attempted
              json.field "failed", coverage.failed
              json.field "succeeded", coverage.succeeded
              json.field "success_percent", coverage.success_rate.round(1)
            end
          end
          json.field "rates" do
            json.array do
              rates_from(lines).each { |rate| rate_json(json, rate) }
            end
          end
          corpus = corpus_report_from(lines)
          json.field "corpus" do
            if corpus
              corpus_json(json, corpus)
            else
              json.null
            end
          end
        end
      end
    end

    # The replay gate as one JSON object: counts per status plus every
    # non-pass case with the signature that decided it.
    private def corpus_json(json : JSON::Builder, corpus : CorpusReport) : Nil
      json.object do
        json.field "total", corpus.total
        json.field "passed", corpus.passed
        json.field "regressed", corpus.regressed
        json.field "drifted", corpus.drifted
        json.field "failed_to_run", corpus.failed
        json.field "skipped", corpus.skipped
        json.field "cases" do
          json.array do
            corpus.rows_with("regressed").concat(corpus.rows_with("drifted"))
              .concat(corpus.rows_with("failed-to-run"))
              .concat(corpus.rows_with("skipped"))
              .each do |row|
                json.object do
                  json.field "case", row.module_name
                  json.field "status", row.corpus_status
                  json.field "playbook", row.playbook
                  json.field "dir", row.corpus_dir
                  json.field "signature", corpus.signature(row)
                  json.field "reason", row.corpus_reason
                end
              end
          end
        end
      end
    end

    private def finding_json(json : JSON::Builder, finding : Finding) : Nil
      json.object do
        json.field "module", finding.module_name
        json.field "kind", finding_kind(finding.signature)
        if signature = finding.signature
          json.field "signature", signature
        else
          json.field "signature", nil
        end
        json.field "count", finding.count
        json.field "core_versions", finding.core_versions
        json.field "playbooks" do
          json.array { finding.playbooks.each { |path| json.scalar path } }
        end
        json.field "example" do
          example = finding.example
          json.object do
            json.field "playbook", example.playbook
            json.field "mode", example.mode
            json.field "run", example.run
            json.field "user", example.user
            json.field "umask", example.umask
            json.field "hosts", example.hosts
            json.field "limit", example.limit
            json.field "connection", example.connection
            json.field "profile", example.profile
            json.field "core_version", example.core_version
            json.field "library_target", example.library_target
            json.field "library_source", example.library_source
            json.field "env", example.env.empty? ? nil : example.env
            json.field "chaos", example.chaos
            json.field "mutations" do
              json.array do
                example.mutations.each do |mutation|
                  json.object do
                    json.field "option", mutation.option
                    json.field "kind", mutation.kind
                  end
                end
              end
            end
            json.field "masked_diff", example.masked_diff
            json.field "state_diff", example.state_diff.empty? ? nil : example.state_diff
            json.field "leftover_temps", example.leftover_temps.empty? ? nil : example.leftover_temps
            json.field "check_mode_diff", example.check_mode_diff.empty? ? nil : example.check_mode_diff
            if error = example.ansible_error
              json.field "ansible_error", error
            else
              json.field "ansible_error", nil
            end
          end
        end
      end
    end

    private def finding_kind(signature : String?) : String
      return "state" if signature.try(&.starts_with?("state:"))
      return "check-mode" if signature.try(&.starts_with?("check-mode:"))

      "output"
    end

    private def error_json(json : JSON::Builder, line : ResultLine) : Nil
      json.object do
        json.field "playbook", line.playbook
        json.field "module", line.module_name
        json.field "error", line.error
      end
    end

    private def rate_json(json : JSON::Builder, rate : Rate) : Nil
      json.object do
        json.field "module", rate.module_name
        json.field "profile", rate.profile
        json.field "identical", rate.identical
        json.field "total", rate.total
      end
    end

    def quality : Array(Quality)
      lines = result_lines
      groups = Hash(String, Array(ResultLine)).new { |hash, key| hash[key] = [] of ResultLine }

      lines.each do |line|
        next unless happy_row?(line)
        next unless line.ansible_failed

        groups[line.module_name] << line
      end

      groups.map do |module_name, entries|
        total = lines.count do |line|
          happy_row?(line) && line.module_name == module_name
        end
        Quality.new(module_name, entries.size, total, entries.first.ansible_error || "unknown error")
      end.sort_by! { |quality| -quality.failed }
    end

    # A row the happy-path metrics count: a generated happy-path playbook's
    # first run. Chaos rows, second-run rows (repeatability, not
    # runnability), replay rows (a curated repro, not a generated happy
    # path), custom-`library/` probes (the extension API, not a module's
    # happy path) and the override table's `expect_failure`/
    # `not_applicable` modules are all out, so the gate measures what it
    # says it measures.
    private def happy_row?(line : ResultLine) : Bool
      return false if line.chaos || line.errored? || line.corpus?
      return false if line.run > 1
      return false if line.library_target
      return false if @overrides.expect_failure?(line.module_name)
      return false if @overrides.not_applicable?(line.module_name)

      true
    end

    # Batch-level version of the quality metric, counting every happy-path
    # playbook (all modules together) the reference engine ran or failed.
    def happy_coverage : HappyCoverage
      happy_coverage_from(result_lines)
    end

    private def happy_coverage_from(lines : Array(ResultLine)) : HappyCoverage
      attempted = 0
      failed = 0
      lines.each do |line|
        next unless happy_row?(line)

        attempted += 1
        failed += 1 if line.ansible_failed
      end
      HappyCoverage.new(attempted, failed)
    end

    # Modules seen in the results that the override table marks as
    # intentionally failing - reported alongside the quality section so
    # the exclusion is visible rather than silent.
    def expected_failures : Array(String)
      result_lines.map(&.module_name).uniq!.select { |name| @overrides.expect_failure?(name) }.sort!
    end

    # Modules that a single-task local playbook cannot exercise at all
    # (reboot, apt_key) - excluded from the coverage metric for the same
    # reason, and reported so the exclusion stays visible.
    def not_applicable_modules : Array(String)
      result_lines.map(&.module_name).uniq!.select { |name| @overrides.not_applicable?(name) }.sort!
    end

    # Provenance written next to results.jsonl by Runner: which mode matrix
    # the batch covered, whether the second-run pass was on, and how long
    # the batch took (so the cost of both is visible in the report).
    # `diff` defaults to false for a legacy versions.txt written before the
    # flag was recorded: those batches never passed --diff, so a repro of
    # one has to skip it too or it compares different bytes.
    def batch_info : NamedTuple(modes: Array(String), duration: String?, second_run: Bool, diff: Bool, cores: Array(String), connections: Array(String))
      path = File.join(@results_dir, "versions.txt")
      modes = [] of String
      duration = nil
      second_run = false
      diff = false
      cores = [] of String
      connections = [] of String
      if File.exists?(path)
        File.each_line(path) do |line|
          key, value = line.split(": ", 2)
          next unless value
          case key
          when "modes"           then modes = value.split(',').map(&.strip)
          when "batch duration"  then duration = value.strip
          when "idempotency"     then second_run = value.strip == "true"
          when "diff"            then diff = value.strip == "true"
          when "reference cores" then cores = value.split(',').map(&.strip)
          when "connections"     then connections = value.split(',').map(&.strip)
          end
        end
      end
      {modes: modes, duration: duration, second_run: second_run, diff: diff, cores: cores, connections: connections}
    end

    def rates : Array(Rate)
      rates_from(result_lines)
    end

    # Per module AND per host image: a distro-polymorphic module is run on
    # both, and a Rocky-only failure would be invisible in a merged rate.
    private def rates_from(lines : Array(ResultLine)) : Array(Rate)
      groups = Hash({String, String}, Array(ResultLine)).new do |hash, key|
        hash[key] = [] of ResultLine
      end

      lines.each do |line|
        next if line.errored?
        # Replay rows are one row per case, not per module; the corpus
        # section reports their identity counts.
        next if line.corpus?

        groups[{line.module_name, line.profile}] << line
      end

      groups.map do |(module_name, profile), entries|
        Rate.new(module_name, profile, entries.count(&.masked_identical), entries.size)
      end.sort_by! { |rate| {rate.module_name, rate.profile} }
    end

    # Copy-paste repro for a single divergent playbook: `run` accepts a
    # playbook file path directly and re-runs it in a fresh host pair. The
    # backend must be one that can host the playbook's module at all - a
    # database or container module needs the microVM path, and sending it to
    # podman would "reproduce" nowhere.
    def self.repro_command(playbook_path : String, module_names : Array(String) = [] of String,
                           mode : String? = nil, run : Int32 = 1, diff : Bool = true,
                           user : String = "root", umask : String = DEFAULT_UMASK,
                           hosts : Int32 = 1,
                           env : Hash(String, String) = {} of String => String,
                           limit : String = "off",
                           core_version : String? = nil,
                           connection : String = "local") : String
      backend = MicrovmBackend.microvm_only?(module_names) ? "--run-on-mixed" : "--run-on-podman"
      command = "krikri-playbook-generator run #{playbook_path} #{backend} --results-dir /tmp/kpg-repro"
      command += " --modes #{mode}" if mode && mode.in?(%w[check real])
      # Local rows ran as the invoking account, which the repro's isolated
      # backend cannot switch to; only the provisioned nonroot profile is
      # meaningful to pin.
      command += " --user-profile nonroot" if user == "nonroot"
      command += " --umask #{umask}"
      # A multi-host row only reproduces on an inventory with that many
      # hosts; a one-host row is the default and stays unpinned.
      command += " --hosts #{hosts}" if hosts > 1
      # A limit row contacts (or deliberately avoids) a different host set;
      # pinning the symbol keeps that shape, including `--limit none`.
      command += " --limit #{limit}" unless limit == "off"
      command = pin_option(command, "--connection", connection, "local")
      # A reference-core row only reproduces against that engine version.
      if core_version && core_version != KrikriPlaybookGenerator::DEFAULT_ANSIBLE_CORE_VERSION
        command += " --reference-core-version #{core_version}"
      end
      command += " --no-second-run" if run <= 1
      command += " --no-diff" unless diff
      # An env-var play keyword lives only in the sidecar, so the repro has
      # to export it itself or it would rerun a different playbook.
      prefix = env.map { |name, value| "#{name}=#{Process.quote(value)}" }.join(" ")
      prefix.empty? ? command : "#{prefix} #{command}"
    end

    # Adds a flag/value pair unless it is the default; separate so the
    # repro builder stays under ameba's complexity limit.
    private def self.pin_option(command : String, flag : String, value : String, default : String) : String
      value == default ? command : "#{command} #{flag} #{value}"
    end

    private def result_lines : Array(ResultLine)
      collected = [] of ResultLine

      skipped = 0
      each_results_line do |line|
        parsed = begin
          JSON.parse(line).as_h?
        rescue JSON::ParseException
          skipped += 1
          nil
        end
        next unless parsed

        result = parse_result_line(parsed)
        collected << result if result
      end

      STDERR.puts "warning: skipped #{skipped} malformed results.jsonl line(s)" if skipped.positive?
      collected
    end

    private def parse_result_line(parsed : Hash(String, JSON::Any)) : ResultLine?
      module_name = parsed["module"]?.try(&.as_s?)
      return unless module_name

      # A skipped replay case has no playbook (nothing ran); its case
      # directory is what the report names instead.
      playbook = parsed["playbook"]?.try(&.as_s?)
      playbook ||= parsed["corpus_dir"]?.try(&.as_s?)
      return unless playbook

      mutations = parse_mutations(parsed)

      masked_diff = parse_masked_diff(parsed)
      divergent = bool_field(parsed, "divergent")
      masked_identical, state_divergent, state_signature, state_diff = parse_state_fields(parsed, divergent)
      check_mode_mutated = bool_field(parsed, "check_mode_mutated")
      check_mode_diff = string_field(parsed, "check_mode_diff", "")
      leftover_temps = string_field(parsed, "leftover_temps", "")

      ResultLine.new(
        playbook, module_name,
        string_field(parsed, "mode", RunMode::Real.label),
        parsed["run"]?.try(&.as_i?) || 1,
        string_field(parsed, "user", UserProfile::Root.label),
        string_field(parsed, "umask", DEFAULT_UMASK),
        parse_hosts(parsed),
        string_field(parsed, "limit", "off"),
        string_field(parsed, "profile", "debian"),
        string_field(parsed, "connection", "local"),
        parse_env(parsed),
        bool_field(parsed, "chaos"),
        divergent,
        result_signature(masked_diff, parsed),
        bool_field(parsed, "ansible_failed"),
        parsed["ansible_error"]?.try(&.as_s?),
        mutations,
        parse_error(parsed),
        masked_diff,
        masked_identical,
        state_divergent,
        state_signature,
        state_diff,
        check_mode_mutated,
        check_mode_diff,
        HostState.check_mode_signature(check_mode_diff),
        leftover_temps,
        parse_library_target(parsed),
        parse_library_source(parsed),
        parse_core_version(parsed),
        parsed["corpus_status"]?.try(&.as_s?),
        parsed["corpus_reason"]?.try(&.as_s?),
        string_field(parsed, "corpus_dir", ""),
        parse_drift_diff(parsed)
      )
    end

    private def string_field(parsed : Hash(String, JSON::Any), key : String, default : String) : String
      parsed[key]?.try(&.as_s?) || default
    end

    private def bool_field(parsed : Hash(String, JSON::Any), key : String) : Bool
      parsed[key]?.try(&.as_bool?) || false
    end

    private def parse_mutations(parsed : Hash(String, JSON::Any)) : Array(MutationEntry)
      parsed["mutations"]?.try(&.as_a?).try do |entries|
        entries.compact_map do |entry|
          entry_hash = entry.as_h?
          next unless entry_hash

          option = entry_hash["option"]?.try(&.as_s?)
          kind = entry_hash["kind"]?.try(&.as_s?)
          MutationEntry.new(option, kind) if option && kind
        end
      end || [] of MutationEntry
    end

    # A null error field means the run did not error.
    private def parse_error(parsed : Hash(String, JSON::Any)) : String?
      error_field = parsed["error"]?
      errored = error_field ? !error_field.raw.nil? : false
      errored ? error_field.try(&.as_s?) : nil
    end

    # The ansible-vs-recording diff a `drifted` replay row carries beside the
    # engine-vs-engine one.
    private def parse_drift_diff(parsed : Hash(String, JSON::Any)) : String
      parsed.dig?("diff", "drift").try(&.as_s?) || ""
    end

    # The target a generated library/ probe imports or exercises; nil for
    # every scanned-module row (including legacy lines).
    private def parse_library_target(parsed : Hash(String, JSON::Any)) : String?
      entry = parsed["library"]?.try(&.as_h?)
      return unless entry

      entry["target"]?.try(&.as_s?)
    end

    private def parse_library_source(parsed : Hash(String, JSON::Any)) : String?
      entry = parsed["library"]?.try(&.as_h?)
      return unless entry

      entry["source"]?.try(&.as_s?)
    end

    # The reference core a row compared against; legacy lines predate the
    # axis and are the default.
    private def parse_core_version(parsed : Hash(String, JSON::Any)) : String
      parsed["core_version"]?.try(&.as_s?) || KrikriPlaybookGenerator::DEFAULT_ANSIBLE_CORE_VERSION
    end

    # A legacy line predates the host-count axis and is one host.
    private def parse_hosts(parsed : Hash(String, JSON::Any)) : Int32
      parsed["hosts"]?.try(&.as_i?) || 1
    end

    # The play-level keyword a row ran with through the environment
    # (ANSIBLE_STRATEGY / ANSIBLE_FORKS); a play-key variant has none.
    private def parse_env(parsed : Hash(String, JSON::Any)) : Hash(String, String)
      result = {} of String => String
      parsed["env"]?.try(&.as_h?).try do |entries|
        entries.each do |name, value|
          result[name] = value.as_s if value.as_s?
        end
      end
      result
    end

    private def parse_state_fields(parsed : Hash(String, JSON::Any),
                                   divergent : Bool) : {Bool, Bool, String?, String}
      # Legacy lines predate the state oracle, so their divergence can only
      # have come from the printed output.
      masked_identical = parsed["masked_identical"]?.try(&.as_bool?) || !divergent
      state_divergent = parsed["state_divergent"]?.try(&.as_bool?) || false
      state_diff = parsed["state_diff"]?.try(&.as_s?) || ""
      {masked_identical, state_divergent, parse_state_signature(state_diff, parsed), state_diff}
    end

    # Recompute a state signature from the stored diff, same reasoning as
    # result_signature; the stored one is the fallback when there is no diff.
    private def parse_state_signature(state_diff : String, parsed : Hash(String, JSON::Any)) : String?
      stored = parsed["state_signature"]?.try(&.as_s?)
      return stored if state_diff.empty?

      HostState.signature(state_diff) || stored
    end

    # Recompute the signature from the stored masked diff rather than
    # trusting the stored one: signature-shaping rules evolve (e.g.
    # unsupported-parameter name normalization), and recomputing lets
    # already-collected results benefit without re-running them. The
    # stored signature is only a fallback for lines with no diff.
    private def result_signature(masked_diff : String, parsed : Hash(String, JSON::Any)) : String?
      ByteDiff.signature(masked_diff) || parsed["signature"]?.try(&.as_s?)
    end

    private def parse_masked_diff(parsed : Hash(String, JSON::Any)) : String
      parsed.dig?("diff", "masked").try(&.as_s?) || ""
    end

    # A truncated final line (e.g. a batch killed mid-write) is skipped
    # and reported, not fatal: one bad line shouldn't sink the whole
    # report over the results that did parse.
    private def each_results_line(& : String ->) : Nil
      results_path = File.join(@results_dir, "results.jsonl")
      unless File.exists?(results_path)
        raise TriageError.new("no results.jsonl under #{@results_dir.inspect} - run `run` first")
      end

      File.each_line(results_path) do |line|
        yield line unless line.blank?
      end
    end
  end
end
