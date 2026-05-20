#!/usr/bin/env bash
#
# decrypt.sh - Decrypt a ColorNote .backup file into a JSON array of notes.
#
#   * Cipher:  AES-128-CBC with PKCS7 padding
#   * Salt:    fixed UTF-8 string "ColorNote Fixed Salt"
#   * Key/IV:  OpenSSL EVP_BytesToKey style derivation with MD5
#               key = MD5(password || salt)
#               iv  = MD5(key || password || salt)
#   * A 28-byte plaintext header at the start of the file is skipped before
#     decryption. The derived IV does not match the one actually used to
#     encrypt the first block, so the first 16 bytes of plaintext are
#     garbage; the per-record cleanup below trims it away.
#
# Usage: ./decrypt.sh <input.backup> <output.json> [password] [offset]

set -euo pipefail

usage() {
    cat >&2 <<EOF
Usage: $(basename "$0") <input-backup> <output-json> [password] [offset]

  input-backup  Path to the encrypted ColorNote .backup file.
  output-json   Path where the decrypted JSON array will be written.
  password      Backup password (default: "0000").
  offset        Bytes to skip before decryption (default: 28).
EOF
    exit 1
}

[[ $# -ge 2 && $# -le 4 ]] || usage

INPUT_FILE=$1
OUTPUT_FILE=$2
PASSWORD=${3:-0000}
OFFSET=${4:-28}

for cmd in openssl perl jq xxd; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: required command '$cmd' not found in PATH" >&2
        exit 1
    fi
done

[[ -f $INPUT_FILE ]] || { echo "error: input file not found: $INPUT_FILE" >&2; exit 1; }

SALT="ColorNote Fixed Salt"

KEY_HEX=$(printf '%s%s' "$PASSWORD" "$SALT" \
    | openssl dgst -md5 -binary \
    | xxd -p -c 32)

IV_HEX=$(
    {
        printf '%s%s' "$PASSWORD" "$SALT" | openssl dgst -md5 -binary
        printf '%s%s' "$PASSWORD" "$SALT"
    } | openssl dgst -md5 -binary | xxd -p -c 32
)

DECRYPTED=$(mktemp -t colornote-decrypt.XXXXXX)
trap 'rm -f "$DECRYPTED"' EXIT

tail -c "+$((OFFSET + 1))" "$INPUT_FILE" \
    | openssl enc -d -aes-128-cbc -K "$KEY_HEX" -iv "$IV_HEX" \
    > "$DECRYPTED"

# Record format in the decrypted stream:
#   * The decrypted body begins with an account/sync metadata blob (whose
#     first 16 bytes are garbage from the IV mismatch noted above) followed
#     by an 8-byte header (record-section type + record count).
#   * Each note record is then framed as a 4-byte big-endian uint32 length
#     prefix followed by exactly that many bytes of UTF-8 JSON.
#
# The PowerShell version splits on the regex \x00\x00.. which silently
# discards any record whose length >= 65536 bytes (the top two bytes of
# the length prefix are then non-zero). We instead locate the first note
# record by finding {"_id":<digit>, back up 4 bytes to its length prefix,
# and walk the length-prefixed frames from there.
perl -0777 -MJSON::PP -ne '
    my $data = $_;
    my $json = JSON::PP->new->utf8(0);

    $data =~ /\{"_id":\d/
        or die "could not locate first note record in decrypted stream\n";
    my $p = $-[0] - 4;
    die "first record found too early to hold a length prefix\n" if $p < 0;

    my @objs;
    my $total = length($data);
    while ($p + 4 <= $total) {
        my $len = unpack("N", substr($data, $p, 4));
        $p += 4;
        last if $len == 0 || $p + $len > $total;
        my $rec = substr($data, $p, $len);
        $p += $len;
        eval { $json->decode($rec); 1 } or do {
            warn sprintf("warning: skipping malformed record at offset %d (len %d)\n",
                         $p - $len - 4, $len);
            next;
        };
        push @objs, $rec;
    }
    print "[", join(",", @objs), "]";
' "$DECRYPTED" \
    | jq '.' > "$OUTPUT_FILE"

count=$(jq 'length' < "$OUTPUT_FILE")
echo "Decrypted $count notes to $OUTPUT_FILE"
