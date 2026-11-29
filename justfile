# krikri-playbook-generator — see README.md for the full model + usage.

BIN := "bin/krikri-playbook-generator"

# Print the available recipes (just with no arguments).
default:
    @just --list

# Install shard dependencies.
install:
    shards install

# Build the generator binary into bin/.
build: install
    mkdir -p bin
    crystal build src/krikri_playbook_generator.cr -o {{BIN}}

# Run the minitest suite (spec/ via crystal spec).
spec: install
    crystal spec

# Lint with ameba (built once into bin/ameba; no prebuilt binary ships).
lint: install
    test -x bin/ameba || crystal build lib/ameba/src/cli.cr -o bin/ameba
    ./bin/ameba

# Enable the tracked git hooks (pre-commit runs ameba over the whole repo).
hooks:
    git config core.hooksPath .githooks

# Format every Crystal source file.
fmt:
    crystal tool format .

# Run the hello-world: generate one debug playbook into playbooks/.
hello: build
    {{BIN}} generate --modules debug --count 1 --out playbooks/

# Generate a batch, then run it inside throwaway podman containers.
generate MODULES="apt,copy,user,cron" COUNT="500" CHAOS="3" RUN_ARGS="--run-on-podman --keep-going":
    {{BIN}} generate --modules {{MODULES}} --seed 42 --count {{COUNT}} \
      --chaos-percentage {{CHAOS}} --out playbooks/ \
      --results-dir ~/scratch/kpg-results {{RUN_ARGS}}

# Run an already-generated batch (directory or single file).
run TARGET="playbooks/" RUN_ARGS="--run-on-podman":
    {{BIN}} run {{TARGET}} --results-dir ~/scratch/kpg-results {{RUN_ARGS}}

# Re-fuzz one module along the axes adjacent to a KPG-derived fix.
# Cheap on purpose: one module, a small count, the existing template images,
# and every adjacent axis in one batch (see README "Re-fuzzing after a fix").
refuzz MODULE COUNT="10" OUT="playbooks/refuzz" RESULTS="~/scratch/kpg-refuzz" RUN_ARGS="--run-on-podman --keep-going":
    rm -rf {{OUT}} {{RESULTS}}
    {{BIN}} generate --modules {{MODULE}} --seed 7 --count {{COUNT}} --chaos-percentage 3 \
      --delegation both --blocks rescue,always --handlers failing,ignoring,chained \
      --retries retried,exhausted,delegated --includes relative,role-inner,loop-tasks \
      --plugin-discovery relative,env,config --strategy-plugins \
      --play-shapes role --gather-facts --out {{OUT}} --results-dir {{RESULTS}} {{RUN_ARGS}}
    {{BIN}} report {{RESULTS}}

# Print the triage report for a results directory.
report DIR="~/scratch/kpg-results":
    {{BIN}} report {{DIR}}

# Replay the curated divergence corpus through both engines (release/nightly gate).
# The corpus lives in krikri's own checkout; podman gives each case a fresh
# container pair, so a recording is reproducible (local shares one host).
corpus DIR="../krikri/test/fixtures/divergence" RESULTS="~/scratch/kpg-corpus" RUN_ARGS="--run-on-podman":
    {{BIN}} run --replay-corpus {{DIR}} --results-dir {{RESULTS}} {{RUN_ARGS}}

# Print the tool version.
version:
    {{BIN}} --version
