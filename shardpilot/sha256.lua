-- SHA-256 over the exact bytes of a Lua string. Keep the 32-bit arithmetic
-- exact in Lua 5.1's number type, including on hosts without BitOp.
local WORD = 4294967296
local floor = math.floor
local powers = {}
for shift = 0, 31 do powers[shift] = 2 ^ shift end
local constants = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
local initial = {
	0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
}
local bitops = bit or bit32
if not bitops then
	local ok, module = pcall(require, "bit")
	if ok then bitops = module end
end
local xor, band
if bitops then
	local bxor, bit_and = bitops.bxor, bitops.band
	xor = function(a, b) return bxor(a, b) % WORD end
	band = function(a, b) return bit_and(a, b) % WORD end
else
	local nibbles = {}
	for a = 0, 15 do
		for b = 0, 15 do
			local x, y, result = a, b, 0
			for place = 0, 3 do
				if x % 2 ~= y % 2 then result = result + 2 ^ place end
				x, y = floor(x / 2), floor(y / 2)
			end
			nibbles[16 * a + b] = result
		end
	end
	xor = function(a, b)
		local result, place = 0, 1
		for _ = 1, 8 do
			result = result + nibbles[16 * (a % 16) + b % 16] * place
			a, b, place = floor(a / 16), floor(b / 16), place * 16
		end
		return result
	end
	band = function(a, b) return (a + b - xor(a, b)) / 2 end
end

local function rotate_right(value, shift)
	local divisor = powers[shift]
	return (value % divisor) * (WORD / divisor) + floor(value / divisor)
end

local function word_bytes(word)
	return string.char(floor(word / 16777216), floor(word / 65536) % 256, floor(word / 256) % 256, word % 256)
end

local function hex_digest(data)
	local length = #data
	local full_blocks = length - length % 64
	local bit_length = word_bytes(floor(length / 536870912)) .. word_bytes(length * 8 % WORD)
	local tail = data:sub(full_blocks + 1) .. "\128" .. string.rep("\0", (55 - length) % 64) .. bit_length
	local state, words = {}, {}
	for i = 1, 8 do state[i] = initial[i] end
	for start = 1, full_blocks + #tail, 64 do
		local block, offset = data, start
		if start > full_blocks then block, offset = tail, start - full_blocks end
		for i = 1, 16 do
			local pos = offset + (i - 1) * 4
			local a, b, c, d = block:byte(pos, pos + 3)
			words[i] = ((a * 256 + b) * 256 + c) * 256 + d
		end
		for i = 17, 64 do
			local first, last = words[i - 15], words[i - 2]
			local s0 = xor(xor(rotate_right(first, 7), rotate_right(first, 18)), floor(first / 8))
			local s1 = xor(xor(rotate_right(last, 17), rotate_right(last, 19)), floor(last / 1024))
			words[i] = (words[i - 16] + s0 + words[i - 7] + s1) % WORD
		end
		local a, b, c, d, e, f, g, h = state[1], state[2], state[3], state[4], state[5], state[6], state[7], state[8]
		for i = 1, 64 do
			local s1 = xor(xor(rotate_right(e, 6), rotate_right(e, 11)), rotate_right(e, 25))
			local choose = xor(g, band(e, xor(f, g)))
			local first = (h + s1 + choose + constants[i] + words[i]) % WORD
			local s0 = xor(xor(rotate_right(a, 2), rotate_right(a, 13)), rotate_right(a, 22))
			local majority = xor(band(a, b), band(c, xor(a, b)))
			h, g, f, e, d, c, b, a = g, f, e, (d + first) % WORD, c, b, a, (first + s0 + majority) % WORD
		end
		state[1], state[2], state[3], state[4] = (state[1] + a) % WORD, (state[2] + b) % WORD, (state[3] + c) % WORD, (state[4] + d) % WORD
		state[5], state[6], state[7], state[8] = (state[5] + e) % WORD, (state[6] + f) % WORD, (state[7] + g) % WORD, (state[8] + h) % WORD
	end
	local hex = {}
	for i = 1, 8 do hex[i] = string.format("%08x", state[i]) end
	return table.concat(hex)
end

return hex_digest
