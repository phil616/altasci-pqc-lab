#!/usr/bin/env python3
"""Build an OpenBao CEL role for an approved AltasCI public key and TLS identity."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
from urllib.parse import urlsplit
from uuid import UUID


PROFILES = {
    "https": 1,
    "mtls-server": 1,
    "mtls-client": 2,
}
MAX_HOURS = 365 * 24
DNS_SUFFIX = "altasci.com"
SPIFFE_HOST = "altasci.com"
# DER SubjectPublicKeyInfo header for an RFC 9881 ML-DSA-87 public key.
ML_DSA_87_HEADER = bytes.fromhex("30820a32300b060960864801650304031303820a2100")
DNS_LABEL = r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?"
DNS_NAME = re.compile(rf"{DNS_LABEL}(?:\.{DNS_LABEL})+")


def public_key_from_csr(csr):
    public_pem = subprocess.run(
        ["openssl", "req", "-verify", "-noout", "-pubkey"],
        input=csr, check=True, stdout=subprocess.PIPE,
    ).stdout
    spki = subprocess.run(
        ["openssl", "pkey", "-pubin", "-outform", "DER"],
        input=public_pem, check=True, stdout=subprocess.PIPE,
    ).stdout
    if not spki.startswith(ML_DSA_87_HEADER) or len(spki) != len(ML_DSA_87_HEADER) + 2592:
        raise ValueError("CSR must contain an ML-DSA-87 public key")
    return spki


def issuer_window(cert):
    output = subprocess.run(
        ["openssl", "x509", "-in", str(cert), "-noout", "-dateopt", "iso_8601", "-dates",
         "-ext", "basicConstraints"],
        check=True, capture_output=True, text=True,
    ).stdout
    if "CA:TRUE, pathlen:0" not in output:
        raise ValueError("issuer certificate must be a pathLen=0 CA")
    dates = dict(line.split("=", 1) for line in output.splitlines() if line.startswith(("notBefore=", "notAfter=")))
    if set(dates) != {"notBefore", "notAfter"} or any(
        not re.fullmatch(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z", value) for value in dates.values()
    ):
        raise ValueError("issuer certificate must contain UTC validity dates")
    return tuple(dates[key].replace(" ", "T") for key in ("notBefore", "notAfter"))


def approved_identity(profile, identity, aliases):
    # Rebuild the SANs from the approved names, and require the same names in the CSR.
    value = json.dumps(identity)
    names = [identity, *aliases]
    if all(len(name) <= 253 and DNS_NAME.fullmatch(name) for name in names):
        if len({name.lower() for name in names}) != len(names):
            raise ValueError("An approved DNS name can only appear once")
        if aliases and profile == "mtls-client":
            raise ValueError("Approve exactly one identity for each mTLS client")
        names_literal = json.dumps(names)
        verify_san = (
            f"size(parsed_csr.DNSNames) == {len(names)} && "
            f"{names_literal}.all(name, name in parsed_csr.DNSNames)"
        )
        subject = f"CommonName: {value}, " if len(identity) <= 64 else ""
        return subject, f"DNSNames: {names_literal}", verify_san

    uri = urlsplit(identity)
    if (profile == "mtls-client" and not aliases and uri.scheme == "spiffe" and uri.hostname == uri.netloc
            and DNS_NAME.fullmatch(uri.netloc) and re.fullmatch(r"(?:/[A-Za-z0-9_.-]+)+", uri.path)
            and all(part not in (".", "..") for part in uri.path[1:].split("/"))
            and identity == f"spiffe://{uri.netloc}{uri.path}"):
        template = f'URIs: [url.URL{{Scheme: "spiffe", Host: {json.dumps(uri.netloc)}, Path: {json.dumps(uri.path)}}}]'
        return "", template, f"parsed_csr.URIs == [{value}]"

    raise ValueError("Use a DNS name, or a canonical SPIFFE URI for mTLS clients")


def dynamic_tls_role(profile, issuer, issuer_start, issuer_end):
    """Build a CSR-only role for the AltasCI DNS and SPIFFE namespaces."""
    client = profile == "mtls-client"
    server_label = rf"(?:{DNS_LABEL}|\*)"
    initial_label = DNS_LABEL if client else server_label
    dns_pattern = rf"^(?i:{initial_label}(?:\.{DNS_LABEL})*\.{re.escape(DNS_SUFFIX)})$"
    # This prefix includes the entire ML-DSA-87 algorithm identifier and ends on a base64 boundary.
    prefix = base64.b64encode(ML_DSA_87_HEADER[:len(ML_DSA_87_HEADER) // 3 * 3]).decode("ascii")
    spiffe_origin = f"spiffe://{SPIFFE_HOST}"
    uri_pattern = rf"^{re.escape(spiffe_origin)}(?:/[A-Za-z0-9_.-]+)+$"
    dns = f"dns_names.size() > 0 && dns_names.all(name, name.size() <= 253 && name.matches({json.dumps(dns_pattern)}))"
    uris = "uris.size() == 0"
    issuer_start_literal = f"timestamp({json.dumps(issuer_start)})"
    paths = [
        {"name": "dns_names", "expression": "parsed_csr.DNSNames"},
        {"name": "uris", "expression": "parsed_csr.URIs"},
        {"name": "requested_lifetime", "expression": 'has(request.ttl) ? duration(string(int(request.ttl)) + "s") : duration("0s")'},
        {"name": "backdated", "expression": 'requested_lifetime > duration("120s") ? now - duration("60s") : now'},
        {"name": "not_before", "expression": f"backdated < {issuer_start_literal} ? {issuer_start_literal} : backdated"},
        {"name": "not_after", "expression": "not_before + requested_lifetime"},
    ]
    uri_template = "[]"
    if client:
        uri = (f"uris.size() == 1 && uris[0].size() <= 2048 && uris[0].matches({json.dumps(uri_pattern)}) && "
               'uris[0].split("/").all(part, part != "." && part != "..")')
        dns_or_uri = f"(({dns}) && ({uris})) || (dns_names.size() == 0 && ({uri}))"
        uri_template = ('uris.map(uri, url.URL{Scheme: "spiffe", '
                        f'Host: {json.dumps(SPIFFE_HOST)}, Path: uri.substring({len(spiffe_origin)})}})')
    else:
        dns_or_uri = f"({dns}) && ({uris})"
    approved = (
        'use_csr && has(request.csr) && !has(request.not_after) && '
        'parsed_csr.SignatureAlgorithm == "ML-DSA-87" && '
        f'parsed_csr.RawSubjectPublicKeyInfo.size() == {len(ML_DSA_87_HEADER) + 2592} && '
        f'base64.encode(parsed_csr.RawSubjectPublicKeyInfo).startsWith({json.dumps(prefix)}) && '
        'parsed_csr.IPAddresses.size() == 0 && parsed_csr.EmailAddresses.size() == 0 && '
        'requested_lifetime > duration("0s") && requested_lifetime < duration("8760h") && '
        f'not_after < timestamp({json.dumps(issuer_end)}) && ({dns_or_uri})'
    )
    template = (
        'CertTemplate{Subject: PKIX.Name{Organization: ["AltasCI Inc"]}, '
        f'DNSNames: dns_names, URIs: {uri_template}, NotBefore: not_before, NotAfter: not_after, '
        f'KeyUsage: 1, ExtKeyUsage: [{PROFILES[profile]}], BasicConstraintsValid: true, IsCA: false}}'
    )
    paths.extend([
        {"name": "approved", "expression": approved},
        {"name": "cert", "expression": f"approved ? {template} : CertTemplate{{}}"},
    ])
    output = f"ValidationOutput{{template: cert, issuer_ref: {json.dumps(str(issuer))}, no_store: false}}"
    return {"variables": paths, "expression": f'approved ? {output} : "CSR, SAN or validity is not allowed by this role"'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=PROFILES)
    parser.add_argument("identity", nargs="?", help="approved DNS SAN or mTLS client SPIFFE URI")
    parser.add_argument("csr", nargs="?", type=Path)
    parser.add_argument("--dns-alias", action="append", default=[], help="additional approved server DNS SAN")
    parser.add_argument("--hours", type=int, help="approved certificate lifetime in hours")
    parser.add_argument("--dynamic", action="store_true", help="restrict CSR SANs to the AltasCI namespaces and use the request TTL")
    parser.add_argument("--issuer", type=UUID, required=True, help="verified OpenBao issuer UUID")
    parser.add_argument("--issuer-cert", type=Path, required=True, help="public PEM for that exact issuer UUID")
    args = parser.parse_args()

    eku = PROFILES[args.profile]
    if args.dynamic:
        if args.identity is not None or args.csr is not None or args.hours is not None or args.dns_alias:
            parser.error("dynamic TLS roles use the request CSR and TTL")
        try:
            issuer_start, issuer_end = issuer_window(args.issuer_cert)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            parser.error(str(error))
        print(json.dumps({"cel_program": dynamic_tls_role(args.profile, args.issuer, issuer_start, issuer_end)}))
        return
    if args.identity is None or args.csr is None or args.hours is None:
        parser.error("specify identity, CSR and --hours for a pinned role")
    if not 1 <= args.hours <= MAX_HOURS:
        parser.error(f"validity must be from 1 to {MAX_HOURS} hours")
    try:
        csr = args.csr.read_bytes()
        common_name, san, verify_san = approved_identity(args.profile, args.identity, args.dns_alias)
        spki = public_key_from_csr(csr)
        skid = hashlib.sha384(spki[len(ML_DSA_87_HEADER):]).digest()[:20]
        issuer_start, issuer_end = issuer_window(args.issuer_cert)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))

    key_literal = json.dumps(base64.b64encode(spki).decode("ascii"))
    issuer_start_literal = f"timestamp({json.dumps(issuer_start)})"
    expected = (
        "use_csr && has(request.csr) && "
        f"base64.encode(parsed_csr.RawSubjectPublicKeyInfo) == {key_literal} && {verify_san} && "
        f"not_after < timestamp({json.dumps(issuer_end)})"
    )
    template = (
        f'CertTemplate{{Subject: PKIX.Name{{{common_name}Organization: ["AltasCI Inc"]}}, '
        f'{san}, NotBefore: not_before, NotAfter: not_after, '
        f'KeyUsage: 1, ExtKeyUsage: [{eku}], BasicConstraintsValid: true, IsCA: false}}'
    )
    skid_literal = "".join(f"\\x{byte:02x}" for byte in skid)
    output = (
        f"ValidationOutput{{template: cert, issuer_ref: {json.dumps(str(args.issuer))}, "
        f"subject_key_id: b'{skid_literal}', no_store: false}}"
    )
    print(json.dumps({"cel_program": {
        "variables": [
            {"name": "backdated", "expression": 'now - duration("60s")'},
            {"name": "not_before", "expression": f"backdated < {issuer_start_literal} ? {issuer_start_literal} : backdated"},
            {"name": "not_after", "expression": f'not_before + duration("{args.hours}h")'},
            {"name": "approved", "expression": expected},
            {"name": "cert", "expression": template},
            {"name": "output", "expression": output},
        ],
        "expression": 'approved ? output : "CSR, SAN or validity does not match this approval"',
    }}))


if __name__ == "__main__":
    main()
