#!/usr/bin/env bash

# RFC 9881 SubjectPublicKeyInfo for ML-DSA-87, with absent parameters.
require_runtime_pack_pq_key() {
  local file=$1 prefix
  [[ -f $file && ! -L $file && $(wc -c <"$file") -eq 2614 ]] ||
    die 'expected an ML-DSA-87 public key in DER format'
  prefix=$(od -An -v -tx1 -N22 "$file" | tr -d '[:space:]')
  [[ $prefix == 30820a32300b060960864801650304031303820a2100 ]] ||
    die 'unexpected runtime-pack public key algorithm'
}

runtime_pack_pq_message() {
  printf 'mitosu-runtime-pack-manifest-v1\0'
  cat -- "$1"
}
