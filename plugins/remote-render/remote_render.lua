local M = {}

local SCAN_MS, EVENT_WAIT, BATCH_BYTES, MAX_BACKOFF_MS, WAIT_LIMIT_S = 1500, 5, 60 * 1024, 30000, 15

local function log(...)
  local args = table.pack(...)
  pcall(function() SV:print('[Remote Render]', table.unpack(args, 1, args.n)) end)
end

-- Entry scripts set package.path to the Lua Extend module directory before calling run().
function M.run(embedded)
  local Extend, json, core = require('sv2_extend'), require('sv2_extend_json'), require('remote_render_core')
  local config, configError = Extend.request('remote.config', {})
  if not embedded and config and config.running then
    SV:showMessageBox('Remote Render', '同步已在运行。')
    SV:finish()
    return
  end
  local stopped, requests = false, {}
  local function finish(message)
    if stopped then return end
    stopped = true
    for handle in pairs(requests) do handle.cancel() end
    if message then Extend.request('remote.status', {text = message}) end
    Extend.request('remote.status', {stopped = true})
    if message and not embedded then SV:showMessageBox('Remote Render', message) end
    if not embedded then SV:finish() end
  end
  if not config then return finish(configError and configError.code == 'EXTENSION_DISABLED' and '请先启用 Lua Extend。' or '无法连接到 Extend Loader。') end
  local projectPath = SV:getProject():getFileName() or ''
  local attachable = Extend.audio.attachable()
  local fileOutput = not attachable
  if fileOutput and not projectPath:lower():match('%.svp$') then
    return finish('请先保存 SVP 工程，再开始同步。')
  end
  if config.scriptSetup then
    local server = SV:showInputBox('Remote Render', '服务端地址', config.server)
    if not server or server == '' then return finish() end
    config.server = server:gsub('/+$', '')
    local host = config.server:match('^https?://([^/]+)')
    if not host or host:find('@') or config.server:find('[%s?#]') then return finish('服务端地址无效。') end
    config.token = ''
    local localHost = host:lower():gsub(':%d+$', '')
    if config.server:match('^https://') or localHost == 'localhost' or localHost == '127.0.0.1' or localHost == '[::1]' then
      config.token = SV:showInputBox('Remote Render', '访问令牌（可选，仅本次使用）', '') or ''
    end
  elseif not config.voice then
    return finish('请先连接渲染服务并选择声库。')
  end
  local base, token = config.server, config.token
  local exportSerial, pendingExport = config.exportSerial, fileOutput
  local exporting, statusText = false, '正在连接渲染服务…'
  local function active()
    if stopped then return false end
    local latest = config.scriptSetup and config or Extend.request('remote.config', {})
    if not latest or latest.stopSerial ~= config.stopSerial or latest.server ~= base or latest.token ~= token then
      finish()
      return false
    end
    if (SV:getProject():getFileName() or '') ~= projectPath then
      finish('工程路径已更改，请重新开始同步。')
      return false
    end
    return latest
  end
  local function guard(fn)
    return function(...)
      if stopped then return end
      local ok, why = pcall(fn, ...)
      if not ok then log('sync failed', tostring(why)); finish('同步失败，请查看脚本日志。') end
    end
  end
  local function heartbeat()
    if not active() then return end
    Extend.request('remote.status', {text = statusText})
    SV:setTimeout(1000, guard(heartbeat))
  end
  local info, voice, sessionId
  local lastSeq = 0
  local declared = {}     -- trackId -> signature of the last accepted declaration
  local tracks = {}       -- trackId -> {index, segments, byKey}
  local mixes = {}        -- trackId -> {managedName, clips = {key -> {path, at}}, dirty, busy, file, waitingSince}
  local inflight = {}
  local downloads, activeDownloads = {}, 0
  local failed = {}       -- trackId .. key -> true for phrases the server could not render
  local forceFull = false

  local function authHeaders(extra)
    local h = extra or {}
    if token ~= '' then h.Authorization = 'Bearer ' .. token end
    return next(h) and h or nil
  end

  local function request(method, path, body, callback)
    local options = {url = base .. path, method = method, headers = authHeaders(body and {['Content-Type'] = 'application/json'} or nil), body = body}
    if not active() then return end
    local handle, completed
    handle = Extend.http.request(options, guard(function(response, failure)
      completed = true
      if handle then requests[handle] = nil end
      if not active() then return end
      if failure and (failure.code == 'HTTP_ACCESS_DENIED' or failure.code == 'FEATURE_DISABLED') then
        return finish('网络请求权限已关闭。')
      end
      if not response then callback(nil, failure or {code = 'HTTP_FAILED'}); return end
      local ok, decoded = pcall(json.decode, response.body or 'null')
      if response.status >= 400 then
        local e = ok and type(decoded) == 'table' and decoded.error
        callback(nil, {code = e and e.code or ('HTTP_' .. response.status), message = e and e.message, status = response.status})
      elseif not ok then callback(nil, {code = 'INVALID_RESPONSE'})
      else callback(decoded, nil) end
    end))
    if not completed and handle then requests[handle] = true end
  end

  -- Each vocal track is mirrored by one instrumental track whose file is the mix of its rendered phrases.
  local sequence = 0
  local prefix = 'mix_'
  if attachable then
    local id = SV:create('NoteGroup'):getUUID()
    prefix = 'live_' .. id:gsub('-', ''):sub(1, 16) .. '_'
  end

  local function cacheDirectory()
    local file = SV:getProject():getFileName() or ''
    if file ~= '' then return (file:gsub('%.[^./\\]*$', '')) .. '.remote-render' end
    return (os.getenv('OPEN_SV2_LOADER_DATA_DIR') or os.getenv('OPEN_SV2_HOST_DATA_DIR')):gsub('\\', '/') .. '/plugin-data/remote-render'
  end

  local function mixFor(trackId)
    mixes[trackId] = mixes[trackId] or {clips = {}}
    return mixes[trackId]
  end

  local function managedIndex(mix)
    if not mix.groupID then return nil end
    local project = SV:getProject()
    for i = 1, project:getNumTracks() do
      local track = project:getTrack(i)
      local main = track:getGroupReference(1)
      if main and main:isInstrumental() and track:getScriptData('remoteRenderGroup') == mix.groupID then return i end
    end
    return nil
  end

  -- Stale clips stay in the mix until every current phrase has audio, so a re-render does not leave a gap.
  local function keepClips(trackId, byKey)
    local mix = mixes[trackId]
    if not mix then return end
    for key in pairs(mix.clips) do
      if not (byKey and byKey[key]) then mix.dirty = true end
    end
  end

  local function pumpDownloads()
    if stopped then return end
    while activeDownloads < 3 and #downloads > 0 do
      local start = table.remove(downloads, 1)
      activeDownloads = activeDownloads + 1
      start()
    end
  end

  local function onReady(trackId, descriptor)
    if stopped then return end
    local track, key, a = tracks[trackId], descriptor.key, descriptor.audio
    if not (track and key and a and a.url and track.byKey[key]) then return end
    local mix = mixFor(trackId)
    if mix.clips[key] or inflight[trackId .. key] then return end
    inflight[trackId .. key] = true
    local origin = base
    local url = a.url:match('^https?://') and a.url or (base .. a.url)
    local at = track.byKey[key].start + (a.offset or 0)
    local function complete()
      activeDownloads = activeDownloads - 1
      inflight[trackId .. key] = nil
      SV:setTimeout(0, pumpDownloads)
    end
    local function download()
      if not active() or origin ~= base or not tracks[trackId] or not tracks[trackId].byKey[key] then complete(); return end
      local headers = url:sub(1, #base + 1) == base .. '/' and authHeaders() or nil
      Extend.audio.fetch({url = url, headers = headers, directory = cacheDirectory(), name = key}, guard(function(fetched, e)
        complete()
        if not active() then return end
        if not fetched then
          if e and (e.code == 'FEATURE_DISABLED' or e.code == 'HTTP_ACCESS_DENIED') then return finish('音频下载权限已关闭。') end
          if e and e.code == 'AUDIO_BUSY' then SV:setTimeout(500, function() onReady(trackId, descriptor) end)
          else log('fetch failed', key, e and e.code); declared[trackId] = nil end
          return
        end
        local current = tracks[trackId]
        if origin == base and current and current.byKey[key] then
          failed[trackId .. key] = nil
          mix.clips[key] = {path = fetched.path, at = at}
          mix.dirty = true
        end
      end))
    end
    downloads[#downloads + 1] = download
    pumpDownloads()
  end

  local function handleReady(trackId, list)
    for _, d in ipairs(list or {}) do onReady(d.trackId or trackId, d) end
  end

  local function publishMix(trackId, mix)
    local index = attachable and managedIndex(mix) or nil
    local current = tracks[trackId] and tracks[trackId].byKey or {}
    local clips = {}
    for key in pairs(mix.clips) do
      if current[key] then clips[#clips + 1] = mix.clips[key] else mix.clips[key] = nil end
    end
    if #clips == 0 then
      if index then SV:getProject():removeTrack(index) end
      mix.file = nil
      return
    end
    mix.busy = true
    sequence = sequence + 1
    local stem = prefix .. trackId
    local output = cacheDirectory() .. '/' .. stem .. '-' .. os.time() .. '-' .. sequence .. '.wav'
    local signature = core.signature(tracks[trackId].segments)
    Extend.audio.compose({output = output, sampleRate = info.sampleRate, clips = clips, prune = attachable and stem or nil, keep = mix.file}, guard(function(composed, e)
      mix.busy = false
      if not active() then return end
      if not tracks[trackId] or core.signature(tracks[trackId].segments) ~= signature then mix.dirty = true; return end
      if not composed then
        if e and (e.code == 'AUDIO_BUSY' or e.code == 'OUTPUT_EXISTS') then mix.dirty = true; return end
        return finish('无法合成音频  ' .. tostring(e and e.code))
      end
      if fileOutput then
        mix.file, mix.signature = output, signature
        return
      end
      index = managedIndex(mix)
      local attached, ae = Extend.audio.attach({path = output, trackIndex = index or 0})
      if not attached then log('attach failed', trackId, ae and ae.code); mix.dirty = true; return end
      if attached.created then
        local target = SV:getProject():getTrack(attached.trackIndex)
        target:setScriptData('remoteRenderGroup', mix.groupID)
        target:setName(mix.managedName)
      end
      mix.file = output
    end))
  end

  local function exportProject()
    if not pendingExport or exporting or not next(tracks) then return end
    local items, tempo = {}, {}
    for _, mark in ipairs(SV:getProject():getTimeAxis():getAllTempoMarks()) do
      tempo[#tempo + 1] = {mark.position, mark.bpm}
    end
    for id, track in pairs(tracks) do
      local mix = mixes[id]
      if not mix or not mix.file or mix.busy or mix.dirty or mix.signature ~= core.signature(track.segments) then return end
      for key in pairs(track.byKey) do if not mix.clips[key] then return end end
      items[#items + 1] = {groupID = track.groupID, path = mix.file, notes = track.notes}
    end
    pendingExport, exporting = false, true
    Extend.audio.project({project = projectPath, tracks = items, tempo = tempo}, guard(function(result, failure)
      exporting = false
      if not active() then return end
      local text = result and ('工程副本  ' .. result.path) or ('另存失败  ' .. tostring(failure and failure.code))
      if failure and failure.code == 'SAVE_CURRENT_PROJECT' then text = '音符或速度与已保存的工程不同，请保存后重试。' end
      Extend.request('remote.status', {mix = true, text = text})
      if config.exportSerial == nil then SV:showMessageBoxAsync('Remote Render', text) end
    end))
  end

  local function mixLoop()
    if not active() then return end
    for trackId, mix in pairs(mixes) do
      local waiting = false
      local current = tracks[trackId]
      for key in pairs(current and current.byKey or {}) do
        if not mix.clips[key] and not failed[trackId .. key] then waiting = true; break end
      end
      if waiting then mix.waitingSince = mix.waitingSince or os.time() else mix.waitingSince = nil end
      if mix.dirty and not mix.busy and (not waiting or attachable and os.time() - mix.waitingSince >= WAIT_LIMIT_S) then
        mix.dirty = false
        local ok, why = pcall(publishMix, trackId, mix)
        if not ok then log('publish failed', trackId, tostring(why)); mix.busy = false end
      end
    end
    exportProject()
    SV:setTimeout(700, guard(mixLoop))
  end

  -- Project scan.
  local function curveReader(group, offset, axis)
    return function(name, lo, hi)
      local ok, automation = pcall(group.getParameter, group, name)
      if not ok or not automation then return nil end
      local points = automation:getPoints(axis:getBlickFromSeconds(lo) - offset, axis:getBlickFromSeconds(hi) - offset)
      local out = {}
      for i, p in ipairs(points) do out[i] = {axis:getSecondsFromBlick(p[1] + offset), p[2]} end
      return out
    end
  end

  local function scan()
    local project = SV:getProject()
    local axis = project:getTimeAxis()
    local result = {}
    for ti = 1, project:getNumTracks() do
      local track = project:getTrack(ti)
      local notes, rows = {}, {}
      for gi = 1, track:getNumGroups() do
        local ref = track:getGroupReference(gi)
        if not ref:isInstrumental() then
          local group, offset, shift = ref:getTarget(), ref:getTimeOffset(), ref:getPitchOffset()
          local reader = curveReader(group, offset, axis)
          for ni = 1, group:getNumNotes() do
            local n = group:getNote(ni)
            local onset = offset + n:getOnset()
            local pitch, lyrics, phonemes = n:getPitch() + shift, n:getLyrics() or '', n:getPhonemes() or ''
            if fileOutput then
              rows[#rows + 1] = string.format('%d:%d:%d:%d:%s%s', onset, n:getDuration(), pitch, #lyrics, lyrics, phonemes)
            end
            notes[#notes + 1] = {start = axis:getSecondsFromBlick(onset), ['end'] = axis:getSecondsFromBlick(onset + n:getDuration()),
              pitch = pitch, lyrics = lyrics, phonemes = phonemes, reader = reader}
          end
        end
      end
      if #notes > 0 then
        table.sort(notes, function(a, b) if a.start ~= b.start then return a.start < b.start end return a.pitch < b.pitch end)
        local segments = {}
        for _, list in ipairs(core.segmentNotes(notes, info)) do
          segments[#segments + 1] = core.buildSegment(voice, list, function(name, lo, hi)
            local merged = {}
            local seen = {}
            for _, n in ipairs(list) do
              if not seen[n.reader] then
                seen[n.reader] = true
                for _, p in ipairs(n.reader(name, lo, hi) or {}) do merged[#merged + 1] = p end
              end
            end
            table.sort(merged, function(a, b) return a[1] < b[1] end)
            return merged
          end)
        end
        local groupID = track:getGroupReference(1):getTarget():getUUID()
        local id = 't' .. groupID:gsub('-', '')
        local byKey = {}
        for _, s in ipairs(segments) do byKey[s.key] = s end
        result[id] = {groupID = groupID, name = track:getName(), segments = segments, byKey = byKey}
        if fileOutput then
          table.sort(rows)
          result[id].notes = core.fnv1a(table.concat(rows, '\0') .. '\0')
        end
      end
    end
    return result
  end

  -- Declaration + upload.
  local function upload(trackId, keys, done)
    local track = tracks[trackId]
    local prefix, suffix = '{"segments":[', '],"trackId":' .. core.canonical(trackId) .. '}'
    local batches, cur, size = {}, {}, #prefix + #suffix
    for _, key in ipairs(keys) do
      local s = track and track.byKey[key]
      if s then
        local text = core.canonical(s)
        if #cur > 0 and size + #text + 1 > BATCH_BYTES then batches[#batches + 1] = cur; cur, size = {}, #prefix + #suffix end
        cur[#cur + 1] = text
        size = size + #text + 1
      end
    end
    if #cur > 0 then batches[#batches + 1] = cur end
    local function step(i)
      if i > #batches then done(nil); return end
      request('POST', '/v1/sessions/' .. sessionId .. '/segments', prefix .. table.concat(batches[i], ',') .. suffix, function(r, e)
        if e then done(e); return end
        for _, rej in ipairs(r.rejected or {}) do
          log('rejected', rej.key, rej.code)
          failed[trackId .. rej.key] = true
        end
        step(i + 1)
      end)
    end
    step(1)
  end

  local function declare(trackId, done)
    local track = tracks[trackId]
    local segments = track and track.segments or {}
    local body = #segments == 0 and '{"segments":[]}' or core.canonical({segments = core.declaration(segments)})
    request('PUT', '/v1/sessions/' .. sessionId .. '/tracks/' .. trackId, body, function(r, e)
      if e then done(e); return end
      if track then
        mixFor(trackId).groupID = track.groupID
        mixFor(trackId).managedName = track.name .. ' (Remote)'
        keepClips(trackId, track.byKey)
      else
        declared[trackId] = nil
        keepClips(trackId, nil)
      end
      handleReady(trackId, r.ready)
      upload(trackId, r.missing or {}, function(failure)
        if not failure and track then declared[trackId] = core.signature(segments) end
        done(failure)
      end)
    end)
  end

  local function createSession(callback)
    local name = (SV:getProject():getFileName() or ''):match('([^/\\]*)$')
    request('POST', '/v1/sessions', core.canonical({project = name ~= '' and name or 'untitled'}), function(r, e)
      if e then callback(e); return end
      sessionId, lastSeq, declared, forceFull = r.sessionId, 0, {}, false
      callback(nil)
    end)
  end

  local function retryDelay(failures) return math.min(MAX_BACKOFF_MS, SCAN_MS * 2 ^ failures) end

  -- Handles SESSION_NOT_FOUND once for both loops.
  local function lost(e)
    if e.code == 'SESSION_NOT_FOUND' then
      sessionId, forceFull = nil, true
      return true
    end
    return false
  end

  local scanFailures = 0
  local function tick()
    local function schedule(failed)
      scanFailures = failed and scanFailures + 1 or 0
      SV:setTimeout(failed and retryDelay(scanFailures) or SCAN_MS, guard(tick))
    end
    local latest = active()
    if not latest then return end
    if not latest.voice then return finish('服务端连接已断开。') end
    voice = {id = latest.voice.id, language = latest.voice.language}
    if not sessionId then
      createSession(function(e) if e then log('session failed', e.code); schedule(true) else tick() end end)
      return
    end
    local ok, current = pcall(scan)
    if not ok then log('scan failed', tostring(current)); schedule(true); return end
    if fileOutput and latest.exportSerial ~= exportSerial then
      exportSerial, pendingExport = latest.exportSerial, true
    end
    tracks = current
    local segmentsById = {}
    for id, t in pairs(current) do segmentsById[id] = t.segments end
    local trackCount, segmentCount, placedCount = 0, 0, 0
    for _, t in pairs(current) do trackCount = trackCount + 1; segmentCount = segmentCount + #t.segments end
    local failures = 0
    for id, track in pairs(current) do
      for key in pairs(track.byKey) do
        if mixes[id] and mixes[id].clips[key] then placedCount = placedCount + 1 end
        if failed[id .. key] then failures = failures + 1 end
      end
    end
    statusText = string.format('%s，%d 条轨，%d/%d 个乐句已下载，%d 个失败', voice.id, trackCount, placedCount, segmentCount, failures)
    local changed = core.changedTracks(forceFull and {} or declared, segmentsById)
    if fileOutput and config.exportSerial == nil and #changed > 0 then pendingExport = true end
    local function step(i)
      if i > #changed then schedule(false); return end
      declare(changed[i], function(e)
        if e then
          log('sync failed', changed[i], e.code)
          if lost(e) then tick() else schedule(true) end
          return
        end
        step(i + 1)
      end)
    end
    step(1)
  end

  local eventFailures = 0
  local function poll()
    if stopped then return end
    if not sessionId then SV:setTimeout(SCAN_MS, poll); return end
    local id = sessionId
    request('GET', '/v1/sessions/' .. id .. '/events?after=' .. lastSeq .. '&wait=' .. EVENT_WAIT, nil, function(r, e)
      if id ~= sessionId then SV:setTimeout(0, poll); return end
      if e then
        eventFailures = eventFailures + 1
        if e.code ~= 'SESSION_NOT_FOUND' then log('events failed', e.code) end
        if lost(e) then SV:setTimeout(0, poll) else SV:setTimeout(retryDelay(eventFailures), poll) end
        return
      end
      eventFailures = 0
      if id == sessionId then
        for _, ev in ipairs(r.events or {}) do
          if ev.type == 'ready' then onReady(ev.trackId, ev)
          elseif ev.type == 'failed' then
            log('render failed', ev.key, ev.error and ev.error.code)
            if ev.trackId and ev.key then failed[ev.trackId .. ev.key] = true; if mixes[ev.trackId] then mixes[ev.trackId].dirty = true end end
          end
          if ev.seq and ev.seq > lastSeq then lastSeq = ev.seq end
        end
        if r.seq and r.seq > lastSeq then lastSeq = r.seq end
      end
      SV:setTimeout(0, poll)
    end)
  end

  heartbeat()
  request('GET', '/v1/info', nil, function(r, e)
    if e then return finish('无法连接渲染服务  ' .. tostring(e.code)) end
    if type(r.voices) ~= 'table' or type(r.sampleRate) ~= 'number' then return finish('服务端配置无效。') end
    if config.scriptSetup then
      local ids = {}
      for _, item in ipairs(r.voices) do ids[#ids + 1] = item.id end
      if #ids == 0 then return finish('没有可用声库。') end
      local selected = SV:showInputBox('Remote Render', '选择声库 ID\n' .. table.concat(ids, '\n'), ids[1])
      for _, item in ipairs(r.voices) do if item.id == selected then config.voice = item end end
      if not config.voice then return finish('没有选择有效声库。') end
    end
    info = r
    voice = {id = config.voice.id, language = config.voice.language}
    tick()
    poll()
    mixLoop()
  end)
end

return M
