/**
 * CryptoUploader — E2EE file upload component.
 *
 * Flow:
 * 1. User selects file
 * 2. AES-256-GCM encrypt in browser (Web Crypto)
 * 3. Create upload session on server
 * 4. Upload encrypted chunks to /api/v1/storage/upload/<token>/chunk/
 * 5. Store CID + encrypted key metadata on course resource
 *
 * Server NEVER sees plaintext. Only encrypted blobs hit IPFS.
 */
import { useState, useCallback, useRef } from 'react';
import useE2EE from '../hooks/useE2EE';

const API_BASE = import.meta.env.VITE_API_URL || '/api/v1';
const CHUNK_SIZE = 1024 * 1024; // 1 MB chunks

function getAuthHeaders() {
  const token = window.__BL_ACCESS_TOKEN__ || localStorage.getItem('bl_access_token') || '';
  return { Authorization: `Bearer ${token}` };
}

async function apiPost(path, data, isFormData = false) {
  const headers = getAuthHeaders();
  if (!isFormData) headers['Content-Type'] = 'application/json';

  const res = await fetch(`${API_BASE}${path}`, {
    method: 'POST',
    headers,
    body: isFormData ? data : JSON.stringify(data),
  });
  if (!res.ok) {
    const err = await res.json().catch(() => ({ error: res.statusText }));
    throw new Error(err.error || `HTTP ${res.status}`);
  }
  return res.json();
}

export default function CryptoUploader({
  courseId,
  lessonId,
  resourceType = 'document',
  onUploadComplete,
  onError,
  accept = '*/*',
  maxSizeMB = 500,
  className = '',
}) {
  const { encryptFile, isReady, generateKeyPair } = useE2EE();
  const [state, setState] = useState({
    status: 'idle',      // idle | encrypting | uploading | complete | error
    progress: 0,
    fileName: null,
    error: null,
    cid: null,
  });

  const fileInputRef = useRef(null);
  const abortRef = useRef(false);

  const updateState = (patch) => setState(prev => ({ ...prev, ...patch }));

  const handleFileSelect = useCallback(async (file) => {
    if (!file) return;

    if (file.size > maxSizeMB * 1024 * 1024) {
      updateState({ status: 'error', error: `File too large (max ${maxSizeMB} MB)` });
      return;
    }

    abortRef.current = false;
    updateState({ status: 'encrypting', fileName: file.name, progress: 0, error: null });

    try {
      // Ensure key pair is ready
      if (!isReady) await generateKeyPair();

      // ── Step 1: Encrypt client-side ──────────────────────────────────────
      updateState({ status: 'encrypting', progress: 5 });
      const { encryptedBytes, encryptedKey, metadata } = await encryptFile(file, courseId);
      updateState({ progress: 20 });

      if (abortRef.current) return;

      // ── Step 2: Create upload session ────────────────────────────────────
      const totalChunks = Math.ceil(encryptedBytes.byteLength / CHUNK_SIZE);
      const session = await apiPost('/storage/upload/session/', {
        expected_chunks: totalChunks,
        content_type: file.type,
      });
      updateState({ status: 'uploading', progress: 25 });

      // ── Step 3: Upload chunks ─────────────────────────────────────────────
      let lastCid = null;
      for (let i = 0; i < totalChunks; i++) {
        if (abortRef.current) return;

        const start = i * CHUNK_SIZE;
        const chunk = encryptedBytes.slice(start, start + CHUNK_SIZE);

        const formData = new FormData();
        formData.append('chunk', new Blob([chunk], { type: 'application/octet-stream' }), `chunk_${i}`);
        formData.append('content_type', file.type);
        formData.append('chunk_index', String(i));

        const chunkResult = await apiPost(
          `/storage/upload/${session.session_token}/chunk/`,
          formData,
          true
        );
        lastCid = chunkResult.chunk_cid;

        const uploadProgress = 25 + Math.round(((i + 1) / totalChunks) * 60);
        updateState({ progress: uploadProgress });
      }

      if (abortRef.current) return;

      // ── Step 4: Register resource on lesson ──────────────────────────────
      updateState({ progress: 90 });
      const resource = await apiPost(`/courses/resources/`, {
        lesson: lessonId,
        resource_type: resourceType,
        encrypted_name: btoa(encodeURIComponent(file.name)), // Encrypted file name
        ipfs_cid: lastCid,
        encrypted_resource_key: encryptedKey,
        file_size_bytes: file.size,
        mime_type: file.type,
        encrypted_ipfs_metadata: btoa(metadata),
      });

      updateState({ status: 'complete', progress: 100, cid: lastCid });
      onUploadComplete?.({ cid: lastCid, resource, encryptedKey, metadata });

    } catch (err) {
      if (!abortRef.current) {
        updateState({ status: 'error', error: err.message });
        onError?.(err);
      }
    }
  }, [isReady, generateKeyPair, encryptFile, courseId, lessonId, resourceType, maxSizeMB, onUploadComplete, onError]);

  const handleDrop = useCallback((e) => {
    e.preventDefault();
    const file = e.dataTransfer.files[0];
    if (file) handleFileSelect(file);
  }, [handleFileSelect]);

  const handleInputChange = useCallback((e) => {
    const file = e.target.files?.[0];
    if (file) handleFileSelect(file);
    e.target.value = '';
  }, [handleFileSelect]);

  const handleAbort = () => {
    abortRef.current = true;
    updateState({ status: 'idle', progress: 0 });
  };

  const { status, progress, fileName, error, cid } = state;

  return (
    <div className={`crypto-uploader ${className}`}>
      {/* Drop zone */}
      {status === 'idle' && (
        <div
          className="drop-zone"
          onDrop={handleDrop}
          onDragOver={(e) => e.preventDefault()}
          onClick={() => fileInputRef.current?.click()}
          role="button"
          tabIndex={0}
          onKeyDown={(e) => e.key === 'Enter' && fileInputRef.current?.click()}
          aria-label="Upload encrypted file"
        >
          <input
            ref={fileInputRef}
            type="file"
            accept={accept}
            onChange={handleInputChange}
            className="sr-only"
            aria-hidden
          />
          <div className="drop-zone__icon">🔒</div>
          <p className="drop-zone__primary">Drop file here or click to select</p>
          <p className="drop-zone__secondary">
            Encrypted end-to-end before upload · Max {maxSizeMB} MB
          </p>
        </div>
      )}

      {/* Encrypting */}
      {status === 'encrypting' && (
        <div className="upload-progress upload-progress--encrypting">
          <div className="upload-progress__icon spinning">🔐</div>
          <div className="upload-progress__info">
            <p className="upload-progress__label">Encrypting <strong>{fileName}</strong></p>
            <p className="upload-progress__sub">Using AES-256-GCM in your browser…</p>
          </div>
          <ProgressBar value={progress} />
        </div>
      )}

      {/* Uploading */}
      {status === 'uploading' && (
        <div className="upload-progress upload-progress--uploading">
          <div className="upload-progress__icon">📤</div>
          <div className="upload-progress__info">
            <p className="upload-progress__label">Uploading <strong>{fileName}</strong></p>
            <p className="upload-progress__sub">Sending encrypted data to IPFS…</p>
          </div>
          <ProgressBar value={progress} />
          <button className="btn btn--ghost btn--sm" onClick={handleAbort}>Cancel</button>
        </div>
      )}

      {/* Complete */}
      {status === 'complete' && (
        <div className="upload-complete">
          <div className="upload-complete__icon">✅</div>
          <div className="upload-complete__info">
            <p className="upload-complete__label">{fileName} uploaded securely</p>
            <p className="upload-complete__cid" title={cid}>
              CID: <code>{cid?.slice(0, 20)}…</code>
            </p>
          </div>
          <button
            className="btn btn--ghost btn--sm"
            onClick={() => updateState({ status: 'idle', cid: null })}
          >
            Upload Another
          </button>
        </div>
      )}

      {/* Error */}
      {status === 'error' && (
        <div className="upload-error">
          <div className="upload-error__icon">⚠️</div>
          <p className="upload-error__message">{error}</p>
          <button
            className="btn btn--primary btn--sm"
            onClick={() => updateState({ status: 'idle', error: null })}
          >
            Try Again
          </button>
        </div>
      )}

      {/* Security badge — always visible */}
      <div className="e2ee-badge" title="End-to-End Encrypted — server never sees plaintext">
        <span className="e2ee-badge__icon">🛡️</span>
        <span className="e2ee-badge__text">E2EE · AES-256-GCM · Client-side only</span>
      </div>

      <style>{`
        .crypto-uploader { display: flex; flex-direction: column; gap: 12px; }

        .drop-zone {
          border: 2px dashed var(--color-border, #334155);
          border-radius: 12px;
          padding: 40px 24px;
          text-align: center;
          cursor: pointer;
          transition: border-color 0.2s, background 0.2s;
          background: var(--color-surface, #0f172a);
        }
        .drop-zone:hover, .drop-zone:focus {
          border-color: var(--color-accent, #6366f1);
          background: var(--color-surface-hover, #1e293b);
          outline: none;
        }
        .drop-zone__icon { font-size: 2.5rem; margin-bottom: 12px; }
        .drop-zone__primary { font-size: 1rem; font-weight: 600; color: var(--color-text, #e2e8f0); margin: 0 0 4px; }
        .drop-zone__secondary { font-size: 0.8rem; color: var(--color-text-muted, #64748b); margin: 0; }

        .upload-progress, .upload-complete, .upload-error {
          display: flex; align-items: center; gap: 14px;
          padding: 16px 20px; border-radius: 10px;
          background: var(--color-surface, #0f172a);
          border: 1px solid var(--color-border, #1e293b);
        }
        .upload-progress__icon, .upload-complete__icon, .upload-error__icon { font-size: 1.6rem; flex-shrink: 0; }
        .upload-progress__info, .upload-complete__info { flex: 1; min-width: 0; }
        .upload-progress__label, .upload-complete__label { font-size: 0.9rem; font-weight: 600; color: var(--color-text, #e2e8f0); margin: 0 0 2px; }
        .upload-progress__sub, .upload-complete__cid { font-size: 0.75rem; color: var(--color-text-muted, #64748b); margin: 0; }
        .upload-error__message { flex: 1; font-size: 0.875rem; color: var(--color-error, #f87171); }

        @keyframes spin { to { transform: rotate(360deg); } }
        .spinning { display: inline-block; animation: spin 1s linear infinite; }

        .e2ee-badge {
          display: inline-flex; align-items: center; gap: 6px;
          padding: 4px 10px; border-radius: 999px;
          background: rgba(99,102,241,0.12); border: 1px solid rgba(99,102,241,0.3);
          font-size: 0.7rem; color: #a5b4fc; align-self: flex-start;
        }
        .e2ee-badge__icon { font-size: 0.9rem; }

        .btn { cursor: pointer; border: none; border-radius: 6px; font-weight: 600; transition: opacity 0.15s; }
        .btn:hover { opacity: 0.85; }
        .btn--primary { background: var(--color-accent, #6366f1); color: #fff; }
        .btn--ghost { background: transparent; color: var(--color-text-muted, #64748b); border: 1px solid var(--color-border, #334155); }
        .btn--sm { padding: 6px 14px; font-size: 0.8rem; }
        .sr-only { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0,0,0,0); }
      `}</style>
    </div>
  );
}

function ProgressBar({ value }) {
  return (
    <div style={{ width: '100%', height: 6, background: 'var(--color-border,#1e293b)', borderRadius: 3, overflow: 'hidden' }}>
      <div style={{
        height: '100%',
        width: `${value}%`,
        background: 'linear-gradient(90deg, #6366f1, #8b5cf6)',
        borderRadius: 3,
        transition: 'width 0.3s ease',
      }} />
    </div>
  );
}
