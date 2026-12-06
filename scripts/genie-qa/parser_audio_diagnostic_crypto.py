"""Versioned owner-only envelope. No private key is needed on the runner."""
import base64
import hashlib
import json
import os
import re

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from negative_http_transport import require
from parser_audio_diagnostic_contract import canonical

ALGORITHM = "RSA-OAEP-SHA256+A256GCM"


def public_key(pem):
    require(isinstance(pem, str) and 0<len(pem)<=4096 and "PRIVATE" not in pem, "AUDIO_PUBLIC_KEY_INVALID")
    key = serialization.load_pem_public_key(pem.encode())
    require(isinstance(key, rsa.RSAPublicKey) and 3072<=key.key_size<=8192
            and key.public_numbers().e==65537, "AUDIO_PUBLIC_KEY_INVALID")
    der = key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return key, hashlib.sha256(der).hexdigest()


def b64(raw):
    return base64.b64encode(raw).decode("ascii")


def decode(value, maximum):
    require(isinstance(value, str) and 0<len(value)<=maximum*2, "AUDIO_ENVELOPE_INVALID")
    raw = base64.b64decode(value, validate=True)
    require(len(raw)<=maximum and b64(raw)==value, "AUDIO_ENVELOPE_INVALID")
    return raw


def seal(value, pem, binding):
    key, digest = public_key(pem)
    require(binding.get("recipient_sha256")==digest and re.fullmatch(r"[0-9a-f]{64}", digest),
            "AUDIO_RECIPIENT_DRIFT")
    raw = canonical(value)
    require(0<len(raw)<=16384, "AUDIO_CAPTURE_TOO_LARGE")
    data_key, nonce = os.urandom(32), os.urandom(12)
    ciphertext = AESGCM(data_key).encrypt(nonce, raw, canonical(binding))
    wrapped = key.encrypt(data_key, padding.OAEP(mgf=padding.MGF1(hashes.SHA256()),
                                                algorithm=hashes.SHA256(), label=canonical(binding)))
    return {"version": 1, "algorithm": ALGORITHM, "binding": binding,
            "wrapped_key": b64(wrapped), "nonce": b64(nonce), "ciphertext": b64(ciphertext)}


def unseal(envelope, private_key, binding):
    require(isinstance(envelope, dict) and set(envelope)==
            {"version","algorithm","binding","wrapped_key","nonce","ciphertext"}
            and type(envelope["version"]) is int and envelope["version"]==1
            and envelope["algorithm"]==ALGORITHM and envelope["binding"]==binding,
            "AUDIO_ENVELOPE_BINDING_INVALID")
    pem = private_key.public_key().public_bytes(serialization.Encoding.PEM,
                                               serialization.PublicFormat.SubjectPublicKeyInfo).decode()
    key, digest = public_key(pem)
    require(digest==binding.get("recipient_sha256"), "AUDIO_RECIPIENT_DRIFT")
    wrapped = decode(envelope["wrapped_key"], 1024)
    require(len(wrapped)==key.key_size//8, "AUDIO_ENVELOPE_INVALID")
    nonce = decode(envelope["nonce"], 12)
    require(len(nonce)==12, "AUDIO_ENVELOPE_INVALID")
    data_key = private_key.decrypt(wrapped, padding.OAEP(mgf=padding.MGF1(hashes.SHA256()),
                                      algorithm=hashes.SHA256(), label=canonical(binding)))
    require(len(data_key)==32, "AUDIO_ENVELOPE_INVALID")
    raw = AESGCM(data_key).decrypt(nonce, decode(envelope["ciphertext"], 16400), canonical(binding))
    value = json.loads(raw)
    require(canonical(value)==raw, "AUDIO_ENVELOPE_FORMAT_INVALID")
    return value
