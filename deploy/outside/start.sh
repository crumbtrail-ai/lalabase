#!/bin/sh
# Our own certificate authority, made once and kept in the volume; the app trusts it next to the public ones.
set -e
cd /certs
if [ ! -f bundle.pem ]; then
  names="DNS:api.openai.com,DNS:push.example.com"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Lalabase sandbox CA" -keyout ca.key -out ca.crt \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=sandbox" -keyout server.key -out server.csr 2>/dev/null
  printf "subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid\nsubjectKeyIdentifier=hash\n" "$names" > ext
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 -extfile ext -out server.crt 2>/dev/null
  cat /etc/ssl/certs/ca-certificates.crt ca.crt > bundle.tmp
  chmod 644 bundle.tmp ca.crt
  chmod 600 ca.key server.key
  mv bundle.tmp bundle.pem
fi
exec python -u /srv/server.py
