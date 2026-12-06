"""Local interactive owner key generation/decryption; never run on a CI runner."""
import argparse
import getpass
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_crypto as crypto


def local_owner():
    if os.environ.get("GITHUB_ACTIONS") or os.environ.get("CI") or not sys.stdin.isatty() or not sys.stdout.isatty():
        raise ValueError("Owner operation requires a local interactive terminal")


def exclusive(path,data):
    with os.fdopen(os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|getattr(os,"O_NOFOLLOW",0),0o600),"wb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())


def password(confirm=False):
    value = getpass.getpass("Local private-key passphrase: ")
    if len(value)<16 or (confirm and value!=getpass.getpass("Repeat passphrase: ")):
        raise ValueError("A matching passphrase of at least 16 characters is required")
    return value.encode()


def generate(directory):
    local_owner()
    directory = directory.resolve()
    if str(directory).startswith("\\\\") or any((parent/".git").exists() for parent in (directory,*directory.parents)):
        raise ValueError("Owner keys must stay on this computer outside Git checkouts")
    directory.mkdir(mode=0o700,parents=True,exist_ok=False)
    secret = password(True)
    key = rsa.generate_private_key(public_exponent=65537,key_size=3072)
    pem = key.public_key().public_bytes(serialization.Encoding.PEM,serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    _,fingerprint = crypto.public_key(pem)
    exclusive(directory/"owner-private.encrypted.pem",key.private_bytes(serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,serialization.BestAvailableEncryption(secret)))
    exclusive(directory/"recipient-public.pem",pem.encode())
    binding = c.binding("0"*40,fingerprint)
    harmless = {"test":"owner-decryption-only-no-provider-data","binding":binding}
    envelope = crypto.seal(harmless,pem,binding)
    stored=serialization.load_pem_private_key(c.fixture.read_bounded(directory/"owner-private.encrypted.pem",16384),password=secret)
    if crypto.unseal(envelope,stored,binding)!=harmless:
        raise ValueError("Owner-side encryption test failed")
    exclusive(directory/"harmless-test.enc.json",c.canonical(envelope))
    print("OWNER_DECRYPTION_TEST_PASS; recipient_sha256="+fingerprint)
    print("Keep the encrypted private key and passphrase only on your computer. Configure only recipient-public.pem and its fingerprint.")


def decrypt(args):
    local_owner()
    if not re.fullmatch(r"[0-9a-f]{40}",args.release_sha) or not re.fullmatch(r"[0-9a-f]{64}",args.ciphertext_sha256):
        raise ValueError("Verified release and ciphertext SHA256 are required")
    raw = c.fixture.read_bounded(args.ciphertext,32768)
    envelope = json.loads(raw)
    if hashlib.sha256(c.canonical(envelope)).hexdigest()!=args.ciphertext_sha256:
        raise ValueError("Ciphertext does not match the verified workflow final readback")
    key = serialization.load_pem_private_key(c.fixture.read_bounded(args.private_key,16384),password=password())
    pem = key.public_key().public_bytes(serialization.Encoding.PEM,serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    _,fingerprint = crypto.public_key(pem)
    binding = c.binding(args.release_sha,fingerprint)
    value = crypto.unseal(envelope,key,binding)
    if (not isinstance(value,dict) or set(value)!={"binding","lines","oracle_matches","retention_hours","status"}
            or value.get("binding")!=binding or value.get("status")!="synthetic_audio_diagnostic_not_certification"
            or value.get("retention_hours")!=24 or type(value.get("oracle_matches")) is not bool):
        raise ValueError("Not a bound synthetic diagnostic result")
    from parser_audio_diagnostic_transport import capture_record
    if capture_record({"ok":True,"lines":value["lines"]},binding)!=value:
        raise ValueError("Diagnostic validation metadata differs")
    print(json.dumps(value,ensure_ascii=True,sort_keys=True,allow_nan=False))
    print("Review locally; do not paste returned product text into public logs or Git. No plaintext file was created.")


def prove_provider(project):
    local_owner()
    if not re.fullmatch(r"[a-z][a-z0-9-]{4,61}[a-z0-9]",project):
        raise ValueError("Use the exact provider project ID shown beside the copied key")
    value = getpass.getpass("Paste the Gemini key from that project's row (hidden, stays local): ")
    if not re.fullmatch(r"[A-Za-z0-9_-]{20,256}",value):
        raise ValueError("Malformed provider key")
    nonce=os.urandom(32).hex()
    digest=hashlib.sha256(value.encode()).digest()
    proof=hmac.new(digest,c.provider_proof_message(project,nonce),hashlib.sha256).hexdigest()
    print("provider_project="+project)
    print("key_project_binding_nonce="+nonce)
    print("key_project_binding_proof="+proof)
    print("Only the nonce/proof may be posted. Independent project/cap review is still required.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action",required=True)
    gen = actions.add_parser("generate-key")
    gen.add_argument("directory",type=Path)
    dec = actions.add_parser("decrypt")
    dec.add_argument("ciphertext",type=Path)
    dec.add_argument("--private-key",type=Path,required=True)
    dec.add_argument("--release-sha",required=True)
    dec.add_argument("--ciphertext-sha256",required=True)
    provider=actions.add_parser("prove-provider-key")
    provider.add_argument("--project-id",required=True)
    args = parser.parse_args()
    try:
        if args.action=="generate-key":
            generate(args.directory)
        elif args.action=="decrypt":
            decrypt(args)
        else:
            prove_provider(args.project_id)
    except Exception:
        print("OWNER_AUDIO_STOP:local_key_or_evidence_validation_failed",file=sys.stderr)
        return 1
    return 0


if __name__=="__main__":
    raise SystemExit(main())
