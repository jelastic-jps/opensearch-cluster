#!/bin/bash
# jcm: Jelastic cluster manager for the OpenSearch cluster, driven by auto-clustering/auto-cluster.jps.
#
# Shared per-cluster CA: its key stays on the master node only; a node key never leaves its node.
#   createClusterCA <masterNodeId> <envDomain>     master: new CA, master node and admin certificates
#   createNodeCsr <nodeId>                         node:   new node key, prints its CSR (base64)
#   signNodeCsr <nodeId> <envDomain> <csr>         master: signs the CSR, prints "<cert>.<ca>.<salt>" (each base64)
#   installNodeCert <bundle>                       node:   installs the output of signNodeCsr
set -e

CONF=/etc/opensearch
YML=$CONF/opensearch.yml

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
umask 077

die() { echo "$*" >&2; exit 1; }
run() { "$@" 2>>"$TMP/openssl.log" || { cat "$TMP/openssl.log" >&2; exit 1; }; }
b64() { base64 -w0 "$@"; }

node_id() { [[ $1 =~ ^[0-9]+$ ]] || die "Invalid node id '$1'"; }
node_san() { printf 'DNS:node%s-%s,DNS:localhost,IP:127.0.0.1,RID:1.2.3.4.5.5' "$1" "$2"; }

# sign_csr <name> <csr> <subjectAltName> <ca> <caKey>: writes $TMP/<name>.pem
sign_csr() {
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$3" > "$TMP/$1.ext"
  run openssl x509 -req -sha256 -days 3650 -in "$2" -extfile "$TMP/$1.ext" -CA "$4" -CAkey "$5" \
    -set_serial "0x$(openssl rand -hex 16)" -out "$TMP/$1.pem"
}

# Drop the demo certificate settings: the admin DN becomes the one issued by createClusterCA.
use_cluster_certs() {
  sed -ci -e '/^plugins\.security\.allow_unsafe_democertificates:/d' \
    -e 's|^\([[:blank:]]*-[[:blank:]]*\)CN=kirk,OU=client,O=client,L=test,C=de[[:blank:]]*$|\1CN=admin,OU=admin,O=Virtuozzo|' "$YML"
}

createClusterCA() {
  [ $# -eq 2 ] || die "Usage: $0 createClusterCA <masterNodeId> <envDomain>"
  node_id "$1"
  run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$TMP/root-ca-key.pem"
  run openssl req -new -x509 -sha256 -days 3650 -key "$TMP/root-ca-key.pem" \
    -subj "/O=Virtuozzo/OU=OpenSearch/CN=Root CA $(openssl rand -hex 4)" -out "$TMP/root-ca.pem"
  issue() {
    run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/$1-key.pem"
    run openssl req -new -key "$TMP/$1-key.pem" -subj "$2" -out "$TMP/$1.csr"
    sign_csr "$1" "$TMP/$1.csr" "$3" "$TMP/root-ca.pem" "$TMP/root-ca-key.pem"
  }
  issue esnode "/O=Virtuozzo/OU=node/CN=node$1" "$(node_san "$1" "$2")"
  issue admin "/O=Virtuozzo/OU=admin/CN=admin" "DNS:admin"
  install -m 600 -o root -g root "$TMP/root-ca-key.pem" "$CONF/root-ca-key.pem"
  # root-ca.pem goes last: until then the node keeps a consistent set of the previous files.
  for f in esnode-key.pem esnode.pem admin-key.pem admin.pem root-ca.pem; do
    install -m 600 -o opensearch -g opensearch "$TMP/$f" "$CONF/$f"
  done
  use_cluster_certs
}

createNodeCsr() {
  [ $# -eq 1 ] || die "Usage: $0 createNodeCsr <nodeId>"
  node_id "$1"
  rm -f "$CONF/root-ca-key.pem"
  run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$CONF/esnode-key.pem.new"
  run openssl req -new -key "$CONF/esnode-key.pem.new" -subj "/O=Virtuozzo/OU=node/CN=node$1" -out "$TMP/esnode.csr"
  b64 "$TMP/esnode.csr"
}

signNodeCsr() {
  [ $# -eq 3 ] || die "Usage: $0 signNodeCsr <nodeId> <envDomain> <csr>"
  node_id "$1"
  [ -f "$CONF/root-ca-key.pem" ] || die "Cluster CA key $CONF/root-ca-key.pem not found"
  printf '%s' "$3" | base64 -d > "$TMP/esnode.csr"
  run openssl req -in "$TMP/esnode.csr" -noout -verify > /dev/null
  local subject salt
  subject=$(openssl req -in "$TMP/esnode.csr" -noout -subject -nameopt RFC2253)
  [ "$subject" = "subject=CN=node$1,OU=node,O=Virtuozzo" ] || die "Unexpected CSR $subject"
  sign_csr esnode "$TMP/esnode.csr" "$(node_san "$1" "$2")" "$CONF/root-ca.pem" "$CONF/root-ca-key.pem"
  salt=$(sed -n 's/^plugins\.security\.compliance\.salt:[[:space:]]*//p' "$YML" | head -n 1)
  # base64 never contains '.', so it separates the fields safely, whatever the salt holds.
  printf '%s.%s.%s' "$(b64 "$TMP/esnode.pem")" "$(b64 "$CONF/root-ca.pem")" "$(printf '%s' "$salt" | b64)"
}

installNodeCert() {
  [ $# -eq 1 ] || die "Usage: $0 installNodeCert <bundle>"
  local cert ca salt
  IFS=. read -r cert ca salt <<< "$1"
  printf '%s' "$cert" | base64 -d > "$TMP/esnode.pem"
  printf '%s' "$ca" | base64 -d > "$TMP/root-ca.pem"
  salt=$(printf '%s' "$salt" | base64 -d)
  [ -s "$TMP/esnode.pem" ] && [ -s "$TMP/root-ca.pem" ] || die "Malformed certificate bundle"
  [ -f "$CONF/esnode-key.pem.new" ] || die "Node key $CONF/esnode-key.pem.new not found"
  run openssl verify -CAfile "$TMP/root-ca.pem" "$TMP/esnode.pem" > /dev/null
  [ "$(openssl x509 -in "$TMP/esnode.pem" -noout -pubkey)" = "$(openssl pkey -in "$CONF/esnode-key.pem.new" -pubout)" ] \
    || die "Certificate does not match the node key"
  install -m 600 -o opensearch -g opensearch "$TMP/esnode.pem" "$CONF/esnode.pem"
  install -m 600 -o opensearch -g opensearch "$CONF/esnode-key.pem.new" "$CONF/esnode-key.pem"
  rm -f "$CONF/esnode-key.pem.new"
  install -m 600 -o opensearch -g opensearch "$TMP/root-ca.pem" "$CONF/root-ca.pem"
  rm -f "$CONF/admin.pem" "$CONF/admin-key.pem"
  # All nodes need the master's audit salt. Delete and append: no sed escaping of the value.
  if [ -n "$salt" ]; then
    sed -ci '/^plugins\.security\.compliance\.salt:/d' "$YML"
    printf 'plugins.security.compliance.salt: %s\n' "$salt" >> "$YML"
  fi
  use_cluster_certs
}

cmd=$1
shift || true
case $cmd in
  createClusterCA|createNodeCsr|signNodeCsr|installNodeCert) "$cmd" "$@" ;;
  *) die "Usage: $0 createClusterCA|createNodeCsr|signNodeCsr|installNodeCert ..." ;;
esac
