-- SPDX-License-Identifier: MIT

-- Provider references and keys for connections whose accounts cannot be keyed by IBAN alone.
local M = {}

---@class YAXI.MoneyMoney.AccountReference: YAXI.RoutexClient.AccountReference
---@field currency string

---@class YAXI.MoneyMoney.ReferencedAccount
---@field source YAXI.RoutexClient.Result.Account
---@field reference YAXI.MoneyMoney.AccountReference
---@field key string

---@class YAXI.MoneyMoney.AccountCatalog
---@field accounts YAXI.MoneyMoney.ReferencedAccount[] Importable accounts.
---@field selectors table<string, YAXI.MoneyMoney.ReferencedAccount|false> False marks an ambiguous provider reference.
---@field unavailable table<string, true> Unique references explicitly marked terminated.
---@field references YAXI.MoneyMoney.AccountReference[]
---@field ambiguous integer
---@field terminated integer

---@param value any
---@return string?
function M.currency(value)
  if type(value) == "string" then
    local upper = value:upper()
    if upper:match("^[A-Z][A-Z][A-Z]$") then
      return upper
    end
  end
  return nil
end

local function identifier(value)
  if type(value) == "string" and value:find("%S") then
    return value
  end
  return nil
end

---@param value any
---@return string?
function M.iban(value)
  local iban = identifier(value)
  return iban and iban:gsub("%s+", ""):upper()
end

---@param reference YAXI.RoutexClient.AccountReference
---@return string?
function M.key(reference)
  local currency = M.currency(reference.currency)
  if not currency then
    return nil
  end
  local iban = M.iban(reference.iban)
  if iban then
    return "iban:" .. currency .. ":" .. iban
  end
  local number = identifier(reference.number)
  if number then
    return "number:" .. currency .. ":" .. number:gsub("%s+", "")
  end
  return nil
end

---@param account YAXI.RoutexClient.Result.Account
---@return YAXI.MoneyMoney.AccountReference?, YAXI.MoneyMoney.AccountReference?
local function referencesFor(account)
  local currency = M.currency(account.currency)
  if not currency then
    return nil, nil
  end
  local iban, number = M.iban(account.iban), identifier(account.number)
  return iban and { iban = iban, currency = currency }, number and { number = number, currency = currency }
end

---@param accounts YAXI.RoutexClient.Result.Account[]
---@param preferred table<string, true>
---@return YAXI.MoneyMoney.AccountCatalog
function M.catalog(accounts, preferred)
  ---@type YAXI.MoneyMoney.AccountCatalog
  local catalog = { accounts = {}, selectors = {}, unavailable = {}, references = {}, ambiguous = 0, terminated = 0 }
  local counts = {}
  local candidates = {}
  for _, account in ipairs(accounts) do
    local iban, number = referencesFor(account)
    local ibanKey, numberKey = iban and M.key(iban), number and M.key(number)
    if ibanKey then
      counts[ibanKey] = (counts[ibanKey] or 0) + 1
    end
    if numberKey then
      counts[numberKey] = (counts[numberKey] or 0) + 1
    end
    candidates[#candidates + 1] =
      { account = account, iban = iban, number = number, ibanKey = ibanKey, numberKey = numberKey }
  end
  for key, count in pairs(counts) do
    if count > 1 then
      catalog.selectors[key] = false
    end
  end

  for _, candidate in ipairs(candidates) do
    local ibanKey, numberKey = candidate.ibanKey, candidate.numberKey
    local iban = ibanKey and counts[ibanKey] == 1 and candidate.iban or nil
    local number = numberKey and counts[numberKey] == 1 and candidate.number or nil
    if candidate.account.status == "Terminated" then
      catalog.terminated = catalog.terminated + 1
      if iban then
        catalog.unavailable[assert(ibanKey)] = true
      end
      if number then
        catalog.unavailable[assert(numberKey)] = true
      end
    elseif iban or number then
      -- Retain a previously selected number if YAXI later adds an IBAN.
      local useNumber = number and numberKey and preferred[numberKey] and not (ibanKey and preferred[ibanKey])
      local reference = assert((useNumber and number) or iban or number)
      local entry = { source = candidate.account, reference = reference, key = assert(M.key(reference)) }
      catalog.accounts[#catalog.accounts + 1] = entry
      catalog.references[#catalog.references + 1] = reference
      if iban then
        catalog.selectors[assert(ibanKey)] = entry
      end
      if number then
        catalog.selectors[assert(numberKey)] = entry
      end
    else
      catalog.ambiguous = catalog.ambiguous + 1
    end
  end
  return catalog
end

---Resolve aliases only against the current account list. Two real identifiers must agree.
---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param reference YAXI.RoutexClient.AccountReference
---@return YAXI.MoneyMoney.ReferencedAccount?, string?
function M.lookup(catalog, reference)
  local iban = M.iban(reference.iban)
  local number = identifier(reference.number)
  local ibanKey = iban and M.key({ iban = iban, currency = reference.currency })
  local numberKey = number and M.key({ number = number, currency = reference.currency })
  local byIban = ibanKey and catalog.selectors[ibanKey]
  local byNumber = numberKey and catalog.selectors[numberKey]
  if (ibanKey and catalog.unavailable[ibanKey]) or (numberKey and catalog.unavailable[numberKey]) then
    return nil, "YAXI reports this account as terminated."
  end
  if byIban and byNumber and byIban ~= byNumber then
    return nil, "The account identifiers refer to different YAXI accounts."
  end
  if byNumber and iban and M.iban(byNumber.source.iban) ~= iban then
    return nil, "The account number and IBAN do not match the current YAXI account list."
  end
  local entry = byIban or byNumber
  if entry then
    return entry
  end
  if byIban == false or byNumber == false then
    return nil, "YAXI returned an ambiguous identifier for this account and currency."
  end
  return nil, "This account and currency are absent from the current YAXI account list."
end

---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param account MM.Account
---@return YAXI.MoneyMoney.ReferencedAccount?, string?
function M.lookupMoneyMoney(catalog, account)
  local accountCurrency, subAccountCurrency = M.currency(account.currency), M.currency(account.subAccount)
  if accountCurrency and subAccountCurrency and accountCurrency ~= subAccountCurrency then
    return nil, "The MoneyMoney account currency and sub-account currency differ."
  end
  local currency = accountCurrency or subAccountCurrency
  if not currency then
    return nil, "This MoneyMoney account has no currency for matching its YAXI account."
  end
  local iban = M.iban(account.iban)
  local number = identifier(account.accountNumber)
  if iban and M.iban(number) == iban then
    number = nil
  end
  local entry, reason = M.lookup(catalog, { iban = iban, number = number, currency = currency })
  if not iban and number then
    -- MoneyMoney can carry a real IBAN as accountNumber. Match it only against the catalog.
    local asIban, asIbanReason = M.lookup(catalog, { iban = number, currency = currency })
    if asIban and entry and asIban ~= entry then
      return nil, "The MoneyMoney account number has more than one meaning in this currency."
    end
    local numberKey = assert(M.key({ number = number, currency = currency }))
    if not entry and catalog.selectors[numberKey] == nil and not catalog.unavailable[numberKey] then
      if asIban or asIbanReason == "YAXI reports this account as terminated." then
        return asIban, asIbanReason
      end
    end
  end
  return entry, reason
end

return M
