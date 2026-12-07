-- SPDX-License-Identifier: MIT

-- Unit tests for yaxi.result module.

dofile("tests/mm_env.lua")

local assert = require("luassert")
local fixtures = require("tests.fixtures")
local result = require("yaxi.result")

local Session = require("yaxi.session")
local accountReference = require("yaxi.account_reference")
local base64 = require("routex-client.util.base64")
local jwt = require("routex-client.jwt")

local FAKE_TEST_KEY_SECRET = "YAXI"
local TEST_KEY_BINARY = base64.decode(FAKE_TEST_KEY_SECRET) or error("Failed to decode key")

local DEMO_IBAN = fixtures.DEMO_IBAN
local DEMO_KEY = "iban:EUR:" .. DEMO_IBAN
local OTHER_IBAN = "DE89370400440532013000"
local OTHER_KEY = "iban:EUR:" .. OTHER_IBAN

---Encode a YAXI-style result JWT with the given data payload.
---@param data any
---@return string
local function encodeResultJWT(data)
  local payload = {
    exp = os.time() + 600,
    data = {
      id = MM.uuid(),
      service = "Test",
      data = data,
    },
  }
  return jwt.encode(payload, TEST_KEY_BINARY, "HS256")
end

---Create a mock session for result caching tests.
---Uses the real transactionMapping to exercise the full decode→map pipeline.
---@return any
local function mockSession()
  local transactionMapping = require("yaxi.mapping.transaction")
  local connection = {
    paymentTypes = { PaymentTypeTransfer },
    mapTransaction = function(_self, tx)
      return transactionMapping.mapTransaction(tx)
    end,
  }

  local sess = setmetatable({}, Session)
  sess.apiKeySecret = FAKE_TEST_KEY_SECRET
  sess.connection = connection
  sess.balancesCache = nil
  sess.transactionsCache = nil
  sess.result = nil
  sess.accountCatalog = accountReference.catalog({
    { iban = DEMO_IBAN, currency = "EUR" },
    { iban = OTHER_IBAN, currency = "EUR" },
  })
  sess.balanceRequests = { [DEMO_KEY] = false, [OTHER_KEY] = false }
  sess.transactionRequest = { key = DEMO_KEY, since = 0 }
  return sess
end

---Create a mock Result OBResponse.
---@param resultJWT string
---@return table
local function mockResult(resultJWT)
  local rc = require("routex-client")
  local obj = setmetatable({}, rc.Result)
  obj.jwt = resultJWT
  return obj
end

local TX_SALARY = fixtures.TX_SALARY
local TX_DIRECT_DEBIT = fixtures.TX_DIRECT_DEBIT

context("yaxi.result", function()
  context("decodeResultData", function()
    test("decodes a YAXI result JWT and returns the data payload", function()
      local original = { foo = "bar", count = 42 }
      local token = encodeResultJWT(original)
      local decoded = result.decodeResultData(token, FAKE_TEST_KEY_SECRET)
      assert.are_same(original, decoded)
    end)
  end)

  context("cacheBalances", function()
    test("populates balancesCache from a balances result", function()
      local balancesData = {
        balances = {
          {
            account = { iban = DEMO_IBAN },
            balances = {
              { balanceType = "Booked", amount = "12500.00", currency = "EUR" },
              { balanceType = "Available", amount = "12000.00", currency = "EUR" },
            },
          },
        },
        missingAccounts = { { iban = "DE89370400440532013000" } },
      }
      local token = encodeResultJWT(balancesData)
      local sess = mockSession()
      sess.result = mockResult(token)

      result.cacheBalances(sess, sess:resultData())

      assert.is_not_nil(sess.balancesCache)
      local cached = sess.balancesCache[DEMO_KEY]
      assert.is_not_nil(cached)
      assert.are_equal(12500.00, cached.balance)
      assert.are_equal(-500.00, cached.pendingBalance)
      -- Missing accounts get a negative marker so they are not re-fetched
      assert.is_false(sess.balancesCache[OTHER_KEY])
    end)

    test("handles multiple accounts", function()
      local balancesData = {
        balances = {
          {
            account = { iban = DEMO_IBAN },
            balances = { { balanceType = "Booked", amount = "12458.31", currency = "EUR" } },
          },
          {
            account = { iban = "DE89370400440532013000" },
            balances = { { balanceType = "Available", amount = "5000.00", currency = "EUR" } },
          },
        },
      }
      local token = encodeResultJWT(balancesData)
      local sess = mockSession()
      sess.result = mockResult(token)

      result.cacheBalances(sess, sess:resultData())

      assert.are_equal(12458.31, sess.balancesCache[DEMO_KEY].balance)
      assert.are_equal(5000.00, sess.balancesCache[OTHER_KEY].balance)
    end)
  end)

  context("cacheTransactions", function()
    test("decodes and maps real transactions through the full pipeline", function()
      local token = encodeResultJWT({ TX_SALARY, TX_DIRECT_DEBIT })
      local sess = mockSession()
      sess.result = mockResult(token)

      result.cacheTransactions(sess, sess:resultData())

      assert.is_not_nil(sess.transactionsCache)
      local cached = sess.transactionsCache[DEMO_KEY].rows
      assert.are_equal(2, #cached)

      local salary = cached[1].amount > 0 and cached[1] or cached[2]
      local debit = cached[1].amount < 0 and cached[1] or cached[2]
      assert.are_equal(3656.58, salary.amount)
      assert.are_equal("DATEV eG", salary.name)
      assert.is_true(salary.booked)
      assert.are_equal(-5.99, debit.amount)
      assert.are_equal("PayPal Europe S.a.r.l. et Cie S.C.A", debit.name)
      assert.are_equal("P6PYPY6Y5N2YU", debit.mandateReference)
    end)

    test("filters out canceled and unmappable pending transactions", function()
      local transactions = {
        TX_SALARY,
        { status = "Canceled", amount = { amount = "42", currency = "EUR" } },
        { status = "Pending" },
      }
      local token = encodeResultJWT(transactions)
      local sess = mockSession()
      sess.result = mockResult(token)

      result.cacheTransactions(sess, sess:resultData())

      assert.are_equal(1, #sess.transactionsCache[DEMO_KEY].rows)
    end)

    test("rejects booked transactions without a valid amount and preserves the cache", function()
      local sess = mockSession()
      result.cacheTransactions(sess, { TX_DIRECT_DEBIT })
      local previous = sess.transactionsCache[DEMO_KEY]
      sess.transactionRequest = { key = DEMO_KEY, since = -1 }
      local invalidRows = {
        { status = "Booked", bookingDate = "2025-02-10" },
        { status = "Invoiced", bookingDate = "2025-02-10", amount = { amount = "invalid", currency = "EUR" } },
        { status = "Paid", bookingDate = "2025-02-10", amount = { amount = "1e999", currency = "EUR" } },
      }
      for _, invalid in ipairs(invalidRows) do
        local ok, err = pcall(result.cacheTransactions, sess, { TX_SALARY, invalid })
        assert.is_false(ok)
        assert.matches("without a valid amount", tostring(err))
        assert.are_equal(previous, sess.transactionsCache[DEMO_KEY])
        assert.are_equal(-1, sess.transactionRequest.since)
      end
    end)

    test("rejects booked transactions with missing or invalid dates instead of dating them today", function()
      local sess = mockSession()
      local invalid = { status = "Booked", amount = { amount = "42", currency = "EUR" } }
      local ok, err = pcall(result.cacheTransactions, sess, { invalid })
      assert.is_false(ok)
      assert.matches("without a valid date", tostring(err))
      assert.is_nil(sess.transactionsCache)

      invalid.bookingDate = "2025-02-30"
      invalid.transactionDate = "invalid"
      invalid.valueDate = "2025-02-11 trailing text"
      ok, err = pcall(result.cacheTransactions, sess, { invalid })
      assert.is_false(ok)
      assert.matches("without a valid date", tostring(err))
      assert.is_nil(sess.transactionsCache)
    end)

    test("uses a valid transaction or value date when the booking date is unusable", function()
      local sess = mockSession()
      result.cacheTransactions(sess, {
        {
          status = "Booked",
          amount = { amount = "42", currency = "EUR" },
          bookingDate = "2025-02-30",
          transactionDate = "2025-02-12",
          valueDate = "2025-02-11",
        },
        { status = "Booked", amount = { amount = "43", currency = "EUR" }, valueDate = "2025-02-11" },
      })
      local rows = sess.transactionsCache[DEMO_KEY].rows
      local timestampToDate = require("yaxi.mapping.transaction").timestampToDate
      assert.are_equal("2025-02-12", timestampToDate(rows[1].bookingDate))
      assert.are_equal("2025-02-11", timestampToDate(rows[2].bookingDate))
    end)
  end)

  context("buildRefreshResponse", function()
    test("assembles balance, transactions, and paymentTypes", function()
      local sess = mockSession()
      sess.balancesCache = {
        [DEMO_KEY] = { balance = 12458.31, pendingBalance = 12000.00 },
      }
      sess.transactionsCache = {
        [DEMO_KEY] = {
          from = 0,
          rows = { { amount = 3656.58, bookingDate = 0 }, { amount = -5.99, bookingDate = 0 } },
        },
      }

      local response = result.buildRefreshResponse(sess, DEMO_KEY, { PaymentTypeTransfer })

      assert.are_equal(12458.31, response.balance)
      assert.are_equal(12000.00, response.pendingBalance)
      assert.are_equal(2, #response.transactions)
      assert.are_same({ PaymentTypeTransfer }, response.paymentTypes)
    end)

    test("errors when the bank delivered no balance", function()
      local sess = mockSession()
      sess.balancesCache = {}
      sess.transactionsCache = { [DEMO_KEY] = { from = 0, rows = {} } }

      local ok, err = pcall(result.buildRefreshResponse, sess, DEMO_KEY)

      assert.is_false(ok)
      assert.are_equal("The bank did not provide an unambiguous balance for this account and currency.", err)
    end)

    test("defaults to empty transactions when no cache", function()
      local sess = mockSession()
      sess.balancesCache = { [DEMO_KEY] = { balance = 12458.31 } }
      sess.transactionsCache = nil

      local response = result.buildRefreshResponse(sess, DEMO_KEY)

      assert.are_same({}, response.transactions)
    end)
  end)
end)
