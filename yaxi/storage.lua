-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Typed access to MoneyMoney's `LocalStorage`. Tables read back carry no metatables.

local StorageKey = require("yaxi.enum").StorageKey

local M = {}

---@return YAXI.RoutexClient.AccountReference[]?
function M.getAccounts()
  return LocalStorage[StorageKey.Accounts]
end

---Read the provider snapshot or reconstruct compatible rows from the former IBAN index.
---@return YAXI.RoutexClient.Result.Account[], boolean
function M.getProviderAccounts()
  local stored = LocalStorage[StorageKey.AccountsData] or {}
  if stored.rows then
    return { table.unpack(stored.rows) }, true
  end
  local rows, seen = {}, {}
  local function add(data, ref)
    local row = {}
    for key, value in pairs(data) do
      row[key] = value
    end
    row.iban, row.currency = ref.iban, ref.currency
    row.number = ref.number or row.number
    rows[#rows + 1] = row
  end
  for _, ref in ipairs(M.getAccounts() or {}) do
    local data = ref.iban and stored[ref.iban]
    -- The old IBAN slot may contain metadata belonging to a sibling currency.
    add(data and data.currency == ref.currency and data or {}, ref)
    if ref.iban then
      seen[ref.iban] = true
    end
  end
  for iban, data in pairs(stored) do
    if not seen[iban] then
      add(data, { iban = iban, currency = data.currency })
    end
  end
  return rows, false
end

---The previous multi-currency implementation stored keys without the corresponding rows.
---@return boolean
function M.hasLegacyAccountKeys()
  return LocalStorage["yaxi-preferred-account-references"] ~= nil
end

---@param rows YAXI.RoutexClient.Result.Account[]
function M.setProviderAccounts(rows)
  LocalStorage[StorageKey.AccountsData] = { rows = rows }
end

---Discovered TAN method `hbciMethod` codes by connection ID.
---@return table<string, string[]>
function M.getTanMethods()
  return LocalStorage[StorageKey.TanMethods] or {}
end

---@param byConnectionId table<string, string[]>
function M.setTanMethods(byConnectionId)
  LocalStorage[StorageKey.TanMethods] = byConnectionId
end

---Service call counts by month (`"YYYY-MM"`) and service.
---@return table<string, table<string, integer>>
function M.getUsage()
  return LocalStorage[StorageKey.Usage] or {}
end

---@param usage table<string, table<string, integer>>
function M.setUsage(usage)
  LocalStorage[StorageKey.Usage] = usage
end

---Last refresh timestamps by account key (IBAN for legacy connections).
---@return table<string, integer>
function M.getLastRefresh()
  return LocalStorage[StorageKey.LastRefresh] or {}
end

---@param byKey table<string, integer>
function M.setLastRefresh(byKey)
  LocalStorage[StorageKey.LastRefresh] = byKey
end

---@param connectionId string
---@return binary?
function M.getConnectionData(connectionId)
  local data = LocalStorage[connectionId]
  return type(data) == "string" and data or nil
end

---@param connectionId string
---@param connectionData binary?
function M.setConnectionData(connectionId, connectionData)
  LocalStorage[connectionId] = connectionData
end

---@param connectionId string
function M.clearSession(connectionId)
  LocalStorage[connectionId .. ":session"] = nil
end

return M
