-- VoiceRender: takes phrases from a Remote Render hub, sings them with this
-- host's voicebanks through WAV export, and uploads the audio.
local M = {}

local LEAD = 0.5         -- seconds of the project before the phrase, for consonants sung ahead of the beat
local NAME = 'VoiceRender'
local POLL_WAIT, MAX_BACKOFF_MS = 5, 30000
local CURVES = {'pitchDelta', 'vibratoEnv', 'loudness', 'tension', 'breathiness', 'voicing', 'gender', 'toneShift'}

local function log(...)
  local args = table.pack(...)
  pcall(function() SV:print('[' .. NAME .. ']', table.unpack(args, 1, args.n)) end)
end

function M.run(embedded)
  local Extend, json = require('sv2_extend'), require('sv2_extend_json')
  local hub, token = os.getenv('OPEN_SV2_VOICERENDER_HUB'), os.getenv('OPEN_SV2_VOICERENDER_TOKEN')
  local workDir = (os.getenv('TEMP') or os.getenv('TMPDIR') or '/tmp'):gsub('\\', '/'):gsub('/+$', '')
  if not (hub and token) then
    SV:showMessageBox(NAME, 'VoiceRender is started by the Remote Render wake agent.')
    if not embedded then SV:finish() end
    return
  end
  hub = hub:gsub('/+$', '')
  local host = hub:match('^http://([^/]+)')
  if host then host = host:lower():gsub(':%d+$', '') end
  if not hub:match('^https://') and host ~= 'localhost' and host ~= '127.0.0.1' and host ~= '[::1]' then
    SV:showMessageBox(NAME, 'A remote hub requires HTTPS.')
    if not embedded then SV:finish() end
    return
  end
  local auth = {Authorization = 'Bearer ' .. token}

  local function request(method, path, body, callback)
    local headers = {Authorization = auth.Authorization}
    if body then headers['Content-Type'] = 'application/json' end
    Extend.http.request({url = hub .. path, method = method, headers = headers, body = body}, function(response, failure)
      if not response then callback(nil, failure or {code = 'HTTP_FAILED'}); return end
      local ok, decoded = pcall(json.decode, response.body ~= '' and response.body or 'null')
      if response.status >= 400 then
        local e = ok and type(decoded) == 'table' and decoded.error
        callback(nil, {code = e and e.code or ('HTTP_' .. response.status), message = e and e.message})
      else callback(ok and decoded or nil, nil) end
    end)
  end

  -- The host loads its voicebank catalog after startup, so an empty or failed read is retried.
  local function reportVoices(done, attempt)
    attempt = attempt or 1
    Extend.voicebanks.list(function(list, e)
      local voices = {}
      for _, v in ipairs(list and list.voicebanks or {}) do
        if type(v) == 'table' and v.voicebankId then voices[#voices + 1] = {id = v.voicebankId, name = v.name or v.voicebankId, language = v.language or 'any'} end
      end
      if #voices == 0 and attempt < 60 then
        if attempt == 1 then log('voicebank catalog not ready', e and e.code or 'empty') end
        SV:setTimeout(2000, function() reportVoices(done, attempt + 1) end)
        return
      end
      request('PUT', '/voicerender/voices', json.encode({voices = voices}), function(_, pe)
        if pe then log('voice report failed', pe.code) else log('reported voices', #voices) end
        done()
      end)
    end)
  end

  local previous
  local function clearProject()
    local project = SV:getProject()
    if (project:getFileName() or '') ~= '' or project:getNumTracks() ~= 1 then error('Use an empty unsaved project') end
    local track = project:getTrack(1)
    local main = track:getGroupReference(1)
    if main:isInstrumental() or main:getTarget():getNumNotes() ~= 0 then error('Use an empty vocal track') end
    if track:getNumGroups() > 1 then
      local ref = track:getGroupReference(2)
      if track:getNumGroups() ~= 2 or ref:isInstrumental() or ref:getTarget():getUUID() ~= previous then
        error('The rendering track contains unrelated clips')
      end
      track:removeGroupReference(2)
    end
    if previous then
      for i = project:getNumNoteGroupsInLibrary(), 1, -1 do
        if project:getNoteGroup(i):getUUID() == previous then project:removeNoteGroup(i); break end
      end
      previous = nil
    end
  end

  local function buildPhrase(segment)
    clearProject()
    local project = SV:getProject()
    local axis = project:getTimeAxis()
    local function blick(t) return axis:getBlickFromSeconds(t - segment.start + LEAD) end
    local group = SV:create('NoteGroup')
    group:setName(NAME)
    for _, n in ipairs(segment.notes) do
      local note = SV:create('Note')
      local onset = blick(n.start)
      note:setOnset(onset)
      note:setDuration(math.max(1, blick(n['end']) - onset))
      note:setPitch(n.pitch)
      note:setLyrics(n.lyrics or 'la')
      if n.phonemes and n.phonemes ~= '' then note:setPhonemes(n.phonemes) end
      group:addNote(note)
    end
    for _, name in ipairs(CURVES) do
      local points = segment.parameters and segment.parameters[name]
      if points and #points > 0 then
        local ok, automation = pcall(group.getParameter, group, name)
        if ok and automation then
          for _, p in ipairs(points) do
            local t = blick(p[1])
            if t >= 0 then automation:add(t, p[2]) end
          end
        end
      end
    end
    project:addNoteGroup(group)
    local reference = SV:create('NoteGroupReference')
    reference:setTarget(group)
    project:getTrack(1):addGroupReference(reference)
    previous = group:getUUID()
    return previous
  end

  local function selectVoice(groupUUID, voiceId, done)
    Extend.call('voicebanks.current', {groupUUID = groupUUID}, function(current, e)
      if not current then done(e or {code = 'VOICE_READ_FAILED'}); return end
      if current.voicebank and current.voicebank.identityKey == voiceId then done(nil); return end
      Extend.call('voicebanks.select', {voicebankId = voiceId, guard = current.guard, groupUUID = groupUUID}, function(_, se) done(se) end)
    end)
  end

  local function export(path, done)
    Extend.exports.snapshot(function(snapshot, e)
      if not snapshot then done(e); return end
      Extend.exports.start({guard = snapshot.guard, outputPath = path, channels = 1, sampleRate = 48000, bitDepth = 16}, function(job, se)
        if not job then done(se); return end
        local function poll()
          Extend.exports.status(job.jobId, function(status, pe)
            if not status then done(pe); return end
            if status.state == 'running' or status.state == 'cancelling' then SV:setTimeout(100, poll); return end
            if status.state == 'completed' then done(nil) else done(status.error or {code = 'EXPORT_' .. string.upper(status.state)}) end
          end)
        end
        poll()
      end)
    end)
  end

  local function render(job, done)
    local function fail(e)
      log('job failed', job.id, e and e.code)
      request('POST', '/voicerender/jobs/' .. job.id .. '/failed', json.encode({code = e and e.code or 'RENDER_FAILED', message = e and e.message or ''}), function() done() end)
    end
    local ok, groupUUID = pcall(buildPhrase, job.segment)
    if not ok then fail({code = 'PHRASE_BUILD_FAILED', message = tostring(groupUUID)}); return end
    selectVoice(groupUUID, job.segment.voice and job.segment.voice.id, function(ve)
      if ve then fail(ve); return end
      local path = workDir .. '/' .. job.id:gsub('[^%w_-]', '') .. '.wav'
      export(path, function(ee)
        if ee then fail(ee); return end
        local headers = {Authorization = auth.Authorization, ['X-Audio-Offset'] = tostring(-LEAD)}
        Extend.audio.upload({url = hub .. '/voicerender/jobs/' .. job.id .. '/audio', path = path, method = 'PUT', headers = headers, deleteAfter = true}, function(sent, ue)
          if not sent or sent.status >= 300 then fail(ue or {code = 'UPLOAD_HTTP_' .. tostring(sent and sent.status)}); return end
          log('rendered', job.segment.key)
          done()
        end)
      end)
    end)
  end

  local failures = 0
  local function loop()
    request('GET', '/voicerender/jobs?wait=' .. POLL_WAIT, nil, function(r, e)
      if e then
        failures = failures + 1
        log('job poll failed', e.code)
        SV:setTimeout(math.min(MAX_BACKOFF_MS, 1000 * 2 ^ failures), loop)
        return
      end
      failures = 0
      if r and r.job then render(r.job, function() SV:setTimeout(0, loop) end)
      else SV:setTimeout(0, loop) end
    end)
  end

  reportVoices(loop)
end

return M
