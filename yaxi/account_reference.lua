-- SPDX-License-Identifier: MIT

-- A catalog is built for one bank access. A row can have two aliases but one request reference.
local M = {
  absent = "The account is absent from the YAXI account list.",
  unavailable = "YAXI reports this account as terminated or blocked.",
}

---@class YAXI.MoneyMoney.ReferencedAccount
---@field source YAXI.RoutexClient.Result.Account
---@field reference YAXI.RoutexClient.AccountReference
---@field key string

---@class YAXI.MoneyMoney.AccountCatalog
---@field accounts YAXI.MoneyMoney.ReferencedAccount[]
---@field selectors table<string, YAXI.MoneyMoney.ReferencedAccount|false|"unavailable">
---@field ambiguous integer

---@param value any
---@return string?
function M.currency(value)
  if type(value) == "string" and value:match("^[A-Za-z][A-Za-z][A-Za-z]$") then
    return value:upper()
  end
  return nil
end

---@param value any
---@return string?
function M.number(value)
  return type(value) == "string" and value:find("%S") and value or nil
end

---@param value any
---@return string?
function M.iban(value)
  local iban = M.number(value)
  return iban and iban:gsub("%s+", ""):upper()
end

---@param reference YAXI.RoutexClient.AccountReference
---@return string?
function M.key(reference)
  local currency = M.currency(reference.currency) or ""
  local iban, number = M.iban(reference.iban), M.number(reference.number)
  if iban then
    return "iban:" .. currency .. ":" .. iban
  elseif number then
    return "number:" .. currency .. ":" .. number
  end
  return nil
end

---@param account YAXI.RoutexClient.Result.Account
---@return YAXI.RoutexClient.AccountReference[]
local function aliases(account)
  local result = {}
  local currency = M.currency(account.currency)
  if account.currency and not currency then
    return result
  end
  local iban, number = M.iban(account.iban), M.number(account.number)
  if iban then
    result[#result + 1] = { iban = iban, currency = currency }
  end
  if number then
    result[#result + 1] = { number = number, currency = currency }
  end
  return result
end

---@param accounts YAXI.RoutexClient.Result.Account[]
---@return YAXI.MoneyMoney.AccountCatalog
function M.catalog(accounts)
  local catalog = { accounts = {}, selectors = {}, ambiguous = 0 }
  local owners = {} ---@type table<string, YAXI.RoutexClient.Result.Account|false>
  local function register(key, account)
    owners[key] = owners[key] == nil and account or false
  end
  for _, account in ipairs(accounts) do
    for _, alias in ipairs(aliases(account)) do
      register(assert(M.key({ iban = alias.iban, number = alias.number })), account)
      if alias.currency then
        register(assert(M.key(alias)), account)
      end
    end
  end

  local entries = {}
  for _, account in ipairs(accounts) do
    if account.status == "Terminated" or account.status == "Blocked" then
      entries[account] = "unavailable"
    else
      for _, alias in ipairs(aliases(account)) do
        local key = assert(M.key(alias))
        if owners[key] == account and (alias.iban or alias.currency) then
          local entry = { source = account, reference = alias, key = key }
          entries[account] = entry
          catalog.accounts[#catalog.accounts + 1] = entry
          break
        end
      end
      if not entries[account] then
        catalog.ambiguous = catalog.ambiguous + 1
      end
    end
  end
  for key, account in pairs(owners) do
    catalog.selectors[key] = account and entries[account] or false
  end
  return catalog
end

---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param reference YAXI.RoutexClient.AccountReference
---@return YAXI.MoneyMoney.ReferencedAccount?, string?
function M.lookup(catalog, reference)
  if reference.currency ~= nil and not M.currency(reference.currency) then
    return nil, "YAXI did not provide a valid account currency."
  end
  local iban, number = M.iban(reference.iban), M.number(reference.number)
  local function find(alias)
    local exact = catalog.selectors[M.key(alias)]
    if exact ~= nil or not alias.currency then
      return exact
    end
    local bare = catalog.selectors[M.key({ iban = alias.iban, number = alias.number })]
    if bare == "unavailable" or (type(bare) == "table" and not bare.reference.currency) then
      return bare
    end
    return nil
  end
  local byIban = iban and find({ iban = iban, currency = reference.currency })
  local byNumber = number and find({ number = number, currency = reference.currency })
  if byIban == "unavailable" or byNumber == "unavailable" then
    return nil, M.unavailable
  end
  local entry = type(byIban) == "table" and byIban or type(byNumber) == "table" and byNumber or nil
  if entry then
    if (iban and M.iban(entry.source.iban) ~= iban) or (number and M.number(entry.source.number) ~= number) then
      return nil, "The account identifiers conflict with the YAXI account list."
    end
    return entry
  end
  if byIban == false or byNumber == false then
    return nil, "YAXI returned an ambiguous account identifier."
  end
  return nil, M.absent
end

---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param account MM.Account
---@return YAXI.MoneyMoney.ReferencedAccount?, string?
function M.lookupMoneyMoney(catalog, account)
  local iban, number = M.iban(account.iban), M.number(account.accountNumber)
  if iban and M.iban(number) == iban then
    number = nil
  end
  if iban and number then
    -- A legacy MoneyMoney display number may differ from the provider's number.
    -- An independently known provider number still has to agree with the IBAN.
    local onlyIban = M.lookup(catalog, { iban = iban, currency = account.currency })
    local onlyNumber, why = M.lookup(catalog, { number = number, currency = account.currency })
    if onlyIban and not onlyNumber and why == M.absent then
      return onlyIban
    end
  end
  local entry, reason = M.lookup(catalog, { iban = iban, number = number, currency = account.currency })
  if not iban and number then
    -- The display field can contain a known IBAN. Consult explicit provider aliases.
    local asIban, why = M.lookup(catalog, { iban = number, currency = account.currency })
    if entry and ((asIban and asIban ~= entry) or (not asIban and why ~= M.absent)) then
      return nil, "The MoneyMoney account number matches different YAXI accounts."
    end
    if not entry and reason == M.absent then
      return asIban, why
    end
  end
  return entry, reason
end

return M
