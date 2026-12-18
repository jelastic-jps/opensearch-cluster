#!/bin/bash
# Generates shared per-cluster TLS material (CA, node and admin certificates) to replace
# the per-container certificates of generate-certs.sh on the OpenSearch cluster nodes.
#
# Runs from auto-clustering/auto-cluster.jps as "jcm <command>". Only the master node keeps
# the CA key. Cluster nodes must keep a shared CA.
#   createClusterCA              master: CA, node and admin certificates, unique salt
#   createNodeCsr                node:   node key, prints its CSR (base64)
#   signNodeCsr <nodeId> <csr>   master: prints the node certificate, CA and salt (base64, '.' separated)
#   installNodeCert <bundle>     node:   installs the output of signNodeCsr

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

# $1 - file prefix, $2 - subject, $3 - subjectAltName
issue() {
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/$1-key.pem"   # PKCS#8
    openssl req -new -key "$TMP/$1-key.pem" -subj "$2" -out "$TMP/$1.csr"
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$3" > "$TMP/$1.ext"
    openssl x509 -req -sha256 -days "$DAYS" -in "$TMP/$1.csr" -extfile "$TMP/$1.ext" \
        -CA "$TMP/root-ca.pem" -CAkey "$TMP/ca-key.pem" -CAcreateserial -out "$TMP/$1.pem"
}

# no arguments; runs on the master node
createClusterCA() {
    # CA (only needed to sign the two certificates below, dropped afterwards)
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$TMP/ca-key.pem"
    openssl req -new -x509 -sha256 -days "$DAYS" -key "$TMP/ca-key.pem" \
        -subj "/O=$ORG/OU=OpenSearch/CN=Root CA $(openssl rand -hex 4)" -out "$TMP/root-ca.pem"

    # RID:1.2.3.4.5.5 marks the certificate as a node certificate for the security plugin
    issue esnode "/O=$ORG/OU=node/CN=$HOST" "DNS:$HOST,DNS:localhost,IP:127.0.0.1,RID:1.2.3.4.5.5"
    issue admin  "/O=$ORG/OU=admin/CN=admin" "DNS:admin"

    install -m 600 "$TMP/root-ca.pem"   root-ca.pem
    install -m 600 "$TMP/esnode.pem"     esnode.pem
    install -m 600 "$TMP/esnode-key.pem" esnode-key.pem
    install -m 600 "$TMP/admin.pem"      admin.pem
    install -m 600 "$TMP/admin-key.pem"  admin-key.pem
    # unlike generate-certs.sh, keep the CA key (root only) to sign the certificates of the other nodes
    install -m 600 "$TMP/ca-key.pem"     root-ca-key.pem

    # drop the demo admin (kirk) certificate and the helper script bound to it
    rm -f kirk.pem kirk-key.pem securityadmin_demo.sh

    # point the security plugin at the new admin certificate, unique salt, no demo certificates
    sed -i -e '/^plugins\.security\.allow_unsafe_democertificates:/d' \
           -e "$REPLACE_ADMIN_DN" \
           -e "s|^\(plugins\.security\.compliance\.salt:\).*|\1 $(openssl rand -hex 8)|" \
           opensearch.yml

    chown "$STACK_USER:$STACK_USER" opensearch.yml root-ca.pem esnode.pem esnode-key.pem admin.pem admin-key.pem
}

# no arguments; runs on a node other than the master
createNodeCsr() {
    # a clone copies the master's CA key to every node: only the master node keeps it
    rm -f root-ca-key.pem

    # node key (kept as esnode-key.pem.new until its certificate is installed)
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/esnode-key.pem"   # PKCS#8
    openssl req -new -key "$TMP/esnode-key.pem" -subj "/O=$ORG/OU=node/CN=$HOST" -out "$TMP/esnode.csr"

    install -m 600 "$TMP/esnode-key.pem" esnode-key.pem.new

    base64 -w0 "$TMP/esnode.csr"
}

# $1 - node id, $2 - CSR of the node (base64); runs on the master node
signNodeCsr() {
    [ -f root-ca-key.pem ] || { echo "Cluster CA key $CONF_DIR/root-ca-key.pem not found" >&2; exit 1; }

    printf '%s' "$2" | base64 -d > "$TMP/esnode.csr"
    install -m 600 root-ca.pem     "$TMP/root-ca.pem"
    install -m 600 root-ca-key.pem "$TMP/ca-key.pem"

    # the CSR of node<ID>: its hostname (node<ID>-<env domain>) is the CN and the DNS name of the certificate
    CSR_SUBJECT="$(openssl req -in "$TMP/esnode.csr" -noout -subject -nameopt RFC2253 2>/dev/null || true)"
    if [[ "$1" =~ ^[0-9]+$ ]] &&
        [[ "$CSR_SUBJECT" =~ ^subject=CN=(node$1-[A-Za-z0-9.-]+),OU=node,O=$ORG$ ]] &&
        openssl req -in "$TMP/esnode.csr" -noout -verify >/dev/null 2>&1; then
        HOST="${BASH_REMATCH[1]}"
    else
        echo "Unexpected CSR of node '$1': $CSR_SUBJECT" >&2
        exit 1
    fi

    # RID:1.2.3.4.5.5 marks the certificate as a node certificate for the security plugin
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "DNS:$HOST,DNS:localhost,IP:127.0.0.1,RID:1.2.3.4.5.5" > "$TMP/esnode.ext"
    openssl x509 -req -sha256 -days "$DAYS" -in "$TMP/esnode.csr" -extfile "$TMP/esnode.ext" \
        -CA "$TMP/root-ca.pem" -CAkey "$TMP/ca-key.pem" -CAcreateserial -out "$TMP/esnode.pem"

    # the cluster shares the master's salt; base64 never contains '.', so it separates the values safely
    SALT="$(sed -n 's/^plugins\.security\.compliance\.salt:[[:space:]]*//p' opensearch.yml | head -n 1)"
    printf '%s.%s.%s' "$(base64 -w0 "$TMP/esnode.pem")" "$(base64 -w0 "$TMP/root-ca.pem")" "$(printf '%s' "$SALT" | base64 -w0)"
}

# $1 - output of signNodeCsr; runs on the node of createNodeCsr
installNodeCert() {
    IFS=. read -r CERT CA SALT <<< "$1"
    printf '%s' "$CERT" | base64 -d > "$TMP/esnode.pem"
    printf '%s' "$CA" | base64 -d > "$TMP/root-ca.pem"
    SALT="$(printf '%s' "$SALT" | base64 -d)"

    # the certificate of the node key from createNodeCsr, signed by the cluster CA; the hex salt of createClusterCA
    if ! { [ -f esnode-key.pem.new ] && [[ "$SALT" =~ ^[[:alnum:]]*$ ]] &&
        openssl verify -CAfile "$TMP/root-ca.pem" "$TMP/esnode.pem" >/dev/null 2>&1 &&
        [[ "$(openssl x509 -in "$TMP/esnode.pem" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in esnode-key.pem.new -pubout 2>/dev/null)" ]]; }; then
        echo "Unexpected node certificate bundle" >&2
        exit 1
    fi

    install -m 600 "$TMP/root-ca.pem"   root-ca.pem
    install -m 600 "$TMP/esnode.pem"     esnode.pem
    install -m 600 esnode-key.pem.new    esnode-key.pem
    rm -f esnode-key.pem.new

    # drop the admin certificate (the master node only holds it), the demo admin (kirk) certificate and the helper script bound to it
    rm -f admin.pem admin-key.pem kirk.pem kirk-key.pem securityadmin_demo.sh

    # point the security plugin at the cluster admin certificate, cluster salt, no demo certificates
    sed -i -e '/^plugins\.security\.allow_unsafe_democertificates:/d' \
           -e "$REPLACE_ADMIN_DN" \
           ${SALT:+-e "s|^\(plugins\.security\.compliance\.salt:\).*|\1 $SALT|"} \
           opensearch.yml

    chown "$STACK_USER:$STACK_USER" opensearch.yml root-ca.pem esnode.pem esnode-key.pem
}

case "${1:-}" in
    createClusterCA) createClusterCA ;;
    createNodeCsr)   createNodeCsr ;;
    signNodeCsr)     signNodeCsr "${2:-}" "${3:-}" ;;
    installNodeCert) installNodeCert "${2:-}" ;;
    *)
        echo "Usage: $0 createClusterCA|createNodeCsr|signNodeCsr <nodeId> <csr>|installNodeCert <bundle>" >&2
        exit 1
        ;;
esac
