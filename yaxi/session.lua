-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- YAXI Session — State container for a single MoneyMoney session

---The `binary` alias is defined in `routex-client/result-types.lua`.

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local rc = require("routex-client")
local RoutexClient = rc.RoutexClient
local Result = rc.Result
local Dialog = rc.Dialog
local Redirect = rc.Redirect
local RedirectHandle = rc.RedirectHandle
local refresh = require("routex-client.refresh")
local RoutexRefreshClient = refresh.RoutexRefreshClient
local UserInSession = refresh.UserInSession

local TicketGenerator = require("yaxi.ticket").Generator
local MMHttpClient = require("yaxi.mm.http").MMHttpClient
local resultMod = require("yaxi.result")
local storage = require("yaxi.storage")

local YAXI_API_URL = "https://api.yaxi.tech"

---@class YAXI.MoneyMoney.Session.BalanceEntry
---@field balance number Primary balance amount
---@field currency string? Currency from the matched balance entries
---@field pendingBalance number? Pending balance amount

---`false` marks an account the bank's balances response did not deliver.
---@alias YAXI.MoneyMoney.Session.BalancesCache table<string, YAXI.MoneyMoney.Session.BalanceEntry|false>

---@class YAXI.MoneyMoney.Session
---@field apiKeySecret string Base64-encoded API key secret for JWT verification
---@field connection YAXI.MoneyMoney.Connection The bank connection this session operates on
---@field client YAXI.RoutexClient.RoutexClient `RoutexClient` instance for interactive API calls
---@field refreshClient YAXI.RoutexRefreshClient `RoutexRefreshClient` instance for non-interactive API calls
---@field interactive boolean? Whether MoneyMoney may prompt the user (from `InitializeSession2`)
---@field ticketGenerator YAXI.MoneyMoney.Ticket.Generator Generates signed YAXI service tickets
---@field credentials YAXI.RoutexClient.Credentials Credentials passed to each service call
---@field connectionInfo YAXI.RoutexClient.ConnectionInfo Metadata from `RoutexClient:info()` (credentials model, labels)
---@field dialog YAXI.RoutexClient.Dialog? Current `Dialog` interrupt (if any)
---@field redirect YAXI.RoutexClient.Redirect? Current `Redirect` interrupt (if any)
---@field result YAXI.RoutexClient.Result? Current `Result` (if service completed)
---@field private _resultData any? Decoded payload of the current result (see `resultData`)
---@field savedSession binary? Latest routex session token seen during this MoneyMoney session (for reuse across service calls)
---@field activeTicket string? YAXI ticket JWT for the current service call
---@field activeService YAXI.RoutexClient.Service? Current service name
---@field activeClient YAXI.RoutexClient.Core? Client that issued the current service call (used to fetch its trace on error)
---@field accountCatalog YAXI.MoneyMoney.AccountCatalog? Provider accounts indexed for the current bank access.
---@field balancesCache YAXI.MoneyMoney.Session.BalancesCache? Decoded balances keyed by account identity
---@field transactionsCache table<string, { from: integer, rows: MM.Transaction[] }>? Decoded transactions keyed by account identity
---@field providerAccounts YAXI.RoutexClient.Result.Account[]?
---@field completeAccountList boolean?
---@field rediscovery boolean? Whether setup already had saved data for this bank access.
---@field existingAccounts MM.Account[]? Accounts supplied by MoneyMoney before rediscovery.
---@field balanceRequests YAXI.MoneyMoney.Session.BalancesCache?
---@field transactionRequest { key: string, currency: string?, since: integer }?
---@field refreshKey string?
---@field sessionType MM.SessionType? MoneyMoney session type (e.g. `"refresh"`, `"new account"`)
---@field pendingVopWarning boolean? Set while a synthetic VoP warning is awaiting user confirmation in `SubmitPayment`
local Session = {}
Session.__index = Session

---Create a new `Session` for the given `Connection`.
---Initializes `RoutexClient`, `TicketGenerator`, loads `connectionData` from
---`LocalStorage`, and fetches `ConnectionInfo` via `RoutexClient:info()` (free call).
---@param connection YAXI.MoneyMoney.Connection
---@param apiKeyId string
---@param apiKeySecret string
---@param version number
---@return YAXI.MoneyMoney.Session
function Session:new(connection, apiKeyId, apiKeySecret, version)
  ---@type YAXI.MoneyMoney.Session
  local obj = setmetatable({}, self)

  obj.apiKeySecret = apiKeySecret
  obj.connection = connection
  local httpClient = MMHttpClient:new(version)
  obj.client = RoutexClient:new(YAXI_API_URL, httpClient)
  obj.client:setRedirectUri("https://service.moneymoney-app.com/1/redirect")
  obj.refreshClient = RoutexRefreshClient:new(YAXI_API_URL, httpClient)
  -- Signal the user's own connection as in-session so YAXI forwards its source IP to the
  -- bank, lifting the bank's limit on requests without a user in session.
  obj.refreshClient:setUserInSession(UserInSession.OnThisConnection)
  obj.ticketGenerator = TicketGenerator:new(apiKeyId, apiKeySecret)

  local connectionData = storage.getConnectionData(connection.id)
  log:debug("Session for %s (connectionData=%s)", connection.service, connectionData and "present" or "absent")

  -- Fetch `ConnectionInfo` (free call)
  local infoTicket = obj.ticketGenerator:accounts(MM.uuid())
  obj.connectionInfo = obj.client:info({
    ticket = infoTicket,
    connectionId = connection.id,
  })

  local model = obj.connectionInfo.credentials
  local credentialModel = model.full and "full" or model.userId and "userId" or "none"
  log:debug("Credentials model: %s", credentialModel)

  obj.credentials = {
    connectionId = obj.connectionInfo.id,
    connectionData = connectionData,
  }
  return obj
end

---Set credentials from the MoneyMoney login credentials based on
---the `ConnectionInfo.credentials` model (`full`, `userId`, or `none`).
---@param mmCredentials MM.LoginCredentials
function Session:setCredentials(mmCredentials)
  local model = self.connectionInfo.credentials
  if model.full then
    self.credentials.userId = mmCredentials[1]
    -- The password is always the last login dialog field
    if #mmCredentials > 1 then
      self.credentials.password = mmCredentials[#mmCredentials]
    end
  elseif model.userId then
    self.credentials.userId = mmCredentials[1]
  end
  -- `none`: no credentials needed
end

---Return the best available routex session token.
---Prefers the current result's session, falls back to the last seen session
---from a prior service call within this MoneyMoney session.
---@return binary?
function Session:routexSession()
  return (self.result and self.result.session) or self.savedSession
end

---Reset interrupt state (`dialog`, `redirect`, `result`, `pendingVopWarning`).
function Session:resetInterruptState()
  self.dialog = nil
  self.redirect = nil
  self.result = nil
  self._resultData = nil
  self.pendingVopWarning = nil
end

---Decoded payload of the completed service call.
---Interactive `Result`s wrap the payload in a JWT, which is decoded and
---verified on first access.
---@return any
function Session:resultData()
  if self._resultData == nil and self.result then
    self._resultData = resultMod.decodeResultData(self.result.jwt, self.apiKeySecret)
  end
  return self._resultData
end

---Whether reads can use the reusable consent carried by the refresh client.
---@return boolean
function Session:canRefresh()
  local data = self.credentials.connectionData
  return data ~= nil and data ~= ""
end

---Companion to `storeResponse` for `RoutexRefreshClient` responses, which
---carry the decoded payload directly (no JWT envelope, no interrupt branches).
---@param response YAXI.RoutexRefreshClient.Response|{ result: any }
function Session:storeRefreshResponse(response)
  self:resetInterruptState()
  self._resultData = response.result
  log:debug("Received refresh response for %s", self.activeService or "unknown")

  if response.connectionData then
    self.credentials.connectionData = response.connectionData
  end
  -- Keep the last seen session token if the response omits one; a subsequent
  -- interactive fallback may still want it.
  self.savedSession = response.session or self.savedSession
end

---Classify and store an `OBResponse` into the appropriate state field
---(`result`, `dialog`, or `redirect`). Updates `connectionData` when a `Result` arrives.
---@param obResponse YAXI.RoutexClient.OBResponse
function Session:storeResponse(obResponse)
  self:resetInterruptState()

  if obResponse:isInstanceOf(Result) then
    ---@cast obResponse YAXI.RoutexClient.Result
    self.result = obResponse
    log:debug("Received Result for %s", self.activeService or "unknown")
    if obResponse.connectionData then
      self.credentials.connectionData = obResponse.connectionData
    end
    self.savedSession = obResponse.session
  elseif obResponse:isInstanceOf(Dialog) then
    ---@cast obResponse YAXI.RoutexClient.Dialog
    self.dialog = obResponse
    log:debug("Received Dialog for %s", self.activeService or "unknown")
  elseif obResponse:isInstanceOf(Redirect) then
    ---@cast obResponse YAXI.RoutexClient.Redirect
    self.redirect = obResponse
    log:debug("Received Redirect for %s", self.activeService or "unknown")
  elseif obResponse:isInstanceOf(RedirectHandle) then
    error("Received RedirectHandle but expected Redirect. Ensure a redirect URI is configured.")
  else
    error(string.format("Unexpected OBResponse type: %s", type(obResponse)))
  end
end

---Persist `connectionData` to `LocalStorage` and clean up any stale session data.
function Session:persist()
  if self.credentials.connectionData then
    storage.setConnectionData(self.connection.id, self.credentials.connectionData)
    log:debug("Persisted connectionData for %s", self.connection.service)
  end

  -- Routex sessions are short-lived and must not be persisted across MoneyMoney
  -- sessions. Clear any stale session data that may have been saved by older versions.
  storage.clearSession(self.connection.id)
end

return Session
