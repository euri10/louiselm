---@diagnostic disable-next-line: undefined-global -- Neovim owns JSON decoding.
local nvim = vim
local M = {}

---Decode a bounded signed Answer without changing Session state.
---@param payload string Exact signed bytes.
---@return table? answer Sequence and either a choice or a structured response.
function M.decode(payload)
  if type(payload) ~= "string" or #payload < 10 or #payload > 4096 then
    return nil
  end
  local sequence = 0
  for index = 2, 9 do
    sequence = sequence * 256 + payload:byte(index)
  end
  if sequence < 1 or sequence > 9007199254740991 then
    return nil
  end
  if payload:byte(1) == 1 then
    local option = payload:byte(10)
    if #payload ~= 10 or option < 1 or option > 50 then
      return nil
    end
    return { sequence = sequence, option_index = option }
  end
  if payload:byte(1) ~= 2 then
    return nil
  end
  local ok, response = pcall(nvim.json.decode, payload:sub(10))
  if not ok or type(response) ~= "table" or nvim.islist(response) then
    return nil
  end
  return { sequence = sequence, response = response }
end

---Map signed option indices to the original question and preview values.
---@param data louiselm.session.InteractionData Original request.
---@param result table Decoded phone response.
---@return table? response Result for the shared ACP validator.
function M.question_response(data, result)
  for key in pairs(result) do
    if key ~= "outcome" and key ~= "selections" then
      return nil
    end
  end
  local outcome = result.outcome
  if outcome == "cancelled" then
    return result.selections == nil and { outcome = outcome } or nil
  end
  if outcome ~= "accepted" and outcome ~= "chat_about_this" and outcome ~= "skip_interview" then
    return nil
  end
  local questions, selections = data.questions, result.selections
  if
    type(questions) ~= "table"
    or type(selections) ~= "table"
    or not nvim.islist(selections)
    or #selections ~= #questions
  then
    return nil
  end
  local answers, annotations = nvim.empty_dict(), nvim.empty_dict()
  for index, question in ipairs(questions) do
    local selection = selections[index]
    if type(selection) ~= "table" or type(selection.options) ~= "table" or not nvim.islist(selection.options) then
      return nil
    end
    for key in pairs(selection) do
      if key ~= "options" and key ~= "notes" then
        return nil
      end
    end
    local notes = selection.notes
    if notes ~= nil and type(notes) ~= "string" then
      return nil
    end
    local labels, previous, preview = {}, 0, nil
    if not question.multi_select and #selection.options > 1 then
      return nil
    end
    for _, option_index in ipairs(selection.options) do
      if type(option_index) ~= "number" or option_index % 1 ~= 0 or option_index <= previous then
        return nil
      end
      local option = question.options[option_index]
      if option == nil then
        return nil
      end
      previous = option_index
      labels[#labels + 1] = option.label
      if not question.multi_select then
        preview = option.preview
      end
    end
    if #labels == 0 and notes ~= nil and notes ~= "" then
      labels = { "Other" }
    end
    if #labels > 0 then
      answers[question.question] = outcome == "accepted" and labels or table.concat(labels, ", ")
      if outcome == "accepted" and (preview ~= nil or (notes ~= nil and notes ~= "")) then
        annotations[question.question] = { preview = preview, notes = notes ~= "" and notes or nil }
      end
    end
  end
  if outcome ~= "accepted" then
    return { outcome = outcome, partial_answers = answers }
  end
  return { outcome = outcome, answers = answers, annotations = next(annotations) ~= nil and annotations or nil }
end

return M
