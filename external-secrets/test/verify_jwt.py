"""verify_jwt.py JWKS TOKEN: verify an ES256 JWT-SVID against a JWKS.

Picks the key by the token's kid, rebuilds it as a PEM public key and the
signature as DER (RFC 7518 3.4 sends R || S), and verifies with
`openssl dgst`. Standard library and openssl only. Exits non-zero when
the kid is unknown, the algorithm is not ES256, or the signature fails.
"""

import base64
import json
import os
import subprocess
import sys
import tempfile

# DER SubjectPublicKeyInfo prefix for an uncompressed P-256 point.
P256_SPKI_PREFIX = bytes.fromhex(
    "3059301306072a8648ce3d020106082a8648ce3d030107034200"
)


def b64url(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def der_int(b):
    b = b.lstrip(b"\x00") or b"\x00"
    if b[0] & 0x80:
        b = b"\x00" + b
    return b"\x02" + bytes([len(b)]) + b


def main():
    jwks = json.load(open(sys.argv[1]))
    token = open(sys.argv[2]).read().strip()
    head_b64, payload_b64, sig_b64 = token.split(".")
    header = json.loads(b64url(head_b64))
    if header.get("alg") != "ES256":
        sys.exit("alg is %r, want ES256" % header.get("alg"))
    keys = [k for k in jwks["keys"] if k.get("kid") == header.get("kid")]
    if len(keys) != 1:
        sys.exit("kid %r: %d matching keys in the JWKS" % (header.get("kid"), len(keys)))
    key = keys[0]
    if key.get("kty") != "EC" or key.get("crv") != "P-256":
        sys.exit("key is not an EC P-256 key")
    point = b"\x04" + b64url(key["x"]) + b64url(key["y"])
    sig = b64url(sig_b64)
    if len(sig) != 64:
        sys.exit("signature is %d bytes, want 64" % len(sig))
    seq = der_int(sig[:32]) + der_int(sig[32:])
    with tempfile.TemporaryDirectory() as d:
        pub = os.path.join(d, "pub.der")
        sig_der = os.path.join(d, "sig.der")
        with open(pub, "wb") as f:
            f.write(P256_SPKI_PREFIX + point)
        with open(sig_der, "wb") as f:
            f.write(b"\x30" + bytes([len(seq)]) + seq)
        r = subprocess.run(
            ["openssl", "dgst", "-sha256", "-keyform", "DER", "-verify", pub, "-signature", sig_der],
            input=(head_b64 + "." + payload_b64).encode(),
            capture_output=True,
        )
    if r.returncode != 0:
        sys.exit("signature does not verify: " + r.stdout.decode() + r.stderr.decode())
    print("verified kid=%s sub=%s" % (header["kid"], json.loads(b64url(payload_b64)).get("sub")))


if __name__ == "__main__":
    main()
