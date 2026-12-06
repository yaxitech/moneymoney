-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Error handling for the YAXI MoneyMoney extension.

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local rc = require("routex-client")
local InvalidCredentialsError = rc.InvalidCredentialsError
local CanceledError = rc.CanceledError
local UnauthorizedError = rc.UnauthorizedError
local InterruptError = rc.InterruptError
local AccessExceededError = rc.AccessExceededError
local TicketError = rc.TicketError
local TicketErrorCode = rc.TicketErrorCode

local Service = require("yaxi.enum").Service
local storage = require("yaxi.storage")
local traces = require("yaxi.traces")

local M = {}

---Handle YAXI errors before returning them to MoneyMoney.
---Maps `RoutexClient.Error` subclasses to appropriate MoneyMoney responses.
---@param session YAXI.MoneyMoney.Session? Current session (may be nil)
---@param err any
---@return string
function M.errorHandler(session, err)
  if type(err) == "string" then
    return err
  end

  if type(err) ~= "table" or not err.isInstanceOf then
    local msg = type(err) == "table" and JSON():set(err):json() or tostring(err)
    log:error("Untyped error: %s", msg)
    return string.format("Err: %s", msg)
  end

  ---@type YAXI.RoutexClient.Error
  local yaxiErr = err
  ---@type string?
  local userMessage = (yaxiErr --[[@as table]])["userMessage"]

  if yaxiErr:isInstanceOf(InterruptError) then
    if
      session
      and session.connection.currencyAwareAccounts
      and (session.activeService == Service.Balances or session.activeService == Service.Transactions)
    then
      -- Accounts can remain accessible when a balance or transaction consent must be renewed.
      -- Clear the local consent so the next manual refresh can authorize once in Accounts.
      session.credentials.connectionData = nil
      storage.setConnectionData(session.connection.id, nil)
      return "YAXI requires renewed authorization for this data. Start a manual refresh to authorize the bank access."
    end
    -- Expected control flow, not a failure: a non-interactive refresh hit an
    -- SCA requirement. Keep `connectionData` and skip the trace; the next
    -- interactive session falls back to the interactive client automatically.
    return "Your bank requires authorization (SCA) to refresh this account. "
      .. "Please refresh the account manually in MoneyMoney."
  end

  if yaxiErr:isInstanceOf(AccessExceededError) then
    -- A background refresh hit the non-interactive refresh limit. Keep
    -- `connectionData` and skip the trace; a manual (interactive) refresh is
    -- not rate-limited.
    return "The automatic refresh limit has been reached. Please refresh the account manually in MoneyMoney."
  end

  if
    yaxiErr:isInstanceOf(TicketError)
    and (yaxiErr --[[@as YAXI.RoutexClient.Error.Ticket]]).code == TicketErrorCode.ExpiredKey
  then
    -- Skip the trace: fetching it would sign with the same expired key
    return "Your YAXI API key has expired. "
      .. "Please create a new key at https://hub.yaxi.tech and update yaxi-config.json."
  end

  -- Save trace for debugging (before early returns so trace is always captured)
  local tracePath = nil
  if session and session.activeService and session.activeTicket then
    tracePath = traces.write(session)
  end

  ---Append trace file path to a message, if available.
  ---@param msg string
  ---@return string
  local function withTrace(msg)
    if not tracePath then
      return msg
    end
    return string.format("%s\n\nEncrypted YAXI trace file:\n%s", msg, tracePath)
  end

  if yaxiErr:isInstanceOf(InvalidCredentialsError) then
    return LoginFailed
  end

  if yaxiErr:isInstanceOf(UnauthorizedError) then
    -- Clear stale connection data
    if session then
      log:debug("Clearing connectionData for %s due to %s", session.connection.service, yaxiErr.name)
      storage.setConnectionData(session.connection.id, nil)
      if session.connection.currencyAwareAccounts then
        session.credentials.connectionData = nil
      end
    end
    return withTrace(userMessage or yaxiErr.message or "Authorization expired. Please try again.")
  end

  if yaxiErr:isInstanceOf(CanceledError) then
    return withTrace(userMessage or yaxiErr.message)
  end

  -- All other errors with userMessage: prefer it
  if userMessage then
    return withTrace(userMessage)
  end

  return withTrace(string.format("%s: %s", yaxiErr.name, yaxiErr.message))
end

---Wrap a function in `xpcall` with the shared `errorHandler`.
---@param session YAXI.MoneyMoney.Session? Current session (may be nil during setup)
---@param fn function
---@param ... any
---@return any
function M.protected(session, fn, ...)
  local args = { ... }
  local _ok, result = xpcall(function()
    return fn(table.unpack(args))
  end, function(err)
    return M.errorHandler(session, err)
  end)
  return result
end

return M
