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

---Match a balance batch by reference and currency. False records an attempted miss.
---@param sess YAXI.MoneyMoney.Session
---@param balancesData YAXI.RoutexClient.Result.Balances?
function M.cacheBalances(sess, balancesData)
  assert(balancesData, "No balances data")
  local catalog = assert(sess.accountCatalog)
  local batch, seen = assert(sess.balanceRequests), {}
  local function accept(reference, balances)
    local entry = accountReference.lookup(catalog, reference)
    if entry and batch[entry.key] ~= nil then
      local value = not seen[entry.key] and balances and balanceMapping.pickBalance(balances)
      if value then
        value.currency = reference.currency
      end
      batch[entry.key], seen[entry.key] = value or false, true
    end
  end
  for _, missing in ipairs(balancesData.missingAccounts or {}) do
    accept(missing)
  end
  for _, payload in ipairs(balancesData.balances or {}) do
    local reference = payload.account --[[@as YAXI.RoutexClient.AccountReference?]]
    if reference then
      local byCurrency = {}
      for _, balance in ipairs(payload.balances or {}) do
        local currency = accountReference.currency(balance.currency)
        if reference.currency and accountReference.currency(reference.currency) ~= currency then
          accept(reference)
        elseif currency and BALANCE_TYPES[balance.balanceType] and tonumber(balance.amount) then
          byCurrency[currency] = byCurrency[currency] or {}
          table.insert(byCurrency[currency], balance)
        end
      end
      for currency, balances in pairs(byCurrency) do
        accept({ iban = reference.iban, number = reference.number, currency = currency }, balances)
      end
    end
  end
  sess.balancesCache = sess.balancesCache or {}
  for key, value in pairs(batch) do
    sess.balancesCache[key] = value
  end
  sess.balanceRequests = nil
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
---@param yaxiTransactions YAXI.RoutexClient.Result.Transaction[]?
function M.cacheTransactions(sess, yaxiTransactions)
  local request = assert(sess.transactionRequest)
  local currency = request.currency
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

  local transactions = {} ---@type MM.Transaction[]
  local byId = {} ---@type table<string, MM.Transaction[]>
  for _, tx in ipairs(yaxiTransactions or {}) do
    if transactionMapping.isBooked(tx.status) then
      local amount = type(tx.amount) == "table" and tonumber(tx.amount.amount)
      assert(amount and math.abs(amount) < math.huge, "YAXI returned a booked transaction without a valid amount.")
      assert(transactionMapping.bookingDate(tx), "YAXI returned a booked transaction without a valid date.")
    end
    local mapped = sess.connection:mapTransaction(tx)
    if mapped then
      assert(
        not currency or accountReference.currency(mapped.currency) == currency,
        "YAXI returned a transaction in a different currency from this account."
      )
      local id = mapped.transactionId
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
  table.sort(transactions, function(a, b)
    return a.bookingDate > b.bookingDate
  end)
  sess.transactionsCache = sess.transactionsCache or {}
  sess.transactionsCache[request.key] = { from = request.since, rows = transactions }
  sess.transactionRequest = nil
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
    error("The bank did not provide an unambiguous balance for this account and currency.", 0)
  end

  local cached = sess.transactionsCache and sess.transactionsCache[accountKey]
  local transactions = cached and cached.rows or {}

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
