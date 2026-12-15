#!/bin/bash

# Captures the current clipboard as a JSON entry on stdout. In watch mode,
# wl-paste invokes this with the payload on stdin and the mime as $1. Without
# arguments, it snapshots the current selection itself.

set -o pipefail
umask 077

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy"
IMAGE_DIR="$STATE_DIR/clipboard-images"
IMAGE_MAX_BYTES=$((20 * 1024 * 1024))
# Bigger texts aren't kept at all (keeping a cut-down copy would paste
# something other than what you copied). The whole history is rewritten on
# every copy, so one huge log would slow down every copy after it.
TEXT_MAX_BYTES=$((1024 * 1024))
# Copied images are yours alone: each file is already 0600 (mktemp), and the
# folder listing shouldn't be open to other users either.
mkdir -p "$IMAGE_DIR"
chmod 700 "$IMAGE_DIR" 2>/dev/null || true

types=$(wl-paste --list-types 2>/dev/null || true)

if [[ ${CLIPBOARD_STATE:-} == "sensitive" ]] || grep -qx 'x-kde-passwordManagerHint' <<<"$types"; then
  exit 0
fi

emit_image() {
  local mime="$1"
  local ext tmp hash file meta inode gen

  ext=${mime#image/}
  [[ $ext == jpeg ]] && ext=jpg
  [[ $ext =~ ^[A-Za-z0-9]+$ ]] || return 0

  tmp=$(mktemp --tmpdir="$IMAGE_DIR" clipboard.XXXXXX) || return 0
  # Hard cap regardless of what the source claims: an unbounded `cat` here
  # would let anything that can write to the clipboard (any app, a web
  # page's "copy image") grow this directory without limit.
  head -c "$IMAGE_MAX_BYTES" >"$tmp"
  if [[ ! -s $tmp ]]; then
    rm -f "$tmp"
    return 0
  fi

  hash=$(sha256sum "$tmp" | awk '{print $1}')
  file="$IMAGE_DIR/$hash.$ext"
  # Same protocol as the native omarchy.clipboard, which shares this folder
  # and the history: the file lands under its .lock (its sweep and image
  # cleanup take the same lock) with a fresh mtime, so neither side's orphan
  # cleanup can take it before the new entry is in the history, and the
  # entry carries the file's inode and a capture generation.
  meta=$(
    {
      flock 9 || exit 1
      mv -f -- "$tmp" "$file" || exit 1
      gen=0
      [[ -f $IMAGE_DIR/.gen ]] && read -r gen <"$IMAGE_DIR/.gen" || true
      [[ $gen =~ ^[0-9]+$ ]] || gen=0
      gen=$((gen + 1))
      printf '%s\n' "$gen" >"$IMAGE_DIR/.gen"
      printf '%s %s\n' "$(stat -c '%i' -- "$file")" "$gen"
    } 9>"$IMAGE_DIR/.lock"
  ) || { rm -f -- "$tmp"; return 0; }
  read -r inode gen <<<"$meta"

  jq -cn --arg mime "$mime" --arg path "$file" --arg inode "$inode" --argjson gen "$gen" --arg captured_at "$(date +'%A %H:%M')" \
    '{type:"image", mime:$mime, path:$path, inode:$inode, gen:$gen, capturedAt:$captured_at}'
}

emit_text() {
  head -c $((TEXT_MAX_BYTES + 1)) | TEXT_MAX_BYTES=$TEXT_MAX_BYTES perl -MEncode=decode,FB_CROAK,LEAVE_SRC -MJSON::PP=encode_json -0777 -e '
    my $raw = <STDIN>;
    exit unless length $raw;
    exit if length($raw) > $ENV{TEXT_MAX_BYTES};

    my $encoding;
    my $heuristic_encoding = 0;
    if ($raw =~ /^(?:\xFF\xFE|\xFE\xFF)/) {
      $encoding = "UTF-16";
    } elsif (length($raw) % 2 == 0 && index($raw, "\0") >= 0) {
      my $units = length($raw) / 2;
      my $nuls = $raw =~ tr/\0/\0/;

      # Neither byte lane can reach the padding threshold when the entire
      # payload contains fewer NULs than that, so avoid two full string passes.
      if ($nuls * 4 >= $units * 3) {
        my $even_bytes = $raw;
        $even_bytes =~ s/(.)./$1/sg;
        my $even_nuls = $even_bytes =~ tr/\0/\0/;
        undef $even_bytes;

        my $odd_bytes = $raw;
        $odd_bytes =~ s/.(.)/$1/sg;
        my $odd_nuls = $odd_bytes =~ tr/\0/\0/;

        # BOM-less UTF-16 is indistinguishable from NUL-separated bytes. Decode
        # only when at least three quarters of the code units have consistent
        # padding and fewer than one quarter have NULs in the opposite byte.
        if ($odd_nuls * 4 >= $units * 3 && $even_nuls * 4 < $units) {
          $encoding = "UTF-16LE";
          $heuristic_encoding = 1;
        } elsif ($even_nuls * 4 >= $units * 3 && $odd_nuls * 4 < $units) {
          $encoding = "UTF-16BE";
          $heuristic_encoding = 1;
        }
      }
    }

    my $text = $encoding ? eval { decode($encoding, $raw, FB_CROAK | LEAVE_SRC) } : undef;
    if ($heuristic_encoding && defined($text) && $text =~ /[\x00-\x08\x0E-\x1A\x1C-\x1F]/) {
      $text = undef;
    }
    $text = decode("UTF-8", $raw) unless defined $text;
    print "{\"type\":\"text\",\"text\":", encode_json($text), "}\n";
  '
}

case "${1:-}" in
text) emit_text; exit 0 ;;
image/*) emit_image "$1"; exit 0 ;;
esac

for mime in image/png image/jpeg image/webp image/gif image/bmp image/tiff; do
  if grep -qx "$mime" <<<"$types"; then
    timeout 2s wl-paste --type "$mime" 2>/dev/null | emit_image "$mime"
    exit 0
  fi
done

if grep -q '^text/' <<<"$types" || grep -qx 'UTF8_STRING' <<<"$types" || grep -qx 'STRING' <<<"$types"; then
  wl-paste --type text --no-newline 2>/dev/null | emit_text
fi
