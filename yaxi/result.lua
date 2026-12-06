-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Result decoding and caching for YAXI service responses.

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local accountReference = require("yaxi.account_reference")
local balanceMapping = require("yaxi.mapping.balance")
local base64 = require("routex-client.util.base64")
local jwt = require("routex-client.jwt")
local standingOrderMapping = require("yaxi.mapping.standing_order")
local transactionMapping = require("yaxi.mapping.transaction")

local M = {}

---Decode and verify a YAXI `Result` JWT (HMAC-SHA256), returning the `data` payload.
---
---The JWT payload structure is: `{ data: { id, service, data: <T> } }`.
---The outer `data` is the YAXI ticket claim; the inner `data` contains the
---service-specific result (e.g., accounts array, balances, transactions).
---@param resultJWT string
---@param apiKeySecret string Base64-encoded API key secret
---@return any The service-specific result data
function M.decodeResultData(resultJWT, apiKeySecret)
  local apiKeyBinary = base64.decode(apiKeySecret) or error("Failed to decode API key secret")
  local payload = jwt.decode(resultJWT, apiKeyBinary, "HS256")
  return payload.data.data
end

local BALANCE_TYPES = { Booked = true, Available = true, Expected = true }

---@param catalog YAXI.MoneyMoney.AccountCatalog
---@param cache YAXI.MoneyMoney.Session.BalancesCache
---@param balancesData YAXI.RoutexClient.Result.Balances
local function cacheReferencedBalances(catalog, cache, balancesData)
  local seen = {}
  for _, entry in ipairs(catalog.accounts) do
    cache[entry.key] = false
  end
  for _, missing in ipairs(balancesData.missingAccounts or {}) do
    local entry = accountReference.lookup(catalog, missing)
    if entry then
      seen[entry.key] = true
    end
  end
  for _, payload in ipairs(balancesData.balances or {}) do
    local reference = payload.account --[[@as YAXI.RoutexClient.AccountReference?]]
    if reference then
      local declaredCurrency = accountReference.currency(reference.currency)
      local byCurrency = {}
      for _, balance in ipairs(payload.balances or {}) do
        local currency = accountReference.currency(balance.currency)
        if currency and (not reference.currency or declaredCurrency == currency) then
          byCurrency[currency] = byCurrency[currency] or {}
          if BALANCE_TYPES[balance.balanceType] and tonumber(balance.amount) ~= nil then
            table.insert(byCurrency[currency], balance)
          end
        end
      end
      for currency, balances in pairs(byCurrency) do
        local entry = accountReference.lookup(catalog, {
          iban = reference.iban,
          number = reference.number,
          currency = currency,
        })
        if entry then
          cache[entry.key] = not seen[entry.key] and #balances > 0 and balanceMapping.pickBalance(balances) or false
          seen[entry.key] = true
        end
      end
    end
  end
end

---Cache balance results by account identity.
---The data crosses a JSON boundary, so nominally required fields may be absent.
---@param sess YAXI.MoneyMoney.Session
---@param balancesData YAXI.RoutexClient.Result.Balances?
function M.cacheBalances(sess, balancesData)
  assert(balancesData, "No balances data")

  sess.balancesCache = sess.balancesCache or {}
  if sess.accountCatalog then
    cacheReferencedBalances(sess.accountCatalog, sess.balancesCache, balancesData)
    return
  end

  ---@type YAXI.RoutexClient.AccountReference[]?
  local missingAccounts = balancesData.missingAccounts
  if missingAccounts then
    for _, missing in ipairs(missingAccounts) do
      log:warn("Missing account in balances response: %s", missing.iban)
      -- Negative marker: attempted but not delivered, so not re-fetched
      if missing.iban then
        sess.balancesCache[missing.iban] = false
      end
    end
  end
  for _, payload in ipairs(balancesData.balances or {}) do
    ---@type string?
    local iban = payload.account and payload.account.iban
    if iban then
      sess.balancesCache[iban] = balanceMapping.pickBalance(payload.balances)
    end
  end

  log:debug("Cached balances for %d account(s)", #(balancesData.balances or {}))
end

---Check equality of mapped rows with the same server transaction identifier.
---@param left MM.Transaction
---@param right MM.Transaction
local function sameTransaction(left, right)
  for key, value in pairs(left) do
    if right[key] ~= value then
      return false
    end
  end
  for key in pairs(right) do
    if left[key] == nil then
      return false
    end
  end
  return true
end

---Store decoded transactions for a single account.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param yaxiTransactions YAXI.RoutexClient.Result.Transaction[]?
---@param currency string? Expected account currency for currency-aware connections.
function M.cacheTransactions(sess, accountKey, yaxiTransactions, currency)
  if currency then
    assert(type(yaxiTransactions) == "table", "YAXI did not return a transaction list.")
    local count = 0
    for index in pairs(yaxiTransactions) do
      assert(
        math.type(index) == "integer" and index >= 1 and index <= #yaxiTransactions,
        "YAXI returned an invalid transaction list."
      )
      count = count + 1
    end
    assert(count == #yaxiTransactions, "YAXI returned an incomplete transaction list.")
  end

  local transactions = {} ---@type MM.Transaction[]
  local byId = {} ---@type table<string, MM.Transaction[]>
  for _, tx in ipairs(yaxiTransactions or {}) do
    if currency and tx.status ~= "Canceled" then
      assert(
        tx.amount and accountReference.currency(tx.amount.currency) == currency,
        "YAXI returned a transaction in a different currency from this account."
      )
      assert(tonumber(tx.amount.amount), "YAXI returned a transaction without a valid amount.")
      assert(
        transactionMapping.safeDateToTimestamp(tx.bookingDate)
          or transactionMapping.safeDateToTimestamp(tx.transactionDate)
          or transactionMapping.safeDateToTimestamp(tx.valueDate),
        "YAXI returned a transaction without a valid date."
      )
    end
    local mapped = sess.connection:mapTransaction(tx)
    if mapped then
      local id = currency and mapped.transactionId
      local duplicate = false
      if id and id ~= "" then
        local previous = byId[id] or {}
        for _, row in ipairs(previous) do
          if sameTransaction(row, mapped) then
            duplicate = true
            break
          end
        end
        if not duplicate then
          previous[#previous + 1] = mapped
          byId[id] = previous
        end
      end
      if not duplicate then
        transactions[#transactions + 1] = mapped
      end
    end
  end
  if currency then
    table.sort(transactions, function(a, b)
      return a.bookingDate > b.bookingDate
    end)
  end

  sess.transactionsCache = sess.transactionsCache or {}
  sess.transactionsCache[accountKey] = transactions
  if not currency then
    log:debug("Cached %d transactions for %s", #transactions, accountKey)
  end
end

---Build the final `RefreshAccount` response from cached balances + transactions.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param paymentTypes MM.PaymentTypeConst[]? Per-account payment types reported in the response
---@return MM.RefreshAccountResponse
function M.buildRefreshResponse(sess, accountKey, paymentTypes)
  local balanceResult = sess.balancesCache and sess.balancesCache[accountKey]
  if not balanceResult then
    -- A fabricated zero balance would silently show the account as empty.
    if sess.accountCatalog then
      error("The bank did not provide an unambiguous balance for this account and currency.", 0)
    end
    error(string.format("The bank did not provide a balance for account %s.", accountKey), 0)
  end

  local transactions = sess.transactionsCache and sess.transactionsCache[accountKey] or {}

  if not sess.accountCatalog then
    log:debug(
      "Refresh result for %s: balance=%.2f, pendingBalance=%s, transactions=%d",
      accountKey,
      balanceResult.balance,
      balanceResult.pendingBalance and string.format("%.2f", balanceResult.pendingBalance) or "nil",
      #transactions
    )
  end

  ---@type MM.RefreshAccountResponse
  return {
    balance = balanceResult.balance,
    pendingBalance = balanceResult.pendingBalance,
    transactions = transactions,
    paymentTypes = paymentTypes,
  }
end

---Build the `FetchScheduledPayments` response from decoded standing orders.
---@param standingOrders YAXI.RoutexClient.Result.StandingOrder[]?
---@return MM.FetchScheduledPaymentsResponse
function M.buildScheduledPaymentsResponse(standingOrders)
  assert(standingOrders, "No standing orders data")

  local payments = standingOrderMapping.mapStandingOrders(standingOrders)
  log:debug("Mapped %d standing orders", #payments)
  return { payments = payments }
end

return M
