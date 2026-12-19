#!/usr/bin/env bash
# Resolve an Ollama model tag to the GGUF blob that backs it.
#
# Usage:
#   export-gguf.sh <model-tag> <output-path>
#
# Example:
#   export-gguf.sh muse-glimmer-1.5:30b ./stage/muse-glimmer-1.5-30b.gguf
#
# The Ollama on-disk layout stores each model as a manifest plus a set
# of sha256-addressed blobs. The manifest references one layer with
# mediaType application/vnd.ollama.image.model — that layer is the
# GGUF. This script reads the manifest, locates the blob, copies it to
# the requested path, and also emits the Modelfile beside it (derived
# from `ollama show --modelfile`, so RENDERER/PARSER/PARAMETER/LICENSE
# survive) so the air-gap side has everything needed for
# `ollama create`.
#
# Dependencies: ollama, jq, sha256sum.

set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <model-tag> <output-path>" >&2
  exit 2
fi

tag="$1"
out="$2"

for cmd in ollama jq sha256sum; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "missing required command: ${cmd}" >&2
    exit 3
  fi
done

# Confirm the tag is present locally; run `ollama pull` separately on a
# connected host if it is not. This script deliberately does not call
# `ollama pull` on the caller's behalf — the whole point is that the
# next step may run disconnected.
if ! ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -Fqx "${tag}"; then
  # -F: tags contain regex metachars (e.g. muse-glimmer-1.5:30b); fixed
  # string match avoids false positives/negatives.
  echo "model tag not found locally: ${tag}" >&2
  echo "run: ollama pull ${tag}" >&2
  exit 4
fi

ollama_home="${OLLAMA_MODELS:-${HOME}/.ollama/models}"
if [[ ! -d "${ollama_home}" ]]; then
  echo "ollama model store not found at ${ollama_home}" >&2
  echo "set OLLAMA_MODELS if you overrode the default" >&2
  exit 5
fi

# Manifest path convention: manifests/<registry>/<ns>/<name>/<tag>.
# For `ollama pull` of library models that's registry.ollama.ai/library;
# other pull sources (Ollama Registry, private mirrors) land under
# their own registry host directory. Try the canonical path first,
# then fall back to a glob over the manifests tree.
name="${tag%%:*}"
ver="${tag#*:}"
manifest_path=""
canonical="${ollama_home}/manifests/registry.ollama.ai/library/${name}/${ver}"
if [[ -f "${canonical}" ]]; then
  manifest_path="${canonical}"
fi

if [[ -z "${manifest_path}" ]]; then
  # Users pulling from alternate registries end up under a different
  # path prefix. The (name, tag) pair alone is unique enough under
  # manifests/ to disambiguate in practice.
  manifest_path="$(find "${ollama_home}/manifests" -type f -path "*/${name}/${ver}" -print -quit 2>/dev/null || true)"
fi

if [[ -z "${manifest_path}" || ! -f "${manifest_path}" ]]; then
  echo "could not locate manifest for ${tag} under ${ollama_home}/manifests" >&2
  exit 6
fi

# Ollama ≥ 0.40 can store a tag as a manifest list (one child per
# runner variant). A list has no layers of its own; resolving the
# selected child is not implemented here, so fail legibly rather
# than with a jq "cannot iterate over null".
manifest_media_type="$(jq -r '.mediaType // ""' "${manifest_path}")"
if [[ "${manifest_media_type}" == "application/vnd.ollama.manifest.list.v2+json" ]]; then
  echo "manifest for ${tag} is a manifest list; this script only supports single manifests" >&2
  exit 7
fi

# Each layer object has digest (sha256:...) and mediaType. The GGUF
# layer is application/vnd.ollama.image.model. Require exactly one
# match — multi-part GGUFs could in principle produce more than one
# layer of this type, and feeding a newline-separated digest into
# the blob-path construction below would produce an invalid path
# that silently resolves to "not found". Fail loudly here instead.
gguf_count="$(jq '[.layers[] | select(.mediaType == "application/vnd.ollama.image.model")] | length' "${manifest_path}")"
if [[ "${gguf_count}" -eq 0 ]]; then
  echo "manifest for ${tag} has no application/vnd.ollama.image.model layer" >&2
  exit 7
fi
if [[ "${gguf_count}" -gt 1 ]]; then
  echo "manifest for ${tag} has ${gguf_count} GGUF layers; this script only supports single-layer models" >&2
  exit 7
fi
gguf_digest="$(jq -r 'first(.layers[] | select(.mediaType == "application/vnd.ollama.image.model") | .digest)' "${manifest_path}")"

# The digest feeds directly into a blobs/ path below. It came from
# a manifest already resident on disk (written by a prior, separate
# `ollama pull`), so today's threat model requires an already-tampered
# local store for this to matter — but validating the shape before it
# touches a path is cheap, and the script already applies this same
# discipline to `tag` (grep -F, not a raw regex) for the same reason.
# A value like "sha256:../../../etc/shadow" must never reach cp -f.
validate_digest() {
  local label="$1" digest="$2"
  if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "manifest for ${tag} has a malformed ${label} digest: ${digest}" >&2
    exit 7
  fi
}
validate_digest "GGUF" "${gguf_digest}"

# Blob path: blobs/sha256-<hex>  (Ollama replaces the ':' with '-').
blob_file="${ollama_home}/blobs/${gguf_digest/:/-}"
if [[ ! -f "${blob_file}" ]]; then
  echo "GGUF blob missing on disk: ${blob_file}" >&2
  exit 8
fi

mkdir -p "$(dirname "${out}")"
cp -f "${blob_file}" "${out}"

# Verify the checksum end-to-end. A silent corruption here would be
# nearly impossible to diagnose on the cluster side, so we pay the
# extra sha256sum pass on the staging host where debugging is cheap.
expected="${gguf_digest#sha256:}"
actual="$(sha256sum "${out}" | awk '{print $1}')"
if [[ "${expected}" != "${actual}" ]]; then
  echo "checksum mismatch: expected ${expected}, got ${actual}" >&2
  rm -f "${out}"
  exit 9
fi

# Emit the Modelfile beside the GGUF, derived from `ollama show
# --modelfile`. Current Ollama keeps a model's RENDERER and PARSER in
# the manifest's config blob, not in a Modelfile layer, and families
# with a built-in renderer (muse-glimmer-1.5 among them) depend on
# both: without PARSER, tool calls arrive as raw text instead of
# structured `tool_calls`, which breaks the bridge. A bare
# `FROM ./x.gguf` Modelfile silently loses them, so carry every
# directive across and rewrite only the file references:
#   - FROM (first): replaced by the staged GGUF's basename.
#   - FROM (later): vision projectors. Dropped: the ORAS artefact
#     carries one GGUF and the gateway sends text only.
#   - DRAFT / ADAPTER: dropped with a warning; they reference blobs
#     this single-GGUF artefact does not carry.
# Multi-line values (TEMPLATE, LICENSE, ...) are quoted with " or """
# by Ollama; the awk state machine below passes them through verbatim
# so that a line inside a licence text that happens to begin with
# "FROM" is never rewritten.
modelfile_out="${out%.gguf}.Modelfile"
if ! show_output="$(ollama show --modelfile "${tag}")"; then
  echo "ollama show --modelfile ${tag} failed" >&2
  rm -f "${out}"
  exit 10
fi

{
  echo "# Generated by export-gguf.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# from \`ollama show --modelfile ${tag}\`"
  echo "FROM ./$(basename "${out}")"
  printf '%s\n' "${show_output}" | awk '
    function closes(s, d,   i) {
      # true when s contains the closing delimiter d
      i = index(s, d)
      return i > 0
    }
    BEGIN { inq = 0; delim = "" }
    {
      if (inq) {
        print
        if (closes($0, delim)) { inq = 0 }
        next
      }
      if ($0 ~ /^#/ || $0 ~ /^[[:space:]]*$/) { next }
      kw = toupper($1)
      if (kw == "FROM" || kw == "DRAFT" || kw == "ADAPTER") {
        if (kw != "FROM" || seen_from) {
          printf "export-gguf.sh: dropping %s directive (blob not carried by the artefact)\n", kw > "/dev/stderr"
        }
        if (kw == "FROM") { seen_from = 1 }
        next
      }
      print
      # Ollama writes "KEYWORD value", or "PARAMETER name value" /
      # "MESSAGE role value", single-space separated, and quotes the
      # value only when it is multi-line or space-padded. Only a value
      # that *starts* with a quote can span lines; an unquoted value
      # containing a stray quote character is single-line.
      if (kw == "PARAMETER" || kw == "MESSAGE") {
        value = substr($0, length($1) + length($2) + 3)
      } else {
        value = substr($0, length($1) + 2)
      }
      if (substr(value, 1, 3) == "\"\"\"") {
        if (!closes(substr(value, 4), "\"\"\"")) { inq = 1; delim = "\"\"\"" }
      } else if (substr(value, 1, 1) == "\"") {
        if (!closes(substr(value, 2), "\"")) { inq = 1; delim = "\"" }
      }
    }
    END {
      if (inq) {
        print "export-gguf.sh: unterminated quoted value in ollama show output" > "/dev/stderr"
        exit 1
      }
    }
  '
} > "${modelfile_out}" || {
  echo "failed to derive Modelfile for ${tag}" >&2
  # Never leave a half-staged pair behind for oras-push-model.sh.
  rm -f "${modelfile_out}" "${out}"
  exit 10
}

echo "wrote GGUF:      ${out}"
echo "wrote Modelfile: ${out%.gguf}.Modelfile"
echo "sha256:          ${actual}"
