#!/usr/bin/env bash
# Offline tests for scripts/air-gap/oras-pull-model.sh.
#
# Runs the script against stub `oras` and `ollama` binaries on PATH, so
# it needs no registry, no Ollama install and no model weights. The
# stub `oras pull` copies the files in $STUB_ORAS_SRC into the --output
# directory; the stub `ollama create` records which Modelfile it was
# given (and its content) in $STUB_LOG.
#
# Usage: test/airgap/oras-pull-model-test.sh
# Dependencies: bash, find, mktemp.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="${repo_root}/scripts/air-gap/oras-pull-model.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin" "${work}/tmp"

cat > "${work}/bin/oras" <<'STUB'
#!/usr/bin/env bash
# oras pull [--plain-http] --output <dir> <ref>
[[ "$1" == pull ]] || exit 1
shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
echo "oras pull" >> "${STUB_LOG}"
cp -R "${STUB_ORAS_SRC}"/. "${out}/"
STUB

cat > "${work}/bin/ollama" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  create)
    # ollama create <tag> -f <file>, run from the Modelfile's directory
    { echo "create $2 $4"; cat "$4"; } >> "${STUB_LOG}" ;;
  list) printf 'NAME ID SIZE MODIFIED\n' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "${work}/bin/oras" "${work}/bin/ollama"

failures=0
pass() { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1"; failures=$((failures + 1)); }

# artefact <name> <file>...: builds a fake artefact directory.
artefact() {
  local dir="${work}/src-$1"
  shift
  mkdir -p "${dir}"
  for f in "$@"; do
    mkdir -p "$(dirname "${dir}/${f}")"
    case "${f}" in
      *.Modelfile) printf 'FROM ./m.gguf\nRENDERER glimmer-1.5\nPARSER glimmer\n' > "${dir}/${f}" ;;
      *) printf 'GGUF stub\n' > "${dir}/${f}" ;;
    esac
  done
  printf '%s\n' "${dir}"
}

# run <expected-exit> <src> [workdir]: runs the script with the stubs.
# Extra environment (e.g. OPENCOST_AI_ALLOW_BARE_MODELFILE) is inherited.
run() {
  local want="$1" src="$2" got=0
  shift 2
  : > "${work}/log"
  PATH="${work}/bin:${PATH}" TMPDIR="${work}/tmp" STUB_LOG="${work}/log" STUB_ORAS_SRC="${src}" \
    bash "${script}" registry.example/ollama-model/m:latest muse-glimmer-1.5:30b "$@" \
    >"${work}/stdout" 2>"${work}/stderr" || got=$?
  [[ "${got}" -eq "${want}" ]]
}

src_ok="$(artefact ok m.gguf m.Modelfile)"
if run 0 "${src_ok}" && grep -q '^create muse-glimmer-1.5:30b m.Modelfile$' "${work}/log" \
  && grep -qx 'PARSER glimmer' "${work}/log"; then
  pass "artefact with a Modelfile is registered with it"
else
  fail "artefact with a Modelfile is registered with it: $(cat "${work}/stderr")"
fi
if [[ -z "$(find "${work}/tmp" -mindepth 1 -print -quit)" ]]; then
  pass "self-created workdir is cleaned up"
else
  fail "self-created workdir is cleaned up"
fi

src_bare="$(artefact bare m.gguf)"
if run 5 "${src_bare}" && ! grep -q '^create' "${work}/log"; then
  pass "artefact without a Modelfile is refused (exit 5), nothing registered"
else
  fail "artefact without a Modelfile is refused (exit 5), nothing registered"
fi

if OPENCOST_AI_ALLOW_BARE_MODELFILE=1 run 0 "${src_bare}" \
  && grep -q '^create muse-glimmer-1.5:30b synth.Modelfile$' "${work}/log" \
  && grep -qx 'FROM ./m.gguf' "${work}/log" && grep -q 'warning:' "${work}/stderr"; then
  pass "OPENCOST_AI_ALLOW_BARE_MODELFILE=1 synthesises FROM-only, with a warning"
else
  fail "OPENCOST_AI_ALLOW_BARE_MODELFILE=1 synthesises FROM-only, with a warning"
fi

if run 4 "$(artefact nogguf m.Modelfile)"; then
  pass "artefact without a GGUF is refused (exit 4)"
else
  fail "artefact without a GGUF is refused (exit 4)"
fi

if run 7 "$(artefact two a.gguf b.gguf m.Modelfile)" && ! grep -q '^create' "${work}/log"; then
  pass "artefact with two GGUFs is refused (exit 7)"
else
  fail "artefact with two GGUFs is refused (exit 7)"
fi

# ORAS recreates nested layer paths; a model file below the top level
# means the artefact is not what oras-push-model.sh produces.
if run 7 "$(artefact nested m.gguf m.Modelfile sub/extra.gguf)" && ! grep -q '^create' "${work}/log"; then
  pass "artefact with a nested model file is refused (exit 7)"
else
  fail "artefact with a nested model file is refused (exit 7)"
fi

# Names are counted NUL-terminated: a newline in the one GGUF's name
# must not read as two files.
if run 0 "$(artefact newline $'m\nx.gguf' m.Modelfile)" && grep -q '^create' "${work}/log"; then
  pass "a single GGUF with a newline in its name is accepted"
else
  fail "a single GGUF with a newline in its name is accepted: $(cat "${work}/stderr")"
fi

# A reused workdir with a leftover Modelfile (here nested, which a
# top-level check would miss) must not let a GGUF-only artefact
# through, and must be refused before anything is pulled.
mkdir -p "${work}/reused/old"
printf 'FROM ./old.gguf\n' > "${work}/reused/old/old.Modelfile"
if run 6 "${src_bare}" "${work}/reused" && ! grep -q 'oras pull' "${work}/log"; then
  pass "non-empty workdir is refused (exit 6) before pulling"
else
  fail "non-empty workdir is refused (exit 6) before pulling"
fi

mkdir -p "${work}/fresh"
if run 0 "${src_ok}" "${work}/fresh" && [[ -f "${work}/fresh/m.gguf" ]]; then
  pass "caller-supplied empty workdir is used and kept"
else
  fail "caller-supplied empty workdir is used and kept"
fi

if [[ "${failures}" -ne 0 ]]; then
  echo "${failures} test(s) failed" >&2
  exit 1
fi
echo "all oras-pull-model.sh tests passed"
