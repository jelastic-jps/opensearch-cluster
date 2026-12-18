#!/bin/bash
# jcm: Jelastic cluster manager for the OpenSearch cluster, driven by auto-clustering/auto-cluster.jps.
#
# Shared per-cluster TLS material, in the format of the image's generate-certs.sh (which runs only on
# single nodes): the CA key stays on the master node only, a node key never leaves its node.
#   createClusterCA                master: new CA, master node and admin certificates
#   createNodeCsr                  node:   new node key, prints its CSR (base64)
#   signNodeCsr <nodeId> <csr>     master: signs the CSR, prints "<cert>.<ca>.<salt>" (each base64)
#   installNodeCert <bundle>       node:   installs the output of signNodeCsr

set -euo pipefail

CONF_DIR="${OPENSEARCH_PATH_CONF:-/etc/opensearch}"
STACK_USER="${STACK_USER:-opensearch}"
ORG="Virtuozzo"
DAYS=3650

cd "$CONF_DIR"

ADMIN_DN="CN=admin,OU=admin,O=$ORG"
DEMO_ADMIN_DN='^\([[:blank:]]*-[[:blank:]]*\)CN=kirk,OU=client,O=client,L=test,C=de[[:blank:]]*$'
REPLACE_ADMIN_DN="s|$DEMO_ADMIN_DN|\1$ADMIN_DN|"

HOST="$(hostname -f 2>/dev/null || hostname)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
umask 077

die() { echo "$*" >&2; exit 1; }
# openssl reports progress on stderr: keep it quiet unless the command fails
run() { "$@" 2>>"$TMP/openssl.log" || { cat "$TMP/openssl.log" >&2; exit 1; }; }
b64() { base64 -w0 "$@"; }

# RID:1.2.3.4.5.5 marks the certificate as a node certificate for the security plugin
node_san() { printf 'DNS:%s,DNS:localhost,IP:127.0.0.1,RID:1.2.3.4.5.5' "$1"; }

# $1 - file prefix, $2 - CSR, $3 - subjectAltName, $4 - CA certificate, $5 - CA key
sign() {
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$3" > "$TMP/$1.ext"
    run openssl x509 -req -sha256 -days "$DAYS" -in "$2" -extfile "$TMP/$1.ext" \
        -CA "$4" -CAkey "$5" -CAserial "$TMP/ca.srl" -CAcreateserial -out "$TMP/$1.pem"
}

# $1 - file prefix, $2 - subject, $3 - subjectAltName
issue() {
    run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/$1-key.pem"   # PKCS#8
    run openssl req -new -key "$TMP/$1-key.pem" -subj "$2" -out "$TMP/$1.csr"
    sign "$1" "$TMP/$1.csr" "$3" "$TMP/root-ca.pem" "$TMP/root-ca-key.pem"
}

# drop the demo admin (kirk) certificate, the helper script bound to it and the demo settings
drop_demo() {
    rm -f kirk.pem kirk-key.pem securityadmin_demo.sh
    sed -i -e '/^plugins\.security\.allow_unsafe_democertificates:/d' -e "$REPLACE_ADMIN_DN" opensearch.yml
    chown "$STACK_USER:$STACK_USER" opensearch.yml
}

createClusterCA() {
    [ $# -eq 0 ] || die "Usage: $0 createClusterCA"
    run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$TMP/root-ca-key.pem"
    run openssl req -new -x509 -sha256 -days "$DAYS" -key "$TMP/root-ca-key.pem" \
        -subj "/O=$ORG/OU=OpenSearch/CN=Root CA $(openssl rand -hex 4)" -out "$TMP/root-ca.pem"

    issue esnode "/O=$ORG/OU=node/CN=$HOST" "$(node_san "$HOST")"
    issue admin  "/O=$ORG/OU=admin/CN=admin" "DNS:admin"

    # the CA key is kept (root only) to sign the certificates of the other cluster nodes
    install -m 600 "$TMP/root-ca-key.pem" root-ca-key.pem
    install -m 600 "$TMP/esnode.pem"      esnode.pem
    install -m 600 "$TMP/esnode-key.pem"  esnode-key.pem
    install -m 600 "$TMP/admin.pem"       admin.pem
    install -m 600 "$TMP/admin-key.pem"   admin-key.pem
    install -m 600 "$TMP/root-ca.pem"     root-ca.pem
    chown "$STACK_USER:$STACK_USER" esnode.pem esnode-key.pem admin.pem admin-key.pem root-ca.pem

    drop_demo
}

createNodeCsr() {
    [ $# -eq 0 ] || die "Usage: $0 createNodeCsr"
    # a clone copies the master's CA key to every node: only the master node keeps it
    rm -f root-ca-key.pem
    run openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out esnode-key.pem.new   # PKCS#8
    run openssl req -new -key esnode-key.pem.new -subj "/O=$ORG/OU=node/CN=$HOST" -out "$TMP/esnode.csr"
    b64 "$TMP/esnode.csr"
}

signNodeCsr() {
    [ $# -eq 2 ] || die "Usage: $0 signNodeCsr <nodeId> <csr>"
    [[ $1 =~ ^[0-9]+$ ]] || die "Invalid node id '$1'"
    [ -f root-ca-key.pem ] || die "Cluster CA key $CONF_DIR/root-ca-key.pem not found"
    printf '%s' "$2" | base64 -d > "$TMP/esnode.csr"
    run openssl req -in "$TMP/esnode.csr" -noout -verify > /dev/null

    # the node hostname (node<ID>-<env domain>) is the CN and the DNS name of its certificate
    local subject node salt
    subject="$(openssl req -in "$TMP/esnode.csr" -noout -subject -nameopt RFC2253)"
    [[ $subject =~ ^subject=CN=(node$1-[A-Za-z0-9.-]+),OU=node,O=$ORG$ ]] || die "Unexpected CSR $subject"
    node="${BASH_REMATCH[1]}"
    sign esnode "$TMP/esnode.csr" "$(node_san "$node")" root-ca.pem root-ca-key.pem

    salt="$(sed -n 's/^plugins\.security\.compliance\.salt:[[:space:]]*//p' opensearch.yml | head -n 1)"
    # base64 never contains '.', so it separates the fields safely, whatever the salt holds
    printf '%s.%s.%s' "$(b64 "$TMP/esnode.pem")" "$(b64 root-ca.pem)" "$(printf '%s' "$salt" | b64)"
}

installNodeCert() {
    [ $# -eq 1 ] || die "Usage: $0 installNodeCert <bundle>"
    local cert ca salt
    IFS=. read -r cert ca salt <<< "$1"
    printf '%s' "$cert" | base64 -d > "$TMP/esnode.pem"
    printf '%s' "$ca" | base64 -d > "$TMP/root-ca.pem"
    salt="$(printf '%s' "$salt" | base64 -d)"
    [ -s "$TMP/esnode.pem" ] && [ -s "$TMP/root-ca.pem" ] || die "Malformed certificate bundle"
    [ -f esnode-key.pem.new ] || die "Node key $CONF_DIR/esnode-key.pem.new not found"
    run openssl verify -CAfile "$TMP/root-ca.pem" "$TMP/esnode.pem" > /dev/null
    [ "$(openssl x509 -in "$TMP/esnode.pem" -noout -pubkey)" = "$(openssl pkey -in esnode-key.pem.new -pubout)" ] \
        || die "Certificate does not match the node key"

    install -m 600 "$TMP/esnode.pem"   esnode.pem
    install -m 600 esnode-key.pem.new  esnode-key.pem
    install -m 600 "$TMP/root-ca.pem"  root-ca.pem
    rm -f esnode-key.pem.new
    chown "$STACK_USER:$STACK_USER" esnode.pem esnode-key.pem root-ca.pem

    # only the master node holds the admin certificate
    rm -f admin.pem admin-key.pem

    # all nodes share the master's audit salt; delete and append: no sed escaping of the value
    if [ -n "$salt" ]; then
        sed -i '/^plugins\.security\.compliance\.salt:/d' opensearch.yml
        printf 'plugins.security.compliance.salt: %s\n' "$salt" >> opensearch.yml
    fi

    drop_demo
}

cmd="${1:-}"
shift || true
case "$cmd" in
    createClusterCA|createNodeCsr|signNodeCsr|installNodeCert) "$cmd" "$@" ;;
    *) die "Usage: $0 createClusterCA|createNodeCsr|signNodeCsr|installNodeCert ..." ;;
esac
