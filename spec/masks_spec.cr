require "./spec_helper"
require "../src/krikri_playbook_generator/fixtures"
require "../src/krikri_playbook_generator/masks"

module KrikriPlaybookGenerator
  describe ByteDiff do
    it "masks the real ansible discovered-Python WARNING line on both sides" do
      text = "PLAY [x]\n[WARNING]: Host 'target' is using the discovered Python interpreter at /usr/bin/python3.12, but future installation of another Python interpreter could change this.\nok: done\n"
      masked = ByteDiff.mask(text)
      refute(masked.includes?("discovered Python interpreter"))
      assert(masked.includes?("PLAY [x]"))
      assert(masked.includes?("ok: done"))
    end

    it "drops real ansible's own Python cryptography DSA warning, and nothing else" do
      warning = "/usr/local/lib/python3.13/dist-packages/ansible/_internal/_ssh/_ssh_agent.py:18: CryptographyDeprecationWarning: DSA is deprecated and support will be removed in a future release. Use a more modern signature algorithm.\n  from cryptography.hazmat.primitives.asymmetric.dsa import (\n"
      rest = "[WARNING]: Deprecation warnings can be disabled by setting `deprecation_warnings=False` in ansible.cfg.\nfatal: [t]: FAILED! => {\"msg\": \"x\"}\n"
      masked = ByteDiff.mask(warning + rest)
      refute(masked.includes?("CryptographyDeprecationWarning"))
      assert_equal(ByteDiff.mask(rest), masked)

      # another cryptography message or another warning stays raw
      blowfish = warning.sub("DSA is deprecated and support will be removed in a future release. Use a more modern signature algorithm.", "Blowfish has been deprecated")
      assert(ByteDiff.mask(blowfish).includes?("CryptographyDeprecationWarning"))
      other = "[WARNING]: something a playbook can see\n"
      assert(ByteDiff.mask(other).includes?("something a playbook can see"))

      # the message without its import source line is not a match
      alone = warning.lines.first
      assert(ByteDiff.mask(alone).includes?("DSA is deprecated"))

      # the playbook's own lines still differ
      refute_equal(ByteDiff.mask(warning + rest), ByteDiff.mask(warning + rest.sub("FAILED", "ok")))
    end

    it "masks the per-engine host address in the SSH known_hosts warning" do
      a = %(Warning: Permanently added '[127.90.1.1]:2422' (ED25519) to the list of known hosts.\n)
      b = %(Warning: Permanently added '[127.90.1.2]:2422' (ED25519) to the list of known hosts.\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("'<HOST>' (ED25519) to the list of known hosts"))

      # the key type and the warning itself must still differ
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("ED25519", "RSA")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("known hosts", "known host")))
    end

    it "masks only the lone discovered_interpreter_python key in a fatal JSON dump" do
      with_key = %(fatal: [t]: FAILED! => {"ansible_facts": {"discovered_interpreter_python": "/usr/bin/python3.13"}, "changed": false, "msg": "x"}\n)
      without = %(fatal: [t]: FAILED! => {"changed": false, "msg": "x"}\n)
      assert_equal(ByteDiff.mask(without), ByteDiff.mask(with_key))

      other = %(fatal: [t]: FAILED! => {"ansible_facts": {"other": 1}, "changed": false}\n)
      assert(ByteDiff.mask(other).includes?(%("ansible_facts": {"other": 1})))
    end

    it "masks the 8 random characters of a tempfile mkstemp name, and nothing else" do
      a = %(msg: [Errno 2] No such file or directory: '/work/78/ansible.qgfgwzyx.txt'\n)
      b = %(msg: [Errno 2] No such file or directory: '/work/78/ansible.abc12_09.txt'\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))

      # a different directory, prefix or suffix must still differ
      other_suffix = %(msg: [Errno 2] No such file or directory: '/work/78/ansible.qgfgwzyx.cfg'\n)
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(other_suffix))
      custom_prefix = %(msg: [Errno 2] No such file or directory: '/work/78/pre_qgfgwzyx.txt'\n)
      # a custom prefix is deterministic and stays; only the random 8 chars go
      assert(ByteDiff.mask(custom_prefix).includes?("pre_<RND>.txt"))
    end

    it "sorts the invalid-option list of include_role (random Python set order in real)" do
      a = %(msg: Invalid options for ansible.builtin.include_role: vars_from_bogus,apply_bogus,name_bogus\n)
      b = %(msg: Invalid options for ansible.builtin.include_role: apply_bogus,name_bogus,vars_from_bogus\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      # different membership must still differ
      c = %(msg: Invalid options for ansible.builtin.include_role: apply_bogus,name_bogus\n)
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(c))
    end

    it "masks the random mkstemp characters of a custom-prefix tempfile name" do
      a = %(msg: [Errno 2] No such file or directory: '77/tmp_f673j131.txt'\n)
      b = %(msg: [Errno 2] No such file or directory: '77/tmp_52amfxwl.txt'\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(b.sub("77/", "/work/77/")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("tmp_", "pre_")))
    end

    it "masks the random mkstemp characters after a numeric or empty prefix" do
      a = %(msg: [Errno 2] No such file or directory: '/work/30/92li3lyz4e.txt'\n)
      b = %(msg: [Errno 2] No such file or directory: '/work/30/92ka3ewei0.txt'\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(b.sub("92", "93")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(b.sub("/30/", "/31/")))
    end

    it "masks the random mkstemp name of a tempfile's state change, and nothing else" do
      a_file = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/ansible.awr66xzg.tmp\n"
      b_file = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/ansible.modpmene.tmp\n"
      assert_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file))
      assert_includes(ByteDiff.mask(a_file), "/tmp/kpg-work/ansible.<RND>.tmp")

      a_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/ansible.awr66xzg.tmp\n"
      b_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/ansible.modpmene.tmp\n"
      assert_equal(ByteDiff.mask(a_hash), ByteDiff.mask(b_hash))

      # a different directory, size, suffix or hash is a real difference
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub("/tmp/kpg-work/", "/tmp/elsewhere/")))
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub("\t0\t/tmp", "\t1\t/tmp")))
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub(".tmp", ".cfg")))
      refute_equal(ByteDiff.mask(a_hash), ByteDiff.mask(b_hash.sub("e3b0", "e3b1")))
      # a file only one engine created stays a divergent line
      refute_equal("", ByteDiff.mask(a_file))
      # a path component that is not the mkstemp shape is untouched
      [
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/ansible.txt\n",
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/ansible.builtin.tempfile\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }
    end

    it "masks the random mkstemp characters of a custom-prefix tempfile's state change" do
      a_file = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/tmp_ygp563av.tmp\n"
      b_file = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/tmp_1ywlj3zf.tmp\n"
      assert_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file))
      assert_includes(ByteDiff.mask(a_file), "/tmp/kpg-work/tmp_<RND>.tmp")

      # the other prefix the overrides data draws, and the .txt suffix
      a_kpg = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/kpg.qgfgwzyx.txt\n"
      b_kpg = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/kpg.abc12_09.txt\n"
      assert_equal(ByteDiff.mask(a_kpg), ByteDiff.mask(b_kpg))
      assert_includes(ByteDiff.mask(a_kpg), "/tmp/kpg-work/kpg.<RND>.txt")

      # no suffix at all: the module was run without one (issue #2357)
      a_bare = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/kpg.l28fgp7_\n"
      b_bare = "file\tadded\tf\t0\t0\t600\t0\t/tmp/kpg-work/kpg.vmfj1tro\n"
      assert_equal(ByteDiff.mask(a_bare), ByteDiff.mask(b_bare))
      assert_includes(ByteDiff.mask(a_bare), "/tmp/kpg-work/kpg.<RND>")
      a_bare_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/kpg.l28fgp7_\n"
      b_bare_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/kpg.vmfj1tro\n"
      assert_equal(ByteDiff.mask(a_bare_hash), ByteDiff.mask(b_bare_hash))
      refute_equal(ByteDiff.mask(a_bare), ByteDiff.mask(b_bare.sub("/tmp/kpg-work/", "/tmp/elsewhere/")))
      refute_equal(ByteDiff.mask(b_bare), ByteDiff.mask(b_bare.sub("kpg.", "tmp_")))
      refute_equal(ByteDiff.mask(a_bare_hash), ByteDiff.mask(b_bare_hash.sub("e3b0", "e3b1")))
      # a name with the prefix but not 8 random characters stays raw
      ["file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/kpg.l28fgp7\n",
       "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/kpg.l28fgp7_x\n"].each do |line|
        assert_equal(line, ByteDiff.mask(line))
      end

      a_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/tmp_ygp563av.tmp\n"
      b_hash = "hash\tadded\te3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  /tmp/kpg-work/tmp_1ywlj3zf.tmp\n"
      assert_equal(ByteDiff.mask(a_hash), ByteDiff.mask(b_hash))

      # a different directory, prefix, size, suffix or hash is a real difference
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub("/tmp/kpg-work/", "/tmp/elsewhere/")))
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub("tmp_", "kpg.")))
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub("\t0\t/tmp", "\t1\t/tmp")))
      refute_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file.sub(".tmp", ".cfg")))
      refute_equal(ByteDiff.mask(a_hash), ByteDiff.mask(b_hash.sub("e3b0", "e3b1")))
      # a file only one engine created stays a divergent line
      refute_equal("", ByteDiff.mask(a_file))
      # a name that is not the mkstemp shape is untouched
      [
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/tmp_.tmp\n",
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/tmp_abcdefghi.txt\n",
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/kpg.txt\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }
    end

    it "masks which wrong-typed string option include_role reports first (random set order)" do
      a = %([ERROR]: Expected a string for tasks_from but got <class 'x'> instead\n)
      b = %([ERROR]: Expected a string for vars_from but got <class 'x'> instead\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("'x'", "'y'")))
    end

    it "sorts the per-process set order of convert_bool's valid-boolean list" do
      a = %(msg: The value 'x' is not a valid boolean. Valid booleans include: 0, '1', 'on', 1, 'yes'\n)
      b = %(msg: The value 'x' is not a valid boolean. Valid booleans include: 'yes', 1, 0, 'on', '1'\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert_includes(ByteDiff.mask(a), "Valid booleans include: '1', 'on', 'yes', 0, 1")
      # only the order is noise: membership and quoting are part of the message
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("'yes'", "'maybe'")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(", 1,", ", '1',")))
      # a JSON fatal line's closing "} is not a member and must stay put
      json = %(fatal: [t]: FAILED! => {"msg": "Valid booleans include: 'y', 1, 0"}\n)
      assert_includes(ByteDiff.mask(json), %("Valid booleans include: 'y', 0, 1"}))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("boolean. Valid", "boolean.  Valid")))
    end

    it "masks the per-process set order of filesystem's fstype choices list" do
      a = %(msg: Task failed: Module failed: value of fstype must be one of: vfat, reiserfs, ufs, ext4, ocfs2, lvm, xfs, btrfs, swap, f2fs, ext3, ext2, bcachefs, ext4dev, got: 43\n)
      b = %(msg: Task failed: Module failed: value of fstype must be one of: btrfs, ext4, xfs, bcachefs, ext3, lvm, reiserfs, ocfs2, f2fs, ext2, ext4dev, swap, vfat, ufs, got: 43\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      # the `got:` tail and the surrounding text must still match
      assert(ByteDiff.mask(a).includes?("<FSTYPE-SET-ORDER>, got: 43"))
      # a different bad value must still differ
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("got: 43", "got: 44")))
      # non-filesystem choice lists are not touched
      untouched = %(msg: value of state must be one of: present, absent, got: bogus\n)
      assert_equal(untouched, ByteDiff.mask(untouched))
    end

    it "sorts the per-container mount order of mount_facts' repeat-mounts warning" do
      a = %([WARNING]: mount_facts: ignoring repeat mounts in the following sources: /etc/mtab (['/dev/random', '/etc/resolv.conf', '/etc/hostname', '/etc/hosts', '/dev/zero']). You can disable this warning by configuring the 'include_aggregate_mounts' option as True or False.\n)
      c = %([WARNING]: mount_facts: ignoring repeat mounts in the following sources: /etc/mtab (['/dev/random', '/etc/hosts', '/etc/hostname', '/etc/resolv.conf', '/dev/zero']). You can disable this warning by configuring the 'include_aggregate_mounts' option as True or False.\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(c))
      assert_includes(ByteDiff.mask(a), "(['/dev/random', '/dev/zero', '/etc/hostname', '/etc/hosts', '/etc/resolv.conf'])")
      # only the order is noise: membership and every neighbouring field are compared
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("'/dev/zero'", "'/dev/one'")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(", '/dev/zero'", "")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("sources: /etc/mtab", "sources: /proc/mounts")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("as True or False", "as True")))
      # a different list that is not mount_facts' warning is not touched
      untouched = %(msg: ignoring repeat mounts in the following sources: x (['b', 'a'])\n)
      assert_equal(untouched, ByteDiff.mask(untouched))
    end

    it "masks ansible temp dir names and timestamps identically" do
      a = "Using module file /root/.ansible/tmp/ansible-tmp-1727612345.123456-123456789012345/AnsiballZ_copy.py\n"
      b = "Using module file /root/.ansible/tmp/ansible-tmp-1727699999.999999-987654321098765/AnsiballZ_copy.py\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))

      stamped_a = "backup saved as /tmp/kpg-work/out1.txt.4242.2026-09-29@12:00:00.123456~\n"
      stamped_b = "backup saved as /tmp/kpg-work/out1.txt.7777.2030-01-01@03:04:05.6~\n"
      assert_equal(ByteDiff.mask(stamped_a), ByteDiff.mask(stamped_b))
    end

    it "masks the staged source path in copy/template diff headers, and nothing else" do
      a = "--- before\n+++ after: /root/.ansible/tmp/ansible-local-30zo8p_sgn/tmpvmed4a7p/template.j2\n"
      b = "--- before\n+++ after: /root/.ansible/tmp/ansible-local-30dt0urbo6/tmprzqt_r2o/template.j2\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("+++ after: /root/.ansible/tmp/ansible-local-<RND>/tmp<RND>/template.j2"))

      # the diff body and a real work path (which lives under /tmp but not
      # under an ansible-local dir) stay raw
      untouched = "+++ after: /opt/kpg-fixtures/src.txt\n-kpg old\n+kpg new\n/tmp/kpg-work/out1.txt\n"
      assert_equal(untouched, ByteDiff.mask(untouched))
    end

    it "masks assemble's staged temp file at the end of a diff header too" do
      a = "--- before: /tmp/kpg-work/dest-0400.txt\n+++ after: /root/.ansible/tmp/ansible-local-62kea_at1d/tmpo6k3wqta\n"
      b = "--- before: /tmp/kpg-work/dest-0400.txt\n+++ after: /root/.ansible/tmp/ansible-local-62qnbs66b5/tmps8sriwdm\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("+++ after: /root/.ansible/tmp/ansible-local-<RND>/tmp<RND>\n"))

      # the before path and a text file name beside the staging dir stay raw
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("/tmp/kpg-work/dest-0400.txt", "/tmp/kpg-work/other.txt")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("ansible-local-62kea_at1d/tmpo6k3wqta", "ansible-local-62kea_at1d/frag-one.txt")))
    end

    it "masks the random container hostname in missing_required_lib messages only" do
      a = "Failed to import the required Python library (libselinux-python) on 390f31e8df6a's Python /usr/bin/python3.13.\n"
      b = "Failed to import the required Python library (libselinux-python) on f8fe8308b659's Python /usr/bin/python3.13.\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("libselinux-python", "libsemanage-python")))
    end

    it "masks the own-container hostname on the hostname module diff's before line only" do
      a = "--- before\n+++ after\n@@ -1 +1 @@\n-hostname = 390f31e8df6a\n+hostname = kpg-host\n"
      b = "--- before\n+++ after\n@@ -1 +1 @@\n-hostname = f8fe8308b659\n+hostname = kpg-host\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("-hostname = <CONTAINER-HOSTNAME>"))

      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("+hostname = kpg-host", "+hostname = kpg-other")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("-hostname = 390f31e8df6a", "-hostname = keep-me")))
    end

    it "masks the OpenSSL thread-id prefix of queued error lines only" do
      a = "40778CA7BB7F0000:error:0280007E:Diffie-Hellman routines:dh_builtin_genparams:modulus too small:../crypto/dh/dh_gen.c:169:\n"
      b = "80D78C48697F0000:error:0280007E:Diffie-Hellman routines:dh_builtin_genparams:modulus too small:../crypto/dh/dh_gen.c:169:\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("0280007E", "0280007F")))
    end

    it "masks CPython's per-process object address in a urllib3 error, and nothing else" do
      a = %([ERROR]: Task failed: Module failed: Error connecting: Error while fetching server API version: HTTPConnectionPool(host='pbssuu', port=2376): Max retries exceeded with url: /version (Caused by NameResolutionError("<urllib3.connection.HTTPConnection object at 0x742d8a80f6b0>: Failed to resolve 'pbssuu' ([Errno -3] Temporary failure in name resolution)"))\n)
      b = %([ERROR]: Task failed: Module failed: Error connecting: Error while fetching server API version: HTTPConnectionPool(host='pbssuu', port=2376): Max retries exceeded with url: /version (Caused by NameResolutionError("<urllib3.connection.HTTPConnection object at 0x78baba5c8d70>: Failed to resolve 'pbssuu' ([Errno -3] Temporary failure in name resolution)"))\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("object at <ADDR>"))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("host='pbssuu'", "host='pbssuv'")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("[Errno -3]", "[Errno -2]")))
      # a bare 0x literal that is not an object repr keeps its bytes
      untouched = "the option is 0x1f and stays\n"
      assert_equal(untouched, ByteDiff.mask(untouched))
    end

    it "masks the HTTP Date header echoed in uri results, and nothing else" do
      a = %("date": "Tue, 10 Nov 2026 05:22:35 GMT", "elapsed": 0, "url": "http://127.0.0.1:18888/template.j2"}\n)
      b = %("date": "Tue, 10 Nov 2026 05:22:37 GMT", "elapsed": 0, "url": "http://127.0.0.1:18888/template.j2"}\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%("date": "<TIME>")))
      # a different header name or a malformed date is not touched
      untouched = %("expires": "Thu, 01 Jan 1970 00:00:01 GMT"}\n)
      assert_equal(untouched, ByteDiff.mask(untouched))
    end

    it "masks the random mkstemp name in a get_url src result value, and nothing else" do
      a = %("changed": false, "msg": "Destination  does not exist", "src": "/opt/kpg-fixtures/dir/tmpk9f5638a", "url": "http://127.0.0.1:18888/dir/inner.txt"}\n)
      b = %("changed": false, "msg": "Destination  does not exist", "src": "/opt/kpg-fixtures/dir/tmpg4_ofcgt", "url": "http://127.0.0.1:18888/dir/inner.txt"}\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%("src": "/opt/kpg-fixtures/dir/tmp<RND>")))
      # a src that is not a bare no-prefix mkstemp component is not touched
      untouched = %("src": "/opt/kpg-fixtures/dir/inner.txt"}\n)
      assert_equal(untouched, ByteDiff.mask(untouched))
      # the same shape in a non-src JSON key is not touched (issue #1120's
      # mask is anchored on the key so other values keep their bytes)
      other_key = %("dest": "/opt/kpg-fixtures/dir/tmpk9f5638a"}\n)
      assert_equal(other_key, ByteDiff.mask(other_key))
    end

    it "masks the atime/mtime float epoch of a file diff, and nothing else" do
      a = %(@@ -1,4 +1,4 @@\n--    "atime": 1796003380.0599098,\n--    "mtime": 1796003380.0599098,\n+-    "atime": 1796003383.4079587,\n+-    "mtime": 1796003383.4079587,\n      "path": "51",\n)
      b = %(@@ -1,4 +1,4 @@\n--    "atime": 1796003391.0620244,\n--    "mtime": 1796003391.0620244,\n+-    "atime": 1796003399.408637,\n+-    "mtime": 1796003399.408637,\n      "path": "51",\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%("atime": <EPOCH-FLOAT>)))
      assert(ByteDiff.mask(a).includes?(%("mtime": <EPOCH-FLOAT>)))
      # the neighbouring fields and the key name itself still differentiate
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(%("path": "51"), %("path": "52"))))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("atime", "ctime")))
      # an explicit modification_time's whole-second value stays raw, so an
      # engine that failed to apply it is still visible as a gap
      fixed = %("mtime": 1700000000.0,\n)
      assert_equal(fixed, ByteDiff.mask(fixed))
    end

    it "masks a whole-second atime/mtime on the diff's before side, and nothing else" do
      a = %(--- before\n+++ after\n@@ -1,6 +1,6 @@\n {\n-    "atime": 1796003645.0,\n+    "atime": 1796003730.92307,\n     "path": "/tmp/kpg-work/dest-0444.txt",\n}\n)
      b = %(--- before\n+++ after\n@@ -1,6 +1,6 @@\n {\n-    "atime": 1796003728.0,\n+    "atime": 1796003734.099065,\n     "path": "/tmp/kpg-work/dest-0444.txt",\n}\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%(-    "atime": <EPOCH-FLOAT>,)))
      assert(ByteDiff.mask(a).includes?(%(+    "atime": <EPOCH-FLOAT>)))
      # the neighbouring fields and the key name itself still differentiate
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("/tmp/kpg-work/dest-0444.txt", "/tmp/kpg-work/dest-0400.txt")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("atime", "ctime")))
      # an explicit whole-second modification_time on the after side stays raw
      fixed = %(+    "mtime": 1700000000.0,\n)
      assert_equal(fixed, ByteDiff.mask(fixed))
      # a whole-second value in a JSON result (no diff marker) stays raw too
      result = %("atime": 1700000000.0, "path": "/tmp/x"}\n)
      assert_equal(result, ByteDiff.mask(result))
    end

    it "masks the per-image seeded ed25519 key on a check-mode authorized_key diff's before side" do
      a = %(--- before: /root/.ssh/authorized_keys\n+++ after: /root/.ssh/authorized_keys\n@@ -1 +1 @@\n-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMjzuViF9f+gZAPNQlBr7nJu2KBcGWzYTUPzD9ZPexIv kpg\n+ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl xtmceh\n)
      b = %(--- before: /root/.ssh/authorized_keys\n+++ after: /root/.ssh/authorized_keys\n@@ -1 +1 @@\n-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGrqzZHkIk4byVmUXM66HqNB7sLrfD3EZlBp+VkLrLkQ kpg\n+ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl xtmceh\n)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI<RND-KEY> kpg"))

      # the written key on the after side, the comment, the key type and the
      # diff header must still differentiate
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("xtmceh", "kpg")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(
        "+ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl",
        "+ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGrqzZHkIk4byVmUXM66HqNB7sLrfD3EZlBp+VkLrLkQ")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("-ssh-ed25519", "-ssh-rsa")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("/root/.ssh/authorized_keys", "/home/kpg/.ssh/authorized_keys")))

      # another comment, a missing comment or an ed25519 key outside a diff
      # body stays raw
      assert(ByteDiff.mask(a.sub(" kpg\n", " other\n")).includes?(
        "-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMjzuViF9f+gZAPNQlBr7nJu2KBcGWzYTUPzD9ZPexIv other"))
      assert(ByteDiff.mask(a.sub(" kpg\n", "\n")).includes?(
        "-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMjzuViF9f+gZAPNQlBr7nJu2KBcGWzYTUPzD9ZPexIv"))
      result = %("key": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMjzuViF9f+gZAPNQlBr7nJu2KBcGWzYTUPzD9ZPexIv kpg"\n)
      assert_equal(result, ByteDiff.mask(result))
    end

    it "does not mask short numbers that carry real meaning" do
      text = "rc=2 changed=1 port=22\n"
      assert_equal(text, ByteDiff.mask(text))
    end

    it "drops a guest's transient wildcard ephemeral UDP socket from a state change" do
      change = "port\tremoved\t/proc/net/udp\t00000000:B80C\n"
      assert_equal("", ByteDiff.mask(change))
      assert_equal("", ByteDiff.mask("port\tadded\t/proc/net/udp\t00000000:E798\n"))
    end

    it "leaves a real listener's socket change alone: fixed port, other address, other protocol" do
      [
        "port\tadded\t/proc/net/udp\t00000000:0035\n",
        "port\tadded\t/proc/net/udp\t0100007F:C1A2\n",
        "port\tadded\t/proc/net/tcp\t00000000:C1A2\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }
      # udp6 stays out of this mask too (the long-digit-run mask owns its zeros).
      assert(ByteDiff.mask("port\tadded\t/proc/net/udp6\t0000C0FE00000000FF005450563412FE:C1A2\n").includes?("udp6"))
    end

    it "drops real ansible's per-run async job bookkeeping file from a state change" do
      a_file = "file\tadded\tf\t0\t0\t644\t9197\t/root/.ansible_async/j112464174112.91\n"
      b_file = "file\tadded\tf\t0\t0\t644\t6773\t/root/.ansible_async/j145821284671.3414898\n"
      assert_equal("", ByteDiff.mask(a_file))
      assert_equal(ByteDiff.mask(a_file), ByteDiff.mask(b_file))

      a_hash = "hash\tadded\tb843e21697fcac013540a800db640ef3d283f115d485f5a6986fd9082b2ebd20  /root/.ansible_async/j112464174112.91\n"
      b_hash = "hash\tadded\tfa246602965d7339b45a42dd65b0ffeb3f7409f1f75f26e4ce63de67d490518b  /root/.ansible_async/j145821284671.3414898\n"
      assert_equal("", ByteDiff.mask(a_hash))
      assert_equal(ByteDiff.mask(a_hash), ByteDiff.mask(b_hash))
    end

    it "leaves other state changes raw, including paths next to the async job files" do
      [
        "file\tadded\tf\t0\t0\t644\t2\t/tmp/kpg-work/retry.count\n",
        "hash\tadded\t1121cfccd5913f0a63fec40a6ffd44ea64f9dc135c66634ba001d10bcf4302a2  /tmp/kpg-work/retry.count\n",
        "file\tadded\tf\t0\t0\t644\t2\t/root/.ansible_async2/j112464174112.91\n",
        "file\tadded\tf\t0\t0\t644\t2\t/root/.ansible_async/other.txt\n",
        "file\tadded\tf\t0\t0\t644\t2\t/root/.ansible_async/j112464174112.91.bak\n",
        "file\tchanged\tf\t0\t0\t644\t2\t/root/.ansible_async/j112464174112.91\tf\t0\t0\t644\t3\t/root/.ansible_async/j112464174113.92\n",
        "package\tadded\tcurl\t1.2\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }
    end

    it "masks subversion's per-image wc.db hash, and nothing else" do
      a = "hash\tadded\tbd27867d05647b84ebf18d4423e8a73ecd77eda7ff299ab5bda9fd489fc5e423  /tmp/kpg-work/svnco/.svn/wc.db\n"
      b = "hash\tadded\t4b9b79768986dc66260cd9a26e3d4caa84215a3beb96e05e9d92ea3ed983ddb7  /tmp/kpg-work/svnco/.svn/wc.db\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("/tmp/kpg-work/svnco/.svn/wc.db"))
      assert(ByteDiff.mask(a).includes?("hash\tadded\t<SVN-WC-DB-HASH>"))

      [
        "hash\tadded\ta1fb50e6c86fae1679ef3351296fd6713411a08cf8dd1790a4fd05fae8688164  /tmp/kpg-work/svnco/.svn/wc.db-journal\n",
        "hash\tadded\ta1fb50e6c86fae1679ef3351296fd6713411a08cf8dd1790a4fd05fae8688164  /tmp/kpg-work/svnco/.svn/entries\n",
        "hash\tadded\t1121cfccd5913f0a63fec40a6ffd44ea64f9dc135c66634ba001d10bcf4302a2  /tmp/kpg-work/retry.count\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }

      # a changed pair masks both digests but keeps both paths and the marker
      changed = "hash\tchanged\tbd27867d05647b84ebf18d4423e8a73ecd77eda7ff299ab5bda9fd489fc5e423  /tmp/kpg-work/svnco/.svn/wc.db\t4b9b79768986dc66260cd9a26e3d4caa84215a3beb96e05e9d92ea3ed983ddb7  /tmp/kpg-work/svnco/.svn/wc.db\n"
      masked = ByteDiff.mask(changed)
      assert(masked.includes?("hash\tchanged\t<SVN-WC-DB-HASH>  /tmp/kpg-work/svnco/.svn/wc.db\t<SVN-WC-DB-HASH>  /tmp/kpg-work/svnco/.svn/wc.db"))

      # the file line is a different field: only its size is compared, so a
      # size difference must still surface after masking
      refute_equal(
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t122880\t/tmp/kpg-work/svnco/.svn/wc.db\n"),
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t122881\t/tmp/kpg-work/svnco/.svn/wc.db\n"))
    end

    it "masks a gzip archive's per-run hash at the generator's .cfg/.txt dests, and nothing else" do
      a = "hash\tadded\t68201d53e1e9cff709b8a911c3e37e74222f11a24ab4b139b1e58f992b7da82c  /tmp/kpg-work/out3.cfg\n"
      b = "hash\tadded\tee61aa6332e15a8acbf94fee338a7a6f0a8baeb79cd0b8cb3c94d99ae9702cb7  /tmp/kpg-work/out3.cfg\n"
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("hash\tadded\t<GZIP-HASH>"))
      assert(ByteDiff.mask(a).includes?("  /tmp/kpg-work/out3.cfg"))

      # archive's dest is a generic work_path drawn from DEST_PATHS, so the
      # archive also lands on the .txt names (issue #2520)
      a_txt = "hash\tadded\tcce142b0af81e02854129f13c5b850a0bd0e3739bbf5ab3191ee4c7f0734ee54  /tmp/kpg-work/out1.txt\n"
      b_txt = "hash\tadded\tbc7b68e467f8c9bbabc393fc4055390f0c10f0c3bd9aacf9a40e76a00453c8a3  /tmp/kpg-work/out1.txt\n"
      assert_equal(ByteDiff.mask(a_txt), ByteDiff.mask(b_txt))
      assert(ByteDiff.mask(a_txt).includes?("hash\tadded\t<GZIP-HASH>"))
      assert(ByteDiff.mask(a_txt).includes?("  /tmp/kpg-work/out1.txt"))

      # any other path keeps its hash compared, as does a removed one and the
      # file line itself
      [
        "hash\tadded\t68201d53e1e9cff709b8a911c3e37e74222f11a24ab4b139b1e58f992b7da82c  /tmp/kpg-work/tree/a.txt\n",
        "hash\tadded\t68201d53e1e9cff709b8a911c3e37e74222f11a24ab4b139b1e58f992b7da82c  /tmp/kpg-work/sub/out3.cfg\n",
        "hash\tadded\t68201d53e1e9cff709b8a911c3e37e74222f11a24ab4b139b1e58f992b7da82c  /tmp/kpg-work/dest-0444.txt\n",
        "hash\tremoved\t68201d53e1e9cff709b8a911c3e37e74222f11a24ab4b139b1e58f992b7da82c  /tmp/kpg-work/out1.txt\n",
        "file\tadded\tf\t0\t0\t644\t36\t/tmp/kpg-work/out3.cfg\n",
        "file\tadded\tf\t0\t0\t644\t184\t/tmp/kpg-work/out1.txt\n",
      ].each { |line| assert_equal(line, ByteDiff.mask(line)) }

      # the file line stays raw, so an archive whose size differs is still a
      # gap - which is exactly issue #2520's finding (real ansible left 184
      # bytes, krikri 106)
      refute_equal(
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t36\t/tmp/kpg-work/out3.cfg\n"),
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t37\t/tmp/kpg-work/out3.cfg\n"))
      refute_equal(
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t184\t/tmp/kpg-work/out1.txt\n"),
        ByteDiff.mask("file\tadded\tf\t0\t0\t644\t106\t/tmp/kpg-work/out1.txt\n"))
    end

    it "produces an empty diff for identical text and +/- lines for differences" do
      assert_equal("", ByteDiff.unified("same\nlines\n", "same\nlines\n"))

      diff = ByteDiff.unified("ok: [target]\n", "failed: [target]\n")
      assert(diff.includes?("-ok: [target]\n"))
      assert(diff.includes?("+failed: [target]\n"))
    end

    it "gives two playbooks with the same root cause the same signature" do
      diff_a = ByteDiff.unified("fatal: [target]: mode 387 is invalid (must be octal)\n",
        "fatal: [target]: mode 711 is invalid (must be octal)\n")
      diff_b = ByteDiff.unified("fatal: [target]: mode 100 is invalid (must be octal)\n",
        "fatal: [target]: mode 999 is invalid (must be octal)\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      assert_equal(sig_a, sig_b)
    end

    it "keys the signature on the ansible side: same - lines, different + lines" do
      # krikri's status line varies with the other options (changed vs ok),
      # but ansible's expected output is the same root cause
      diff_a = ByteDiff.unified("fatal: [target]: mode 387 is invalid (must be octal)\n",
        "fatal: [target]: bogus\nchanged: [target]\n")
      diff_b = ByteDiff.unified("fatal: [target]: mode 999 is invalid (must be octal)\n",
        "fatal: [target]: bogus\nok: [target]\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      assert_equal(sig_a, sig_b)
    end

    it "gives different signatures to different ansible-side lines" do
      diff_a = ByteDiff.unified("fatal: [target]: mode 387 is invalid\n", "ok: [target]\n")
      diff_b = ByteDiff.unified("fatal: [target]: owner 999 does not exist\n", "ok: [target]\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      refute_equal(sig_a, sig_b)
    end

    it "keeps a krikri-only diff distinct from an ansible diff with the same lines" do
      diff_a = ByteDiff.unified("changed: [target]\n", "changed: [target]\nextra krikri output\n")
      diff_b = ByteDiff.unified("extra krikri output\n", "ok: [target]\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      refute_nil(sig_b)
      refute_equal(sig_a, sig_b)
    end

    it "splits bare-status ansible lines by krikri's first changed line" do
      diff_a = ByteDiff.unified("ok: [target]\n", "[ERROR]: X\n")
      diff_b = ByteDiff.unified("ok: [target]\n", "[ERROR]: Y\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      refute_equal(sig_a, sig_b)
    end

    it "merges bare-status ansible lines with the same krikri failure" do
      diff_a = ByteDiff.unified("ok: [target]\n", "[ERROR]: X\nmode 387 bogus\n")
      diff_b = ByteDiff.unified("ok: [target]\n", "[ERROR]: X\nmode 999 bogus\n")

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      assert_equal(sig_a, sig_b)
    end

    it "skips blank changed lines when picking the first changed line" do
      diff_a = "-\n-fatal: [target]: boom\n+changed: [target]\n"
      diff_b = "-fatal: [target]: boom\n+changed: [target]\n"
      assert_equal(ByteDiff.signature(diff_b), ByteDiff.signature(diff_a))

      diff_c = "+\n+extra krikri output\n"
      diff_d = "+extra krikri output\n"
      assert_equal(ByteDiff.signature(diff_d), ByteDiff.signature(diff_c))
    end

    it "returns nil for a signature when there are no changed lines" do
      assert_nil(ByteDiff.signature(" stdout\n"))
    end

    it "gives one signature to unsupported-parameter errors whatever names they list" do
      full = ->(names : String, supported : String) {
        "Unsupported parameters for (ansible.posix.synchronize) module: #{names}. " \
        "Supported parameters include: #{supported}.\n"
      }
      diff_a = ByteDiff.unified(full.call("moed, checksum_bogus, existin_gonly", "delimit, verify_host"),
        full.call("other_bogus", "delimit, verify_host"))
      diff_b = ByteDiff.unified(full.call("x_y_bogus, zzz", "private_key, links"),
        full.call("qq_bogus", "private_key, links"))

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      assert_equal(sig_a, sig_b)
    end

    it "gives one signature to truncated unsupported-parameter errors too" do
      truncated = ->(names : String) {
        %(fatal: [t]: FAILED! => {"changed": false, "msg": "Unsupported parameters for (ansible.posix.synchronize) module: #{names}\n)
      }
      diff_a = ByteDiff.unified(truncated.call("moed, checksum_bogus"), truncated.call("other_bogus"))
      diff_b = ByteDiff.unified(truncated.call("x_y_bogus"), truncated.call("zzz"))

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      assert_equal(sig_a, sig_b)
    end

    it "normalizes the singular unsupported-parameter form the same way" do
      singular = ->(name : String, supported : String) {
        "Unsupported parameter for (ansible.posix.synchronize) module: #{name}. " \
        "Supported parameters include: #{supported}.\n"
      }
      diff_a = ByteDiff.unified(singular.call("moed", "delimit, verify_host"), singular.call("other", "delimit, verify_host"))
      diff_b = ByteDiff.unified(singular.call("zzz", "private_key, links"), singular.call("qqq", "private_key, links"))

      assert_equal(ByteDiff.signature(diff_a), ByteDiff.signature(diff_b))
    end

    it "masks rsync's race-dependent ssh-resolve error, and nothing else" do
      unexplained = "rsync error: unexplained error (code 255) at io.c(285) [sender=3.5.0]\n"
      protocol = "rsync error: error in rsync protocol data stream (code 12) at io.c(285) [sender=3.5.0]\n"
      assert_equal(ByteDiff.mask(unexplained), ByteDiff.mask(protocol))
      assert(ByteDiff.mask(unexplained).includes?("rsync error: <RSYNC-SSH-RACE> at io.c(285) [sender=3.5.0]"))

      # a different code, another rsync error or another rsync version must still differ
      refute_equal(ByteDiff.mask(unexplained), ByteDiff.mask(unexplained.sub("(code 255)", "(code 23)")))
      refute_equal(ByteDiff.mask(unexplained), ByteDiff.mask(unexplained.sub("unexplained error", "some files could not be transferred")))
      refute_equal(ByteDiff.mask(unexplained), ByteDiff.mask(unexplained.sub("sender=3.5.0", "sender=3.2.7")))
    end

    it "masks the matching rc inside a synchronize failure's JSON, and nothing else" do
      line = ->(reason : String, code : Int32) {
        %(failed: [t -> t2] (item=/x) => {"changed": false, "msg": "ssh: Could not resolve hostname h: Name or service not known\\r\\nrsync error: #{reason} (code #{code}) at io.c(285) [sender=3.5.0]\\n", "rc": #{code}}\n)
      }
      a = line.call("unexplained error", 255)
      b = line.call("error in rsync protocol data stream", 12)
      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%("rc": <RSYNC-SSH-RACE>})))
      assert(ByteDiff.mask(a).includes?("ssh: Could not resolve hostname h"))

      # an rc that does not belong to the rsync message stays raw
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(%("rc": 255}), %("rc": 23}))))
      # an rc elsewhere in the output is untouched
      other = %(fatal: [t]: FAILED! => {"msg": "The command exited with a non-zero return code.", "rc": 255}\n)
      assert(ByteDiff.mask(other).includes?(%("rc": 255)))
    end

    it "collapses a repeated rsync dial-failure summary block, and nothing else" do
      block = ->(reason : String, code : Int32) {
        "[ERROR]: Task failed: Module failed: ssh: Could not resolve hostname h: Name or service not known\n" \
        "rsync: connection unexpectedly closed (0 bytes received so far) [sender]\n" \
        "rsync error: #{reason} (code #{code}) at io.c(285) [sender=3.5.0]\n" \
        "\n" \
        "Origin: /work/play.yml:22:7\n" \
        "\n" \
        "20     kpg_expr_value: '{{ ''abc-123'' | regex_replace(''([a-z]+)-(\\d+)'', ''\\2-\\1'') }}'\n" \
        "21   tasks:\n" \
        "22     - name: 'Synchronize #23.0'\n" \
        "         ^ column 7\n" \
        "\n"
      }
      item = ->(name : String, reason : String, code : Int32) {
        %(failed: [t -> t2] (item=/x/#{name}) => {"changed": false, "msg": "ssh: Could not resolve hostname h: Name or service not known\\r\\nrsync error: #{reason} (code #{code}) at io.c(285) [sender=3.5.0]\\n", "rc": #{code}}\n)
      }
      first = block.call("error in rsync protocol data stream", 12)
      second = block.call("unexplained error", 255)
      tail = "...ignoring\n"
      one = first + item.call("a", "error in rsync protocol data stream", 12) +
            item.call("b", "error in rsync protocol data stream", 12) + tail
      two = first + item.call("a", "error in rsync protocol data stream", 12) +
            item.call("b", "error in rsync protocol data stream", 12) + second + tail

      assert_equal(ByteDiff.mask(one), ByteDiff.mask(two))
      assert_equal(1, ByteDiff.mask(two).scan("[ERROR]: Task failed").size)
      assert(ByteDiff.mask(two).includes?(%(item=/x/b)))
      assert(ByteDiff.mask(two).includes?("^ column 7"))

      # a repeated summary whose origin or message differs is not the same block
      other_origin = two.sub("Origin: /work/play.yml:22:7", "Origin: /work/play.yml:99:7")
      refute_equal(ByteDiff.mask(two), ByteDiff.mask(other_origin))
      # an identical summary of a different error, or a different rsync message, stays
      plain = "[ERROR]: Task failed: Module failed: Something else\n\nOrigin: /work/play.yml:22:7\n\n22     - name: x\n         ^ column 7\n\n"
      refute_equal(ByteDiff.mask(plain + plain), ByteDiff.mask(plain))
      code23 = block.call("some files could not be transferred", 23)
      refute_equal(ByteDiff.mask(code23 + code23), ByteDiff.mask(code23))
    end

    it "still gives different signatures to unsupported-parameter errors that differ elsewhere" do
      line = ->(mod : String, names : String) {
        "Unsupported parameters for #{mod} module: #{names}. " \
        "Supported parameters include: delimit, verify_host.\n"
      }
      diff_a = ByteDiff.unified(line.call("(ansible.posix.synchronize)", "moed, checksum_bogus"),
        line.call("(ansible.posix.synchronize)", "other_bogus"))
      diff_b = ByteDiff.unified(line.call("(ansible.builtin.copy)", "moed, checksum_bogus"),
        line.call("(ansible.builtin.copy)", "other_bogus"))

      sig_a = ByteDiff.signature(diff_a)
      sig_b = ByteDiff.signature(diff_b)
      refute_nil(sig_a)
      refute_equal(sig_a, sig_b)
    end

    it "masks the body of a generated key's public_key value, and nothing else" do
      key = ->(body : String) {
        %(    "public_key": "-----BEGIN PUBLIC KEY-----\\n#{body}\\n-----END PUBLIC KEY-----\\n",\n)
      }
      a = %(    "can_parse_key": true,\n) + key.call("MIICIjANBgkq\\nhkiG9w0BAQEF==")
      b = %(    "can_parse_key": true,\n) + key.call("MIIBIjANBgkq\\nAAAA9w0BAQEF==")

      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?("<KEY-BODY>"))
      assert(ByteDiff.mask(a).includes?("-----BEGIN PUBLIC KEY-----"))
      assert(ByteDiff.mask(a).includes?("-----END PUBLIC KEY-----"))

      # another PEM type, a missing footer or a different neighbouring field is a gap
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("BEGIN PUBLIC KEY", "BEGIN RSA PUBLIC KEY")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("\\n-----END PUBLIC KEY-----", "")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(%("can_parse_key": true), %("can_parse_key": false))))
    end

    it "masks a generated key's sha256 fingerprint value, and nothing else" do
      fingerprint = ->(digest : String) { %(        "sha256": "#{digest}"\n) }
      a = fingerprint.call("45:ad:8e:3d:a7:9d:76:cc:c4:51:56:e4:b4:a3:10:b7:20:8d:33:8c:d0:89:83:7f:78:0f:42:9c:2e:39:07:38")
      b = fingerprint.call("d6:e3:27:33:f1:3b:b2:f8:53:d5:46:6f:0c:3d:ae:e7:08:5e:6a:1e:6f:5b:8f:13:0a:8d:b6:89:de:b2:01:98")

      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(%(        "sha256": "<FINGERPRINT>")))

      # another key name, another shape of digest or another field is a gap
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(%("sha256"), %("md5"))))
      short = fingerprint.call("45:ad")
      assert(ByteDiff.mask(short).includes?("45:ad"))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub(%("sha256": ), "")))
    end

    it "masks only the new digest of an in-place rewrite under the work root" do
      line = ->(old_digest : String, path : String, new_digest : String) {
        "hash\tchanged\t#{old_digest}  #{path}\t#{new_digest}  #{path}"
      }
      before = "82cdf04d8f3db054655ee526cbf86c513e8dc7c8d0abc45f96911906e380c588"
      a = line.call(before, "/tmp/kpg-work/readonly/dest.txt",
        "1ffb661ce47434c013ec632046d5dd42d7d390c9e50f088813ec7910dfb8ea46")
      b = line.call(before, "/tmp/kpg-work/readonly/dest.txt",
        "37ba6e420c0a9b97e59d683e3e741fe59ab5552646435fca54d735194799bf1c")

      assert_equal(ByteDiff.mask(a), ByteDiff.mask(b))
      assert(ByteDiff.mask(a).includes?(before))
      assert(ByteDiff.mask(a).includes?("/tmp/kpg-work/readonly/dest.txt"))

      # a different pre-run digest, another path or another verb is a gap
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(line.call(before.sub("82", "83"),
        "/tmp/kpg-work/readonly/dest.txt",
        "1ffb661ce47434c013ec632046d5dd42d7d390c9e50f088813ec7910dfb8ea46")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("/tmp/kpg-work/readonly/dest.txt", "/etc/ssl/kpg.pem")))
      refute_equal(ByteDiff.mask(a), ByteDiff.mask(a.sub("hash\tchanged", "hash\tadded")))
    end
  end
end
