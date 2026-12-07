-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- YAXI Account Mapper — YAXI account → `MM.Account`

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local accountReference = require("yaxi.account_reference")

local M = {}

---@type table<YAXI.RoutexClient.AccountType, MM.AccountTypeConst>
local typeMap = {
  Current = AccountTypeGiro,
  Card = AccountTypeCreditCard,
  Savings = AccountTypeSavings,
  CallMoney = AccountTypeSavings,
  TimeDeposit = AccountTypeFixedTermDeposit,
  Loan = AccountTypeLoan,
  Securities = AccountTypePortfolio,
  Insurance = AccountTypeInsuranceContracts,
  Commerce = AccountTypeOther,
  Rewards = AccountTypeOther,
}

---Derive supported payment types for a YAXI account from its capabilities.
---Returns the connection defaults when capabilities are absent or when
---`SinglePayment` is present; returns `nil` otherwise.
---@param yaxiAccount YAXI.RoutexClient.Result.Account?
---@param connection YAXI.MoneyMoney.Connection
---@return MM.PaymentTypeConst[]?
function M.derivePaymentTypes(yaxiAccount, connection)
  if connection.paymentTypes and #connection.paymentTypes == 0 then
    return {}
  end
  if not yaxiAccount then
    return nil
  end
  if not yaxiAccount.capabilities then
    return connection.paymentTypes
  end
  for _, cap in ipairs(yaxiAccount.capabilities) do
    if cap == "SinglePayment" then
      return connection.paymentTypes
    end
  end
  return nil
end

---Map a YAXI account to an `MM.Account`.
---@param yaxiAccount YAXI.RoutexClient.Result.Account
---@param connection YAXI.MoneyMoney.Connection
---@return MM.Account
function M.mapAccount(yaxiAccount, connection)
  ---@type MM.Account
  local account = {
    iban = yaxiAccount.iban,
    accountNumber = yaxiAccount.number,
    bic = yaxiAccount.bic or connection.bic,
    bankCode = yaxiAccount.bankCode,
    currency = yaxiAccount.currency,
    name = yaxiAccount.displayName or yaxiAccount.name or yaxiAccount.productName,
    owner = yaxiAccount.ownerName,
  }

  if yaxiAccount.type then
    account.type = typeMap[yaxiAccount.type]
    if not account.type then
      log:warn("Unknown YAXI account type: %s", yaxiAccount.type)
    end
  end

  if account.type == AccountTypePortfolio then
    account.portfolio = true
  end

  return account
end

---Apply the established mapper without replacing fields that MoneyMoney uses for identity.
---@param account MM.Account
---@param mapped MM.Account
---@return MM.Account?
function M.updateAccount(account, mapped)
  if not account.accountNumber or not account.currency then
    return nil
  end
  local updated = {}
  for key, value in pairs(account) do
    updated[key] = value
  end
  local changed = false
  for _, key in ipairs({ "name", "owner", "type", "portfolio" }) do
    if mapped[key] ~= nil and mapped[key] ~= account[key] then
      updated[key] = mapped[key]
      changed = true
    end
  end
  return changed and updated or nil
end

---Number and sub-account are also used by MoneyMoney's first pairing pass.
---@param account MM.Account
---@return string?
local function moneyMoneyKey(account)
  local number = accountReference.number(account.accountNumber) or accountReference.iban(account.iban)
  if number and accountReference.iban(number) == accountReference.iban(account.iban) then
    number = accountReference.iban(account.iban)
  end
  return number and (#number .. ":" .. number .. (account.subAccount or "")) or nil
end

---Offer existing accounts first and keep their persisted identity when a sibling is added.
---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param existing MM.Account[]
---@param connection YAXI.MoneyMoney.Connection
---@return MM.Account[]
function M.discover(catalog, existing, connection)
  local accounts, used, matched = {}, {}, {}
  for _, account in ipairs(existing) do
    local key = moneyMoneyKey(account)
    if key then
      assert(not used[key], "Existing MoneyMoney accounts share an account number and sub-account.")
      used[key] = true
    end
    local entry, reason = accountReference.lookupMoneyMoney(catalog, account)
    if entry then
      assert(not matched[entry.key], "Existing MoneyMoney accounts match the same YAXI account.")
      matched[entry.key] = true
      accounts[#accounts + 1] = M.updateAccount(account, connection:mapAccount(entry.source)) or account
    elseif reason ~= accountReference.absent and reason ~= accountReference.unavailable then
      error(reason)
    end
  end
  table.sort(catalog.accounts, function(a, b)
    return a.key < b.key
  end)
  for _, entry in ipairs(catalog.accounts) do
    if not matched[entry.key] then
      local ok, account = pcall(connection.mapAccount, connection, entry.source)
      if ok and account then
        account.accountNumber = accountReference.number(account.accountNumber) or accountReference.iban(account.iban)
        local key = assert(moneyMoneyKey(account), "The provider account has no MoneyMoney account number.")
        if used[key] then
          assert(
            not account.subAccount or account.subAccount == "",
            "The provider sub-account identifier is already in use."
          )
          account.subAccount = assert(entry.reference.currency, "A shared account identifier needs a currency.")
          key = assert(moneyMoneyKey(account))
          assert(not used[key], "The account number and currency do not distinguish the MoneyMoney accounts.")
        end
        used[key] = true
        accounts[#accounts + 1] = account
      end
    end
  end
  return accounts
end

return M
