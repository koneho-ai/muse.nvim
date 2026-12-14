-- Unit tests for muse.link.crypto and muse.link.noise.
-- Run from the repo root:
--   nvim --headless -u NONE -c "luafile tests/link/test_crypto_noise.lua" -c "qa"
-- Prints PASS/FAIL per case and exits nonzero on any failure.
package.path = package.path .. ";lua/?.lua;lua/?/init.lua"

local ffi = require("ffi")
local crypto = require("muse.link.crypto")
local noise = require("muse.link.noise")

local failures = 0
local passes = 0

local function check(name, cond, extra)
  if cond then
    passes = passes + 1
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (extra and (" -- " .. tostring(extra)) or ""))
  end
end

local function hex_decode(hex)
  return (hex:gsub("..", function(cc)
    return string.char(tonumber(cc, 16))
  end))
end

local function hex_encode(s)
  return (s:gsub(".", function(c)
    return string.format("%02x", string.byte(c))
  end))
end

local function expect_error(name, fn, pattern)
  local ok, err = pcall(fn)
  if ok then
    check(name, false, "expected error, got success")
  elseif pattern and not tostring(err):find(pattern, 1, true) then
    check(name, false, "wrong error: " .. tostring(err))
  else
    check(name, true)
  end
end

-- Load vectors.json (nvim provides vim.json)
local vec_path = "tests/link/vectors.json"
local f = io.open(vec_path, "r")
if not f then
  print("FAIL cannot open " .. vec_path)
  os.exit(1)
end
local vectors = vim.json.decode(f:read("*a"))
f:close()

-- ---------------------------------------------------------------------------
-- crypto.sha256
-- ---------------------------------------------------------------------------
check("sha256(abc)", crypto.sha256("abc") == hex_decode(vectors.sha256.abc))
check("sha256(empty)", crypto.sha256("") == hex_decode(vectors.sha256.empty))
check("sha256(1M a)", crypto.sha256(string.rep("a", 1000000)) == hex_decode(vectors.sha256.long))

-- ---------------------------------------------------------------------------
-- crypto.hmac_sha256
-- ---------------------------------------------------------------------------
for i, v in ipairs(vectors.hmac_sha256) do
  check("hmac_sha256 case " .. i,
    crypto.hmac_sha256(hex_decode(v.key), hex_decode(v.msg)) == hex_decode(v.out))
end

-- ---------------------------------------------------------------------------
-- crypto.hkdf (Noise variant)
-- ---------------------------------------------------------------------------
local hkdf2 = crypto.hkdf(hex_decode(vectors.hkdf.ck), hex_decode(vectors.hkdf.ikm), 2)
check("hkdf n=2 out1", hkdf2[1] == hex_decode(vectors.hkdf.n2[1]))
check("hkdf n=2 out2", hkdf2[2] == hex_decode(vectors.hkdf.n2[2]))
local hkdf3 = crypto.hkdf(hex_decode(vectors.hkdf.ck), hex_decode(vectors.hkdf.ikm), 3)
check("hkdf n=3 out1", hkdf3[1] == hex_decode(vectors.hkdf.n3[1]))
check("hkdf n=3 out2", hkdf3[2] == hex_decode(vectors.hkdf.n3[2]))
check("hkdf n=3 out3", hkdf3[3] == hex_decode(vectors.hkdf.n3[3]))
expect_error("hkdf n=1 errors", function()
  crypto.hkdf("x", "y", 1)
end, "hkdf supports 2 or 3 outputs")

-- ---------------------------------------------------------------------------
-- crypto.aesgcm
-- ---------------------------------------------------------------------------
for i, v in ipairs(vectors.aesgcm) do
  local key, nonce, pt, ad = hex_decode(v.key), hex_decode(v.nonce),
    hex_decode(v.plaintext), hex_decode(v.ad)
  local ct, err = crypto.aesgcm_encrypt(key, nonce, pt, ad)
  check("aesgcm encrypt case " .. i, ct == hex_decode(v.ciphertext),
    err or (ct and hex_encode(ct) or "nil"))
  local dec, derr = crypto.aesgcm_decrypt(key, nonce, hex_decode(v.ciphertext), ad)
  check("aesgcm decrypt case " .. i, dec == pt, derr)
end
-- Tampered tag must fail
local v0 = vectors.aesgcm[1]
local bad_ct = hex_decode(v0.ciphertext)
bad_ct = bad_ct:sub(1, -2) .. string.char(bit.bxor(string.byte(bad_ct:sub(-1)), 1))
local dec_bad = crypto.aesgcm_decrypt(hex_decode(v0.key), hex_decode(v0.nonce), bad_ct, hex_decode(v0.ad))
check("aesgcm tampered tag fails", dec_bad == nil)
-- Wrong key length / nonce length
check("aesgcm short key fails", crypto.aesgcm_encrypt("short", string.rep("\0", 12), "x", "") == nil)
check("aesgcm short nonce fails", crypto.aesgcm_encrypt(string.rep("\0", 32), "short", "x", "") == nil)

-- ---------------------------------------------------------------------------
-- crypto.x25519
-- ---------------------------------------------------------------------------
local x = vectors.x25519
check("x25519 dh a->b",
  crypto.x25519_dh(hex_decode(x.priv_a), hex_decode(x.pub_b)) == hex_decode(x.shared))
check("x25519 dh b->a",
  crypto.x25519_dh(hex_decode(x.priv_b), hex_decode(x.pub_a)) == hex_decode(x.shared))
-- Fixed private keys reproduce the recorded public keys
do
  -- derive public from private via a DH-free path: generate is random, so
  -- verify instead that DH with the recorded pubkeys is symmetric (above)
  -- and that a fresh keypair round-trips.
  local kp = crypto.x25519_generate()
  check("x25519 generate lengths", #kp.private == 32 and #kp.public == 32)
  local kp2 = crypto.x25519_generate()
  local s1 = crypto.x25519_dh(kp.private, kp2.public)
  local s2 = crypto.x25519_dh(kp2.private, kp.public)
  check("x25519 fresh pair dh symmetric", s1 ~= nil and s1 == s2)
end
-- Low-order point rejection: all 7 points from the SDK
for i, hx in ipairs(vectors.low_order_points) do
  local s, err = crypto.x25519_dh(hex_decode(x.priv_a), hex_decode(hx))
  check("x25519 rejects low-order point " .. i, s == nil and err ~= nil, err)
end
-- The Lua module's own copy of the low-order list matches the vectors
for i, hx in ipairs(vectors.low_order_points) do
  check("low-order list copy " .. i, crypto._low_order_points[i] == hex_decode(hx))
end
check("x25519 short public key fails",
  crypto.x25519_dh(hex_decode(x.priv_a), "short") == nil)

-- ---------------------------------------------------------------------------
-- crypto.random
-- ---------------------------------------------------------------------------
local r1 = crypto.random(32)
local r2 = crypto.random(32)
check("random length", #r1 == 32 and #crypto.random(0) == 0)
check("random differs", r1 ~= r2)
local ri = crypto.random_int64()
check("random_int64 is int64 cdata", tostring(ffi.typeof(ri)) == "ctype<int64_t>")

-- ---------------------------------------------------------------------------
-- noise.CipherState
-- ---------------------------------------------------------------------------
do
  local cs = noise.CipherState.new()
  check("cipher unkeyed has_key false", cs:has_key() == false)
  check("cipher unkeyed encrypt passthrough", cs:encrypt_with_ad("ad", "plain") == "plain")
  check("cipher unkeyed decrypt passthrough", cs:decrypt_with_ad("ad", "ct") == "ct")
  local key = hex_decode(vectors.aesgcm[1].key)
  cs:initialize_key(key)
  check("cipher keyed has_key true", cs:has_key() == true)
  local ct1 = cs:encrypt_with_ad("ad", "hello")
  local ct2 = cs:encrypt_with_ad("ad", "hello")
  check("cipher nonce increments (ct differs)", ct1 ~= ct2)
  -- Decrypt with a fresh cipher at the same nonce sequence
  local cs2 = noise.CipherState.new()
  cs2:initialize_key(key)
  check("cipher roundtrip 1", cs2:decrypt_with_ad("ad", ct1) == "hello")
  check("cipher roundtrip 2", cs2:decrypt_with_ad("ad", ct2) == "hello")
  -- Wrong AD fails and poisons
  local cs3 = noise.CipherState.new()
  cs3:initialize_key(key)
  expect_error("cipher decrypt wrong ad fails", function()
    cs3:decrypt_with_ad("wrong-ad", ct1)
  end, "CipherState: decrypt failed")
  expect_error("cipher poisoned after failure", function()
    cs3:encrypt_with_ad("ad", "x")
  end, "poisoned after prior failure")
  -- Nonce cap: white-box the counter to the edge
  local cs4 = noise.CipherState.new()
  cs4:initialize_key(key)
  cs4._nonce = noise.MAX_SAFE_NONCE - 1
  local ok_last = pcall(function() cs4:encrypt_with_ad("", "last") end)
  check("cipher last nonce ok", ok_last)
  expect_error("cipher nonce exhausted", function()
    cs4:encrypt_with_ad("", "too far")
  end, "nonce exhausted")
  expect_error("cipher bad key length", function()
    noise.CipherState.new():initialize_key("short")
  end, "AES-GCM key must be 32 bytes")
end

-- ---------------------------------------------------------------------------
-- noise phase errors
-- ---------------------------------------------------------------------------
do
  local init = noise.NoiseXXInitiator.new()
  expect_error("write_message1 before initialize", function()
    init:write_message1()
  end, "wrong phase")
  expect_error("read_message2 before msg1", function()
    init:read_message2(string.rep("\0", 96))
  end, "wrong phase")
  expect_error("split before msg3", function()
    init:split()
  end, "wrong phase")
  init:initialize()
  expect_error("initialize twice", function()
    init:initialize()
  end, "wrong phase")
  init:write_message1()
  expect_error("short msg2 kills handshake", function()
    init:read_message2("tiny")
  end, "message 2 too short")
  expect_error("dead handshake rejects calls", function()
    init:write_message3()
  end, "dead handshake")
  local init2 = noise.NoiseXXInitiator.new()
  init2:initialize()
  init2:destroy()
  expect_error("destroyed handshake rejects calls", function()
    init2:write_message1()
  end, "dead handshake")
end

-- ---------------------------------------------------------------------------
-- noise.SymmetricState init vector
-- ---------------------------------------------------------------------------
do
  local ss = noise.SymmetricState.new()
  ss:initialize()
  -- h = SHA256(protocol_name padded to 32 || b"") ; protocol name is 28 bytes
  local padded = "Noise_XX_25519_AESGCM_SHA256" .. string.rep("\0", 4)
  check("symmetric init h", ss:handshake_hash() == crypto.sha256(padded))
  -- mix_hash / mix_key behaviour: mix_key rekeys the cipher
  local ss2 = noise.SymmetricState.new()
  ss2:initialize()
  check("symmetric cipher unkeyed before mix_key", ss2._cipher:has_key() == false)
  ss2:mix_key("ikm-material")
  check("symmetric cipher keyed after mix_key", ss2._cipher:has_key() == true)
  local c1, c2 = ss2:split()
  check("split ciphers keyed", c1:has_key() and c2:has_key())
  local enc = c1:encrypt_with_ad("", "split-test")
  local c1b = noise.CipherState.new()
  -- split keys are hkdf outputs; verify c1/c2 are distinct keys via ct
  local enc2 = c2:encrypt_with_ad("", "split-test")
  check("split c1/c2 differ", enc ~= enc2)
end

print(string.format("\n%d passed, %d failed", passes, failures))
if failures > 0 then
  os.exit(1)
end
os.exit(0)
