function getClientInfo()
  return {name='SV2 Extend Runtime',author='SV2 Extend',category='SV2 Extend',versionNumber=1,minEditorVersion=0x020300}
end

function main()
  local root = os.getenv('OPEN_SV2_HOST_DATA_DIR')
  assert(type(root)=='string' and root~='', 'Managed host data directory is unavailable')
  local modules = root:gsub('\\','/') .. '/Local/SV2Extend/EditorLua/'
  package.path = modules .. '?.lua;' .. package.path
  require('editor_provider')
  if os.getenv('OPEN_SV2_AUTO_SCRIPT') == 'VoiceRender' then
    require('voicerender').run(true)
    return
  end
  local extend = require('sv2_extend')
  local function pollRemote()
    SV:setTimeout(500, pollRemote)
    local result = extend.request('remote.take_start', {})
    if result and result.start then
      local ok, why = pcall(function() require('remote_render').run(true) end)
      if not ok then
        extend.request('remote.status', {text='启动失败：' .. tostring(why)})
        extend.request('remote.status', {stopped=true})
      end
    end
  end
  pollRemote()
end
