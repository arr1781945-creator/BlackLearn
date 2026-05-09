/**
 * useE2EE — Web Crypto API hook for client-side end-to-end encryption.
 *
 * Provides:
 *  - generateKeyPair()      → ECDH P-384 keypair (classical, until PQ WebCrypto lands)
 *  - encryptContent()       → AES-256-GCM encrypt before upload
 *  - decryptContent()       → AES-256-GCM decrypt after download
 *  - encryptForRecipient()  → ECDH key agreement + AES encrypt for a recipient pubkey
 *  - deriveSharedKey()      → ECDH + HKDF shared secret
 *  - exportPublicKey()      → JWK for server storage
 *  - importPublicKey()      → JWK → CryptoKey
 *
 * All keys are generated/stored in-browser (WebCrypto non-extractable where possible).
 * The server NEVER receives plaintext or unencrypted private keys.
 */
import { useState, useCallback, useRef } from 'react';

const ECDH_CURVE = 'P-384';
const AES_ALG = { name: 'AES-GCM', length: 256 };
const HKDF_HASH = 'SHA-384';
const HKDF_INFO = new TextEncoder().encode('BlackLearn-E2EE-v1');

// ─── Low-level helpers ────────────────────────────────────────────────────────

async function generateECDHKeyPair() {
  return crypto.subtle.generateKey(
    { name: 'ECDH', namedCurve: ECDH_CURVE },
    true,   // extractable — needed to export public key to server
    ['deriveKey', 'deriveBits']
  );
}

async function deriveAESKey(privateKey, recipientPublicKey, salt = null) {
  const sharedBits = await crypto.subtle.deriveBits(
    { name: 'ECDH', public: recipientPublicKey },
    privateKey,
    384
  );
  const hkdfKey = await crypto.subtle.importKey(
    'raw', sharedBits, { name: 'HKDF' }, false, ['deriveKey']
  );
  return crypto.subtle.deriveKey(
    {
      name: 'HKDF',
      hash: HKDF_HASH,
      salt: salt || new Uint8Array(48),
      info: HKDF_INFO,
    },
    hkdfKey,
    AES_ALG,
    false,
    ['encrypt', 'decrypt']
  );
}

async function generateAESKey() {
  return crypto.subtle.generateKey(AES_ALG, true, ['encrypt', 'decrypt']);
}

async function aesEncrypt(key, plaintext, additionalData = null) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const data = plaintext instanceof Uint8Array ? plaintext : new TextEncoder().encode(plaintext);
  const encrypted = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv, additionalData: additionalData || undefined },
    key,
    data
  );
  // Pack: [iv(12)][ciphertext+tag]
  const result = new Uint8Array(12 + encrypted.byteLength);
  result.set(iv, 0);
  result.set(new Uint8Array(encrypted), 12);
  return result;
}

async function aesDecrypt(key, encryptedData, additionalData = null) {
  const iv = encryptedData.slice(0, 12);
  const ciphertext = encryptedData.slice(12);
  const decrypted = await crypto.subtle.decrypt(
    { name: 'AES-GCM', iv, additionalData: additionalData || undefined },
    key,
    ciphertext
  );
  return new Uint8Array(decrypted);
}

async function exportPublicKeyJWK(publicKey) {
  return crypto.subtle.exportKey('jwk', publicKey);
}

async function importPublicKeyJWK(jwk) {
  return crypto.subtle.importKey(
    'jwk', jwk,
    { name: 'ECDH', namedCurve: ECDH_CURVE },
    true,
    []
  );
}

async function exportRawKey(key) {
  const raw = await crypto.subtle.exportKey('raw', key);
  return btoa(String.fromCharCode(...new Uint8Array(raw)));
}

async function importRawAESKey(b64) {
  const raw = Uint8Array.from(atob(b64), c => c.charCodeAt(0));
  return crypto.subtle.importKey('raw', raw, AES_ALG, false, ['encrypt', 'decrypt']);
}

function concatBuffers(...buffers) {
  const total = buffers.reduce((sum, b) => sum + b.byteLength, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const buf of buffers) {
    out.set(new Uint8Array(buf), offset);
    offset += buf.byteLength;
  }
  return out;
}

function b64ToBytes(b64) {
  return Uint8Array.from(atob(b64), c => c.charCodeAt(0));
}

function bytesToB64(bytes) {
  return btoa(String.fromCharCode(...bytes));
}

// ─── React hook ───────────────────────────────────────────────────────────────

export function useE2EE() {
  const [keyPair, setKeyPair] = useState(null);
  const [isReady, setIsReady] = useState(false);
  const [error, setError] = useState(null);

  // Cache for derived shared keys per recipient
  const sharedKeyCache = useRef(new Map());

  /**
   * Generate a new ECDH keypair and store in state.
   * Call once on app init or when user logs in.
   */
  const generateKeyPair = useCallback(async () => {
    try {
      const kp = await generateECDHKeyPair();
      const publicKeyJWK = await exportPublicKeyJWK(kp.publicKey);
      setKeyPair(kp);
      setIsReady(true);
      setError(null);
      return { keyPair: kp, publicKeyJWK };
    } catch (err) {
      setError(err.message);
      throw err;
    }
  }, []);

  /**
   * Restore keypair from exported private key (stored encrypted in localStorage).
   * Expects privateKeyJWK exported with extractable: true.
   */
  const restoreKeyPair = useCallback(async (privateKeyJWK, publicKeyJWK) => {
    try {
      const privateKey = await crypto.subtle.importKey(
        'jwk', privateKeyJWK,
        { name: 'ECDH', namedCurve: ECDH_CURVE },
        true,
        ['deriveKey', 'deriveBits']
      );
      const publicKey = await importPublicKeyJWK(publicKeyJWK);
      const kp = { privateKey, publicKey };
      setKeyPair(kp);
      setIsReady(true);
      return kp;
    } catch (err) {
      setError(err.message);
      throw err;
    }
  }, []);

  /**
   * Encrypt a file or bytes before upload.
   * Returns: { encryptedBytes: Uint8Array, encryptedKey: string (b64) }
   * The encryptedKey is the AES key encrypted with the user's own public key
   * (so they can decrypt their own uploads).
   */
  const encryptContent = useCallback(async (plaintext, additionalData = null) => {
    if (!keyPair) throw new Error('KeyPair not initialized');

    // Generate a fresh AES-256-GCM content key
    const contentKey = await generateAESKey();

    // Encrypt the content
    const plaintextBytes = plaintext instanceof Uint8Array
      ? plaintext
      : new TextEncoder().encode(plaintext);
    const aad = additionalData ? new TextEncoder().encode(additionalData) : null;
    const encryptedBytes = await aesEncrypt(contentKey, plaintextBytes, aad);

    // Wrap content key: derive shared key from own keypair (ECDH with self)
    const sharedKey = await deriveAESKey(keyPair.privateKey, keyPair.publicKey);
    const rawKey = await crypto.subtle.exportKey('raw', contentKey);
    const encryptedKeyBytes = await aesEncrypt(sharedKey, new Uint8Array(rawKey));
    const encryptedKey = bytesToB64(encryptedKeyBytes);

    return { encryptedBytes, encryptedKey };
  }, [keyPair]);

  /**
   * Decrypt content downloaded from IPFS.
   */
  const decryptContent = useCallback(async (encryptedBytes, encryptedKeyB64, additionalData = null) => {
    if (!keyPair) throw new Error('KeyPair not initialized');

    // Unwrap content key
    const sharedKey = await deriveAESKey(keyPair.privateKey, keyPair.publicKey);
    const encryptedKeyBytes = b64ToBytes(encryptedKeyB64);
    const rawKey = await aesDecrypt(sharedKey, encryptedKeyBytes);
    const contentKey = await crypto.subtle.importKey('raw', rawKey, AES_ALG, false, ['decrypt']);

    // Decrypt content
    const aad = additionalData ? new TextEncoder().encode(additionalData) : null;
    return aesDecrypt(contentKey, encryptedBytes, aad);
  }, [keyPair]);

  /**
   * Encrypt content for a specific recipient (e.g., instructor → student key share).
   * recipientPublicKeyJWK: JWK exported from recipient's keypair.
   * Returns: { encryptedBytes, ephemeralPublicKeyJWK }
   */
  const encryptForRecipient = useCallback(async (plaintext, recipientPublicKeyJWK) => {
    // Generate ephemeral keypair for this encryption
    const ephemeralKP = await generateECDHKeyPair();
    const recipientPubKey = await importPublicKeyJWK(recipientPublicKeyJWK);

    // Derive shared key between ephemeral private + recipient public
    const sharedKey = await deriveAESKey(ephemeralKP.privateKey, recipientPubKey);

    const plaintextBytes = plaintext instanceof Uint8Array
      ? plaintext
      : typeof plaintext === 'string'
        ? new TextEncoder().encode(plaintext)
        : new Uint8Array(plaintext);

    const encryptedBytes = await aesEncrypt(sharedKey, plaintextBytes);
    const ephemeralPublicKeyJWK = await exportPublicKeyJWK(ephemeralKP.publicKey);

    return { encryptedBytes, ephemeralPublicKeyJWK };
  }, []);

  /**
   * Decrypt content encrypted by encryptForRecipient().
   */
  const decryptFromSender = useCallback(async (encryptedBytes, ephemeralPublicKeyJWK) => {
    if (!keyPair) throw new Error('KeyPair not initialized');

    const ephemeralPubKey = await importPublicKeyJWK(ephemeralPublicKeyJWK);
    const sharedKey = await deriveAESKey(keyPair.privateKey, ephemeralPubKey);
    return aesDecrypt(sharedKey, encryptedBytes);
  }, [keyPair]);

  /**
   * Encrypt a file (File or Blob) and return as Blob for upload.
   */
  const encryptFile = useCallback(async (file, courseId = '') => {
    if (!keyPair) throw new Error('KeyPair not initialized');

    const arrayBuffer = await file.arrayBuffer();
    const plaintext = new Uint8Array(arrayBuffer);
    const aad = courseId || undefined;

    const { encryptedBytes, encryptedKey } = await encryptContent(plaintext, aad);

    const metadata = JSON.stringify({
      fileName: file.name,
      mimeType: file.type,
      size: file.size,
      encryptedKey,
      courseId,
    });

    return {
      encryptedBlob: new Blob([encryptedBytes], { type: 'application/octet-stream' }),
      encryptedBytes,
      encryptedKey,
      metadata,
    };
  }, [keyPair, encryptContent]);

  /**
   * Export public key as JWK for sending to server.
   */
  const getPublicKeyJWK = useCallback(async () => {
    if (!keyPair) throw new Error('KeyPair not initialized');
    return exportPublicKeyJWK(keyPair.publicKey);
  }, [keyPair]);

  /**
   * Export private key as JWK (for backup/restore — should be stored encrypted).
   */
  const exportPrivateKey = useCallback(async () => {
    if (!keyPair) throw new Error('KeyPair not initialized');
    return crypto.subtle.exportKey('jwk', keyPair.privateKey);
  }, [keyPair]);

  /**
   * Encrypt a text message for a live chat session.
   * Uses session symmetric key if available.
   */
  const encryptChatMessage = useCallback(async (text, sessionKeyB64) => {
    const sessionKey = await importRawAESKey(sessionKeyB64);
    const plaintext = new TextEncoder().encode(text);
    const encrypted = await aesEncrypt(sessionKey, plaintext);
    return bytesToB64(encrypted);
  }, []);

  /**
   * Decrypt a chat message using session key.
   */
  const decryptChatMessage = useCallback(async (encryptedB64, sessionKeyB64) => {
    const sessionKey = await importRawAESKey(sessionKeyB64);
    const encryptedBytes = b64ToBytes(encryptedB64);
    const decrypted = await aesDecrypt(sessionKey, encryptedBytes);
    return new TextDecoder().decode(decrypted);
  }, []);

  return {
    isReady,
    error,
    keyPair,
    generateKeyPair,
    restoreKeyPair,
    encryptContent,
    decryptContent,
    encryptForRecipient,
    decryptFromSender,
    encryptFile,
    getPublicKeyJWK,
    exportPrivateKey,
    encryptChatMessage,
    decryptChatMessage,
    // Expose utilities for advanced usage
    utils: { b64ToBytes, bytesToB64, concatBuffers, importPublicKeyJWK, exportPublicKeyJWK },
  };
}

export default useE2EE;
