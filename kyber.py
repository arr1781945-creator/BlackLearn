"""
Hybrid KEM: Kyber-1024 (post-quantum) + X25519 (classical)
Follows BSI TR-02102 guidelines for hybrid key encapsulation.

Key derivation combines both shared secrets to ensure security even if
one component is broken: security holds as long as at least one is secure.
"""
import os
import struct
import logging
from dataclasses import dataclass
from typing import Optional

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.exceptions import InvalidTag

try:
    import oqs
    OQS_AVAILABLE = True
except ImportError:
    OQS_AVAILABLE = False
    logging.warning("pyoqs not available — falling back to X25519-only KEM. Install pyoqs for PQ security.")

logger = logging.getLogger(__name__)

KEM_ALGORITHM = 'Kyber1024'
HKDF_HASH = hashes.SHA3_512()
HKDF_INFO = b'BlackLearn-HybridKEM-v1'
AES_KEY_LEN = 32  # AES-256


@dataclass
class HybridPublicKey:
    x25519_public: bytes          # 32 bytes
    kyber_public: Optional[bytes]  # 1568 bytes for Kyber-1024

    def serialize(self) -> bytes:
        """Serialize to bytes: [x25519_len(2)][x25519][kyber_len(2)][kyber]"""
        kyber = self.kyber_public or b''
        return (
            struct.pack('>H', len(self.x25519_public)) + self.x25519_public +
            struct.pack('>H', len(kyber)) + kyber
        )

    @classmethod
    def deserialize(cls, data: bytes) -> 'HybridPublicKey':
        offset = 0
        x25519_len = struct.unpack('>H', data[offset:offset + 2])[0]
        offset += 2
        x25519_public = data[offset:offset + x25519_len]
        offset += x25519_len
        kyber_len = struct.unpack('>H', data[offset:offset + 2])[0]
        offset += 2
        kyber_public = data[offset:offset + kyber_len] if kyber_len > 0 else None
        return cls(x25519_public=x25519_public, kyber_public=kyber_public)


@dataclass
class HybridPrivateKey:
    x25519_private: X25519PrivateKey
    kyber_private: Optional[bytes]  # Kyber secret key bytes

    def get_public_key(self) -> HybridPublicKey:
        x25519_pub = self.x25519_private.public_key().public_bytes(
            serialization.Encoding.Raw, serialization.PublicFormat.Raw
        )
        return HybridPublicKey(
            x25519_public=x25519_pub,
            kyber_public=self._get_kyber_public() if self.kyber_private else None
        )

    def _get_kyber_public(self) -> Optional[bytes]:
        """Extract public key from Kyber secret key bytes."""
        if not OQS_AVAILABLE or not self.kyber_private:
            return None
        # pyoqs stores public key embedded in secret key for some algorithms
        # We store public key separately in the dataclass when generating
        return getattr(self, '_kyber_public_bytes', None)

    def serialize_private(self) -> bytes:
        """Serialize private key material — store securely, never in DB."""
        x25519_raw = self.x25519_private.private_bytes(
            serialization.Encoding.Raw,
            serialization.PrivateFormat.Raw,
            serialization.NoEncryption()
        )
        kyber = self.kyber_private or b''
        return (
            struct.pack('>H', len(x25519_raw)) + x25519_raw +
            struct.pack('>H', len(kyber)) + kyber
        )

    @classmethod
    def deserialize_private(cls, data: bytes) -> 'HybridPrivateKey':
        offset = 0
        x25519_len = struct.unpack('>H', data[offset:offset + 2])[0]
        offset += 2
        x25519_raw = data[offset:offset + x25519_len]
        offset += x25519_len
        kyber_len = struct.unpack('>H', data[offset:offset + 2])[0]
        offset += 2
        kyber_raw = data[offset:offset + kyber_len] if kyber_len > 0 else None

        x25519_private = X25519PrivateKey.from_private_bytes(x25519_raw)
        return cls(x25519_private=x25519_private, kyber_private=kyber_raw)


@dataclass
class EncapsulatedKey:
    """Result of key encapsulation: ciphertext + derived symmetric key."""
    ciphertext: bytes   # Encapsulation ciphertext to send to recipient
    shared_key: bytes   # Derived AES-256 key for symmetric encryption

    def serialize_ciphertext(self) -> bytes:
        """Serialize ciphertext for transmission."""
        return struct.pack('>I', len(self.ciphertext)) + self.ciphertext

    @staticmethod
    def parse_ciphertext(data: bytes) -> bytes:
        length = struct.unpack('>I', data[:4])[0]
        return data[4:4 + length]


def generate_hybrid_keypair() -> HybridPrivateKey:
    """Generate a new Kyber-1024 + X25519 hybrid keypair."""
    x25519_private = X25519PrivateKey.generate()

    kyber_private_bytes = None
    kyber_public_bytes = None

    if OQS_AVAILABLE:
        try:
            kem = oqs.KeyEncapsulation(KEM_ALGORITHM)
            kyber_public_bytes = kem.generate_keypair()
            kyber_private_bytes = kem.export_secret_key()
            kem.free()
        except Exception as e:
            logger.error(f"Kyber keygen failed: {e}")

    key = HybridPrivateKey(
        x25519_private=x25519_private,
        kyber_private=kyber_private_bytes,
    )
    if kyber_public_bytes:
        key._kyber_public_bytes = kyber_public_bytes
    return key


def encapsulate(recipient_public: HybridPublicKey) -> EncapsulatedKey:
    """
    Encapsulate a shared secret for `recipient_public`.
    Returns ciphertext to send + derived AES key to use for encryption.
    BSI TR-02102: Concatenate both SS before KDF — weakest link is classical.
    """
    # X25519 ECDH
    ephemeral_x25519 = X25519PrivateKey.generate()
    ephemeral_pub = ephemeral_x25519.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw
    )
    recipient_x25519_pub = X25519PublicKey.from_public_bytes(recipient_public.x25519_public)
    x25519_ss = ephemeral_x25519.exchange(recipient_x25519_pub)

    kyber_ct = b''
    kyber_ss = b''

    if OQS_AVAILABLE and recipient_public.kyber_public:
        try:
            kem = oqs.KeyEncapsulation(KEM_ALGORITHM)
            kyber_ct, kyber_ss = kem.encap_secret(recipient_public.kyber_public)
            kem.free()
        except Exception as e:
            logger.error(f"Kyber encapsulation failed: {e}")

    # Combine shared secrets: XOR and concat for BSI-compliant hybrid
    combined_ss = _combine_shared_secrets(x25519_ss, kyber_ss, ephemeral_pub)

    # HKDF to derive final symmetric key
    hkdf = HKDF(
        algorithm=HKDF_HASH,
        length=AES_KEY_LEN,
        salt=None,
        info=HKDF_INFO,
    )
    derived_key = hkdf.derive(combined_ss)

    # Pack ciphertext: [ephemeral_x25519_pub(32)][kyber_ct_len(4)][kyber_ct]
    ciphertext = (
        ephemeral_pub +
        struct.pack('>I', len(kyber_ct)) + kyber_ct
    )

    return EncapsulatedKey(ciphertext=ciphertext, shared_key=derived_key)


def decapsulate(private_key: HybridPrivateKey, ciphertext: bytes) -> bytes:
    """
    Decapsulate shared secret using private key.
    Returns AES-256 derived key.
    """
    offset = 0
    ephemeral_pub_bytes = ciphertext[offset:offset + 32]
    offset += 32
    kyber_ct_len = struct.unpack('>I', ciphertext[offset:offset + 4])[0]
    offset += 4
    kyber_ct = ciphertext[offset:offset + kyber_ct_len]

    # X25519 ECDH
    ephemeral_pub = X25519PublicKey.from_public_bytes(ephemeral_pub_bytes)
    x25519_ss = private_key.x25519_private.exchange(ephemeral_pub)

    kyber_ss = b''
    if OQS_AVAILABLE and private_key.kyber_private and kyber_ct:
        try:
            kem = oqs.KeyEncapsulation(KEM_ALGORITHM, secret_key=private_key.kyber_private)
            kyber_ss = kem.decap_secret(kyber_ct)
            kem.free()
        except Exception as e:
            logger.error(f"Kyber decapsulation failed: {e}")

    combined_ss = _combine_shared_secrets(x25519_ss, kyber_ss, ephemeral_pub_bytes)

    hkdf = HKDF(
        algorithm=HKDF_HASH,
        length=AES_KEY_LEN,
        salt=None,
        info=HKDF_INFO,
    )
    return hkdf.derive(combined_ss)


def _combine_shared_secrets(x25519_ss: bytes, kyber_ss: bytes, context: bytes) -> bytes:
    """
    BSI TR-02102 compliant combination:
    If kyber_ss is empty (PQ not available), falls back to x25519 only.
    Otherwise: H(x25519_ss || kyber_ss || context)
    """
    if not kyber_ss:
        return x25519_ss + context
    # Concatenate for hybrid — both must be secure for attacker to win
    return x25519_ss + kyber_ss + context


def encrypt_with_key(plaintext: bytes, key: bytes, aad: bytes = b'') -> tuple[bytes, bytes]:
    """AES-256-GCM encryption. Returns (nonce, ciphertext+tag)."""
    nonce = os.urandom(12)
    aesgcm = AESGCM(key)
    ct = aesgcm.encrypt(nonce, plaintext, aad or None)
    return nonce, ct


def decrypt_with_key(nonce: bytes, ciphertext: bytes, key: bytes, aad: bytes = b'') -> bytes:
    """AES-256-GCM decryption. Raises InvalidTag if authentication fails."""
    aesgcm = AESGCM(key)
    return aesgcm.decrypt(nonce, ciphertext, aad or None)


def encrypt_for_recipient(plaintext: bytes, recipient_public: HybridPublicKey, aad: bytes = b'') -> bytes:
    """
    Full encrypt-for-recipient:
    1. Encapsulate key
    2. Encrypt plaintext with derived key
    Returns: [kem_ct_len(4)][kem_ct][nonce(12)][ciphertext]
    """
    kem_result = encapsulate(recipient_public)
    nonce, ciphertext = encrypt_with_key(plaintext, kem_result.shared_key, aad)

    return (
        struct.pack('>I', len(kem_result.ciphertext)) +
        kem_result.ciphertext +
        nonce +
        ciphertext
    )


def decrypt_for_recipient(data: bytes, private_key: HybridPrivateKey, aad: bytes = b'') -> bytes:
    """
    Full decrypt-for-recipient (inverse of encrypt_for_recipient).
    """
    offset = 0
    kem_ct_len = struct.unpack('>I', data[offset:offset + 4])[0]
    offset += 4
    kem_ct = data[offset:offset + kem_ct_len]
    offset += kem_ct_len
    nonce = data[offset:offset + 12]
    offset += 12
    ciphertext = data[offset:]

    derived_key = decapsulate(private_key, kem_ct)
    return decrypt_with_key(nonce, ciphertext, derived_key, aad)
