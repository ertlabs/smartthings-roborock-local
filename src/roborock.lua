-- Roborock local protocol, version "1.0", over TCP 58867.
--
-- Written from the wire format rather than from a library port, and checked
-- two ways before any of it reached the hub: frames built here were compared
-- byte for byte against ones built by python-roborock, and the result was then
-- run against the real vacuum. Both passed.
--
-- The one thing that is easy to get wrong, and that costs an afternoon when
-- you do: on the LOCAL connection a command goes out with protocol 4
-- (general_request), not 101 (rpc_request). 101 is the cloud path, and it
-- additionally carries a `security` object derived from cloud credentials.
-- Send 101 locally and the device answers nothing at all -- no error, no
-- close, just silence.

-- Edge drivers run on cosock's cooperative scheduler, and network calls have
-- to go through it. The plain luasocket module blocks the whole driver thread
-- instead of yielding.
local cosock = require "cosock"
local socket = cosock.socket
local json = require "st.json"
local security = require "st.security"
local md5 = require "md5"
local log = require "log"

local M = {}

local PORT = 58867
local VERSION = "1.0"
local SALT = "TXdfu$jyZ#TZHsg4"

local PROTO_HELLO_REQUEST = 0
local PROTO_HELLO_RESPONSE = 1
local PROTO_GENERAL_REQUEST = 4   -- the local command channel
local PROTO_GENERAL_RESPONSE = 5  -- bare acknowledgement, carries no payload

local TIMEOUT = 8

---------------------------------------------------------------------------
-- primitives
---------------------------------------------------------------------------

-- CRC-32 (IEEE 802.3), built once on load.
local CRC_TABLE = {}
do
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c & 1 == 1 then
                c = (c >> 1) ~ 0xEDB88320
            else
                c = c >> 1
            end
        end
        CRC_TABLE[i] = c
    end
end

local function crc32(bytes)
    local crc = 0xFFFFFFFF
    for i = 1, #bytes do
        crc = (crc >> 8) ~ CRC_TABLE[(crc ~ string.byte(bytes, i)) & 0xFF]
    end
    return (crc ~ 0xFFFFFFFF) & 0xFFFFFFFF
end

local function u32(n)
    return string.char((n >> 24) & 0xFF, (n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF)
end

local function u16(n)
    return string.char((n >> 8) & 0xFF, n & 0xFF)
end

local function read_u32(s, pos)
    local a, b, c, d = string.byte(s, pos, pos + 3)
    if not d then return nil end
    return a * 0x1000000 + b * 0x10000 + c * 0x100 + d
end

local function read_u16(s, pos)
    local a, b = string.byte(s, pos, pos + 1)
    if not b then return nil end
    return a * 0x100 + b
end

---------------------------------------------------------------------------
-- key derivation
---------------------------------------------------------------------------

-- The frame's own timestamp is folded into the key, so a reply can only be
-- decrypted with the timestamp it was sent with. The hex digits are shuffled
-- by a fixed permutation first; the published order is zero-based, so these
-- are the same positions written for Lua's one-based strings.
local PERMUTATION = { 6, 7, 4, 8, 2, 3, 1, 5 }

local function scrambled_timestamp(ts)
    local hex = string.format("%08x", ts)
    local out = {}
    for i = 1, 8 do
        out[i] = hex:sub(PERMUTATION[i], PERMUTATION[i])
    end
    return table.concat(out)
end

local function frame_key(ts, local_key)
    return md5.sum(scrambled_timestamp(ts) .. local_key .. SALT)
end

---------------------------------------------------------------------------
-- AES-128-ECB
---------------------------------------------------------------------------

-- st.security is OpenSSL-backed but the set of cipher names it accepts is not
-- documented, and "aes128-ecb" may not be among them. encrypt_ecb therefore
-- falls back to building ECB out of CBC: with a zero IV and one block at a
-- time, CBC *is* ECB, since the only difference is that CBC xors each block
-- with the previous ciphertext. Which path worked is logged once, so this
-- stops being a guess.
local BLOCK = 16
local ZERO_IV = string.rep("\0", BLOCK)
local ecb_supported = nil

local function pkcs7_pad(data)
    local n = BLOCK - (#data % BLOCK)
    return data .. string.rep(string.char(n), n)
end

local function pkcs7_unpad(data)
    if #data == 0 then return data end
    local n = string.byte(data, #data)
    if not n or n < 1 or n > BLOCK or n > #data then return data end
    return data:sub(1, #data - n)
end

local function try_native(fn, data, key, cipher, padding)
    local ok, result = pcall(fn, data, key, { cipher = cipher, padding = padding })
    if ok and result then return result end
    return nil
end

-- One block at a time through CBC with a zero IV.
local function blockwise(fn, data, key)
    local out = {}
    for i = 1, #data, BLOCK do
        local block = data:sub(i, i + BLOCK - 1)
        local ok, result = pcall(fn, block, key, {
            cipher = "aes128-cbc", iv = ZERO_IV, padding = false,
        })
        if not ok or not result then return nil end
        out[#out + 1] = result
    end
    return table.concat(out)
end

local function encrypt_ecb(plain, key)
    local padded = pkcs7_pad(plain)
    if ecb_supported ~= false then
        local native = try_native(security.encrypt_bytes, padded, key, "aes128-ecb", false)
        if native then
            if ecb_supported == nil then
                ecb_supported = true
                log.info("st.security handles aes128-ecb directly")
            end
            return native
        end
        if ecb_supported == nil then
            ecb_supported = false
            log.info("st.security would not take aes128-ecb; using CBC one block at a time")
        end
    end
    return blockwise(security.encrypt_bytes, padded, key)
end

local function decrypt_ecb(cipher_text, key)
    if #cipher_text == 0 then return "" end
    local plain
    if ecb_supported ~= false then
        plain = try_native(security.decrypt_bytes, cipher_text, key, "aes128-ecb", false)
    end
    if not plain then
        plain = blockwise(security.decrypt_bytes, cipher_text, key)
    end
    if not plain then return nil end
    return pkcs7_unpad(plain)
end

---------------------------------------------------------------------------
-- frames
---------------------------------------------------------------------------

--- Build one frame.
--- An empty payload is not "a payload of length zero": the two-byte length
--- field is left out of the frame entirely. Getting this wrong shifts every
--- later field and the device ignores the frame.
local function build(seq, random, ts, protocol, payload, local_key)
    local body = VERSION .. u32(seq) .. u32(random) .. u32(ts) .. u16(protocol)
    if payload and #payload > 0 then
        local encrypted = encrypt_ecb(payload, frame_key(ts, local_key))
        if not encrypted then return nil, "could not encrypt the request" end
        body = body .. u16(#encrypted) .. encrypted
    end
    body = body .. u32(crc32(body))
    return u32(#body) .. body
end

--- Split a buffer into frames and decrypt each payload.
--- Returns a list of { protocol, seq, text } and whatever trailing bytes did
--- not yet form a whole frame.
local function parse(buffer, local_key)
    local out, i = {}, 1
    while i + 4 <= #buffer + 1 do
        local length = read_u32(buffer, i)
        if not length or i + 4 + length > #buffer + 1 then break end
        local body = buffer:sub(i + 4, i + 3 + length)
        i = i + 4 + length

        local seq = read_u32(body, 4)
        local ts = read_u32(body, 12)
        local protocol = read_u16(body, 16)
        local text = ""
        -- 17 bytes of header plus 4 of CRC is an empty frame; anything longer
        -- carries a length field and a payload.
        if #body > 21 then
            local payload_length = read_u16(body, 18)
            if payload_length and payload_length > 0 then
                local cipher_text = body:sub(20, 19 + payload_length)
                text = decrypt_ecb(cipher_text, frame_key(ts, local_key)) or ""
            end
        end
        out[#out + 1] = { protocol = protocol, seq = seq, text = text }
    end
    return out, buffer:sub(i)
end

---------------------------------------------------------------------------
-- request
---------------------------------------------------------------------------

local sequence = 1
local function next_sequence()
    sequence = sequence + 1
    if sequence > 0x7FFFFFFF then sequence = 1 end
    return sequence
end

local request_id = 10000
local function next_request_id()
    request_id = request_id + 1
    if request_id > 32767 then request_id = 10000 end
    return request_id
end

--- Pull the result out of a decrypted frame, if it answers `id`.
--- The reply arrives as JSON inside JSON: the outer object has a `dps` map,
--- and key "102" holds the real answer as a *string* that has to be decoded
--- a second time.
local function result_for(text, id)
    if not text or #text == 0 then return nil end
    local ok, outer = pcall(json.decode, text)
    if not ok or type(outer) ~= "table" or type(outer.dps) ~= "table" then return nil end
    for _, raw in pairs(outer.dps) do
        if type(raw) == "string" then
            local decoded_ok, inner = pcall(json.decode, raw)
            if decoded_ok and type(inner) == "table" and inner.id == id then
                return inner.result, inner.error
            end
        end
    end
    return nil
end

--- Send one method and wait for its answer.
--- Each call opens its own connection, says hello and closes again. A kept
--- connection would need a ping every ten seconds to stay alive, and a poll
--- every thirty is not worth that machinery.
---
--- Replies are matched on the `id` inside the payload, not on the frame's
--- sequence number: the device answers with a sequence number of its own and
--- pushes unrelated status frames in between.
function M.call(ip, local_key, method, params)
    if type(local_key) ~= "string" or #local_key == 0 then
        return nil, "the local key is empty"
    end

    local sock, err = socket.tcp()
    if not sock then return nil, "no socket: " .. tostring(err) end
    sock:settimeout(TIMEOUT)

    local ok
    ok, err = sock:connect(ip, PORT)
    if not ok then
        sock:close()
        return nil, string.format("could not reach %s:%d (%s)", ip, PORT, tostring(err))
    end

    local function fail(message)
        sock:close()
        return nil, message
    end

    -- Hello. The device answers protocol 1 with an empty payload; its only
    -- job is to settle which protocol version this connection speaks.
    local hello = build(next_sequence(), math.random(10000, 32767), os.time(),
                        PROTO_HELLO_REQUEST, "", local_key)
    if not hello then return fail("could not build the hello frame") end
    ok, err = sock:send(hello)
    if not ok then return fail("could not send hello: " .. tostring(err)) end

    local buffer = ""
    local greeted = false
    local deadline = os.time() + TIMEOUT
    while not greeted and os.time() < deadline do
        local chunk, receive_err, partial = sock:receive(1024)
        chunk = chunk or partial
        if not chunk or #chunk == 0 then
            return fail("no answer to hello: " .. tostring(receive_err))
        end
        buffer = buffer .. chunk
        local frames
        frames, buffer = parse(buffer, local_key)
        for _, frame in ipairs(frames) do
            if frame.protocol == PROTO_HELLO_RESPONSE then greeted = true end
        end
    end
    if not greeted then return fail("the device did not answer hello") end

    -- The command itself.
    local id = next_request_id()
    local ts = os.time()
    local inner = json.encode({ id = id, method = method, params = params or {} })
    local payload = json.encode({ dps = { ["101"] = inner }, t = ts })

    local frame
    frame, err = build(next_sequence(), math.random(10000, 32767), ts,
                       PROTO_GENERAL_REQUEST, payload, local_key)
    if not frame then return fail(err or "could not build the request") end
    ok, err = sock:send(frame)
    if not ok then return fail("could not send the command: " .. tostring(err)) end

    deadline = os.time() + TIMEOUT
    while os.time() < deadline do
        local chunk, receive_err, partial = sock:receive(4096)
        chunk = chunk or partial
        if not chunk or #chunk == 0 then
            return fail("no answer to " .. method .. ": " .. tostring(receive_err))
        end
        buffer = buffer .. chunk
        local frames
        frames, buffer = parse(buffer, local_key)
        for _, f in ipairs(frames) do
            -- Protocol 5 is the bare acknowledgement; the answer comes in a
            -- separate frame that the device sends with protocol 4.
            if f.protocol ~= PROTO_GENERAL_RESPONSE then
                local result, call_error = result_for(f.text, id)
                if call_error ~= nil then
                    sock:close()
                    return nil, "the device refused " .. method .. ": " .. tostring(call_error)
                end
                if result ~= nil then
                    sock:close()
                    return result
                end
            end
        end
    end
    return fail("timed out waiting for " .. method)
end

-- Seams for the offline test harness in tests/, which builds frames here and
-- compares them byte for byte against ones built by python-roborock. The
-- driver itself does not call these.
M._build, M._parse = build, parse
M._scrambled_timestamp, M._crc32 = scrambled_timestamp, crc32

--- get_status and get_consumable both answer with a single-element list.
function M.first(ip, local_key, method, params)
    local result, err = M.call(ip, local_key, method, params)
    if not result then return nil, err end
    if type(result) == "table" and result[1] ~= nil then return result[1] end
    return result
end

return M
