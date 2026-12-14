-- Pure Lua (LuaJIT + FFI) crypto primitives for the Muse gadget link layer.
-- Backed by OpenSSL libcrypto via FFI. Mirrors the Python SDK's
-- musegadget.noise.noise_xx primitives byte-for-byte, including the Noise
-- HKDF variant (NOT RFC 5869) and the X25519 low-order point rejection list.
local ffi = require("ffi")
local bit = require("bit")

local C = ffi.load("crypto")

ffi.cdef[[
typedef struct evp_md_st EVP_MD;
typedef struct evp_cipher_st EVP_CIPHER;
typedef struct evp_cipher_ctx_st EVP_CIPHER_CTX;
typedef struct evp_pkey_st EVP_PKEY;
typedef struct evp_pkey_ctx_st EVP_PKEY_CTX;
typedef struct engine_st ENGINE;

const EVP_MD *EVP_sha256(void);
const EVP_CIPHER *EVP_aes_256_gcm(void);
unsigned char *SHA256(const unsigned char *d, size_t n, unsigned char *md);
unsigned char *HMAC(const EVP_MD *evp_md, const void *key, int key_len,
                    const unsigned char *d, size_t n,
                    unsigned char *md, unsigned int *md_len);
int RAND_bytes(unsigned char *buf, int num);

EVP_CIPHER_CTX *EVP_CIPHER_CTX_new(void);
void EVP_CIPHER_CTX_free(EVP_CIPHER_CTX *ctx);
int EVP_CIPHER_CTX_ctrl(EVP_CIPHER_CTX *ctx, int type, int arg, void *ptr);
int EVP_EncryptInit_ex(EVP_CIPHER_CTX *ctx, const EVP_CIPHER *cipher,
                       ENGINE *impl, const unsigned char *key,
                       const unsigned char *iv);
int EVP_EncryptUpdate(EVP_CIPHER_CTX *ctx, unsigned char *out, int *outl,
                      const unsigned char *in, int inl);
int EVP_EncryptFinal_ex(EVP_CIPHER_CTX *ctx, unsigned char *out, int *outl);
int EVP_DecryptInit_ex(EVP_CIPHER_CTX *ctx, const EVP_CIPHER *cipher,
                       ENGINE *impl, const unsigned char *key,
                       const unsigned char *iv);
int EVP_DecryptUpdate(EVP_CIPHER_CTX *ctx, unsigned char *out, int *outl,
                      const unsigned char *in, int inl);
int EVP_DecryptFinal_ex(EVP_CIPHER_CTX *ctx, unsigned char *out, int *outl);

EVP_PKEY *EVP_PKEY_new_raw_private_key(int type, ENGINE *e,
                                      const unsigned char *priv, size_t len);
EVP_PKEY *EVP_PKEY_new_raw_public_key(int type, ENGINE *e,
                                     const unsigned char *pub, size_t len);
int EVP_PKEY_get_raw_public_key(const EVP_PKEY *pkey,
                               unsigned char *pub, size_t *len);
void EVP_PKEY_free(EVP_PKEY *pkey);
EVP_PKEY_CTX *EVP_PKEY_CTX_new(EVP_PKEY *pkey, ENGINE *e);
void EVP_PKEY_CTX_free(EVP_PKEY_CTX *ctx);
int EVP_PKEY_derive_init(EVP_PKEY_CTX *ctx);
int EVP_PKEY_derive_set_peer(EVP_PKEY_CTX *ctx, EVP_PKEY *peer);
int EVP_PKEY_derive(EVP_PKEY_CTX *ctx, unsigned char *key, size_t *keylen);
]]

local EVP_PKEY_X25519 = 1034
local EVP_CTRL_GCM_SET_IVLEN = 9
local EVP_CTRL_GCM_GET_TAG = 16
local EVP_CTRL_GCM_SET_TAG = 17

local M = {}

-- Dummy buffer so zero-length inputs still pass a valid pointer to OpenSSL.
local _dummy = ffi.new("unsigned char[1]")

local function to_ptr(s)
  if #s == 0 then
    return _dummy
  end
  return s
end

--- SHA-256 of data -> 32-byte string.
function M.sha256(data)
  local md = ffi.new("unsigned char[32]")
  local r = C.SHA256(to_ptr(data), #data, md)
  if r == nil then
    error("crypto: SHA256 failed", 0)
  end
  return ffi.string(md, 32)
end

--- HMAC-SHA-256(key, data) -> 32-byte string.
function M.hmac_sha256(key, data)
  local md = ffi.new("unsigned char[32]")
  local md_len = ffi.new("unsigned int[1]")
  local r = C.HMAC(C.EVP_sha256(), to_ptr(key), #key, to_ptr(data), #data, md, md_len)
  if r == nil or md_len[0] ~= 32 then
    error("crypto: HMAC failed", 0)
  end
  return ffi.string(md, 32)
end

--- Noise HKDF variant (NOT RFC 5869):
--- temp = HMAC(ck, ikm); out1 = HMAC(temp, 0x01);
--- out2 = HMAC(temp, out1 || 0x02); out3 = HMAC(temp, out2 || 0x03).
--- Returns a table of n outputs (n = 2 or 3).
function M.hkdf(ck, ikm, n)
  if n ~= 2 and n ~= 3 then
    error("crypto: hkdf supports 2 or 3 outputs", 0)
  end
  local temp = M.hmac_sha256(ck, ikm)
  local out1 = M.hmac_sha256(temp, "\x01")
  local out2 = M.hmac_sha256(temp, out1 .. "\x02")
  if n == 2 then
    return { out1, out2 }
  end
  local out3 = M.hmac_sha256(temp, out2 .. "\x03")
  return { out1, out2, out3 }
end

--- Generate a fresh X25519 keypair. Returns { private = ..., public = ... }.
function M.x25519_generate()
  local priv = M.random(32)
  local pkey = C.EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, nil, priv, 32)
  if pkey == nil then
    error("crypto: x25519 key generation failed", 0)
  end
  local pubbuf = ffi.new("unsigned char[32]")
  local publen = ffi.new("size_t[1]", 32)
  local ok = C.EVP_PKEY_get_raw_public_key(pkey, pubbuf, publen)
  C.EVP_PKEY_free(pkey)
  if ok ~= 1 or publen[0] ~= 32 then
    error("crypto: x25519 public key export failed", 0)
  end
  return { private = priv, public = ffi.string(pubbuf, 32) }
end

-- The 7 low-order X25519 points, copied byte-for-byte from the Python SDK
-- (musegadget/noise/noise_xx.py X25519_LOW_ORDER_POINTS), as hex strings.
local LOW_ORDER_POINTS_HEX = {
  string.rep("00", 32),
  "01" .. string.rep("00", 31),
  "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
  "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
  "ec" .. string.rep("ff", 30) .. "7f",
  "ed" .. string.rep("ff", 30) .. "7f",
  "ee" .. string.rep("ff", 30) .. "7f",
}

local function hex_decode(hex)
  return (hex:gsub("..", function(cc)
    return string.char(tonumber(cc, 16))
  end))
end

local LOW_ORDER_POINTS = {}
for i, hx in ipairs(LOW_ORDER_POINTS_HEX) do
  LOW_ORDER_POINTS[i] = hex_decode(hx)
end

local ALL_ZEROS_32 = string.rep("\0", 32)

--- X25519 Diffie-Hellman. Returns the 32-byte shared secret, or
--- nil, err when the peer public key is a low-order point, the DH output
--- is all zeros, or the inputs have the wrong length.
function M.x25519_dh(private, public)
  if #private ~= 32 then
    return nil, "x25519: invalid private key length"
  end
  if #public ~= 32 then
    return nil, "x25519: invalid public key length"
  end
  for _, low in ipairs(LOW_ORDER_POINTS) do
    if public == low then
      return nil, "x25519: rejected low-order public key"
    end
  end
  local privkey = C.EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, nil, private, 32)
  if privkey == nil then
    return nil, "x25519: invalid private key"
  end
  local pubkey = C.EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, nil, public, 32)
  if pubkey == nil then
    C.EVP_PKEY_free(privkey)
    return nil, "x25519: invalid public key"
  end
  local ctx = C.EVP_PKEY_CTX_new(privkey, nil)
  local secret = nil
  local err = nil
  if ctx == nil then
    err = "x25519: derive context allocation failed"
  else
    if C.EVP_PKEY_derive_init(ctx) ~= 1 then
      err = "x25519: derive init failed"
    elseif C.EVP_PKEY_derive_set_peer(ctx, pubkey) ~= 1 then
      err = "x25519: derive set peer failed"
    else
      local outlen = ffi.new("size_t[1]", 0)
      if C.EVP_PKEY_derive(ctx, nil, outlen) ~= 1 or outlen[0] ~= 32 then
        err = "x25519: derive failed"
      else
        local outbuf = ffi.new("unsigned char[32]")
        if C.EVP_PKEY_derive(ctx, outbuf, outlen) ~= 1 then
          err = "x25519: derive failed"
        else
          secret = ffi.string(outbuf, 32)
        end
      end
    end
    C.EVP_PKEY_CTX_free(ctx)
  end
  C.EVP_PKEY_free(pubkey)
  C.EVP_PKEY_free(privkey)
  if err ~= nil then
    return nil, err
  end
  if secret == ALL_ZEROS_32 then
    return nil, "x25519: DH produced all-zeros output"
  end
  return secret
end

--- AES-256-GCM encrypt. Returns ciphertext with the 16-byte tag appended
--- (same layout as Python's cryptography AESGCM), or nil, err on failure.
function M.aesgcm_encrypt(key, nonce12, plaintext, ad)
  if #key ~= 32 then
    return nil, "aesgcm: key must be 32 bytes"
  end
  if #nonce12 ~= 12 then
    return nil, "aesgcm: nonce must be 12 bytes"
  end
  ad = ad or ""
  local ctx = C.EVP_CIPHER_CTX_new()
  if ctx == nil then
    return nil, "aesgcm: context allocation failed"
  end
  local outbuf = ffi.new("unsigned char[?]", #plaintext + 16)
  local tag = ffi.new("unsigned char[16]")
  local outl = ffi.new("int[1]")
  local tmplen = ffi.new("int[1]")
  local ok = true
  local total = 0
  if C.EVP_EncryptInit_ex(ctx, C.EVP_aes_256_gcm(), nil, nil, nil) ~= 1 then
    ok = false
  elseif C.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, nil) ~= 1 then
    ok = false
  elseif C.EVP_EncryptInit_ex(ctx, nil, nil, key, nonce12) ~= 1 then
    ok = false
  elseif #ad > 0 and C.EVP_EncryptUpdate(ctx, nil, outl, ad, #ad) ~= 1 then
    ok = false
  elseif #plaintext > 0 and C.EVP_EncryptUpdate(ctx, outbuf, outl, plaintext, #plaintext) ~= 1 then
    ok = false
  else
    if #plaintext > 0 then
      total = outl[0]
    end
    if C.EVP_EncryptFinal_ex(ctx, outbuf + total, tmplen) ~= 1 then
      ok = false
    else
      total = total + tmplen[0]
      if C.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag) ~= 1 then
        ok = false
      end
    end
  end
  C.EVP_CIPHER_CTX_free(ctx)
  if not ok then
    return nil, "aesgcm: encrypt failed"
  end
  return ffi.string(outbuf, total) .. ffi.string(tag, 16)
end

--- AES-256-GCM decrypt. ct_with_tag is ciphertext with the 16-byte tag
--- appended. Returns the plaintext, or nil, err on failure (bad tag etc.).
function M.aesgcm_decrypt(key, nonce12, ct_with_tag, ad)
  if #key ~= 32 then
    return nil, "aesgcm: key must be 32 bytes"
  end
  if #nonce12 ~= 12 then
    return nil, "aesgcm: nonce must be 12 bytes"
  end
  if #ct_with_tag < 16 then
    return nil, "aesgcm: ciphertext too short"
  end
  ad = ad or ""
  local ctlen = #ct_with_tag - 16
  local ct = ct_with_tag:sub(1, ctlen)
  local tagbuf = ffi.new("unsigned char[16]", ct_with_tag:sub(ctlen + 1))
  local ctx = C.EVP_CIPHER_CTX_new()
  if ctx == nil then
    return nil, "aesgcm: context allocation failed"
  end
  local outbuf = ffi.new("unsigned char[?]", ctlen + 16)
  local outl = ffi.new("int[1]")
  local tmplen = ffi.new("int[1]")
  local ok = true
  local total = 0
  if C.EVP_DecryptInit_ex(ctx, C.EVP_aes_256_gcm(), nil, nil, nil) ~= 1 then
    ok = false
  elseif C.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, nil) ~= 1 then
    ok = false
  elseif C.EVP_DecryptInit_ex(ctx, nil, nil, key, nonce12) ~= 1 then
    ok = false
  elseif #ad > 0 and C.EVP_DecryptUpdate(ctx, nil, outl, ad, #ad) ~= 1 then
    ok = false
  elseif ctlen > 0 and C.EVP_DecryptUpdate(ctx, outbuf, outl, ct, ctlen) ~= 1 then
    ok = false
  else
    if ctlen > 0 then
      total = outl[0]
    end
    if C.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, tagbuf) ~= 1 then
      ok = false
    elseif C.EVP_DecryptFinal_ex(ctx, outbuf + total, tmplen) ~= 1 then
      ok = false
    else
      total = total + tmplen[0]
    end
  end
  C.EVP_CIPHER_CTX_free(ctx)
  if not ok then
    return nil, "aesgcm: decrypt failed"
  end
  return ffi.string(outbuf, total)
end

--- n random bytes from the OS CSPRNG.
function M.random(n)
  local buf = ffi.new("unsigned char[?]", n)
  if C.RAND_bytes(buf, n) ~= 1 then
    error("crypto: RAND_bytes failed", 0)
  end
  return ffi.string(buf, n)
end

--- A uniform random signed 64-bit integer (FFI int64_t cdata).
function M.random_int64()
  local buf = ffi.new("int64_t[1]")
  if C.RAND_bytes(ffi.cast("unsigned char *", buf), 8) ~= 1 then
    error("crypto: RAND_bytes failed", 0)
  end
  return buf[0]
end

-- Exposed for tests: the low-order points as raw 32-byte strings.
M._low_order_points = LOW_ORDER_POINTS

return M
