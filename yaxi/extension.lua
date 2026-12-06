-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local manifest = require("yaxi.manifest")

local base64 = require("routex-client.util.base64")

local Connection = require("yaxi.connections")
local Session = require("yaxi.session")
local accountMapping = require("yaxi.mapping.account")
local accountReference = require("yaxi.account_reference")
local enum = require("yaxi.enum")
local storage = require("yaxi.storage")
local util = require("yaxi.util")

local Phase = enum.Phase
local VopMode = enum.VopMode
---Maximum number of days that `RefreshAccount` may look back beyond the last
---successful refresh. If `since` is older than `lastRefresh - LAST_REFRESH_MAX_AGE_DAYS`,
---it is clamped to `today - LAST_REFRESH_MAX_AGE_DAYS`.
local LAST_REFRESH_MAX_AGE_DAYS = 89

---Warning shown before submitting a transfer to a bank without native Verification of Payee support.
local VOP_WARNING = "This bank does not support Verification of Payee (VoP). "
  .. "Please verify the recipient's name and IBAN yourself before authorizing the transfer.\n\n"
  .. "This warning can be disabled via the suppressVopWarning configuration option."
local PAYMENTS_DISABLED = "Payments are disabled for this bank connection."
local demoConnection = require("yaxi.connections.demo")
local errors = require("yaxi.errors")
local interrupt = require("yaxi.interrupt")
local result = require("yaxi.result")
local service = require("yaxi.service")
local ticketMod = require("yaxi.ticket")

--region State

---@class YAXI.MoneyMoney.Extension : MM.WebBankingExtension
local YAXI = {}

---@type string
local YAXI_API_KEY_ID
---@type string
local YAXI_API_KEY_SECRET

---@type boolean
local YAXI_SUPPRESS_VOP_WARNING = false

---@type YAXI.MoneyMoney.Session?
local session = nil

--endregion State

--region Setup

---Check whether the YAXI API key is configured.
---@return boolean
local function hasApiKey()
  return YAXI_API_KEY_ID ~= nil and YAXI_API_KEY_ID ~= "" and YAXI_API_KEY_SECRET ~= nil and YAXI_API_KEY_SECRET ~= ""
end

---Check whether the configured API key is an integration/test key.
---@return boolean
local function isIntegrationKey()
  if not YAXI_API_KEY_ID then
    return false
  end
  return YAXI_API_KEY_ID:match("^api%-key%-integration") ~= nil or YAXI_API_KEY_ID:match("^test") ~= nil
end

---Register the extension with MoneyMoney.
---Services are filtered based on the configured API key:
---no key → no services; integration/test key → includes demo; production key → excludes demo.
local function register()
  local serviceNames = {}
  ---@type table<MM.PaymentTypeConst, true>
  local paymentTypeSet = {}
  if not hasApiKey() then
    error("No YAXI API key configured. No bank services will be available.")
  else
    local isDemoKey = isIntegrationKey()
    for name, conn in pairs(Connection.registry) do
      if name ~= demoConnection.service or isDemoKey then
        serviceNames[#serviceNames + 1] = name
        if conn:allowsPayments() then
          for _, pt in ipairs(conn.paymentTypes) do
            paymentTypeSet[pt] = true
          end
        end
      end
    end
  end

  local paymentTypes = {}
  for pt in pairs(paymentTypeSet) do
    paymentTypes[#paymentTypes + 1] = pt
  end

  WebBanking({
    version = manifest.version,
    description = manifest.description,
    services = serviceNames,
    url = manifest.url,
    paymentTypes = paymentTypes,
  })
end

---Initialize the extension with API key credentials and register with MoneyMoney.
---@param config { apiKeyId: string, apiKeySecret: string, suppressVopWarning: boolean? }
function YAXI.setup(config)
  local id = config.apiKeyId
  local secret = config.apiKeySecret
  if id and id ~= "" and not id:match("^api%-key%-") then
    log:warn("API key ID has unexpected format: %s", id)
  end
  if secret and secret ~= "" then
    local decoded = base64.decode(secret)
    if not decoded or #decoded == 0 then
      log:warn("API key secret does not appear to be valid Base64")
    end
  end
  YAXI_API_KEY_ID = id
  YAXI_API_KEY_SECRET = secret
  YAXI_SUPPRESS_VOP_WARNING = config.suppressVopWarning or false

  register()
end

--endregion Setup

--region Helpers

local REDACTED_KEYS = {
  credentials = true,
  tan = true,
}

---Build a debug log line like `"FnName(a=1, b={...})"` from named arguments.
---@param name string
---@param ... any Alternating key, value pairs
local function logCall(name, ...)
  if log.level ~= "DEBUG" then
    return
  end
  local args = { ... }
  local parts = {}
  for i = 1, #args, 2 do
    local key = args[i]
    local value = REDACTED_KEYS[key] and "***" or util.fmt(args[i + 1])
    parts[#parts + 1] = string.format("%s=%s", key, value)
  end
  log:debug("%s(%s)", name, table.concat(parts, ", "))
end

---Shorthand for `errors.protected` bound to the module-level `session`.
---@param fn function
---@param ... any
---@return any
local function protected(fn, ...)
  return errors.protected(session, fn, ...)
end

---Persist the current time for the account we actually refreshed.
---@param accountKey string
local function recordLastRefresh(accountKey)
  local byKey = storage.getLastRefresh()
  byKey[accountKey] = os.time()
  storage.setLastRefresh(byKey)
end

---Clamp `since` to prevent overly broad date ranges on recurring refreshes.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param since MM.Timestamp?
---@return MM.Timestamp?
local function clampSince(sess, accountKey, since)
  if sess.accountCatalog and (not since or since == 0) then
    return os.time() - LAST_REFRESH_MAX_AGE_DAYS * 86400
  end
  if sess.sessionType ~= "refresh" or not since then
    return since
  end
  local lastRefresh = storage.getLastRefresh()[accountKey] ---@type integer?
  if not lastRefresh then
    return since
  end
  local maxAgeSince = lastRefresh - LAST_REFRESH_MAX_AGE_DAYS * 86400
  if since >= maxAgeSince then
    return since
  end
  local clamped = os.time() - LAST_REFRESH_MAX_AGE_DAYS * 86400
  log:info(
    "Clamping account history from %s to %s (last refresh %s, max age %d days)",
    os.date("%Y-%m-%d", since),
    os.date("%Y-%m-%d", clamped),
    os.date("%Y-%m-%d", lastRefresh),
    LAST_REFRESH_MAX_AGE_DAYS
  )
  MM.printStatus(string.format("Limiting transaction history to %d days.", LAST_REFRESH_MAX_AGE_DAYS))
  return clamped
end

---Fetch balances for all accounts if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param reference YAXI.RoutexClient.AccountReference
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchBalances(sess, accountKey, reference, accountName)
  -- `false` marks an account the bank did not deliver; do not re-fetch it
  if sess.balancesCache and sess.balancesCache[accountKey] ~= nil then
    return nil
  end
  local label = (sess.accountCatalog and reference.currency) or accountName or reference.currency or "account"
  MM.printStatus(string.format("Fetching balances for %s…", label))
  local accountRefs = sess.accountCatalog and sess.accountCatalog.references or storage.getAccounts() or { reference }
  local obResponse = service.callBalances(sess, accountRefs)
  if obResponse then
    local challenge = interrupt.mapToChallenge(sess, obResponse)
    if challenge then
      sess.phase = Phase.Balances
      return challenge
    end
  end
  result.cacheBalances(sess, sess:resultData())
  return nil
end

---Fetch transactions for a single account if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param reference YAXI.RoutexClient.AccountReference
---@param since integer
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchTransactions(sess, accountKey, reference, since, accountName)
  if sess.transactionsCache and sess.transactionsCache[accountKey] then
    local cachedSince = sess.transactionSince and sess.transactionSince[accountKey]
    if not sess.accountCatalog or (cachedSince and cachedSince <= since) then
      return nil
    end
  end
  local label = (sess.accountCatalog and reference.currency) or accountName or reference.currency or "account"
  MM.printStatus(string.format("Fetching transactions for %s…", label))
  local obResponse = service.callTransactions(sess, reference, since)
  if obResponse then
    local challenge = interrupt.mapToChallenge(sess, obResponse)
    if challenge then
      sess.phase = Phase.Transactions
      return challenge
    end
  end
  result.cacheTransactions(sess, accountKey, sess:resultData(), sess.accountCatalog and reference.currency)
  if sess.accountCatalog then
    sess.transactionSince = sess.transactionSince or {}
    sess.transactionSince[accountKey] = since
  end
  return nil
end

---Build the final refresh response and record the last-refresh timestamp.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param paymentTypes MM.PaymentTypeConst[]? Per-account payment types reported in the response
---@return MM.RefreshAccountResponse
local function finishRefresh(sess, accountKey, paymentTypes)
  local response = result.buildRefreshResponse(sess, accountKey, paymentTypes)
  recordLastRefresh(accountKey)
  return response
end

---Process the Accounts response from either YAXI client.
---@param sess YAXI.MoneyMoney.Session
---@param response YAXI.RoutexClient.OBResponse?
---@return MM.SessionChallenge?
local function finishAccounts(sess, response)
  if response then
    local challenge = interrupt.mapToChallenge(sess, response)
    if challenge then
      return challenge
    end
  end
  if sess.connection.currencyAwareAccounts then
    local accounts = sess:resultData()
    assert(type(accounts) == "table", "YAXI did not return an account list.")
    local catalog = accountReference.catalog(accounts, storage.getPreferredAccountReferences())
    sess.accountCatalog = catalog
    storage.rememberAccountReferences(catalog)
  end
  return nil
end

--endregion Helpers

--region Callbacks

function YAXI.SupportsBank(protocol, bankCode, _fetchStatements, _fetchScheduledPayments, isPaymentSession)
  logCall("SupportsBank", "protocol", protocol, "bankCode", bankCode, "isPaymentSession", isPaymentSession)

  if protocol ~= ProtocolWebBanking then
    return false
  end
  local conn = Connection.registry[bankCode]
  if not conn or (isPaymentSession and not conn:allowsPayments()) then
    return false
  end
  ---@type MM.SupportsBankResponse
  return {
    url = conn.url,
    since = conn.since,
  }
end

function YAXI.InitializeSession2(protocol, bankCode, step, credentials, interactive, tanMethods, sessionType)
  local conn = Connection.registry[bankCode]
  if conn and sessionType == "payment" and not conn:allowsPayments() then
    session = nil
    return PAYMENTS_DISABLED
  end
  logCall(
    "InitializeSession2",
    "protocol",
    protocol,
    "bankCode",
    bankCode,
    "step",
    step,
    "credentials",
    credentials,
    "interactive",
    interactive,
    "tanMethods",
    tanMethods,
    "sessionType",
    sessionType
  )
  if step == 1 and not hasApiKey() then
    return "YAXI API key not configured. Get your free key at https://hub.yaxi.tech"
  end

  return protected(function()
    if step == 1 then
      local bank = conn or error("Unsupported bank: " .. bankCode)
      local sess = Session:new(bank, YAXI_API_KEY_ID, YAXI_API_KEY_SECRET, manifest.version)
      session = sess
      sess.sessionType = sessionType
      sess.interactive = interactive
      sess:setCredentials(credentials --[[@as MM.LoginCredentials]])
      if sessionType == "new account" or (bank.currencyAwareAccounts and sessionType == "refresh") then
        MM.printStatus("Fetching accounts…")
        return finishAccounts(sess, service.callAccounts(sess))
      end
    elseif sessionType == "new account" or (conn and conn.currencyAwareAccounts and sessionType == "refresh") then
      assert(session, "No active session")
      if session.connection.currencyAwareAccounts then
        assert(session.connection == conn, "No active session for this connection")
      end
      local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
      return finishAccounts(session, obResponse)
    end
    return nil
  end)
end

function YAXI.ListAccounts(knownAccounts)
  logCall("ListAccounts", "knownAccounts", knownAccounts)
  return protected(function()
    if session and session.accountCatalog then
      local catalog = session.accountCatalog
      local accounts = {}
      if catalog.ambiguous > 0 then
        MM.printStatus(
          "Some accounts could not be listed because YAXI provided no unique identifier for their currency."
        )
      end
      if catalog.terminated > 0 then
        MM.printStatus("Accounts explicitly marked terminated by YAXI were excluded.")
      end
      for _, entry in ipairs(catalog.accounts) do
        accounts[#accounts + 1] = accountMapping.mapReferencedAccount(entry, session.connection)
      end
      if #accounts == 0 then
        return "YAXI did not provide any open accounts with an unambiguous identifier and currency."
      end
      return accounts
    end
    if not session or not session.result then
      return "The session initialization did not produce a valid list of accounts"
    end

    local yaxiAccounts = session:resultData()
    ---@type MM.Account[]
    local accounts = {}
    ---@type YAXI.RoutexClient.AccountReference[]
    local accountRefs = {}
    ---@type table<string, YAXI.RoutexClient.Result.Account>
    local yaxiAccountsByIban = {}

    for _, yaxiAccount in ipairs(yaxiAccounts or {}) do
      local ok, mapped = pcall(session.connection.mapAccount, session.connection, yaxiAccount)
      if ok and mapped then
        table.insert(accounts, mapped)
        if mapped.iban then
          table.insert(accountRefs, {
            iban = mapped.iban,
            currency = mapped.currency,
          })
          yaxiAccountsByIban[mapped.iban] = yaxiAccount
        end
      else
        log:warn("Failed to map account: %s", tostring(mapped))
      end
    end
    log:debug("Mapped %d accounts", #accounts)

    -- Persist YAXI account data for MapAccount and bulk balance fetching
    storage.setAccounts(accountRefs)
    storage.setAccountsData(yaxiAccountsByIban)

    return accounts
  end)
end

---@return MM.RefreshAccountResponse|MM.SessionChallenge|MM.ErrorMessage
function YAXI.RefreshAccount(account, since, isKnownTransactionId, step, credentials)
  logCall(
    "RefreshAccount",
    "account",
    account,
    "since",
    since,
    "isKnownTransactionId",
    isKnownTransactionId,
    "step",
    step,
    "credentials",
    credentials
  )
  return protected(function()
    assert(session, "No active session")
    local accountKey, reference, accountData
    if session.connection.currencyAwareAccounts then
      local catalog = assert(session.accountCatalog, "A current YAXI account list is required.")
      local entry, reason = accountReference.lookupMoneyMoney(catalog, account)
      if not entry then
        return reason
      end
      accountKey, reference, accountData = entry.key, entry.reference, entry.source
    else
      accountKey = assert(account.iban, "Account has no IBAN")
      reference = { iban = accountKey, currency = account.currency }
      accountData = storage.getAccountsData()[accountKey]
    end
    since = clampSince(session, accountKey, since)
    local paymentTypes = accountMapping.derivePaymentTypes(accountData, session.connection)

    if step == 1 or not step then
      local challenge = fetchBalances(session, accountKey, reference, account.name)
        or fetchTransactions(session, accountKey, reference, since or 0, account.name)
      return challenge or finishRefresh(session, accountKey, paymentTypes)
    end

    -- step > 1: respond to interrupt
    local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
    local challenge = interrupt.mapToChallenge(session, obResponse)
    if challenge then
      return challenge
    end

    -- Cache the completed phase's result
    if session.phase == Phase.Balances then
      result.cacheBalances(session, session:resultData())
    elseif session.phase == Phase.Transactions then
      result.cacheTransactions(session, accountKey, session:resultData(), session.accountCatalog and reference.currency)
    end

    -- Continue with remaining phases
    challenge = fetchBalances(session, accountKey, reference, account.name)
      or fetchTransactions(session, accountKey, reference, since or 0, account.name)
    return challenge or finishRefresh(session, accountKey, paymentTypes)
  end)
end

function YAXI.FetchScheduledPayments(account)
  logCall("FetchScheduledPayments", "account", account)
  return protected(function()
    assert(session, "No active session")

    -- Returning `nil` keeps the scheduled payments MoneyMoney already knows
    if not session.connection.standingOrders or not session.credentials.connectionData then
      return nil
    end
    local iban = assert(account.iban, "Account has no IBAN")

    local obResponse = service.callStandingOrders(session, iban, account.currency)
    if not obResponse then
      return nil
    end
    session:storeResponse(obResponse)
    return result.buildScheduledPaymentsResponse(session:resultData())
  end)
end

function YAXI.GetTanMethods(account)
  logCall("GetTanMethods", "account", account)
  return protected(function()
    for _, conn in pairs(Connection.registry) do
      local bankInfo = BankInfo(account.bankCode or "")
      if conn:allowsPayments() and (bankInfo and bankInfo.bic == conn.bic or conn.bic == account.bic) then
        return conn:getEffectiveTanMethods()
      end
    end

    error(string.format("No connection found for BIC %s", account.bic))
  end)
end

function YAXI.SubmitPayment(step, account, payment, tanMethod, credentials)
  if session and not session.connection:allowsPayments() then
    return PAYMENTS_DISABLED
  end
  logCall(
    "SubmitPayment",
    "step",
    step,
    "account",
    account,
    "payment",
    payment,
    "tanMethod",
    tanMethod,
    "credentials",
    credentials
  )
  return protected(function()
    assert(session, "No active session")

    if step == 1 then
      session:resetInterruptState()

      -- Banks without native VoP get a synthetic confirmation BEFORE `callTransfer`,
      -- so the user can still verify (and abort) while no transfer is in flight.
      -- The `vop` field gates: MoneyMoney shows its payee verification sheet
      -- and continues only once the user confirms; `poll` plays no role here.
      if session.connection.vop == VopMode.None and not YAXI_SUPPRESS_VOP_WARNING then
        session.pendingVopWarning = true
        return {
          status = "pending",
          challenge = VOP_WARNING,
          poll = true,
          vop = VOP_WARNING,
        }
      end
    end

    if session.pendingVopWarning then
      session.pendingVopWarning = nil
      MM.printStatus("Submitting transfer…")
      local obResponse = service.callTransfer(session, account, payment, payment.type or PaymentTypeTransfer)
      return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
    end

    if step == 1 then
      MM.printStatus("Submitting transfer…")
      local obResponse = service.callTransfer(session, account, payment, payment.type or PaymentTypeTransfer)
      return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
    end

    if session.result then
      local ticketId = session.activeTicket and ticketMod.getId(session.activeTicket) or nil
      return { status = "accepted", orderId = ticketId }
    end
    local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
    return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
  end)
end

function YAXI.MapAccount(account)
  -- Keep the original persistent MoneyMoney fields when updating an existing account.
  if session and session.connection.currencyAwareAccounts then
    return account
  end
  logCall("MapAccount", "account", account)
  return protected(function()
    if not session then
      return nil
    end

    -- Re-map from stored YAXI account data if available
    local iban = account.iban
    local yaxiAccount = iban and storage.getAccountsData()[iban]
    if yaxiAccount then
      return session.connection:mapAccount(yaxiAccount)
    end

    return nil
  end)
end

function YAXI.EndSession()
  logCall("EndSession")
  if session then
    session:persist()
  end

  local name = session and session.connection.service or "unknown"
  local stats = service.getUsageStats()
  log:info(
    "%s usage this month so far: %d total (accounts=%d, balances=%d, transactions=%d, standingOrders=%d, transfer=%d)",
    name,
    stats.total,
    stats.accounts,
    stats.balances,
    stats.transactions,
    stats.standingOrders,
    stats.transfer
  )
end

--endregion Callbacks

--region Exports

SupportsBank = YAXI.SupportsBank
InitializeSession2 = YAXI.InitializeSession2
ListAccounts = YAXI.ListAccounts
RefreshAccount = YAXI.RefreshAccount
FetchScheduledPayments = YAXI.FetchScheduledPayments
GetTanMethods = YAXI.GetTanMethods
MapAccount = YAXI.MapAccount
SubmitPayment = YAXI.SubmitPayment
EndSession = YAXI.EndSession

return YAXI

--endregion Exports
