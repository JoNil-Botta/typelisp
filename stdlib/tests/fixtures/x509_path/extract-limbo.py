"""Extract the pinned x509-limbo subset into limbo.in (run once, by hand).

    curl -o limbo.json https://raw.githubusercontent.com/C2SP/x509-limbo/<commit>/limbo.json
    python3 -I stdlib/tests/fixtures/x509_path/extract-limbo.py limbo.json

Tests never run this script. Each case becomes a `case` line (id, limbo's
expected result, validation time in epoch milliseconds) followed by `anchor`,
`inter` and `leaf` lines of lowercase DER hex. Cases without a limbo
validation time use 2026-12-01T00:00:00Z, inside the validity of limbo's
generated certificates (which begin in 1970) and after its expired ones.
"""
import base64
import datetime
import os
import sys

CASES = [
    "online::fastly.com",
    "online::docs.python.org",
    "online::google.com",
    "online::apple.com",
    "pathlen::intermediate-violates-pathlen-0",
    "pathlen::self-issued-certs-pathlen",
    "pathological::intermediate-cycle-distinct-cas",
    "pathological::multiple-chains-expired-intermediate",
    "pathological::pathological-chain-same-subject-distinct-key",
    "rfc5280::nc::permitted-dns-match",
    "rfc5280::nc::excluded-dns-match",
    "rfc5280::nc::permitted-ipv4-match",
    "rfc5280::nc::excluded-ipv6-match",
    "rfc5280::nc::permitted-self-issued",
    "rfc5280::nc::intermediate-with-san-rejected-by-root-nc",
    "rfc5280::nc::restrictive-permits-in-intermediates-widens",
    "rfc5280::nc::nc-forbids-dnsname-wildcard-san",
]


def der_hex(pem):
    body = "".join(line for line in pem.strip().splitlines() if not line.startswith("-----"))
    return base64.b64decode(body).hex()


def epoch_ms(stamp):
    return int(datetime.datetime.fromisoformat(stamp).timestamp() * 1000)


def main():
    import json
    with open(sys.argv[1]) as handle:
        cases = {case["id"]: case for case in json.load(handle)["testcases"]}
    out = []
    for name in CASES:
        case = cases[name]
        if case["validation_time"]:
            when = epoch_ms(case["validation_time"])
        else:
            when = epoch_ms("2026-12-01T00:00:00+00:00")
        out.append(f"case {name} {case['expected_result']} {when}")
        out += [f"anchor {der_hex(pem)}" for pem in case["trusted_certs"]]
        out += [f"inter {der_hex(pem)}" for pem in case["untrusted_intermediates"]]
        out.append(f"leaf {der_hex(case['peer_certificate'])}")
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "limbo.in")
    with open(target, "w") as handle:
        handle.write("\n".join(out) + "\n")


main()
