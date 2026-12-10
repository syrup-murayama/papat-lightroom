--[[
  CreateGallery.lua — Library menu: "papat でギャラリーを作る…"

  Checks the API key and the plug-in version, takes the selected photos (videos are left out),
  then makes the gallery the way lib/create.lua does (dialog, POST /galleries, result window,
  background send). 1.2.7: the flow itself moved to lib/create.lua, so that
  "papat の既存のギャラリーに追加…" can make a new gallery the same way when the photos do not fit.

  Yielding calls (dialogs, HTTP, export, catalog) are never inside pcall. Errors that
  escape are shown by LrDialogs.attachErrorDialogToFunctionContext.
]]

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrTasks = import 'LrTasks'

local function load(name) return dofile(_PLUGIN.path .. '/lib/' .. name .. '.lua') end
local create = load('create')
local ui = load('ui')
local update = load('update')

local function run(context)
  LrDialogs.attachErrorDialogToFunctionContext(context)

  ui.offerStandardLocationOnce()

  local apiKey = ui.requireApiKey()
  if not apiKey then return end

  if not update.checkAndTell(apiKey) then return end

  local catalog = LrApplication.activeCatalog()
  local targets = catalog:getTargetPhotos() or {}
  if #targets == 0 then
    LrDialogs.message('写真が選択されていません', 'ギャラリーに入れる写真を選んでから、もう一度実行してください。', 'info')
    return
  end

  -- videos are not part of a photo gallery (their "preview" would be a still frame)
  local selected, videos = {}, 0
  for _, photo in ipairs(targets) do
    if photo:getRawMetadata('isVideo') == true then
      videos = videos + 1
    else
      selected[#selected + 1] = photo
    end
  end
  if #selected == 0 then
    LrDialogs.message('動画は送れません', '選択されているのは動画だけです。写真を選んでから、もう一度実行してください。', 'info')
    return
  end

  create.run(context, { apiKey = apiKey, catalog = catalog, selected = selected, videos = videos })
end

LrTasks.startAsyncTask(function()
  LrFunctionContext.callWithContext('papatCreateGallery', run)
end)
