#!/usr/bin/env bash
# Resolve an Ollama model tag to the GGUF blob that backs it.
#
# Usage:
#   export-gguf.sh <model-tag> <output-path>
#
# Example:
#   export-gguf.sh muse-glimmer-1.5:30b ./stage/muse-glimmer-1.5-30b.gguf
#
# Ollama stores each model as content-addressed blobs under
# $OLLAMA_MODELS/blobs/sha256-<hex>. Rather than parse Ollama's
# manifest store (whose layout changed in 0.40: a `manifests-v2/`
# tree, and manifest *lists* with one child per runner variant —
# muse-glimmer-1.5 ships that way), this script asks Ollama itself:
# the first FROM line of `ollama show --modelfile <tag>` is the
# resolved GGUF blob path for the variant this host would run. The
# script validates that path, copies the blob, verifies its sha256
# against the digest in its filename, and emits a Modelfile beside it
# (derived from the same `ollama show` output, so RENDERER/PARSER/
# PARAMETER/LICENSE survive) so the air-gap side has everything needed
# for `ollama create`.
#
# Run it on a Linux staging host: on Apple silicon Ollama may select
# a model's MLX (safetensors) variant, which is not a GGUF and is
# rejected below.
#
# Dependencies: ollama, sha256sum.

set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <model-tag> <output-path>" >&2
  exit 2
fi

tag="$1"
out="$2"

for cmd in ollama sha256sum; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "missing required command: ${cmd}" >&2
    exit 3
  fi
done

# Confirm the tag is present locally; run `ollama pull` separately on a
# connected host if it is not. This script deliberately does not call
# `ollama pull` on the caller's behalf — the whole point is that the
# next step may run disconnected.
if ! ollama list 2>/dev/null | awk -v tag="${tag}" 'NR>1 && $1 == tag { found = 1 } END { exit !found }'; then
  # awk string equality, not a regex: tags contain regex metachars
  # (e.g. muse-glimmer-1.5:30b). awk reads to EOF, so there is no
  # grep -q early-exit/SIGPIPE race under pipefail.
  echo "model tag not found locally: ${tag}" >&2
  echo "run: ollama pull ${tag}" >&2
  exit 4
fi

ollama_home="${OLLAMA_MODELS:-${HOME}/.ollama/models}"
if [[ ! -d "${ollama_home}/blobs" ]]; then
  echo "ollama blob store not found at ${ollama_home}/blobs" >&2
  echo "set OLLAMA_MODELS if you overrode the default" >&2
  exit 5
fi
blobs_dir="$(cd "${ollama_home}/blobs" && pwd -P)"

if ! show_output="$(ollama show --modelfile "${tag}")"; then
  echo "ollama show --modelfile ${tag} failed" >&2
  exit 10
fi

# Ollama always writes the model reference as the first directive.
# awk reads to EOF (no early exit) so printf never sees SIGPIPE under
# pipefail.
from_line="$(printf '%s\n' "${show_output}" | awk '!/^#/ && NF && !done { print; done = 1 }')"
if [[ "${from_line}" != FROM\ * ]]; then
  echo "unexpected ollama show output for ${tag}: first directive is not FROM" >&2
  exit 6
fi
blob_file="${from_line#FROM }"

# The path comes from Ollama's own store, so today's threat model
# requires an already-tampered local store for this to matter — but
# validating the shape before it touches cp is cheap. A value like
# "../../../etc/shadow" must never reach cp. Require a regular file
# (not a symlink: its target could be anywhere, and the directory
# check below would not see it) named sha256-<64 hex> directly in
# <blobs_dir>, compared after resolving directory symlinks.
blob_name="$(basename "${blob_file}")"
if [[ ! "${blob_name}" =~ ^sha256-[0-9a-f]{64}$ ]]; then
  echo "${tag}: model reference is not a GGUF blob: ${blob_file}" >&2
  echo "(an MLX/safetensors variant? run this on a Linux staging host)" >&2
  exit 7
fi
if [[ -L "${blob_file}" ]]; then
  echo "${tag}: blob ${blob_file} is a symlink; refusing to follow it" >&2
  exit 7
fi
if [[ ! -f "${blob_file}" ]]; then
  echo "GGUF blob missing on disk: ${blob_file}" >&2
  exit 8
fi
blob_parent="$(cd "$(dirname "${blob_file}")" && pwd -P)"
if [[ "${blob_parent}" != "${blobs_dir}" ]]; then
  echo "${tag}: blob ${blob_file} is outside ${blobs_dir}" >&2
  echo "set OLLAMA_MODELS to the store the ollama server uses" >&2
  exit 7
fi
if [[ "$(head -c 4 "${blob_file}")" != "GGUF" ]]; then
  echo "${tag}: blob ${blob_file} is not a GGUF file (bad magic)" >&2
  exit 7
fi
# A split GGUF (llama.cpp gguf-split) is stored as several model
# layers, and `ollama show --modelfile` names only the first, so
# copying it would silently stage a fragment. Every shard carries a
# split.count key in its GGUF header. Heuristic: look for that key
# name in the first 64 MiB (the header, including tokenizer arrays,
# fits well inside that). grep -c reads to EOF, so head never sees
# SIGPIPE under pipefail.
split_hits="$(head -c 67108864 "${blob_file}" | LC_ALL=C grep -a -F -c 'split.count' || true)"
if [[ "${split_hits:-0}" -ne 0 ]]; then
  echo "${tag}: ${blob_file} is one shard of a split GGUF; not supported" >&2
  echo "(this script stages exactly one GGUF file per model)" >&2
  exit 11
fi
gguf_digest="sha256:${blob_name#sha256-}"

# Stage into temporary files beside the outputs and rename them into
# place only after every check has passed, so an interrupted copy, a
# full disk or a failed check never leaves a truncated GGUF or a
# half-written Modelfile at the final paths (oras-push-model.sh would
# happily push either). Same directory, so the rename is atomic.
out_dir="$(dirname "${out}")"
mkdir -p "${out_dir}"
modelfile_out="${out%.gguf}.Modelfile"
tmp_gguf="$(mktemp "${out}.tmp.XXXXXX")"
tmp_modelfile="$(mktemp "${modelfile_out}.tmp.XXXXXX")"
trap 'rm -f "${tmp_gguf}" "${tmp_modelfile}"' EXIT
cp "${blob_file}" "${tmp_gguf}"

# Verify the checksum end-to-end. A silent corruption here would be
# nearly impossible to diagnose on the cluster side, so we pay the
# extra sha256sum pass on the staging host where debugging is cheap.
expected="${gguf_digest#sha256:}"
actual="$(sha256sum "${tmp_gguf}" | awk '{print $1}')"
if [[ "${expected}" != "${actual}" ]]; then
  echo "checksum mismatch: expected ${expected}, got ${actual}" >&2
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
#   - CAPABILITY vision: dropped with the projector. `ollama create`
#     accepts and stores an explicit capability as-is, so keeping it
#     would advertise image input the staged model cannot serve.
#   - DRAFT / ADAPTER: dropped with a warning; they reference blobs
#     this single-GGUF artefact does not carry.
# Multi-line values (TEMPLATE, LICENSE, ...) are quoted with " or """
# by Ollama; the awk state machine below passes them through verbatim
# so that a line inside a licence text that happens to begin with
# "FROM" or "#" is never rewritten or dropped. It closes a quoted value
# the way Ollama's own parser does (parser.go, v0.40.25): only at the
# end of a line whose right-trimmed text ends with the delimiter, so a
# """ in the middle of a template line does not end the value.

{
  echo "# Generated by export-gguf.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# from \`ollama show --modelfile ${tag}\`"
  echo "FROM ./$(basename "${out}")"
  printf '%s\n' "${show_output}" | awk '
    function rtrim(s) { sub(/[[:space:]]+$/, "", s); return s }
    function endswith(s, d) {
      return length(s) >= length(d) && substr(s, length(s) - length(d) + 1) == d
    }
    BEGIN { inq = 0; delim = "" }
    {
      if (inq) {
        print
        if (endswith(rtrim($0), delim)) { inq = 0 }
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
      if (kw == "CAPABILITY" && tolower($2) == "vision") {
        print "export-gguf.sh: dropping CAPABILITY vision (projector not carried by the artefact)" > "/dev/stderr"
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
      # Same minimum lengths as Ollama unquote(): """x""" needs 6+
      # characters to close on its opening line, "x" needs 2+.
      v = rtrim(value)
      if (substr(v, 1, 3) == "\"\"\"") {
        if (!(length(v) >= 6 && endswith(v, "\"\"\""))) { inq = 1; delim = "\"\"\"" }
      } else if (substr(v, 1, 1) == "\"") {
        if (!(length(v) >= 2 && endswith(v, "\""))) { inq = 1; delim = "\"" }
      }
    }
    END {
      if (inq) {
        print "export-gguf.sh: unterminated quoted value in ollama show output" > "/dev/stderr"
        exit 1
      }
    }
  '
} > "${tmp_modelfile}" || {
  echo "failed to derive Modelfile for ${tag}" >&2
  exit 10
}

# mktemp creates 0600 files; give the staged pair the mode a plain
# file created under the caller's umask would have.
chmod "$(printf '%04o' $(( 0666 & ~$(umask) )))" "${tmp_gguf}" "${tmp_modelfile}"
# Each rename is atomic, the pair is not. Remove the old Modelfile
# first: if the run stops between the steps below, what is left is a
# GGUF with no Modelfile, which oras-push-model.sh refuses (exit 5),
# never new weights beside an old Modelfile (stale RENDERER, PARSER,
# PARAMETER or LICENSE). Re-running the export repairs it.
rm -f "${modelfile_out}"
mv -f "${tmp_gguf}" "${out}"
mv -f "${tmp_modelfile}" "${modelfile_out}"

echo "wrote GGUF:      ${out}"
echo "wrote Modelfile: ${modelfile_out}"
echo "sha256:          ${actual}"
