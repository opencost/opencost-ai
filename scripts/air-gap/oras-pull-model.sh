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
# matching blob, `ollama create` is a no-op on the PVC.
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
# `oras pull` deposits each layer at the filename recorded in the
# manifest. The push side (scripts/air-gap/oras-push-model.sh)
# enforces a `.gguf` / `.Modelfile` extension convention, so we can
# locate the blobs by extension here without re-parsing the
# manifest. Artefacts pushed by other tooling that drop the
# convention will not load — flag and exit rather than silently
# pick the wrong file.
oras pull "${oras_flags[@]}" --output "${workdir}" "${ref}"

gguf="$(find "${workdir}" -maxdepth 1 -name '*.gguf' -print -quit)"
modelfile="$(find "${workdir}" -maxdepth 1 -name '*.Modelfile' -print -quit)"

if [[ -z "${gguf}" ]]; then
  echo "no *.gguf found in ${workdir} after oras pull" >&2
  echo "the artefact at ${ref} must carry a layer with a .gguf filename" >&2
  echo "(push artefacts using scripts/air-gap/oras-push-model.sh to enforce this)" >&2
  exit 4
fi

if [[ -z "${modelfile}" ]]; then
  # Synthesise a minimal Modelfile. `ollama create` requires one.
  # A bare FROM carries no RENDERER/PARSER: model families that need
  # them (muse-glimmer-1.5) will load but return tool calls as raw
  # text. Artefacts from oras-push-model.sh always carry a Modelfile.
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
