--[[
  lib/catalog.lua — everything that reads or writes the Lightroom catalog

  Rules this file keeps:
    * adopted photos go into a collection; the pick flag, caption (appended) and
      keywords (added) follow the Plug-in Manager switches;
    * the star rating and the color label are never written, not even as an option;
    * nothing is cleared or replaced: the caption keeps the photographer's text and
      gets "— papat: <memo>" on a new line (not repeated on re-import), keywords go
      under a "papat" parent keyword that is not exported;
    * papat's own plug-in fields (papatSourceId, papatSid, papatFilename) are written
      when a gallery is created, so a result can be matched back to the photo;
    * re-running an import does not duplicate collections, keywords or caption text;
    * a virtual copy inherits the master's plug-in fields when Lightroom makes it: an id it
      shares with its master is the master's, not its own (1.2.7). Such a copy gets its own id
      when it is sent, and is not taken for the master when results are read back.

  Call from an async task. Catalog writes happen inside withWriteAccessDo /
  withPrivateWriteAccessDo. Lightroom's Lua cannot yield through a plain pcall, and many SDK
  calls yield: everything that is protected here goes through LrTasks.pcall, and what must be
  read (the existing captions) is read in one batch call BEFORE the write gate, so inside it
  only setRawMetadata / the keyword calls run.
]]

local LrTasks = import 'LrTasks'

local config = dofile(_PLUGIN.path .. '/lib/config.lua')
local text = dofile(_PLUGIN.path .. '/lib/text.lua')
local log = dofile(_PLUGIN.path .. '/lib/log.lua')

local M = {}

local FIELD_IDS = { 'papatSourceId', 'papatSid', 'papatFilename' }

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------

local function candidatesFor(catalog, photos, withProperties)
  if not photos or #photos == 0 then return {} end
  local raw = catalog:batchGetRawMetadata(photos, { 'path' }) or {}
  local props = withProperties and catalog:batchGetPropertyForPlugin(photos, _PLUGIN, FIELD_IDS) or {}

  local out = {}
  for _, photo in ipairs(photos) do
    local r = raw[photo] or {}
    local p = props[photo] or {}
    out[#out + 1] = {
      handle = photo,
      sourceId = type(p.papatSourceId) == 'string' and p.papatSourceId or '',
      sid = type(p.papatSid) == 'string' and p.papatSid or '',
      papatFilename = type(p.papatFilename) == 'string' and p.papatFilename or '',
      fileName = text.leafOf(r.path or ''),
    }
  end
  return out
end

--- 1.2.7: which of `photos` are virtual copies that only carry their master's record. Lightroom
--- copies all three plug-in fields into a virtual copy when it is made, so a copy that was never
--- sent has the master's source id, gallery and file name. A copy that WAS sent (up to 1.2.6 it
--- kept the master's id, but its own gallery and file name were recorded after the send) is its
--- own photo and stays as it is. Copied = the same id AND (the same gallery and file name as the
--- master, or no gallery of its own).
--- @param recs table  [photo] = { sourceId, sid, filename } (photos without an id are absent)
--- @param raw table   batchGetRawMetadata(photos, VC_KEYS)
--- @return table  [photo] = true
local VC_KEYS = { 'isVirtualCopy', 'masterPhoto' }
local function copiedFromMaster(catalog, photos, recs, raw)
  local masterOf, masters, seen = {}, {}, {}
  for _, photo in ipairs(photos) do
    local r = raw[photo]
    if recs[photo] and type(r) == 'table' and r.isVirtualCopy == true and r.masterPhoto then
      masterOf[photo] = r.masterPhoto
      if not seen[r.masterPhoto] then
        seen[r.masterPhoto] = true
        masters[#masters + 1] = r.masterPhoto
      end
    end
  end
  if #masters == 0 then return {} end
  local props = catalog:batchGetPropertyForPlugin(masters, _PLUGIN, FIELD_IDS) or {}
  local out = {}
  for photo, master in pairs(masterOf) do
    local m, rec = props[master], recs[photo]
    if m and m.papatSourceId == rec.sourceId
      and (rec.sid == '' or (rec.sid == (m.papatSid or '') and rec.filename == (m.papatFilename or ''))) then
      out[photo] = true
    end
  end
  return out
end

local function str(v) return type(v) == 'string' and v or '' end

--- Photos this plug-in has uploaded before (carry papat metadata). A virtual copy that only
--- carries its master's fields (never sent itself) is left out: the result belongs to the master.
function M.linkedCandidates(catalog)
  local photos = catalog:findPhotosWithProperty(config.PLUGIN_ID, 'papatSourceId')
  local list = candidatesFor(catalog, photos, true)
  if #list == 0 then return list end
  local recs, handles = {}, {}
  for _, c in ipairs(list) do
    if c.sourceId ~= '' then recs[c.handle] = { sourceId = c.sourceId, sid = c.sid, filename = c.papatFilename } end
    handles[#handles + 1] = c.handle
  end
  local raw = catalog:batchGetRawMetadata(handles, VC_KEYS) or {}
  local copied = copiedFromMaster(catalog, handles, recs, raw)
  if next(copied) == nil then return list end
  local out = {}
  for _, c in ipairs(list) do
    if not copied[c.handle] then out[#out + 1] = c end
  end
  log.info('linked: %d virtual cop(ies) carry only their master\'s record', #list - #out)
  return out
end

--- Every photo in the catalog, by file name only (fallback matching).
function M.allCandidates(catalog)
  return candidatesFor(catalog, catalog:getAllPhotos(), false)
end

--- Existing source ids for photos, so a photo keeps one id across galleries.
--- 1.2.7: one id, one photo. A virtual copy that only carries its master's record (copied by
--- Lightroom when the copy was made; see copiedFromMaster) has no id of its own: the caller gives
--- it a new one, recorded after the send. A copy sent before (by 1.2.6 or earlier) keeps its id. Should two selected photos still carry the same id, it stays with one of them (a
--- photo that is not a virtual copy first, else the first in the selection) and the others get
--- new ones — the server refuses a gallery that lists one id twice. The master's id never changes.
--- @return table  [photo] = source id (photos without one are absent)
function M.sourceIds(catalog, photos)
  local props = catalog:batchGetPropertyForPlugin(photos, _PLUGIN, FIELD_IDS) or {}
  local ids, recs, withId = {}, {}, {}
  for _, photo in ipairs(photos) do
    local p = props[photo]
    if p and type(p.papatSourceId) == 'string' and p.papatSourceId ~= '' then
      ids[photo] = p.papatSourceId
      recs[photo] = { sourceId = p.papatSourceId, sid = str(p.papatSid), filename = str(p.papatFilename) }
      withId[#withId + 1] = photo
    end
  end
  if #withId == 0 then return {} end

  local raw = catalog:batchGetRawMetadata(withId, VC_KEYS) or {}
  local copied = copiedFromMaster(catalog, withId, recs, raw)
  local owner = {}
  for pass = 1, 2 do
    for _, photo in ipairs(withId) do
      local r = raw[photo]
      local virtual = type(r) == 'table' and r.isVirtualCopy == true
      if not copied[photo] and not owner[ids[photo]] and (pass == 2 or not virtual) then
        owner[ids[photo]] = photo
      end
    end
  end
  local out, dropped = {}, 0
  for _, photo in ipairs(withId) do
    if owner[ids[photo]] == photo then out[photo] = ids[photo] else dropped = dropped + 1 end
  end
  if dropped > 0 then log.info('source ids: %d photo(s) get a new id (virtual copy / shared id)', dropped) end
  return out
end

-- ---------------------------------------------------------------------------
-- Writing: after upload
-- ---------------------------------------------------------------------------

--- records: array of { photo, sourceId, sid, filename }
--- @return string status  'executed' | 'queued' | 'aborted'
function M.recordUploads(catalog, records)
  return catalog:withPrivateWriteAccessDo(function()
    for _, r in ipairs(records) do
      r.photo:setPropertyForPlugin(_PLUGIN, 'papatSourceId', r.sourceId)
      r.photo:setPropertyForPlugin(_PLUGIN, 'papatSid', r.sid)
      r.photo:setPropertyForPlugin(_PLUGIN, 'papatFilename', r.filename)
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Writing: put the adopted photos into collections (nothing else)
-- ---------------------------------------------------------------------------

local function trySet(photo, key, value)
  local ok, err = LrTasks.pcall(photo.setRawMetadata, photo, key, value)
  if not ok then log.warn('setRawMetadata(%s) failed: %s', key, tostring(err)) end
  return ok
end

--- The captions the photos have now, read in one batch call (outside the write gate).
--- The caption is a *formatted* key in the SDK; getRawMetadata('caption') raises 'Unknown key'
--- (1.0.0 – 1.2.2), and photo:getFormattedMetadata yields, so it cannot be called one photo at a
--- time inside a plain pcall or the write gate (1.2.3 skipped every memo for that reason).
--- @return table|nil captions  [photo] = { caption = string|nil }; nil when the batch read itself failed
local function readCaptions(catalog, photos)
  if #photos == 0 then return {} end
  local ok, result = LrTasks.pcall(function()
    return catalog:batchGetFormattedMetadata(photos, { 'caption' })
  end)
  if not ok or type(result) ~= 'table' then
    log.warn('captions could not be read, memos are skipped: %s', tostring(result))
    return nil
  end
  return result
end

--- Append the memo to the photo's caption, one photo on its own: an error writing the caption
--- skips this photo only (the pick flag, collection and tags of the others go on).
--- @param existing string|nil the caption read before the gate; false when it could not be read
--- @return string 'written' | 'unchanged' (already there) | 'failed'
local function tryAppendMemo(photo, existing, memo)
  if existing == false then return 'failed' end
  local merged = text.appendMemo(existing, memo)
  if not merged then return 'unchanged' end
  local ok, err = LrTasks.pcall(photo.setRawMetadata, photo, 'caption', merged)
  if not ok then
    log.warn('caption (memo) skipped for one photo: %s', tostring(err))
    return 'failed'
  end
  return 'written'
end

--- @param plan table[]    from matching.collectionPlan
--- @param matched table[] { item, handle }
--- @param settings table  from config.settings()
--- @return string status ('executed' | 'queued' | 'aborted'), table summary
function M.apply(catalog, plan, matched, settings)
  local summary = { picked = 0, captioned = 0, keyworded = 0, pickFailed = 0, captionFailed = 0, tagFailed = 0 }

  -- before the gate: the existing captions of the photos that get a memo
  local captions = {}
  if settings.applyMemo then
    local memoPhotos = {}
    for _, m in ipairs(matched) do
      if m.item.memo ~= '' then memoPhotos[#memoPhotos + 1] = m.handle end
    end
    captions = readCaptions(catalog, memoPhotos) or false
  end

  local status = catalog:withWriteAccessDo('papat のセレクトを反映', function()
    local sets = {}
    for _, entry in ipairs(plan) do
      local parent = nil
      if entry.set then
        parent = sets[entry.set]
        if not parent then
          parent = catalog:createCollectionSet(entry.set, nil, true)
          sets[entry.set] = parent
        end
      end
      local collection = catalog:createCollection(entry.name, parent, true)
      collection:addPhotos(entry.handles)
    end

    if not (settings.applyPick or settings.applyMemo or settings.applyTags) then return end

    local parentKeyword
    local keywordCache = {}
    local function keywordFor(name)
      if not parentKeyword then
        parentKeyword = catalog:createKeyword(config.KEYWORD_PARENT, {}, false, nil, true)
      end
      local kw = keywordCache[name]
      if not kw then
        kw = catalog:createKeyword(name, {}, false, parentKeyword, true)
        keywordCache[name] = kw
      end
      return kw
    end

    for _, m in ipairs(matched) do
      local photo, item = m.handle, m.item

      if settings.applyPick then
        if trySet(photo, 'pickStatus', 1) then
          summary.picked = summary.picked + 1
        else
          summary.pickFailed = summary.pickFailed + 1
        end
      end

      if settings.applyMemo and item.memo ~= '' then
        local existing = false -- the batch read failed: do not guess, skip the memo
        if captions then
          local entry = captions[photo]
          -- the photo's row is missing from the batch answer: its caption is unknown, and an
          -- empty one would be overwritten. A row without a caption is an empty caption.
          if type(entry) == 'table' then existing = entry.caption or '' end
        end
        local outcome = tryAppendMemo(photo, existing, item.memo)
        if outcome == 'written' then
          summary.captioned = summary.captioned + 1
        elseif outcome == 'failed' then
          summary.captionFailed = summary.captionFailed + 1
        end
      end

      if settings.applyTags and #item.tags > 0 then
        -- one photo on its own, like the caption: a keyword Lightroom refuses skips this
        -- photo's tags only (LrTasks.pcall: see the note at the top of this file).
        local okTags, errTags = LrTasks.pcall(function()
          for _, tag in ipairs(item.tags) do
            local kw = keywordFor(tag)
            if kw then photo:addKeyword(kw) end
          end
        end)
        if okTags then
          summary.keyworded = summary.keyworded + 1
        else
          log.warn('tags skipped for one photo: %s', tostring(errTags))
          summary.tagFailed = summary.tagFailed + 1
        end
      end
    end
  end)

  return status, summary
end

return M
