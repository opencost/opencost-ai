#!/usr/bin/env bash
# Pull an OCI model artefact and register it with Ollama.
#
# Usage:
#   oras-pull-model.sh <oci-ref> <model-tag> [<workdir>]
#
# Example:
#   oras-pull-model.sh \
#     registry.internal.example/ollama-model/muse-glimmer-1.5-30b:latest \
#     muse-glimmer-1.5:30b
#
# Intended to run:
#   - Inside the in-cluster model-bootstrap Job (see
#     docs/air-gap-install.md §3a), OR
#   - On a helper pod with the Ollama PVC mounted at $HOME.
#
# The script is idempotent: if the tag is already registered with a
# matching blob, `ollama create` is a no-op on the PVC. A <workdir> you
# pass must be empty or absent (exit 6); omit it to get a fresh
# temporary directory that is removed afterwards.
#
# Environment:
#   ORAS_PLAIN_HTTP=1                  pull over plain HTTP (test registries)
#   OPENCOST_AI_ALLOW_BARE_MODELFILE=1 accept an artefact without a
#                                      Modelfile layer (see below)
#
# Dependencies: oras, ollama.

set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: $0 <oci-ref> <model-tag> [<workdir>]" >&2
  exit 2
fi

ref="$1"
tag="$2"
# When the caller supplies a workdir, treat it as theirs to manage.
# When we mint one, take responsibility for cleaning it up so this
# script does not accumulate /tmp/tmp.* directories on long-lived
# helper pods or on a sneakernet host that pulls many models.
workdir_owned=0
if [[ $# -eq 3 ]]; then
  workdir="$3"
else
  workdir="$(mktemp -d)"
  workdir_owned=1
fi

cleanup() {
  if [[ "${workdir_owned}" == 1 && -n "${workdir:-}" && -d "${workdir}" ]]; then
    rm -rf -- "${workdir}"
  fi
}
trap cleanup EXIT

for cmd in oras ollama; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "missing required command: ${cmd}" >&2
    exit 3
  fi
done

oras_flags=()
if [[ "${ORAS_PLAIN_HTTP:-0}" == "1" ]]; then
  oras_flags+=("--plain-http")
fi

mkdir -p "${workdir}"
# A caller-supplied workdir may be reused between runs. Everything in
# it after the pull must come from this artefact: a leftover GGUF or
# Modelfile could be registered instead of the pulled layers, and a
# stale Modelfile would let a GGUF-only artefact past the Modelfile
# check. Require it to be empty rather than guess what is stale.
if [[ -n "$(find "${workdir}" -mindepth 1 -print -quit)" ]]; then
  echo "workdir ${workdir} is not empty" >&2
  echo "use an empty directory (or omit the workdir argument)" >&2
  exit 6
fi
# `oras pull` deposits each layer at the filename recorded in the
# manifest. The push side (scripts/air-gap/oras-push-model.sh)
# enforces a `.gguf` / `.Modelfile` extension convention, so we can
# locate the blobs by extension here without re-parsing the
# manifest. Artefacts pushed by other tooling that drop the
# convention will not load — flag and exit rather than silently
# pick the wrong file.
oras pull "${oras_flags[@]}" --output "${workdir}" "${ref}"

# Exactly one of each, at the top level: with two candidates, find's
# order would decide which weights or which Modelfile get registered,
# and ORAS recreates nested layer paths, so a model file in a
# subdirectory means the artefact is not what oras-push-model.sh
# produces. Count NUL-terminated names so a newline in a filename
# cannot inflate the count.
count_top() {
  find "${workdir}" -maxdepth 1 -name "$1" -print0 | tr -cd '\0' | wc -c
}
gguf_count="$(count_top '*.gguf')"
modelfile_count="$(count_top '*.Modelfile')"
if [[ "${gguf_count}" -gt 1 || "${modelfile_count}" -gt 1 ]]; then
  echo "${ref} carries ${gguf_count} *.gguf and ${modelfile_count} *.Modelfile layers; expected one of each" >&2
  exit 7
fi
if [[ -n "$(find "${workdir}" -mindepth 2 \( -name '*.gguf' -o -name '*.Modelfile' \) -print -quit)" ]]; then
  echo "${ref} carries *.gguf or *.Modelfile layers in subdirectories; expected top-level files only" >&2
  exit 7
fi
gguf="$(find "${workdir}" -maxdepth 1 -name '*.gguf' -print -quit)"
modelfile="$(find "${workdir}" -maxdepth 1 -name '*.Modelfile' -print -quit)"

if [[ -z "${gguf}" ]]; then
  echo "no *.gguf found in ${workdir} after oras pull" >&2
  echo "the artefact at ${ref} must carry a layer with a .gguf filename" >&2
  echo "(push artefacts using scripts/air-gap/oras-push-model.sh to enforce this)" >&2
  exit 4
fi

if [[ -z "${modelfile}" ]]; then
  # Fail closed. A synthesised `FROM ./x.gguf` Modelfile carries no
  # RENDERER/PARSER (current Ollama keeps those in the config blob,
  # not in the GGUF), so a model family that needs them —
  # muse-glimmer-1.5, the chart default — would register and load but
  # return tool calls as raw text, which breaks the bridge with no
  # error at install time. Artefacts from oras-push-model.sh always
  # carry a Modelfile. Opt in to the bare-FROM fallback only for a
  # model you know needs no built-in renderer.
  if [[ "${OPENCOST_AI_ALLOW_BARE_MODELFILE:-0}" != "1" ]]; then
    echo "${ref} has no *.Modelfile layer" >&2
    echo "re-stage it with scripts/air-gap/export-gguf.sh and oras-push-model.sh" >&2
    echo "(set OPENCOST_AI_ALLOW_BARE_MODELFILE=1 to synthesise FROM-only, without RENDERER/PARSER)" >&2
    exit 5
  fi
  echo "warning: ${ref} has no *.Modelfile; synthesising FROM-only (no RENDERER/PARSER)" >&2
  modelfile="${workdir}/synth.Modelfile"
  cat > "${modelfile}" <<MODELFILE
# Synthesised by oras-pull-model.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)
# for tag: ${tag}
FROM ./$(basename "${gguf}")
MODELFILE
fi

# `ollama create` resolves FROM relative to the Modelfile's directory.
(
  cd "$(dirname "${modelfile}")"
  ollama create "${tag}" -f "$(basename "${modelfile}")"
)

echo "registered ${tag} from ${ref}"
# awk equality on the first column — tags contain regex metachars
# (e.g. muse-glimmer-1.5:...) so a grep -E pattern would be a hazard.
ollama list | awk -v tag="${tag}" 'NR>1 && $1 == tag' || true
