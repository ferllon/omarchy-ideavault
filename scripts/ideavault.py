#!/usr/bin/env python3
"""IdeaVault backend for Omarchy shell plugin (ferllon.ideavault).

Handles:
- Local Markdown ideas file reading, atomic writing, folder browsing, and new file creation.
- Authenticated encryption (AES-256-GCM + scrypt KDF) for vault.enc using stdlib + OpenSSL libcrypto
  (or python-cryptography when available), with zero external pip dependencies required.
- Safe clipboard copy via wl-copy (supporting --sensitive and delayed hash-checked auto-clear).

All sensitive inputs (PINs, vault JSON, clipboard secrets) are passed strictly via stdin JSON,
never via command-line arguments or environment variables.
"""

from __future__ import annotations

import base64
import ctypes
import ctypes.util
import errno
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
from typing import Any

MAX_IDEAS_BYTES = 2 * 1024 * 1024  # 2 MiB safety bound
MAX_VAULT_BYTES = 2 * 1024 * 1024  # 2 MiB safety bound
MAX_VAULT_FILE_BYTES = MAX_VAULT_BYTES * 2  # base64 JSON envelope bound
MAX_CONFIG_BYTES = 64 * 1024  # 64 KiB safety bound
MAX_REQUEST_BYTES = 4 * 1024 * 1024  # 4 MiB stdin JSON bound
MAX_PIN_LEN = 128
MIN_PIN_LEN = 4
SCRYPT_N = 32768
SCRYPT_R = 8
SCRYPT_P = 1
SALT_LEN = 16
NONCE_LEN = 12
TAG_LEN = 16
VAULT_FORMAT = "ideavault-v1"
SAFE_FILENAME_RE = re.compile(r"^[A-Za-z0-9._ -]{1,80}$")
WL_COPY_DIRS = ("/usr/bin", "/run/current-system/sw/bin", "/bin")


class VaultError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def _find_fixed_binary(name: str) -> str | None:
    for directory in WL_COPY_DIRS:
        candidate = os.path.join(directory, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _derive_key(pin: str, salt: bytes, n: int = SCRYPT_N, r: int = SCRYPT_R, p: int = SCRYPT_P) -> bytes:
    if not isinstance(pin, str) or len(pin) < MIN_PIN_LEN or len(pin) > MAX_PIN_LEN:
        raise VaultError("invalid_pin", f"PIN must be between {MIN_PIN_LEN} and {MAX_PIN_LEN} characters")
    maxmem = max(64 * 1024 * 1024, 256 * n * r)
    return hashlib.scrypt(pin.encode("utf-8"), salt=salt, n=n, r=r, p=p, maxmem=maxmem, dklen=32)


def _load_libcrypto() -> ctypes.CDLL:
    lib_name = ctypes.util.find_library("crypto") or "libcrypto.so.3"
    try:
        lib = ctypes.CDLL(lib_name)
    except OSError as exc:
        raise VaultError("crypto_unavailable", f"OpenSSL libcrypto is unavailable: {exc}") from exc

    lib.EVP_CIPHER_CTX_new.restype = ctypes.c_void_p
    lib.EVP_CIPHER_CTX_free.argtypes = [ctypes.c_void_p]
    lib.EVP_aes_256_gcm.restype = ctypes.c_void_p

    lib.EVP_EncryptInit_ex.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
    lib.EVP_EncryptInit_ex.restype = ctypes.c_int
    lib.EVP_EncryptUpdate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.c_void_p, ctypes.c_int]
    lib.EVP_EncryptUpdate.restype = ctypes.c_int
    lib.EVP_EncryptFinal_ex.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
    lib.EVP_EncryptFinal_ex.restype = ctypes.c_int

    lib.EVP_DecryptInit_ex.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
    lib.EVP_DecryptInit_ex.restype = ctypes.c_int
    lib.EVP_DecryptUpdate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.c_void_p, ctypes.c_int]
    lib.EVP_DecryptUpdate.restype = ctypes.c_int
    lib.EVP_DecryptFinal_ex.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
    lib.EVP_DecryptFinal_ex.restype = ctypes.c_int

    lib.EVP_CIPHER_CTX_ctrl.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    lib.EVP_CIPHER_CTX_ctrl.restype = ctypes.c_int
    return lib


# OpenSSL EVP_CTRL_GCM constants (stable across OpenSSL 1.1 / 3.x / 4.x)
EVP_CTRL_GCM_SET_IVLEN = 0x9
EVP_CTRL_GCM_GET_TAG = 0x10
EVP_CTRL_GCM_SET_TAG = 0x11


def _aes256_gcm_encrypt(key: bytes, nonce: bytes, plaintext: bytes, aad: bytes) -> tuple[bytes, bytes]:
    lib = _load_libcrypto()
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise VaultError("crypto_error", "Failed to allocate cipher context")
    try:
        if lib.EVP_EncryptInit_ex(ctx, lib.EVP_aes_256_gcm(), None, None, None) != 1:
            raise VaultError("crypto_error", "Failed to initialize AES-256-GCM")
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(nonce), None) != 1:
            raise VaultError("crypto_error", "Failed to set GCM nonce length")
        if lib.EVP_EncryptInit_ex(ctx, None, None, key, nonce) != 1:
            raise VaultError("crypto_error", "Failed to set AES-256-GCM key and nonce")

        out_len = ctypes.c_int(0)
        if aad:
            if lib.EVP_EncryptUpdate(ctx, None, ctypes.byref(out_len), aad, len(aad)) != 1:
                raise VaultError("crypto_error", "Failed to authenticate AAD")

        out_buf = ctypes.create_string_buffer(len(plaintext) + 16)
        written = 0
        if plaintext:
            if lib.EVP_EncryptUpdate(ctx, out_buf, ctypes.byref(out_len), plaintext, len(plaintext)) != 1:
                raise VaultError("crypto_error", "Encryption failed")
            written = out_len.value

        final_buf = ctypes.create_string_buffer(16)
        final_len = ctypes.c_int(0)
        if lib.EVP_EncryptFinal_ex(ctx, final_buf, ctypes.byref(final_len)) != 1:
            raise VaultError("crypto_error", "Encryption finalization failed")

        ciphertext = out_buf.raw[:written] + final_buf.raw[:final_len.value]
        tag_buf = ctypes.create_string_buffer(TAG_LEN)
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, TAG_LEN, tag_buf) != 1:
            raise VaultError("crypto_error", "Failed to read GCM tag")
        return ciphertext, tag_buf.raw
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def _aes256_gcm_decrypt(key: bytes, nonce: bytes, ciphertext: bytes, tag: bytes, aad: bytes) -> bytes:
    lib = _load_libcrypto()
    ctx = lib.EVP_CIPHER_CTX_new()
    if not ctx:
        raise VaultError("crypto_error", "Failed to allocate cipher context")
    try:
        if lib.EVP_DecryptInit_ex(ctx, lib.EVP_aes_256_gcm(), None, None, None) != 1:
            raise VaultError("crypto_error", "Failed to initialize AES-256-GCM decrypt")
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(nonce), None) != 1:
            raise VaultError("crypto_error", "Failed to set GCM nonce length")
        if lib.EVP_DecryptInit_ex(ctx, None, None, key, nonce) != 1:
            raise VaultError("crypto_error", "Failed to set AES-256-GCM key and nonce")

        out_len = ctypes.c_int(0)
        if aad:
            if lib.EVP_DecryptUpdate(ctx, None, ctypes.byref(out_len), aad, len(aad)) != 1:
                raise VaultError("crypto_error", "Failed to authenticate AAD")

        out_buf = ctypes.create_string_buffer(len(ciphertext) + 16)
        written = 0
        if ciphertext:
            if lib.EVP_DecryptUpdate(ctx, out_buf, ctypes.byref(out_len), ciphertext, len(ciphertext)) != 1:
                raise VaultError("wrong_pin", "Incorrect PIN or corrupted vault")
            written = out_len.value

        tag_buf = ctypes.create_string_buffer(tag, TAG_LEN)
        if lib.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, TAG_LEN, tag_buf) != 1:
            raise VaultError("crypto_error", "Failed to set GCM tag")

        final_buf = ctypes.create_string_buffer(16)
        final_len = ctypes.c_int(0)
        if lib.EVP_DecryptFinal_ex(ctx, final_buf, ctypes.byref(final_len)) != 1:
            raise VaultError("wrong_pin", "Incorrect PIN or corrupted vault")

        return out_buf.raw[:written] + final_buf.raw[:final_len.value]
    finally:
        lib.EVP_CIPHER_CTX_free(ctx)


def _vault_aad(salt: bytes, n: int, r: int, p: int) -> bytes:
    header = f"{VAULT_FORMAT}|scrypt|{n}|{r}|{p}|aes-256-gcm|"
    return header.encode("ascii") + salt


def encrypt_vault_payload(pin: str, entries: list[dict[str, Any]]) -> dict[str, Any]:
    salt = secrets.token_bytes(SALT_LEN)
    nonce = secrets.token_bytes(NONCE_LEN)
    key = _derive_key(pin, salt, SCRYPT_N, SCRYPT_R, SCRYPT_P)
    aad = _vault_aad(salt, SCRYPT_N, SCRYPT_R, SCRYPT_P)
    plaintext = json.dumps({"version": 1, "entries": entries}, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(plaintext) > MAX_VAULT_BYTES:
        raise VaultError("vault_too_large", "Vault exceeds maximum allowed size")
    ciphertext, tag = _aes256_gcm_encrypt(key, nonce, plaintext, aad)
    return {
        "format": VAULT_FORMAT,
        "kdf": "scrypt",
        "scrypt": {"n": SCRYPT_N, "r": SCRYPT_R, "p": SCRYPT_P},
        "cipher": "aes-256-gcm",
        "salt": base64.b64encode(salt).decode("ascii"),
        "nonce": base64.b64encode(nonce).decode("ascii"),
        "tag": base64.b64encode(tag).decode("ascii"),
        "ciphertext": base64.b64encode(ciphertext).decode("ascii"),
    }


def decrypt_vault_payload(pin: str, envelope: dict[str, Any]) -> list[dict[str, Any]]:
    if not isinstance(envelope, dict) or envelope.get("format") != VAULT_FORMAT:
        raise VaultError("invalid_vault", "Unsupported or corrupted vault format")
    if envelope.get("kdf") != "scrypt" or envelope.get("cipher") != "aes-256-gcm":
        raise VaultError("invalid_vault", "Unsupported vault cipher parameters")
    sc = envelope.get("scrypt") or {}
    try:
        n = int(sc["n"])
        r = int(sc["r"])
        p = int(sc["p"])
        if n < 16384 or n > 1048576 or (n & (n - 1)) != 0 or r < 1 or r > 32 or p < 1 or p > 16:
            raise ValueError("out of bounds")
        salt = base64.b64decode(envelope["salt"], validate=True)
        nonce = base64.b64decode(envelope["nonce"], validate=True)
        tag = base64.b64decode(envelope["tag"], validate=True)
        ciphertext = base64.b64decode(envelope["ciphertext"], validate=True)
    except Exception as exc:
        raise VaultError("invalid_vault", "Corrupted vault metadata") from exc

    if len(salt) != SALT_LEN or len(nonce) != NONCE_LEN or len(tag) != TAG_LEN:
        raise VaultError("invalid_vault", "Invalid cryptographic parameter lengths")

    key = _derive_key(pin, salt, n, r, p)
    aad = _vault_aad(salt, n, r, p)
    plaintext = _aes256_gcm_decrypt(key, nonce, ciphertext, tag, aad)
    try:
        payload = json.loads(plaintext.decode("utf-8"))
    except Exception as exc:
        raise VaultError("invalid_vault", "Decrypted vault is not valid JSON") from exc

    entries = payload.get("entries")
    if not isinstance(entries, list):
        raise VaultError("invalid_vault", "Vault payload missing entries list")
    return entries


def _resolve_dir(raw_dir: str | None) -> Path:
    default_dir = Path.home() / "Documents" / "IdeaVault"
    if not raw_dir or not str(raw_dir).strip():
        return default_dir.resolve()
    expanded = os.path.expanduser(str(raw_dir).strip())
    return Path(expanded).resolve()


def _safe_md_name(raw_name: str | None) -> str:
    name = (raw_name or "ideas.md").strip()
    name = os.path.basename(name)
    if not name:
        name = "ideas.md"
    if not name.lower().endswith(".md"):
        name += ".md"
    if not SAFE_FILENAME_RE.match(name) or name in (".", "..") or name.startswith("."):
        raise VaultError("invalid_filename", "Filename must use letters, numbers, spaces, dots, hyphens, or underscores")
    return name


def _atomic_write_text(path: Path, content: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.parent / f".{path.name}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    fd = os.open(tmp_path, flags, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _list_md_files(storage_dir: Path) -> list[str]:
    if not storage_dir.is_dir():
        return []
    files = []
    try:
        for entry in sorted(storage_dir.iterdir(), key=lambda p: p.name.lower()):
            if entry.is_file() and not entry.is_symlink() and entry.name.lower().endswith(".md"):
                files.append(entry.name)
    except OSError:
        return []
    return files


def _vault_path(storage_dir: Path) -> Path:
    return storage_dir / "vault.enc"


def _ideas_path(storage_dir: Path, filename: str | None) -> Path:
    return storage_dir / _safe_md_name(filename)


def _config_path() -> Path:
    state_home = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    return Path(state_home) / "omarchy-ideavault" / "config.json"


def _is_regular_file(path: Path) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode)


def _read_regular_file_bytes(
    path: Path,
    max_bytes: int,
    *,
    too_large_code: str,
    too_large_msg: str,
    not_regular_code: str | None = None,
    not_regular_msg: str = "Path is not a regular file",
) -> bytes | None:
    """Open path once with O_NOFOLLOW|O_NONBLOCK, validate via fstat, and read up to max_bytes."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return None
    except OSError as exc:
        if exc.errno in (errno.ELOOP, errno.EISDIR, errno.ENXIO):
            if not_regular_code is not None:
                raise VaultError(not_regular_code, not_regular_msg) from exc
            return None
        raise

    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            if not_regular_code is not None:
                raise VaultError(not_regular_code, not_regular_msg)
            return None
        if st.st_size > max_bytes:
            raise VaultError(too_large_code, too_large_msg)

        chunks: list[bytes] = []
        total = 0
        limit = max_bytes + 1
        while total < limit:
            chunk = os.read(fd, min(65536, limit - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
            if total > max_bytes:
                raise VaultError(too_large_code, too_large_msg)
        return b"".join(chunks)
    finally:
        os.close(fd)


def _read_vault_envelope(vault_path: Path, *, missing_ok: bool = False) -> dict[str, Any] | None:
    raw = _read_regular_file_bytes(
        vault_path,
        MAX_VAULT_FILE_BYTES,
        too_large_code="vault_too_large",
        too_large_msg="Vault file exceeds size limit",
        not_regular_code="invalid_vault",
        not_regular_msg="Vault path is not a regular file",
    )
    if raw is None:
        if missing_ok:
            return None
        raise VaultError("vault_missing", "No vault exists in this folder yet")
    try:
        envelope = json.loads(raw.decode("utf-8"))
    except Exception as exc:
        raise VaultError("invalid_vault", "Vault file is not valid JSON") from exc
    if not isinstance(envelope, dict):
        raise VaultError("invalid_vault", "Vault file is not a valid JSON object")
    return envelope


def _load_saved_config() -> dict[str, Any]:
    path = _config_path()
    try:
        raw = _read_regular_file_bytes(
            path,
            MAX_CONFIG_BYTES,
            too_large_code="invalid_config",
            too_large_msg="Config file exceeds size limit",
        )
        if raw is None:
            return {}
        data = json.loads(raw.decode("utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_config(storage_dir: str | None = None, ideas_file: str | None = None, auto_lock_minutes: int | None = None) -> dict[str, Any]:
    cfg = _load_saved_config()
    if storage_dir is not None:
        cfg["storageDir"] = str(_resolve_dir(storage_dir))
    if ideas_file is not None:
        cfg["ideasFile"] = _safe_md_name(ideas_file)
    if auto_lock_minutes is not None:
        cfg["autoLockMinutes"] = max(0, min(60, int(auto_lock_minutes)))
    _atomic_write_text(_config_path(), json.dumps(cfg, indent=2) + "\n", mode=0o600)
    return cfg


def _effective_dir_and_file(req: dict[str, Any]) -> tuple[Path, str, dict[str, Any]]:
    saved = _load_saved_config()
    raw_dir = req.get("storageDir")
    if not raw_dir or not str(raw_dir).strip():
        raw_dir = saved.get("storageDir")
    raw_file = req.get("ideasFile")
    if not raw_file or not str(raw_file).strip():
        raw_file = saved.get("ideasFile")
    return _resolve_dir(raw_dir), _safe_md_name(raw_file), saved


def handle_status(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir, filename, saved = _effective_dir_and_file(req)
    ideas_path = storage_dir / filename
    vault_path = _vault_path(storage_dir)

    raw_ideas = _read_regular_file_bytes(
        ideas_path,
        MAX_IDEAS_BYTES,
        too_large_code="file_too_large",
        too_large_msg="Markdown file exceeds the 2 MiB limit",
    )
    ideas_exists = raw_ideas is not None
    content = raw_ideas.decode("utf-8", errors="replace") if raw_ideas is not None else ""

    return {
        "ok": True,
        "storageDir": str(storage_dir),
        "home": str(Path.home()),
        "ideasFile": filename,
        "ideasPath": str(ideas_path),
        "ideasExists": ideas_exists,
        "content": content,
        "mdFiles": _list_md_files(storage_dir),
        "vaultExists": _is_regular_file(vault_path),
        "vaultPath": str(vault_path),
        "autoLockMinutes": saved.get("autoLockMinutes"),
    }


def handle_set_config(req: dict[str, Any]) -> dict[str, Any]:
    cfg = _save_config(
        storage_dir=req.get("storageDir"),
        ideas_file=req.get("ideasFile"),
        auto_lock_minutes=req.get("autoLockMinutes"),
    )
    return handle_status({"storageDir": cfg.get("storageDir"), "ideasFile": cfg.get("ideasFile")})


def handle_save_ideas(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir, filename, _ = _effective_dir_and_file(req)
    content = req.get("content", "")
    if not isinstance(content, str):
        raise VaultError("invalid_content", "Content must be text")
    if len(content.encode("utf-8")) > MAX_IDEAS_BYTES:
        raise VaultError("file_too_large", "Markdown file exceeds the 2 MiB limit")

    ideas_path = storage_dir / filename
    _atomic_write_text(ideas_path, content, mode=0o644)
    return {
        "ok": True,
        "storageDir": str(storage_dir),
        "ideasFile": filename,
        "ideasPath": str(ideas_path),
        "mdFiles": _list_md_files(storage_dir),
    }


def handle_create_file(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir, filename, _ = _effective_dir_and_file(req)
    storage_dir.mkdir(parents=True, exist_ok=True)
    ideas_path = storage_dir / filename
    if not ideas_path.exists():
        _atomic_write_text(ideas_path, "", mode=0o644)
    _save_config(storage_dir=str(storage_dir), ideas_file=filename)
    return handle_status({"storageDir": str(storage_dir), "ideasFile": filename})


def handle_browse_dir(req: dict[str, Any]) -> dict[str, Any]:
    current = _resolve_dir(req.get("path") or req.get("storageDir"))
    if not current.exists():
        # Walk up to nearest existing parent so the user can still navigate cleanly
        probe = current
        while not probe.exists() and probe != probe.parent:
            probe = probe.parent
        current = probe

    subdirs = []
    md_files = []
    try:
        for entry in sorted(current.iterdir(), key=lambda p: p.name.lower()):
            if entry.name.startswith("."):
                continue
            if entry.is_dir() and not entry.is_symlink():
                subdirs.append({"name": entry.name, "path": str(entry)})
            elif entry.is_file() and not entry.is_symlink() and entry.name.lower().endswith(".md"):
                md_files.append(entry.name)
    except OSError as exc:
        raise VaultError("browse_failed", f"Cannot read folder: {exc}") from exc

    parent = str(current.parent) if current != current.parent else ""
    return {
        "ok": True,
        "path": str(current),
        "parent": parent,
        "home": str(Path.home()),
        "dirs": subdirs[:100],
        "mdFiles": md_files[:100],
    }


def handle_vault_init(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir = _resolve_dir(req.get("storageDir"))
    vault_path = _vault_path(storage_dir)
    if vault_path.exists() or vault_path.is_symlink():
        raise VaultError("vault_exists", "A vault already exists in this folder")
    pin = req.get("pin", "")
    envelope = encrypt_vault_payload(pin, [])
    _atomic_write_text(vault_path, json.dumps(envelope, indent=2) + "\n", mode=0o600)
    return {"ok": True, "entries": [], "vaultExists": True, "vaultPath": str(vault_path)}


def handle_vault_unlock(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir = _resolve_dir(req.get("storageDir"))
    vault_path = _vault_path(storage_dir)
    envelope = _read_vault_envelope(vault_path, missing_ok=False)
    assert envelope is not None
    entries = decrypt_vault_payload(req.get("pin", ""), envelope)
    return {"ok": True, "entries": entries, "vaultExists": True}


def handle_vault_save(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir = _resolve_dir(req.get("storageDir"))
    vault_path = _vault_path(storage_dir)
    pin = req.get("pin", "")
    entries = req.get("entries")
    if not isinstance(entries, list):
        raise VaultError("invalid_entries", "Entries must be a list")

    # Verify the PIN against the existing vault before overwriting so a bug cannot clobber it
    existing = _read_vault_envelope(vault_path, missing_ok=True)
    if existing is not None:
        decrypt_vault_payload(pin, existing)

    envelope = encrypt_vault_payload(pin, entries)
    _atomic_write_text(vault_path, json.dumps(envelope, indent=2) + "\n", mode=0o600)
    return {"ok": True, "vaultExists": True}


def handle_vault_change_pin(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir = _resolve_dir(req.get("storageDir"))
    vault_path = _vault_path(storage_dir)
    existing = _read_vault_envelope(vault_path, missing_ok=False)
    assert existing is not None

    current_pin = req.get("currentPin", "")
    new_pin = req.get("newPin", "")
    entries = decrypt_vault_payload(current_pin, existing)
    envelope = encrypt_vault_payload(new_pin, entries)
    _atomic_write_text(vault_path, json.dumps(envelope, indent=2) + "\n", mode=0o600)
    return {"ok": True, "entries": entries}


def handle_generate_password(req: dict[str, Any]) -> dict[str, Any]:
    length = int(req.get("length", 20))
    length = max(12, min(64, length))
    lower = "abcdefghijkmnopqrstuvwxyz"
    upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    digits = "23456789"
    symbols = "!@#$%^&*-_=+"
    all_chars = lower + upper + digits + symbols
    chars = [
        secrets.choice(lower),
        secrets.choice(upper),
        secrets.choice(digits),
        secrets.choice(symbols),
    ]
    chars.extend(secrets.choice(all_chars) for _ in range(length - len(chars)))
    # Fisher-Yates shuffle with CSPRNG
    for i in range(len(chars) - 1, 0, -1):
        j = secrets.randbelow(i + 1)
        chars[i], chars[j] = chars[j], chars[i]
    return {"ok": True, "password": "".join(chars)}


def handle_copy(req: dict[str, Any]) -> dict[str, Any]:
    text = req.get("text", "")
    if not isinstance(text, str):
        raise VaultError("invalid_text", "Copy text must be a string")
    sensitive = bool(req.get("sensitive", False))
    clear_after = int(req.get("clearAfter", 25 if sensitive else 0))
    clear_after = max(0, min(300, clear_after))

    wl_copy = _find_fixed_binary("wl-copy")
    if not wl_copy:
        raise VaultError("missing_wl_copy", "wl-copy is not installed")

    cmd = [wl_copy]
    if sensitive:
        cmd.append("--sensitive")

    try:
        proc = subprocess.run(
            cmd,
            input=text.encode("utf-8"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise VaultError(
            "sensitive_copy_failed" if sensitive else "copy_failed",
            "Timed out copying to Wayland clipboard",
        ) from exc

    if proc.returncode != 0:
        if sensitive:
            raise VaultError(
                "sensitive_copy_failed",
                "Failed to copy secret securely (wl-copy --sensitive failed)",
            )
        raise VaultError("copy_failed", "Failed to copy to Wayland clipboard")

    if sensitive and clear_after > 0:
        digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
        py = _find_fixed_binary("python3") or sys.executable
        subprocess.Popen(
            [py, os.path.abspath(__file__), "--clear-clipboard", str(clear_after), digest],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    return {"ok": True, "sensitive": sensitive, "clearAfter": clear_after if sensitive else 0}


def handle_open_folder(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir = _resolve_dir(req.get("storageDir"))
    storage_dir.mkdir(parents=True, exist_ok=True)
    xdg_open = _find_fixed_binary("xdg-open")
    if not xdg_open:
        raise VaultError("missing_xdg_open", "xdg-open is not installed")
    subprocess.Popen(
        [xdg_open, str(storage_dir)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )
    return {"ok": True, "storageDir": str(storage_dir)}


def _run_delayed_clipboard_clear(delay: int, expected_sha256: str) -> int:
    time.sleep(max(1, min(300, delay)))
    wl_paste = _find_fixed_binary("wl-paste")
    wl_copy = _find_fixed_binary("wl-copy")
    if not wl_paste or not wl_copy:
        return 0
    proc = subprocess.run([wl_paste, "--no-newline"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if proc.returncode != 0:
        return 0
    current_digest = hashlib.sha256(proc.stdout).hexdigest()
    if current_digest == expected_sha256:
        subprocess.run([wl_copy, "--clear"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    return 0


def _pick_via_portal(mode: str, title: str, start_dir: Path) -> str | None:
    """Open the native XDG Desktop Portal FileChooser (Folio on Omarchy)."""
    try:
        from gi.repository import Gio, GLib
    except Exception:
        return None

    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    sender = bus.get_unique_name().lstrip(":").replace(".", "_")
    token = f"ideavault_{os.getpid()}_{secrets.token_hex(4)}"
    expected_path = f"/org/freedesktop/portal/desktop/request/{sender}/{token}"

    loop = GLib.MainLoop()
    outcome: dict[str, Any] = {"done": False, "path": None, "cancelled": False}

    def on_response(_conn, _sender, _obj_path, _iface, _signal, params, _user_data=None):
        try:
            response_code, results = params.unpack()
            if response_code == 0:
                uris = results.get("uris") or []
                if uris:
                    parsed = urllib.parse.urlparse(str(uris[0]))
                    if parsed.scheme == "file":
                        outcome["path"] = urllib.parse.unquote(parsed.path)
            else:
                outcome["cancelled"] = True
        finally:
            outcome["done"] = True
            loop.quit()

    sub_id = bus.signal_subscribe(
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        expected_path,
        None,
        Gio.DBusSignalFlags.NONE,
        on_response,
    )

    try:
        opts: dict[str, Any] = {
            "handle_token": GLib.Variant("s", token),
            "directory": GLib.Variant("b", mode == "folder"),
            "modal": GLib.Variant("b", True),
        }
        probe = start_dir
        while not probe.exists() and probe != probe.parent:
            probe = probe.parent
        if probe.is_dir():
            opts["current_folder"] = GLib.Variant("ay", os.fsencode(str(probe)) + b"\x00")
        if mode == "file":
            opts["filters"] = GLib.Variant(
                "a(sa(us))",
                [
                    ("Markdown (*.md)", [(0, "*.md")]),
                    ("All files", [(0, "*")]),
                ],
            )

        bus.call_sync(
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.FileChooser",
            "OpenFile",
            GLib.Variant("(ssa{sv})", ("", title, opts)),
            GLib.VariantType("(o)"),
            Gio.DBusCallFlags.NONE,
            10000,
            None,
        )
        # Allow up to 5 minutes for the user to browse folders/files
        timeout_id = GLib.timeout_add_seconds(300, lambda: (loop.quit(), False)[1])
        try:
            loop.run()
        finally:
            GLib.source_remove(timeout_id)
    finally:
        bus.signal_unsubscribe(sub_id)

    if outcome["cancelled"]:
        return ""
    return outcome["path"]


def handle_pick_folder(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir, _, _ = _effective_dir_and_file(req)
    title = str(req.get("title") or "Select IdeaVault folder")
    picked = _pick_via_portal("folder", title, storage_dir)
    if picked is None:
        raise VaultError("picker_unavailable", "Native file chooser portal is unavailable")
    if picked == "":
        return {"ok": True, "cancelled": True}

    chosen_dir = Path(picked).resolve()
    if chosen_dir.is_file():
        chosen_dir = chosen_dir.parent
    md_files = _list_md_files(chosen_dir)
    if "ideas.md" in md_files:
        chosen_file = "ideas.md"
    elif md_files:
        chosen_file = md_files[0]
    else:
        chosen_file = "ideas.md"

    _save_config(storage_dir=str(chosen_dir), ideas_file=chosen_file)
    res = handle_status({"storageDir": str(chosen_dir), "ideasFile": chosen_file})
    res["cancelled"] = False
    return res


def handle_pick_file(req: dict[str, Any]) -> dict[str, Any]:
    storage_dir, _, _ = _effective_dir_and_file(req)
    title = str(req.get("title") or "Select Markdown file")
    picked = _pick_via_portal("file", title, storage_dir)
    if picked is None:
        raise VaultError("picker_unavailable", "Native file chooser portal is unavailable")
    if picked == "":
        return {"ok": True, "cancelled": True}

    chosen_path = Path(picked).resolve()
    if chosen_path.is_dir():
        return handle_pick_folder({"storageDir": str(chosen_path)})
    chosen_dir = chosen_path.parent
    chosen_file = _safe_md_name(chosen_path.name)
    _save_config(storage_dir=str(chosen_dir), ideas_file=chosen_file)
    res = handle_status({"storageDir": str(chosen_dir), "ideasFile": chosen_file})
    res["cancelled"] = False
    return res


ACTIONS = {
    "status": handle_status,
    "set_config": handle_set_config,
    "save_ideas": handle_save_ideas,
    "create_file": handle_create_file,
    "browse_dir": handle_browse_dir,
    "pick_folder": handle_pick_folder,
    "pick_file": handle_pick_file,
    "vault_init": handle_vault_init,
    "vault_unlock": handle_vault_unlock,
    "vault_save": handle_vault_save,
    "vault_change_pin": handle_vault_change_pin,
    "generate_password": handle_generate_password,
    "copy": handle_copy,
    "open_folder": handle_open_folder,
}


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "--clear-clipboard":
        try:
            return _run_delayed_clipboard_clear(int(argv[2]), argv[3])
        except Exception:
            return 0

    try:
        raw = sys.stdin.read(MAX_REQUEST_BYTES + 1)
        if len(raw.encode("utf-8")) > MAX_REQUEST_BYTES:
            raise VaultError("request_too_large", "Request payload exceeds maximum allowed size")
        req = json.loads(raw) if raw.strip() else {}
        if not isinstance(req, dict):
            raise VaultError("invalid_request", "Request must be a JSON object")
        action = req.get("action")
        handler = ACTIONS.get(str(action))
        if not handler:
            raise VaultError("unknown_action", f"Unknown action: {action}")
        result = handler(req)
        sys.stdout.write(json.dumps(result, ensure_ascii=False))
        return 0
    except VaultError as exc:
        sys.stdout.write(json.dumps({"ok": False, "code": exc.code, "error": exc.message}, ensure_ascii=False))
        return 0
    except Exception as exc:
        sys.stdout.write(json.dumps({"ok": False, "code": "internal_error", "error": str(exc)}, ensure_ascii=False))
        return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
