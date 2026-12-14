-- Pure Lua (LuaJIT + FFI) Noise XX handshake for the Muse gadget link layer.
-- Ports musegadget.noise.noise_xx (Python SDK) byte-for-byte:
-- Noise_XX_25519_AESGCM_SHA256, Noise HKDF variant, nonce layout
-- (4 zero bytes || u64 big-endian), (1<<53)-1 nonce cap with poisoning,
-- low-order X25519 rejection, and the same phase/error behaviour.
local bit = require("bit")
local crypto = require("muse.link.crypto")

local M = {}

local PROTOCOL_NAME = "Noise_XX_25519_AESGCM_SHA256"
local DH_KEY_LEN = 32
local AEAD_TAG_LEN = 16
local MIN_MSG2_LEN = DH_KEY_LEN + (DH_KEY_LEN + AEAD_TAG_LEN) + AEAD_TAG_LEN -- 96
local MIN_MSG3_LEN = DH_KEY_LEN + AEAD_TAG_LEN + AEAD_TAG_LEN -- 64
local MAX_SAFE_NONCE = (2 ^ 53) - 1

local ZEROS_32 = string.rep("\0", 32)

--- 12-byte nonce IV: 4 zero bytes || counter as u64 big-endian.
local function build_nonce_iv(nonce)
  local hi = math.floor(nonce / 4294967296)
  local lo = nonce % 4294967296
  return string.char(
    0, 0, 0, 0,
    bit.band(bit.rshift(hi, 24), 0xFF),
    bit.band(bit.rshift(hi, 16), 0xFF),
    bit.band(bit.rshift(hi, 8), 0xFF),
    bit.band(hi, 0xFF),
    bit.band(bit.rshift(lo, 24), 0xFF),
    bit.band(bit.rshift(lo, 16), 0xFF),
    bit.band(bit.rshift(lo, 8), 0xFF),
    bit.band(lo, 0xFF)
  )
end

-- ---------------------------------------------------------------------------
-- CipherState
-- ---------------------------------------------------------------------------

local CipherState = {}
CipherState.__index = CipherState

function CipherState.new()
  return setmetatable({
    _key = nil,
    _keyed = false,
    _nonce = 0,
    _poisoned = false,
  }, CipherState)
end

function CipherState:_assert_alive()
  if self._poisoned then
    error("CipherState: poisoned after prior failure", 0)
  end
end

function CipherState:initialize_key(key)
  self:_assert_alive()
  if #key ~= 32 then
    error("CipherState: AES-GCM key must be 32 bytes", 0)
  end
  self._key = key
  self._keyed = true
  self._nonce = 0
end

function CipherState:has_key()
  return self._keyed
end

function CipherState:_next_nonce()
  if self._nonce >= MAX_SAFE_NONCE then
    self._poisoned = true
    error("CipherState: nonce exhausted", 0)
  end
  local current = self._nonce
  self._nonce = self._nonce + 1
  return current
end

function CipherState:encrypt_with_ad(ad, plaintext)
  self:_assert_alive()
  if not self._keyed then
    return plaintext
  end
  local nonce = self:_next_nonce()
  local ct, err = crypto.aesgcm_encrypt(self._key, build_nonce_iv(nonce), plaintext, ad)
  if not ct then
    self._poisoned = true
    error(err or "CipherState: encrypt failed", 0)
  end
  return ct
end

function CipherState:decrypt_with_ad(ad, ciphertext)
  self:_assert_alive()
  if not self._keyed then
    return ciphertext
  end
  local nonce = self:_next_nonce()
  local pt, err = crypto.aesgcm_decrypt(self._key, build_nonce_iv(nonce), ciphertext, ad)
  if not pt then
    self._poisoned = true
    error("CipherState: decrypt failed", 0)
  end
  return pt
end

M.CipherState = CipherState
M.MAX_SAFE_NONCE = MAX_SAFE_NONCE

-- ---------------------------------------------------------------------------
-- SymmetricState
-- ---------------------------------------------------------------------------

local SymmetricState = {}
SymmetricState.__index = SymmetricState

function SymmetricState.new()
  return setmetatable({
    _ck = ZEROS_32,
    _h = ZEROS_32,
    _cipher = CipherState.new(),
  }, SymmetricState)
end

function SymmetricState:initialize()
  local padded = PROTOCOL_NAME .. string.rep("\0", 32 - #PROTOCOL_NAME)
  self._h = padded
  self._ck = padded
  self:mix_hash("")
end

function SymmetricState:mix_hash(data)
  self._h = crypto.sha256(self._h .. data)
end

function SymmetricState:mix_key(input_key_material)
  local outs = crypto.hkdf(self._ck, input_key_material, 2)
  self._ck = outs[1]
  self._cipher = CipherState.new()
  self._cipher:initialize_key(outs[2])
end

function SymmetricState:encrypt_and_hash(plaintext)
  local ciphertext = self._cipher:encrypt_with_ad(self._h, plaintext)
  self:mix_hash(ciphertext)
  return ciphertext
end

function SymmetricState:decrypt_and_hash(ciphertext)
  local plaintext = self._cipher:decrypt_with_ad(self._h, ciphertext)
  self:mix_hash(ciphertext)
  return plaintext
end

function SymmetricState:split()
  local outs = crypto.hkdf(self._ck, "", 2)
  self._ck = ZEROS_32
  self._h = ZEROS_32
  local c1 = CipherState.new()
  c1:initialize_key(outs[1])
  local c2 = CipherState.new()
  c2:initialize_key(outs[2])
  return c1, c2
end

function SymmetricState:handshake_hash()
  return self._h
end

M.SymmetricState = SymmetricState

-- ---------------------------------------------------------------------------
-- Phases
-- ---------------------------------------------------------------------------

local PHASE = {
  CREATED = 0,
  INITIALIZED = 1,
  MSG1_SENT = 2,
  MSG2_READ = 3,
  MSG3_SENT = 4,
  SPLIT = 5,
  DEAD = 6,
}

local function require_phase(self, expected, method)
  if self._phase == PHASE.DEAD then
    error("NoiseXX: " .. method .. " called on dead handshake", 0)
  end
  if self._phase ~= expected then
    error(string.format(
      "NoiseXX: %s called in wrong phase (expected %d, got %d)",
      method, expected, self._phase), 0)
  end
end

-- ---------------------------------------------------------------------------
-- NoiseXXInitiator
-- ---------------------------------------------------------------------------

local NoiseXXInitiator = {}
NoiseXXInitiator.__index = NoiseXXInitiator

function NoiseXXInitiator.new()
  return setmetatable({
    _ss = SymmetricState.new(),
    _e = nil,
    _s = nil,
    _re = nil,
    _rs = nil,
    _phase = PHASE.CREATED,
  }, NoiseXXInitiator)
end

function NoiseXXInitiator:initialize()
  require_phase(self, PHASE.CREATED, "initialize")
  self._ss:initialize()
  self._phase = PHASE.INITIALIZED
end

function NoiseXXInitiator:write_message1()
  require_phase(self, PHASE.INITIALIZED, "write_message1")
  local ok, res = pcall(function()
    local kp = crypto.x25519_generate()
    self._e = kp
    self._ss:mix_hash(kp.public)
    self._ss:encrypt_and_hash("")
    self._phase = PHASE.MSG1_SENT
    return kp.public
  end)
  if not ok then
    self._phase = PHASE.DEAD
    error(res, 0)
  end
  return res
end

function NoiseXXInitiator:read_message2(msg)
  require_phase(self, PHASE.MSG1_SENT, "read_message2")
  if #msg < MIN_MSG2_LEN then
    self._phase = PHASE.DEAD
    error(string.format("NoiseXX: message 2 too short (%d < %d)", #msg, MIN_MSG2_LEN), 0)
  end
  local ok, res = pcall(function()
    local offset = 1
    local re = msg:sub(offset, offset + DH_KEY_LEN - 1)
    offset = offset + DH_KEY_LEN
    self._re = re
    self._ss:mix_hash(re)

    local ee, err = crypto.x25519_dh(self._e.private, re)
    if not ee then
      error("NoiseXX: " .. err, 0)
    end
    self._ss:mix_key(ee)

    local enc_rs = msg:sub(offset, offset + DH_KEY_LEN + AEAD_TAG_LEN - 1)
    offset = offset + DH_KEY_LEN + AEAD_TAG_LEN
    local rs = self._ss:decrypt_and_hash(enc_rs)
    self._rs = rs

    local es, err2 = crypto.x25519_dh(self._e.private, rs)
    if not es then
      error("NoiseXX: " .. err2, 0)
    end
    self._ss:mix_key(es)

    local payload = self._ss:decrypt_and_hash(msg:sub(offset))
    self._phase = PHASE.MSG2_READ
    return payload
  end)
  if not ok then
    self._phase = PHASE.DEAD
    error(res, 0)
  end
  return res
end

function NoiseXXInitiator:write_message3()
  require_phase(self, PHASE.MSG2_READ, "write_message3")
  local ok, res = pcall(function()
    local kp = crypto.x25519_generate()
    self._s = kp
    local enc_s = self._ss:encrypt_and_hash(kp.public)

    local se, err = crypto.x25519_dh(kp.private, self._re)
    if not se then
      error("NoiseXX: " .. err, 0)
    end
    self._ss:mix_key(se)

    local enc_payload = self._ss:encrypt_and_hash("")
    self._phase = PHASE.MSG3_SENT
    return enc_s .. enc_payload
  end)
  if not ok then
    self._phase = PHASE.DEAD
    error(res, 0)
  end
  return res
end

function NoiseXXInitiator:split()
  require_phase(self, PHASE.MSG3_SENT, "split")
  self._phase = PHASE.SPLIT
  local c1, c2 = self._ss:split()
  self._e = nil
  self._s = nil
  self._re = nil
  self._rs = nil
  return c1, c2
end

function NoiseXXInitiator:destroy()
  self._e = nil
  self._s = nil
  self._re = nil
  self._rs = nil
  self._phase = PHASE.DEAD
end

function NoiseXXInitiator:remote_static_public_key()
  return self._rs
end

function NoiseXXInitiator:handshake_hash()
  return self._ss:handshake_hash()
end

M.NoiseXXInitiator = NoiseXXInitiator
M.MIN_MSG2_LEN = MIN_MSG2_LEN
M.MIN_MSG3_LEN = MIN_MSG3_LEN

return M
