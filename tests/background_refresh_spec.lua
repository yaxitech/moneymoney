-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Tests for background (non-interactive) refreshes: access options (credentials
-- vs. `connectionData`), interrupt rejection and error propagation.

dofile("tests/mm_env.lua")

local assert = require("luassert")

local Session = require("yaxi.session")
local enum = require("yaxi.enum")
local errors = require("yaxi.errors")
local interrupt = require("yaxi.interrupt")
local service = require("yaxi.service")

local rc = require("routex-client")
local Result = rc.Result
local Dialog = rc.Dialog
local rcErrors = require("routex-client.errors")
local InterruptError = rcErrors.InterruptError
local AccessExceededError = rcErrors.AccessExceededError

local TEST_IBAN = "DE02120300000000202051"
local ACCOUNT_REFS = { { iban = TEST_IBAN, currency = "EUR" } }

local extension = require("yaxi.extension")
extension.setup({ apiKeyId = "test", apiKeySecret = "dGVzdA==" })

---A fake `OBResponse` of the given class.
---@param cls table
local function fakeResponse(cls)
  return {
    isInstanceOf = function(_self, other)
      return other == cls
    end,
  }
end

---Create a mock session with a stubbed client and ticket generator.
---@param opts { interactive: boolean?, connectionData: string?, client: table? }
---@return any session
local function mockSession(opts)
  local sess = setmetatable({}, Session)
  sess.sessionType = "refresh"
  sess.interactive = opts.interactive
  ---@diagnostic disable-next-line: missing-fields
  sess.connection = { id = "mock-conn", service = "MockBank", paymentTypes = {} }
  sess.credentials = {
    connectionId = "mock-conn",
    userId = "user",
    password = "secret",
    connectionData = opts.connectionData,
  }
  ---@diagnostic disable-next-line: missing-fields
  sess.ticketGenerator = {
    balances = function()
      return "ticket-balances"
    end,
    transactions = function()
      return "ticket-transactions"
    end,
  }
  sess.client = (opts.client or {}) --[[@as YAXI.RoutexClient.RoutexClient]]
  return sess
end

---A client stub whose `balances` and `transactions` record their options and
---return `response` (or raise it if it is an error).
---@param response any
---@return table client, any[] calls
local function recordingClient(response)
  local calls = {}
  local function handler(_self, options)
    table.insert(calls, options)
    if type(response) == "table" and response.name then
      error(response)
    end
    return response
  end
  return { balances = handler, transactions = handler }, calls
end

local function resetState()
  EndSession()
  for k in pairs(LocalStorage) do
    LocalStorage[k] = nil
  end
end

---Name of a typed error value raised via `error()`.
---@param err any
---@return string?
local function errName(err)
  return type(err) == "table" and err.name or nil
end

context("Background refresh", function()
  teardown(resetState)

  context("service calls", function()
    test("passes credentials when connectionData is absent", function()
      local result = fakeResponse(Result)
      local client, calls = recordingClient(result)
      local sess = mockSession({ interactive = false, client = client })

      assert.are_equal(result, service.callBalances(sess, ACCOUNT_REFS))

      assert.are_equal(1, #calls)
      assert.are_equal(sess.credentials, calls[1].credentials)
      assert.is_nil(calls[1].connectionData)
      assert.is_true(calls[1].recurringConsents)
      assert.are_same(ACCOUNT_REFS, calls[1].accounts)
    end)

    test("passes credentials for an interactive session even with connectionData", function()
      local client, calls = recordingClient(fakeResponse(Result))
      local sess = mockSession({ interactive = true, connectionData = "blob", client = client })

      service.callTransactions(sess, TEST_IBAN, "EUR", 0)

      assert.are_equal(sess.credentials, calls[1].credentials)
      assert.is_nil(calls[1].connectionData)
    end)

    test("passes only connectionData for a non-interactive session", function()
      local result = fakeResponse(Result)
      local client, calls = recordingClient(result)
      local sess = mockSession({ interactive = false, connectionData = "blob", client = client })

      assert.are_equal(result, service.callBalances(sess, ACCOUNT_REFS))
      assert.are_equal(result, service.callTransactions(sess, TEST_IBAN, "EUR", 0))

      for _, options in ipairs(calls) do
        assert.are_equal("blob", options.connectionData)
        assert.is_nil(options.credentials)
        assert.is_nil(options.recurringConsents)
      end
      assert.are_same(ACCOUNT_REFS, calls[1].accounts)
      assert.are_equal("ticket-transactions", calls[2].ticket)
    end)

    test("rejects an interrupt on a connectionData-only call", function()
      local client = recordingClient(fakeResponse(Dialog))
      local sess = mockSession({ interactive = false, connectionData = "blob", client = client })

      local ok, err = pcall(service.callBalances, sess, ACCOUNT_REFS)

      assert.is_false(ok)
      assert.are_equal("InterruptError", errName(err))
    end)

    test("returns an interrupt for a credentials call", function()
      local dialog = fakeResponse(Dialog)
      local client = recordingClient(dialog)
      local sess = mockSession({ interactive = true, connectionData = "blob", client = client })

      assert.are_equal(dialog, service.callBalances(sess, ACCOUNT_REFS))
    end)

    test("propagates InterruptError", function()
      local client = recordingClient(InterruptError:new())
      local sess = mockSession({ interactive = false, connectionData = "blob", client = client })

      local ok, err = pcall(service.callBalances, sess, ACCOUNT_REFS)

      assert.is_false(ok)
      assert.are_equal("InterruptError", errName(err))
    end)

    test("propagates AccessExceededError", function()
      local client = recordingClient(AccessExceededError:new())
      local sess = mockSession({ interactive = false, connectionData = "blob", client = client })

      local ok, err = pcall(service.callTransactions, sess, TEST_IBAN, "EUR", 0)

      assert.is_false(ok)
      assert.are_equal("AccessExceededError", errName(err))
    end)
  end)

  context("_readOBResponse status-code compat", function()
    -- MoneyMoney cannot surface HTTP status codes; `yaxi.mm.http` patches
    -- `RoutexClient._readOBResponse` to map error bodies despite status 200. A
    -- connectionData-only call relies on this to raise `InterruptError` and
    -- `AccessExceededError` instead of returning a response.
    local RoutexClient = rc.RoutexClient --[[@as table]]

    local function readOBResponse(body)
      return RoutexClient._readOBResponse({ status = 200, headers = {}, body = body })
    end

    test("raises InterruptError for an error body with status 200", function()
      local ok, err = pcall(readOBResponse, '{"InterruptError":{}}')
      assert.is_false(ok)
      assert.are_equal("InterruptError", errName(err))
    end)

    test("raises AccessExceededError for an error body with status 200", function()
      local ok, err = pcall(readOBResponse, '{"AccessExceeded":{"userMessage":"limit"}}')
      assert.is_false(ok)
      assert.are_equal("AccessExceededError", errName(err))
    end)
  end)

  context("errorHandler", function()
    test("maps InterruptError to a manual-refresh message without side effects", function()
      local traces = require("yaxi.traces")
      local origWrite = traces.write
      local traceWritten = false
      traces.write = function()
        traceWritten = true
        return "trace-path"
      end

      LocalStorage["mock-conn"] = "blob"
      local sess = mockSession({ interactive = false, connectionData = "blob" })
      sess.activeService = enum.Service.Balances
      sess.activeTicket = "ticket"

      local message = errors.errorHandler(sess, InterruptError:new())

      traces.write = origWrite
      assert.is_truthy(message:find("authorization %(SCA%)"))
      assert.are_equal("blob", LocalStorage["mock-conn"])
      assert.is_false(traceWritten)
    end)

    test("maps AccessExceededError to a manual-refresh message without side effects", function()
      local traces = require("yaxi.traces")
      local origWrite = traces.write
      local traceWritten = false
      traces.write = function()
        traceWritten = true
        return "trace-path"
      end

      LocalStorage["mock-conn"] = "blob"
      local sess = mockSession({ interactive = false, connectionData = "blob" })
      sess.activeService = enum.Service.Balances
      sess.activeTicket = "ticket"

      local message = errors.errorHandler(sess, AccessExceededError:new("server limit message"))

      traces.write = origWrite
      assert.is_truthy(message:find("automatic refresh limit"))
      assert.is_falsy(message:find("server limit message", 1, true))
      assert.are_equal("blob", LocalStorage["mock-conn"])
      assert.is_false(traceWritten)
    end)
  end)

  context("InitializeSession2", function()
    ---Patch `Session.new` to inject a mock session, run `InitializeSession2`
    ---with the given flag, then restore. Returns the injected session.
    ---@param sessionType MM.SessionType
    ---@param interactive boolean
    ---@return any session
    local function initWithMockSession(sessionType, interactive)
      local origNew = Session.new
      local injected
      ---@diagnostic disable-next-line: duplicate-set-field
      Session.new = function(_cls, conn)
        injected = mockSession({ interactive = nil, connectionData = nil })
        injected.sessionType = nil
        injected.connection = conn
        injected.connectionInfo = { id = "mock-conn", credentials = {} }
        return injected
      end
      local origCallAccounts = service.callAccounts
      local origMapToChallenge = interrupt.mapToChallenge
      service.callAccounts = function()
        return { kind = "obResponse" }
      end
      interrupt.mapToChallenge = function()
        return nil
      end

      InitializeSession2(ProtocolWebBanking, "YAXI Demo", 1, { "", "" }, interactive, {}, sessionType)

      ---@diagnostic disable-next-line: duplicate-set-field
      Session.new = origNew
      service.callAccounts = origCallAccounts
      interrupt.mapToChallenge = origMapToChallenge
      return injected
    end

    test("stores the interactive flag for refresh sessions", function()
      resetState()
      local sess = initWithMockSession("refresh", false)
      assert.is_false(sess.interactive)
    end)

    test("stores the interactive flag for new-account sessions", function()
      resetState()
      local sess = initWithMockSession("new account", true)
      assert.is_true(sess.interactive)
    end)
  end)
end)
