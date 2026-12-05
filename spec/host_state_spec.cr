require "./spec_helper"
require "../src/krikri_playbook_generator/host_state"

module KrikriPlaybookGenerator
  describe HostState do
    def baseline : String
      <<-SNAP
        #boot
        boot-1
        #files
        d\t0\t0\t755\t4096\t/tmp/kpg-work
        f\t0\t0\t644\t100\t/etc/passwd
        f\t0\t0\t644\t100\t/etc/group
        #hashes
        h1  /etc/passwd
        h2  /etc/group
        #packages
        bash\t5.2
        #units
        cron.service
        #ports
        /proc/net/tcp\t0100007F:1F90
        SNAP
    end

    it "parses sections and canonicalizes their order" do
      first = HostState::Snapshot.parse(baseline)
      refute_nil(first)
      snapshot = first.as(HostState::Snapshot)
      shuffled = HostState::Snapshot.parse("#ports\n/proc/net/tcp\t0100007F:1F90\n#boot\nboot-1\n" \
                                           "#files\nf\t0\t0\t644\t100\t/etc/group\nf\t0\t0\t644\t100\t/etc/passwd\n" \
                                           "d\t0\t0\t755\t4096\t/tmp/kpg-work\n#hashes\nh2  /etc/group\nh1  /etc/passwd\n" \
                                           "#packages\nbash\t5.2\n#units\ncron.service\n")
      refute_nil(shuffled)
      assert_equal(snapshot.canonical, shuffled.as(HostState::Snapshot).canonical)
      assert_equal(snapshot.digest, shuffled.as(HostState::Snapshot).digest)
      assert_equal(["f\t0\t0\t644\t100\t/etc/passwd", "f\t0\t0\t644\t100\t/etc/group"],
        snapshot["files"][1..])
    end

    it "keeps every section a truncated snapshot did arrive with" do
      snapshot = HostState::Snapshot.parse("#boot\nboot-1\n#files\nf\t0\t0\t644\t1\t/etc/x\n")
      refute_nil(snapshot)
      assert_equal(["boot-1"], snapshot.as(HostState::Snapshot)["boot"])
      assert_equal([] of String, snapshot.as(HostState::Snapshot)["packages"])
      assert_nil(HostState::Snapshot.parse("not a snapshot"))
    end

    it "reports the deltas a module leaves behind, not the whole host" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(baseline
        .sub("f\t0\t0\t644\t100\t/etc/passwd", "f\t0\t0\t600\t100\t/etc/passwd")
        .sub("h1  /etc/passwd", "h9  /etc/passwd")
        .sub("f\t0\t0\t644\t100\t/etc/group", "f\t1000\t0\t644\t100\t/etc/group\nf\t0\t0\t644\t7\t/tmp/kpg-work/leftover")
        .sub("/proc/net/tcp\t0100007F:1F90", "/proc/net/tcp\t0100007F:1F90\n/proc/net/tcp\t0100007F:0050")
        .sub("cron.service", "cron.service\nsshd.service")
        .sub("bash\t5.2", "bash\t5.2\ncurl\t8.0")).as(HostState::Snapshot)

      changes = HostState.changes(before_snapshot, after)
      assert_includes(changes, "file\tchanged\tf\t0\t0\t644\t100\t/etc/passwd\tf\t0\t0\t600\t100\t/etc/passwd")
      assert_includes(changes, "file\tchanged\tf\t0\t0\t644\t100\t/etc/group\tf\t1000\t0\t644\t100\t/etc/group")
      assert_includes(changes, "hash\tchanged\th1  /etc/passwd\th9  /etc/passwd")
      assert_includes(changes, "package\tadded\tcurl\t8.0")
      assert_includes(changes, "unit\tadded\tsshd.service")
      assert_includes(changes, "port\tadded\t/proc/net/tcp\t0100007F:0050")
      assert_includes(changes, "file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover")
      assert_equal(changes, changes.sort)
    end

    it "reports a reboot as one stable line" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      rebooted = HostState::Snapshot.parse(baseline.sub("boot-1", "boot-2")).as(HostState::Snapshot)
      assert_equal(["boot\trebooted"], HostState.changes(before_snapshot, rebooted))
    end

    it "sees no change when both snapshots are the same" do
      snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      assert_equal([] of String, HostState.changes(snapshot, snapshot))
      assert_equal("", HostState.diff([] of String, [] of String))
      assert_nil(HostState.signature(""))
    end

    it "diffs one engine's changes against the other's" do
      ansible = ["file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover"]
      krikri = [] of String
      diff = HostState.diff(ansible, krikri)
      assert_includes(diff, "-file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover")
      signature = HostState.signature(diff)
      refute_nil(signature)
      assert(signature.as(String).starts_with?("state:"))
      other = HostState.signature(HostState.diff(
        ["file\tadded\tf\t0\t0\t600\t9\t/tmp/kpg-work/other"], krikri))
      assert_equal(signature, other)
    end

    it "hashes versionlock.list without dnf's wall-clock comment, and only that path" do
      script = HostState::SNAPSHOT_SCRIPT
      assert_includes(script, "-path #{HostState::VERSIONLOCK} -prune")
      assert_includes(script, "sed '/^[[:space:]]*#/d' #{HostState::VERSIONLOCK}")
      # A real content difference of that file is still a state difference: the
      # hash line is not masked away.
      before = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      line = "hash\tchanged\t#{before}  #{HostState::VERSIONLOCK}\t#{before}  #{HostState::VERSIONLOCK}"
      assert_equal([line], HostState.masked_changes([line]))
    end

    it "hashes crontab spool files without cron's install header, and only that line" do
      script = HostState::SNAPSHOT_SCRIPT
      assert_includes(script, "-path #{HostState::CRONTAB_ROOT} -prune")
      assert_includes(script, "find #{HostState::CRONTAB_ROOT} -xdev -type f")
      assert_includes(script, "sed '/^# (.* installed on .*)$/d' \"$kpg_crontab\"")

      # Two installs of the same job at different moments carry a different
      # temp file name and date in that one header line; stripping only it
      # makes them hash equal, while a different job body still hashes apart.
      job = ->(temp : String, installed : String, value : String) do
        "# DO NOT EDIT THIS FILE - edit the master and reinstall.\n" \
        "# (#{temp} installed on #{installed})\n" \
        "# (Cron version -- $Id: crontab.c,v 2.13 1994/01/17 03:20:37 vixie Exp $)\n" \
        "MAILTO=x\nFOO=#{value}\n"
      end
      stripped = ->(body : String) do
        Digest::SHA256.hexdigest(body.each_line.reject(&.matches?(/^# \(.* installed on .*$/)).join)
      end
      first = job.call("/tmp/crontab.aa11bb22", "Tue Dec  1 15:00:56 2026", "bar")
      second = job.call("/tmp/crontab.zz99yy88", "Wed Dec  2 08:11:02 2026", "bar")
      refute_equal(first, second)
      assert_equal(stripped.call(first), stripped.call(second))
      refute_equal(stripped.call(first), stripped.call(job.call("/tmp/crontab.aa11bb22", "Tue Dec  1 15:00:56 2026", "baz")))
    end

    it "masks run-to-run socket churn before an engine's changes are diffed" do
      ansible = ["port\tremoved\t/proc/net/udp\t00000000:B80C"]
      krikri = ["port\tremoved\t/proc/net/udp\t00000000:8B2C"]
      assert_equal("", HostState.diff(ansible, krikri))
      # A real listener on a fixed port still shows up as a difference.
      refute_equal("", HostState.diff(["port\tadded\t/proc/net/udp\t00000000:0035"], [] of String))
    end

    it "re-sorts after masking, so an already-masked volatile digest is not an ordering diff" do
      # Each engine image seeds its own svn repo (random UUID), so the hash line
      # for .svn/wc.db carries a different digest on each side and, sorted on raw
      # text, lands in a different slot (issue #2356).
      low = "hash\tadded\ta0b1c2d3e4f5061728394a5b6c7d8e9f00112233445566778899aabbccddeeff  /tmp/kpg-work/svnco/.svn/wc.db"
      high = "hash\tadded\tf0e1d2c3b4a5968778695a4b3c2d1e0f00112233445566778899aabbccddeeff  /tmp/kpg-work/svnco/.svn/wc.db"
      entries = "hash\tadded\ta1fb50e6c86fae1679ef3351296fd6713411a08cf8dd1790a4fd05fae8688164  /tmp/kpg-work/svnco/.svn/entries"
      refute_equal([low, entries], [entries, high])
      assert_equal("", HostState.diff([low, entries], [entries, high]))
      # A real difference at another path still shows up.
      refute_equal("", HostState.diff([low, entries], [high]))
    end

    it "judges a check-mode run on its masked delta, so socket churn is not a mutation" do
      churn = ["port\tremoved\t/proc/net/udp\t00000000:B80C"]
      assert_equal([] of String, HostState.masked_changes(churn))
      real = ["file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover"]
      assert_equal(real, HostState.masked_changes(real))
    end

    it "snapshots the documented roots and excludes per-host files" do
      script = HostState::SNAPSHOT_SCRIPT
      HostState::ROOTS.each { |root| assert_includes(script, root) }
      HostState::EXCLUDED_PATHS.each { |path| assert_includes(script, path) }
      refute_includes(script, "ROOTS;")
      refute_includes(script, "EXCLUDE_PREDICATE")
      assert_includes(script, "${Package}\\t${Version}\\n")
      assert_includes(script, "%{NAME}\\t%{VERSION}-%{RELEASE}\\n")
      assert_includes(script, "\\( -path /etc/hostname")
    end

    it "covers both identity homes and excludes each home's control-side state" do
      assert_equal(["/root", "/home/kpg"], HostState::HOME_ROOTS)
      excluded = %w[.ansible .cache .ssh/known_hosts kpg-venv .sudo_as_admin_successful]
      HostState::HOME_ROOTS.each do |home|
        assert_includes(HostState::ROOTS, home)
        assert_includes(HostState::TEMP_ROOTS, home)
        assert_includes(HostState::SNAPSHOT_SCRIPT, home)
        excluded.each do |suffix|
          path = File.join(home, suffix)
          assert_includes(HostState::EXCLUDED_PATHS, path)
          assert_includes(HostState::CHECK_MODE_IGNORED_PATHS, path)
        end
      end
    end

    it "scans the staging-file prefixes in their own temp section" do
      script = HostState::SNAPSHOT_SCRIPT
      assert_equal(HostState::ROOTS + %w[/tmp], HostState::TEMP_ROOTS)
      assert_includes(script, "#temps")
      HostState::TEMP_PATTERNS.each { |pattern| assert_includes(script, pattern) }
      refute_includes(script, "TEMP_PREDICATE")
      refute_includes(script, "KPG_TEMP_ROOTS")
    end

    it "reports a leftover staging file as one temp change, not a file change" do
      temp = "f\t/tmp/kpg-work/.krikri-playbook-copy-abc.tmp"
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(
        baseline.sub("#packages\n", "#temps\n#{temp}\n#packages\n")).as(HostState::Snapshot)

      assert_equal(["temp\tadded\t#{temp}"], HostState.changes(before_snapshot, after))
      assert_equal([temp], HostState.leftover_temps(before_snapshot, after))
      assert_equal([] of String, HostState.leftover_temps(before_snapshot, before_snapshot))
      assert_equal([] of String, HostState.leftover_temps(after, before_snapshot))
      assert_nil(HostState.leftover_temps(nil, after))
      assert_equal("/tmp/kpg-work/.krikri-playbook-copy-abc.tmp", HostState.temp_path(temp))
    end

    it "finds nothing to report when a check-mode run left the host alone" do
      snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      assert_equal([] of String, HostState.check_mode_changes(snapshot, snapshot))
      assert_nil(HostState.check_mode_changes(nil, snapshot))
      assert_nil(HostState.check_mode_changes(snapshot, nil))
    end

    it "reports what a check-mode run changed, including two engines agreeing" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(baseline
        .sub("f\t0\t0\t644\t100\t/etc/passwd", "f\t0\t0\t600\t100\t/etc/passwd")
        .sub("bash\t5.2", "bash\t5.2\ncurl\t8.0")
        .sub("cron.service", "cron.service\nsshd.service")).as(HostState::Snapshot)

      changes = HostState.check_mode_changes(before_snapshot, after)
      refute_nil(changes)
      assert_includes(changes.as(Array(String)), "package\tadded\tcurl\t8.0")
      assert_includes(changes.as(Array(String)), "unit\tadded\tsshd.service")
      assert_includes(changes.as(Array(String)),
        "file\tchanged\tf\t0\t0\t644\t100\t/etc/passwd\tf\t0\t0\t600\t100\t/etc/passwd")
    end

    it "does not treat the SSH transport's socket dir as a leftover temp" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(baseline
        .sub("#temps\n", "#temps\nd\t/tmp/.krikri-playbook-ssh\n")).as(HostState::Snapshot)

      assert_equal([] of String, HostState.leftover_temps(before_snapshot, after))
    end

    it "ignores SSH controller bookkeeping in check mode" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(baseline
        .sub("cron.service", "cron.service\nsshd.service")
        .sub("#files\n", "#files\nf\t0\t0\t644\t42\t/root/.ssh/known_hosts\n")).as(HostState::Snapshot)

      changes = HostState.check_mode_changes(before_snapshot, after)
      refute_nil(changes)
      assert_equal(["unit\tadded\tsshd.service"], changes)
      assert(HostState.check_mode_ignored?("file\tadded\tf\t0\t0\t644\t42\t/root/.ssh/known_hosts"))
    end

    it "ignores the engines' documented control-side keepers in check mode" do
      before_snapshot = HostState::Snapshot.parse(baseline).as(HostState::Snapshot)
      after = HostState::Snapshot.parse(baseline
        .sub("cron.service", "cron.service\nsshd.service")
        .sub("#hashes\n", "#hashes\nh3  /root/.ansible/tmp/staged\n")).as(HostState::Snapshot)

      changes = HostState.check_mode_changes(before_snapshot, after)
      refute_nil(changes)
      assert_equal(["unit\tadded\tsshd.service"], changes)
      assert(HostState.check_mode_ignored?("hash\tadded\th3  /root/.ansible/tmp/staged"))
      refute(HostState.check_mode_ignored?("file\tadded\tf\t0\t0\t644\t7\t/root/.ansiblex"))
    end

    it "signs a check-mode mutation by the engine that made it" do
      krikri = "krikri:\n+ krikri: file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover\n"
      signature = HostState.check_mode_signature(krikri)
      refute_nil(signature)
      assert(signature.as(String).starts_with?("check-mode:"))
      other = HostState.check_mode_signature(
        "krikri:\n+ krikri: file\tadded\tf\t0\t0\t600\t9\t/tmp/kpg-work/other\n")
      assert_equal(signature, other)
      ansible = HostState.check_mode_signature(
        "ansible:\n+ ansible: file\tadded\tf\t0\t0\t644\t7\t/tmp/kpg-work/leftover\n")
      refute_equal(signature, ansible)
      assert_nil(HostState.check_mode_signature(""))
    end

    it "only calls a run successful when it neither failed nor timed out" do
      ok = HostState::Observation.new(Cmd::Result.new(0, "ok", ""))
      assert(HostState.succeeded?(ok))
      refute(HostState.succeeded?(HostState::Observation.new(Cmd::Result.new(2, "ok", ""))))
      refute(HostState.succeeded?(HostState::Observation.new(Cmd::Result.new(0, "ok", "", true))))
      refute(HostState.succeeded?(HostState::Observation.new(
        Cmd::Result.new(0, "fatal: [target]: FAILED! => boom", ""))))
    end
  end
end
