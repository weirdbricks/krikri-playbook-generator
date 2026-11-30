require "minitest/autorun"

# krikri-loop runs this suite with KRIKRI_FORCE_COLOR=1 when it sits on a terminal (it keeps its
# piped children's colours), which made every colour-sensitive spec fail inside the loop only and
# rolled back each mask pass. The suite starts from a neutral environment; a spec that needs either
# variable sets it itself (log_spec, table_spec).
ENV.delete("KRIKRI_FORCE_COLOR")
ENV.delete("NO_COLOR")

# Runner specs on the local backend must not try to create /opt/kpg-fixtures.
KrikriPlaybookGenerator::Fixtures.seed_local_enabled = false
