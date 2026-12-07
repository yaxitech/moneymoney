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

local Service = enum.Service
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
        for _, pt in ipairs(conn.paymentTypes) do
          paymentTypeSet[pt] = true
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

---Load the saved list once, without an Accounts request on a normal refresh.
---@param sess YAXI.MoneyMoney.Session
---@return YAXI.MoneyMoney.AccountCatalog
local function loadCatalog(sess)
  if not sess.accountCatalog then
    local rows, complete = storage.getProviderAccounts()
    sess.providerAccounts, sess.completeAccountList = rows, complete
    sess.accountCatalog = accountReference.catalog(rows)
  end
  return sess.accountCatalog
end

---@param sess YAXI.MoneyMoney.Session
---@param account MM.Account
---@return YAXI.MoneyMoney.ReferencedAccount?, string?
local function resolveAccount(sess, account)
  local catalog = loadCatalog(sess)
  local entry, reason = accountReference.lookupMoneyMoney(catalog, account)
  local iban, currency = accountReference.iban(account.iban), accountReference.currency(account.currency)
  local rows = assert(sess.providerAccounts)
  if entry and iban and currency and not entry.reference.currency then
    -- The provider omitted currency, but this existing account has it.
    for index, row in ipairs(rows) do
      if row == entry.source then
        local qualified = {} ---@type table<string, any>
        for key, value in pairs(row) do
          qualified[key] = value
        end
        qualified.currency = currency
        rows[index] = qualified --[[@as YAXI.RoutexClient.Result.Account]]
        break
      end
    end
  elseif not entry and not sess.completeAccountList and iban and reason == accountReference.absent then
    -- Older versions sometimes saved no list. Use the installed account's explicit IBAN
    -- and currency without borrowing metadata from another currency.
    rows[#rows + 1] = { iban = iban, currency = currency, capabilities = {} }
  else
    return entry, reason
  end
  sess.accountCatalog = accountReference.catalog(rows)
  return accountReference.lookupMoneyMoney(sess.accountCatalog, account)
end

---@param sess YAXI.MoneyMoney.Session
---@param entry YAXI.MoneyMoney.ReferencedAccount
---@param since MM.Timestamp?
---@return MM.Timestamp
local function clampSince(sess, entry, since)
  if (not since or since == 0) and sess:canRefresh() then
    return os.time() - LAST_REFRESH_MAX_AGE_DAYS * 86400
  end
  if sess.sessionType ~= "refresh" or not since then
    return since or 0
  end
  local history = storage.getLastRefresh()
  local lastRefresh = history[entry.key]
  local iban = accountReference.iban(entry.source.iban)
  local catalog = assert(sess.accountCatalog)
  for _, alias in ipairs({
    { iban = iban, currency = entry.reference.currency },
    { number = entry.source.number, currency = entry.reference.currency },
  }) do
    local key = accountReference.key(alias)
    if key and history[key] and accountReference.lookup(catalog, alias) == entry then
      lastRefresh = math.max(lastRefresh or 0, history[key])
    end
  end
  if not lastRefresh and iban and accountReference.lookup(catalog, { iban = iban }) == entry then
    for _, oldReference in ipairs(storage.getAccounts() or {}) do
      if
        accountReference.key(oldReference) == accountReference.key({ iban = iban, currency = entry.reference.currency })
      then
        lastRefresh = history[iban]
        break
      end
    end
  end
  if not lastRefresh or since >= lastRefresh - LAST_REFRESH_MAX_AGE_DAYS * 86400 then
    return since
  end
  MM.printStatus(string.format("Limiting transaction history to %d days.", LAST_REFRESH_MAX_AGE_DAYS))
  return os.time() - LAST_REFRESH_MAX_AGE_DAYS * 86400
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
  MM.printStatus(string.format("Fetching balances for %s…", accountName or reference.currency or "account"))
  local refs, batch = {}, {}
  for _, entry in ipairs(assert(sess.accountCatalog).accounts) do
    if not sess.balancesCache or sess.balancesCache[entry.key] == nil then
      refs[#refs + 1], batch[entry.key] = entry.reference, false
    end
  end
  sess.balanceRequests = batch
  local obResponse = service.callBalances(sess, refs)
  if obResponse then
    local challenge = interrupt.mapToChallenge(sess, obResponse)
    if challenge then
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
  local balance = sess.balancesCache and sess.balancesCache[accountKey]
  if not balance then
    error("The bank did not provide an unambiguous balance for this account and currency.", 0)
  end
  local cached = sess.transactionsCache and sess.transactionsCache[accountKey]
  if cached and cached.from <= since then
    return nil
  end
  MM.printStatus(string.format("Fetching transactions for %s…", accountName or reference.currency or "account"))
  local currency = reference.currency or balance.currency
  sess.transactionRequest = { key = accountKey, currency = currency, since = since }
  local obResponse =
    service.callTransactions(sess, { iban = reference.iban, number = reference.number, currency = currency }, since)
  if obResponse then
    local challenge = interrupt.mapToChallenge(sess, obResponse)
    if challenge then
      return challenge
    end
  end
  result.cacheTransactions(sess, sess:resultData())
  return nil
end

---Build the final refresh response and record the last-refresh timestamp.
---@param sess YAXI.MoneyMoney.Session
---@param accountKey string
---@param paymentTypes MM.PaymentTypeConst[]? Per-account payment types reported in the response
---@return MM.RefreshAccountResponse
local function finishRefresh(sess, accountKey, paymentTypes)
  local response = result.buildRefreshResponse(sess, accountKey, paymentTypes)
  local lastRefresh = storage.getLastRefresh()
  lastRefresh[accountKey] = os.time()
  storage.setLastRefresh(lastRefresh)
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
  local accounts = sess:resultData()
  assert(type(accounts) == "table", "YAXI did not return an account list.")
  local catalog = accountReference.catalog(accounts)
  sess.providerAccounts, sess.accountCatalog, sess.completeAccountList = accounts, catalog, true
  if sess.sessionType == "refresh" then
    storage.setProviderAccounts(accounts)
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
      local needsAccounts = sessionType == "new account"
      local hasConsent = sess:canRefresh()
      if needsAccounts then
        local priorRows = storage.getProviderAccounts()
        -- Consent can persist from setup before any accounts were offered to MoneyMoney.
        sess.rediscovery = #priorRows > 0 or storage.hasLegacyAccountKeys()
      elseif sessionType == "refresh" then
        loadCatalog(sess)
        if sess.completeAccountList then
          needsAccounts = interactive and not hasConsent
        elseif storage.hasLegacyAccountKeys() then
          needsAccounts = interactive or hasConsent
        else
          needsAccounts = hasConsent and #assert(sess.providerAccounts) == 0
        end
      end
      if needsAccounts then
        MM.printStatus("Fetching accounts…")
        return finishAccounts(sess, service.callAccounts(sess))
      end
    elseif session and session.activeService == Service.Accounts and (session.dialog or session.redirect) then
      assert(session.connection == conn, "No active session for this connection")
      local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
      return finishAccounts(session, obResponse)
    end
    return nil
  end)
end

function YAXI.ListAccounts(_knownAccounts)
  logCall("ListAccounts")
  return protected(function()
    if not session or not session.completeAccountList then
      return "The session initialization did not produce a valid list of accounts"
    end
    -- MoneyMoney supplies knownAccounts for FinTS only. Web Banking uses MapAccount.
    if session.rediscovery and not session.existingAccounts then
      return "MoneyMoney did not supply the existing accounts for rediscovery. Their identities could not be verified."
    end
    local catalog = assert(session.accountCatalog)
    if catalog.ambiguous > 0 then
      MM.printStatus("Some accounts have no unambiguous identifier in the YAXI account list.")
    end
    local accounts = accountMapping.discover(catalog, session.existingAccounts or {}, session.connection)
    storage.setProviderAccounts(assert(session.providerAccounts))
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
    local entry, reason = resolveAccount(session, account)
    if not entry then
      return reason
    end
    local accountKey, reference = entry.key, entry.reference
    since = clampSince(session, entry, since)
    local paymentTypes = reference.number and {} or accountMapping.derivePaymentTypes(entry.source, session.connection)

    if step == 1 or not step then
      session.balanceRequests, session.transactionRequest = nil, nil
      session.refreshKey = accountKey
      local challenge = fetchBalances(session, accountKey, reference, account.name)
        or fetchTransactions(session, accountKey, reference, since or 0, account.name)
      return challenge or finishRefresh(session, accountKey, paymentTypes)
    end

    -- A response to a challenge belongs to the original account and requested range.
    assert(session.refreshKey == accountKey, "The refresh challenge belongs to another account.")
    local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
    local challenge = interrupt.mapToChallenge(session, obResponse)
    if challenge then
      return challenge
    end

    -- Cache the completed phase's result
    if session.balanceRequests then
      result.cacheBalances(session, session:resultData())
    elseif session.transactionRequest then
      result.cacheTransactions(session, session:resultData())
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
    local entry = resolveAccount(session, account)
    if not entry then
      return nil
    end
    local iban = accountReference.iban(entry.source.iban)
    if
      not iban
      or accountReference.lookup(assert(session.accountCatalog), {
          iban = iban,
          currency = entry.reference.currency,
        })
        ~= entry
    then
      return nil
    end

    local obResponse = service.callStandingOrders(session, iban, entry.reference.currency)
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

    local entry = accountReference.lookupMoneyMoney(loadCatalog(session), account)
    if entry and entry.reference.number then
      return PAYMENTS_DISABLED
    end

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
  return protected(function()
    if not session then
      return nil
    end
    session.existingAccounts = session.existingAccounts or {}
    table.insert(session.existingAccounts, account)
    local entry = accountReference.lookupMoneyMoney(loadCatalog(session), account)
    if entry then
      return accountMapping.updateAccount(account, session.connection:mapAccount(entry.source))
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
