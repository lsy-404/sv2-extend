-- Remote Render client core: canonical JSON, content keys, phrase segmentation. Pure Lua 5.4.
local M = {}

local escapes = {['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t'}
local function quote(s)
  return '"' .. s:gsub('[%c"\\]', function(c) return escapes[c] or (c == '\127' and c) or string.format('\\u%04x', c:byte()) end) .. '"'
end

local function number(x)
  if math.type(x) == 'integer' then return string.format('%d', x) end
  assert(x == x and x ~= math.huge and x ~= -math.huge, 'non-finite number')
  local s = string.format('%.6f', x):gsub('0+$', ''):gsub('%.$', '')
  return s == '-0' and '0' or s
end

-- Empty tables encode as objects; arrays are non-empty sequences.
local function encode(v)
  local t = type(v)
  if t == 'string' then return quote(v)
  elseif t == 'number' then return number(v)
  elseif t == 'boolean' then return tostring(v)
  elseif t == 'table' then
    local out = {}
    if #v > 0 then
      for i = 1, #v do out[i] = encode(v[i]) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys)
    for i, k in ipairs(keys) do out[i] = quote(k) .. ':' .. encode(v[k]) end
    return '{' .. table.concat(out, ',') .. '}'
  end
  error('unsupported type ' .. t)
end
M.canonical = encode

function M.round6(x) return math.tointeger(x) or tonumber(string.format('%.6f', x)) end

function M.fnv1a(s)
  local h = 0xcbf29ce484222325
  for i = 1, #s do h = (h ~ s:byte(i)) * 0x100000001b3 end
  return string.format('%016x', h)
end

function M.keyOf(segment)
  local body = {}
  for k, v in pairs(segment) do if k ~= 'key' then body[k] = v end end
  return 'v1-' .. M.fnv1a(encode(body))
end

-- notes: sorted by start, each {start,end,pitch,lyrics,phonemes} in absolute seconds.
-- Returns arrays of notes, split at gaps >= gap, then recursively at the largest gap while over the limits.
function M.segmentNotes(notes, opts)
  local gap, maxSec, maxNotes = opts.phraseGapSeconds or 0.3, opts.maxSegmentSeconds or 12, opts.maxSegmentNotes or 128
  local phrases, cur, curEnd = {}, nil, nil
  for _, n in ipairs(notes) do
    if cur and n.start - curEnd >= gap then phrases[#phrases + 1] = cur; cur = nil end
    if not cur then cur, curEnd = {}, n['end'] end
    cur[#cur + 1] = n
    if n['end'] > curEnd then curEnd = n['end'] end
  end
  if cur then phrases[#phrases + 1] = cur end

  local result = {}
  local function split(list)
    local last = 0
    for _, n in ipairs(list) do if n['end'] > last then last = n['end'] end end
    if #list < 2 or (last - list[1].start <= maxSec and #list <= maxNotes) then result[#result + 1] = list; return end
    local best, at, runEnd = -math.huge, 2, list[1]['end']
    for i = 2, #list do
      local g = list[i].start - runEnd
      if g > best then best, at = g, i end
      if list[i]['end'] > runEnd then runEnd = list[i]['end'] end
    end
    split(table.move(list, 1, at - 1, 1, {}))
    split(table.move(list, at, #list, 1, {}))
  end
  for _, p in ipairs(phrases) do split(p) end
  return result
end

local CURVES = {'pitchDelta', 'vibratoEnv', 'loudness', 'tension', 'breathiness', 'voicing', 'gender', 'toneShift'}
M.curveNames = CURVES

-- curveAt(name, lo, hi) returns absolute-second points {{t,v},...} or nil.
function M.buildSegment(voice, notes, curveAt)
  local first, last = notes[1].start, 0
  local list = {}
  for i, n in ipairs(notes) do
    if n['end'] > last then last = n['end'] end
    list[i] = {start = M.round6(n.start), ['end'] = M.round6(n['end']), pitch = n.pitch, lyrics = n.lyrics or '', phonemes = n.phonemes or ''}
  end
  local lo, hi = first - 0.5, last + 0.5
  local params = {}
  for _, name in ipairs(CURVES) do
    local pts = {}
    for _, p in ipairs(curveAt and curveAt(name, lo, hi) or {}) do
      if p[1] >= lo and p[1] <= hi then pts[#pts + 1] = {M.round6(p[1]), M.round6(p[2])} end
    end
    if #pts > 0 then params[name] = pts end
  end
  local seg = {voice = voice, start = M.round6(first), ['end'] = M.round6(last), notes = list, parameters = params}
  seg.key = M.keyOf(seg)
  return seg
end

function M.declaration(segments)
  local d = {}
  for i, s in ipairs(segments) do d[i] = {key = s.key, start = s.start, ['end'] = s['end']} end
  return d
end

function M.signature(segments)
  local parts = {}
  for i, s in ipairs(segments) do parts[i] = s.key .. '@' .. number(s.start) .. '-' .. number(s['end']) end
  return table.concat(parts, ',')
end

-- previous: trackId -> signature; current: trackId -> segment list. Returns sorted trackIds whose declaration differs (removed tracks included).
function M.changedTracks(previous, current)
  local changed = {}
  for id, segments in pairs(current) do
    if previous[id] ~= M.signature(segments) then changed[#changed + 1] = id end
  end
  for id in pairs(previous) do if not current[id] then changed[#changed + 1] = id end end
  table.sort(changed)
  return changed
end

return M
