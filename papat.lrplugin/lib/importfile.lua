-- Parse local selections without any Lightroom SDK or network calls.
local json = dofile(_PLUGIN.path .. '/lib/json.lua')
local selections = dofile(_PLUGIN.path .. '/lib/selections.lua')
local M = {}
function M.parse(body)
  if type(body) ~= 'string' then return nil, nil, 'ファイルの内容を読み込めませんでした。' end
  local ok, data = pcall(json.decode, body)
  if not ok or type(data) ~= 'table' then return nil, nil, 'JSON の形式が正しくありません。' end
  local selection, err = selections.normalize(data)
  if not selection then return nil, nil, err end
  if selection.sid == '' then
    -- the old attachment (…-adopted_list.json: { version = 1, adopted = [...] }) has no gallery id
    if data.schema == nil and type(data.adopted) == 'table' then
      return nil, nil, 'この形式（adopted_list.json）は読めません。同じメールに添付されている「…-selections.json」を選んでください。'
    end
    return nil, nil, 'ギャラリーの識別子がありません。'
  end
  local gallery = type(data.gallery) == 'table' and data.gallery or {}
  return selection, gallery
end
return M
