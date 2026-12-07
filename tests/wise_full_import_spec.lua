-- SPDX-License-Identifier: MIT

-- All banking values and authentication data below are synthetic test fixtures.
dofile("tests/mm_env.lua")

local Session = require("yaxi.session")
local accountReference = require("yaxi.account_reference")
local base64 = require("routex-client.util.base64")
local check = require("luassert")
local extension = require("yaxi.extension")
local http = require("routex-client.http")
local json = require("routex-client.vendor.json")
local jwt = require("routex-client.jwt")
local routexClient = require("routex-client").RoutexClient --[[@as table]]
local refreshClient = require("routex-client.refresh").RoutexRefreshClient --[[@as table]]
local service = require("yaxi.service")
local storage = require("yaxi.storage")

local BANK = "YAXI Wise"
local SHARED_IBAN = "GB00000000000000000001"
local EUR_IBAN = "BE00000000000001"
local KEY = "offline-test-secret"
local SINCE = os.time() - 30 * 86400
local WISE_ID = "connection-573e9be6-4c1c-4ac4-b4e6-83a0f1dc8057"

local function fixtureAccounts()
  return {
    { iban = SHARED_IBAN, currency = "CHF", number = "008100", status = "Available" },
    { iban = EUR_IBAN, currency = "EUR", number = "251641" },
    { number = "004821", currency = "AUD", status = "Available" },
    { number = "004821", currency = "CAD" },
    { iban = SHARED_IBAN, currency = "GBP" },
    { iban = "PL00000000000000000000000002", currency = "PLN" },
    { number = "004822", currency = "USD" },
    { number = "004824", currency = "SGD", status = "Terminated" },
  }
end

local function response(body)
  return http.Response:new(200, {}, json.encode(body))
end

local function identityKey(ref)
  return assert(accountReference.key(ref))
end

local function booked(currency, id, purpose, amount)
  return {
    amount = { amount = amount, currency = currency },
    transactionId = id,
    bookingDate = "2025-02-10",
    valueDate = "2025-02-11",
    remittanceInformation = purpose,
    status = "Booked",
  }
end

context("Wise currency account identity", function()
  test("keeps shared IBANs and numbers separate by currency", function()
    local catalog = accountReference.catalog(fixtureAccounts())
    check.are.equal(7, #catalog.accounts)
    for _, currency in ipairs({ "CHF", "GBP" }) do
      local account = assert(accountReference.lookup(catalog, { iban = SHARED_IBAN, currency = currency }))
      check.are.equal("iban:" .. currency .. ":" .. SHARED_IBAN, account.key)
    end
    for _, currency in ipairs({ "AUD", "CAD" }) do
      local account = assert(accountReference.lookup(catalog, { number = "004821", currency = currency }))
      check.are.equal("number:" .. currency .. ":004821", account.key)
    end
    local _, reason = accountReference.lookup(catalog, { number = "004824", currency = "SGD" })
    check.matches("terminated", assert(reason))
  end)

  test("uses distinct provider numbers when IBAN and currency both collide", function()
    local catalog = accountReference.catalog({
      { iban = SHARED_IBAN, currency = "GBP", number = "010001" },
      { iban = "gb00 000000000000000001", currency = "GBP", number = "010002" },
      { number = "010003", currency = "AUD" },
      { number = "01 0003", currency = "AUD" },
      { number = "010004" },
    })
    check.are.equal(4, #catalog.accounts)
    check.are.equal(1, catalog.ambiguous)
    local first = assert(accountReference.lookupMoneyMoney(catalog, {
      iban = SHARED_IBAN,
      accountNumber = "010001",
      currency = "GBP",
      subAccount = "GBP",
    }))
    check.are.same({ number = "010001", currency = "GBP" }, first.reference)
    local ambiguous, reason = accountReference.lookupMoneyMoney(catalog, { iban = SHARED_IBAN, currency = "GBP" })
    check.is_nil(ambiguous)
    check.matches("ambiguous", assert(reason))
  end)

  test("resolves the installed account number when the provider later supplies an IBAN", function()
    local accounts = { { number = "00042", currency = "USD", iban = "US00000042" } }
    local catalog = accountReference.catalog(accounts)
    check.are.same({ iban = "US00000042", currency = "USD" }, assert(catalog.accounts[1]).reference)
    local account = assert(accountReference.lookupMoneyMoney(catalog, { accountNumber = "00042", currency = "USD" }))
    check.are.equal("iban:USD:US00000042", account.key)
  end)

  test("matches a unique legacy IBAN without currency and rejects an unavailable alias", function()
    local catalog = accountReference.catalog({
      { iban = SHARED_IBAN, number = "00042" },
      { iban = EUR_IBAN, status = "Blocked" },
    })
    local entry = assert(accountReference.lookupMoneyMoney(catalog, { iban = SHARED_IBAN, accountNumber = "00042" }))
    check.are.same({ iban = SHARED_IBAN }, entry.reference)
    check.is_nil(accountReference.lookupMoneyMoney(catalog, { iban = EUR_IBAN, currency = "EUR" }))
    check.is_nil(accountReference.lookupMoneyMoney(catalog, { accountNumber = "unknown", currency = "GBP" }))
  end)

  test("rejects identities assembled from different provider accounts", function()
    local catalog = accountReference.catalog({
      { iban = SHARED_IBAN, currency = "EUR" },
      { iban = EUR_IBAN, number = "00043", currency = "EUR" },
    })
    local wrong = accountReference.lookupMoneyMoney(catalog, {
      iban = SHARED_IBAN,
      accountNumber = "00043",
      currency = "EUR",
    })
    check.is_nil(wrong)
  end)
end)

context("Wise full import through MoneyMoney callbacks", function()
  local originalInfo, originalRequest, originalRedirect, originalRefresh
  local accounts = {} ---@type YAXI.RoutexClient.Result.Account[]
  local requests = {} ---@type { endpoint: string, data: table, claim: table? }[]
  local transactions = {} ---@type table<string, table[]>
  local overrides = {} ---@type { missingAccounts: table[]?, balanceAuthorizationRequired: boolean? }
  local balances = {} ---@type table[]
  local newConsent = ""

  local function initialize(sessionType, step, credentials, bank)
    return InitializeSession2(ProtocolWebBanking, bank or BANK, step or 1, credentials or {}, true, {}, sessionType)
  end

  local function initializeWithConsent(sessionType, bank)
    local challenge = initialize(sessionType, nil, nil, bank)
    assert(type(challenge) == "table")
    check.are.equal("sample-state", challenge.state)
    check.is_nil(initialize(sessionType, 2, { "sample-code", "", false }, bank))
  end

  local function receivedAccounts()
    local mapped = {}
    local list = ListAccounts({})
    assert(type(list) == "table")
    for _, account in ipairs(list) do
      mapped[assert(account.currency)] = account
    end
    return mapped, list
  end

  local function refresh(account, since)
    return RefreshAccount(account, since or SINCE, function()
      return nil
    end, 1, {})
  end

  local function refreshed(account, since)
    local value = refresh(account, since)
    assert(type(value) == "table" and value.transactions, tostring(value))
    return value --[[@as MM.RefreshAccountResponse]]
  end

  local function rejected(account)
    local value = refresh(account)
    assert(type(value) == "string")
    return value
  end

  before_each(function()
    for key in pairs(LocalStorage) do
      LocalStorage[key] = nil
    end
    accounts = fixtureAccounts()
    requests, transactions, overrides = {}, {}, {}
    newConsent = "first-consent"
    balances = {
      {
        account = { iban = SHARED_IBAN },
        balances = {
          { amount = "101.21", currency = "CHF", balanceType = "Booked" },
          { amount = "59.20", currency = "GBP", balanceType = "Booked" },
        },
      },
      {
        account = { number = "004821", currency = "AUD" },
        balances = { { amount = "12.34", currency = "AUD", balanceType = "Booked" } },
      },
      {
        account = { number = "004821" },
        balances = { { amount = "34.56", currency = "CAD", balanceType = "Booked" } },
      },
      {
        account = { number = "004822", currency = "USD" },
        balances = { { amount = "0", currency = "USD", balanceType = "Booked" } },
      },
      {
        account = { iban = EUR_IBAN, currency = "EUR" },
        balances = { { amount = "9", currency = "EUR", balanceType = "Booked" } },
      },
    }
    extension.setup({ apiKeyId = "api-key-offline-test", apiKeySecret = base64.encode(KEY) })
    originalInfo, originalRequest = routexClient.info, routexClient._request
    originalRedirect, originalRefresh = routexClient.sealedRequest, refreshClient._request
    routexClient.info = function(_, options)
      return { id = options.connectionId, credentials = { none = true } }
    end
    routexClient.sealedRequest = function()
      return { body = "" }
    end
    routexClient._request = function(_, _ticket, endpoint, data)
      requests[#requests + 1] = { endpoint = endpoint, data = data }
      if endpoint == "accounts/service" then
        check.is_nil(data.filter)
        check.is_true(data.recurringConsents)
        return response({
          Redirect = {
            url = "https://wise.invalid/consent?state=sample-state",
            context = base64.encode("sample-context"),
          },
        })
      end
      check.are.equal("accounts/confirmation", endpoint)
      local result = jwt.encode({ data = { data = accounts } }, KEY, "HS256")
      return response({ Result = { result, base64.encode("account-session"), base64.encode(newConsent) } })
    end
    refreshClient._request = function(_, ticket, endpoint, data)
      local claim = jwt.decode(ticket, KEY, "HS256").data
      requests[#requests + 1] = { endpoint = endpoint, data = data, claim = claim }
      if endpoint == "accounts/non-interactive" then
        check.is_nil(data.filter)
        return response({ result = accounts })
      end
      check.are.equal(newConsent, base64.decode(data.connectionData))
      if endpoint == "balances/non-interactive" then
        if overrides.balanceAuthorizationRequired then
          return response({ InterruptError = {} })
        end
        return response({ result = { balances = balances, missingAccounts = overrides.missingAccounts or {} } })
      end
      check.are.equal("transactions/non-interactive", endpoint)
      local ref = claim.data.account
      local rows = transactions[identityKey(ref)] or {}
      return response({ result = rows })
    end
  end)

  after_each(function()
    EndSession()
    routexClient.info, routexClient._request = originalInfo, originalRequest
    routexClient.sealedRequest, refreshClient._request = originalRedirect, originalRefresh
  end)

  test("imports all available currency identities using one balance batch", function()
    initializeWithConsent("new account")
    local mapped, list = receivedAccounts()
    check.are.equal(7, #list)
    check.are.equal("004821", mapped.AUD.accountNumber)
    check.is_nil(mapped.AUD.iban)
    check.is_nil(mapped.AUD.subAccount)
    check.are.equal("CAD", mapped.CAD.subAccount)
    check.are.equal(SHARED_IBAN, mapped.GBP.accountNumber)
    check.is_nil(mapped.GBP.subAccount)
    check.is_nil(mapped.CHF.subAccount)
    check.are.equal(EUR_IBAN, mapped.EUR.iban)
    check.is_nil(mapped.SGD)

    local expected = { AUD = 12.34, CAD = 34.56, CHF = 101.21, GBP = 59.20, USD = 0, EUR = 9 }
    for currency, balance in pairs(expected) do
      local result = refreshed(mapped[currency])
      check.are.equal(balance, result.balance)
      check.are.same({}, result.transactions)
      check.are.same({}, result.paymentTypes)
    end
    check.are.equal(9, #requests)
    local batch = assert(requests[3])
    check.are.equal("balances/non-interactive", batch.endpoint)
    check.are.equal(7, #batch.data.accounts)
    local routed = {}
    for index = 4, #requests do
      local ref = assert(requests[index].claim).data.account
      routed[ref.currency] = ref
    end
    check.are.same({ number = "004821", currency = "AUD" }, routed.AUD)
    check.are.same({ iban = SHARED_IBAN, currency = "GBP" }, routed.GBP)
    check.are.same({ iban = SHARED_IBAN, currency = "CHF" }, routed.CHF)
  end)

  test("refreshes legacy accounts under the same bank access without remapping their fields", function()
    storage.setConnectionData(WISE_ID, newConsent)
    LocalStorage[require("yaxi.enum").StorageKey.AccountsData] = { [SHARED_IBAN] = { currency = "GBP" } }
    LocalStorage[require("yaxi.enum").StorageKey.Accounts] = { { iban = SHARED_IBAN, currency = "GBP" } }
    local old = { iban = SHARED_IBAN, accountNumber = "008100", currency = "CHF", subAccount = "" }
    check.is_nil(initialize("refresh"))
    check.is_nil(MapAccount(old))
    check.are.equal(101.21, refreshed(old).balance)
    check.are.equal("", old.subAccount)
    check.are.equal("008100", old.accountNumber)
    local history = storage.getLastRefresh()
    check.is_truthy(history["iban:CHF:" .. SHARED_IBAN])
    check.is_nil(history["iban:GBP:" .. SHARED_IBAN])
    check.are.equal("balances/non-interactive", assert(requests[1]).endpoint)
  end)

  test("rehydrates legacy number accounts once when the former key set has no rows", function()
    LocalStorage["yaxi-preferred-account-references"] = { ["number:AUD:004821"] = true }
    LocalStorage[require("yaxi.enum").StorageKey.Accounts] = { { iban = SHARED_IBAN, currency = "GBP" } }
    storage.setConnectionData(WISE_ID, newConsent)
    local account = { accountNumber = "004821", subAccount = "AUD", currency = "AUD" }
    check.is_nil(initialize("refresh"))
    check.are.equal("accounts/non-interactive", assert(requests[1]).endpoint)
    check.are.equal(12.34, refreshed(account).balance)
    EndSession()
    local before = #requests
    check.is_nil(initialize("refresh"))
    check.are.equal(before, #requests)
    check.are.equal(12.34, refreshed(account).balance)
  end)

  test("keeps a shared identifier separate on a normal connection regardless of discovery order", function()
    local chf = { iban = SHARED_IBAN, currency = "CHF" }
    local gbp = { iban = SHARED_IBAN, currency = "GBP" }
    local aud = { number = "004821", currency = "AUD" }
    local function discover(rows)
      accounts = rows
      local bank = "YAXI DKB"
      local challenge = InitializeSession2(ProtocolWebBanking, bank, 1, {}, true, {}, "new account")
      assert(type(challenge) == "table")
      check.is_nil(
        InitializeSession2(ProtocolWebBanking, bank, 2, { "sample-code", "", false }, true, {}, "new account")
      )
      return receivedAccounts()
    end
    local forward = discover({ chf, gbp, aud })
    check.are.equal(forward.CHF.accountNumber, forward.GBP.accountNumber)
    check.is_nil(forward.CHF.subAccount)
    check.are.equal("GBP", forward.GBP.subAccount)
    check.are.equal("004821", forward.AUD.accountNumber)
    check.are.equal(12.34, refreshed(forward.AUD).balance)
    EndSession()
    for key in pairs(LocalStorage) do
      LocalStorage[key] = nil
    end
    local reverse = discover({ aud, gbp, chf })
    check.are.same(forward, reverse)
  end)

  test("allows first-time discovery when only consent is already stored", function()
    storage.setConnectionData(WISE_ID, newConsent)
    initializeWithConsent("new account")
    local _, list = receivedAccounts()
    check.are.equal(7, #list)
  end)

  test("guards legacy rediscovery when only account references remain in storage", function()
    LocalStorage["yaxi-preferred-account-references"] = { ["number:AUD:004821"] = true }
    storage.setConnectionData(WISE_ID, newConsent)
    initializeWithConsent("new account")

    local uncertain = ListAccounts({})
    assert(type(uncertain) == "string")
    check.matches("existing accounts for rediscovery", uncertain)
    local existing = { accountNumber = "004821", subAccount = "AUD", currency = "AUD" }
    check.is_nil(MapAccount(existing))
    local mapped = receivedAccounts()
    check.are.same(existing, mapped.AUD)
  end)

  test("reserves an installed account identity when an earlier-sorting sibling appears", function()
    local gbp = { iban = SHARED_IBAN, currency = "GBP", displayName = "Original" }
    accounts = { gbp }
    initializeWithConsent("new account")
    local initial = receivedAccounts()
    local old = initial.GBP
    old.subAccount = ""
    old.bankCode = "unchanged"
    check.is_nil(MapAccount(old))
    EndSession()
    accounts = { { iban = SHARED_IBAN, currency = "CHF" }, gbp }
    initializeWithConsent("new account")
    local uncertain = ListAccounts({})
    assert(type(uncertain) == "string")
    check.matches("existing accounts for rediscovery", uncertain)
    check.is_nil(MapAccount(old))
    local nextAccounts = receivedAccounts()
    check.are.same(old, nextAccounts.GBP)
    check.are.equal("CHF", nextAccounts.CHF.subAccount)
  end)

  test("keeps existing N26 Space identity while applying provider metadata", function()
    local provider =
      { iban = EUR_IBAN, number = "00042", currency = "EUR", productName = "Space", displayName = "Updated Space" }
    accounts = { provider }
    initializeWithConsent("new account", "YAXI N26")
    local existing = {
      iban = EUR_IBAN,
      accountNumber = "00042",
      currency = "EUR",
      subAccount = "CHF",
      bankCode = "old-bank",
      bic = "old-bic",
      name = "Original Space",
      type = AccountTypeSavings,
    }
    local update = MapAccount(existing)
    assert(type(update) == "table")
    check.are.equal("Updated Space", update.name)
    check.are.equal("CHF", update.subAccount)
    check.are.equal("00042", update.accountNumber)
    check.are.equal("EUR", update.currency)
    check.are.equal(EUR_IBAN, update.iban)
    check.are.equal("old-bank", update.bankCode)
    check.are.equal("old-bic", update.bic)
    local mapped = receivedAccounts()
    check.are.same(update, mapped.EUR)
    check.are.equal(9, refreshed(update).balance)
  end)

  test("does not merge N26 Spaces whose MoneyMoney subAccounts share a YAXI reference", function()
    local bank = "YAXI N26"
    local connection = require("yaxi.connections").registry[bank]
    local function space(name)
      return { iban = EUR_IBAN, number = "00042", currency = "EUR", productName = "Space", displayName = name }
    end
    local first, second = space("Holiday"), space("Repairs")
    accounts = { first, second, { iban = SHARED_IBAN, number = "00043", currency = "EUR" } }

    initializeWithConsent("new account", bank)
    local _, list = receivedAccounts()
    check.are.equal(1, #list)
    check.are.equal("00043", assert(list[1]).accountNumber)
    EndSession()

    initializeWithConsent("new account", bank)
    local calls = #requests
    for _, provider in ipairs({ first, second }) do
      local existing = connection:mapAccount(provider)
      check.are.equal(provider.displayName, existing.subAccount)
      check.is_nil(MapAccount(existing))
      check.matches("ambiguous account identifier", rejected(existing))
    end
    local rediscovered = ListAccounts({})
    assert(type(rediscovered) == "string")
    check.matches("ambiguous account identifier", rediscovered)
    check.are.equal(calls, #requests)
  end)

  test("matches split balance rows and transactions in either response and refresh order", function()
    local chfRef, gbpRef = { iban = SHARED_IBAN, currency = "CHF" }, { iban = SHARED_IBAN, currency = "GBP" }
    local chf = { account = chfRef, balances = { { currency = "CHF", amount = "11", balanceType = "Booked" } } }
    local gbp = { account = gbpRef, balances = { { currency = "GBP", amount = "22", balanceType = "Booked" } } }
    transactions[identityKey(chfRef)] = { booked("CHF", "same-id", { "CHF line" }, "11") }
    transactions[identityKey(gbpRef)] = { booked("GBP", "same-id", { "GBP line" }, "22") }
    local function verify(order, first, second)
      balances = order
      check.is_nil(initialize("refresh"))
      local expected = { CHF = 11, GBP = 22 }
      for _, ref in ipairs({ first, second }) do
        local actual = refreshed(ref)
        check.are.equal(expected[ref.currency], actual.balance)
        check.are.equal(ref.currency .. " line", assert(assert(actual.transactions)[1]).purpose)
      end
      EndSession()
    end
    initializeWithConsent("new account")
    receivedAccounts()
    EndSession()
    verify({ chf, gbp }, gbpRef, chfRef)
    verify({ gbp, chf }, chfRef, gbpRef)
  end)

  test("preserves booked transactions and their FX data across repeat and renewed-consent refreshes", function()
    local chf = booked("CHF", "shared-id", { "First line", "Second line" }, "-10.50")
    chf.originalAmount = { amount = "-11", currency = "EUR" }
    chf.exchanges = { { sourceCurrency = "EUR", targetCurrency = "CHF", exchangeRate = "0.9545" } }
    local chfFee = booked("CHF", "shared-id", { "Conversion fee" }, "-0.32")
    transactions["iban:CHF:" .. SHARED_IBAN] = { chf, chf, chfFee }
    transactions["iban:GBP:" .. SHARED_IBAN] = { booked("GBP", "shared-id", { "Separate GBP entry" }, "20") }

    initializeWithConsent("new account")
    local mapped = receivedAccounts()
    local chfResult = assert(refreshed(mapped.CHF).transactions)
    local gbpResult = assert(refreshed(mapped.GBP).transactions)
    check.are.equal(2, #chfResult)
    check.are.equal(1, #gbpResult)
    check.are.equal("Separate GBP entry", assert(gbpResult[1]).purpose)
    local first = assert(chfResult[1])
    local fx = assert(first.amount == -10.5 and first or chfResult[2])
    local purpose = assert(fx.purpose)
    check.are.equal(-10.5, fx.amount)
    check.are.equal("shared-id", fx.transactionId)
    check.are.equal("CHF", fx.currency)
    check.matches("First line\nSecond line\n", purpose, 1, true)
    check.matches("Original amount: 11.00 EUR", purpose, 1, true)
    check.matches("Exchange rate:", purpose, 1, true)
    check.are.equal(1739145600, fx.bookingDate)
    check.are.equal(1739232000, fx.valueDate)
    local priorCount = #requests
    check.are.same(chfResult, refreshed(mapped.CHF).transactions)
    check.are.equal(priorCount, #requests)
    check.are.same(chfResult, refreshed(mapped.CHF, SINCE - 86400).transactions)
    check.are.equal(priorCount + 1, #requests)
    EndSession()

    local previous = #requests
    check.is_nil(initialize("refresh"))
    check.are.equal(previous, #requests)
    check.are.same(gbpResult, refreshed(mapped.GBP).transactions)
    overrides.balanceAuthorizationRequired = true
    EndSession()
    check.is_nil(initialize("refresh"))
    check.matches("requires renewed authorization", rejected(mapped.CHF))
    EndSession()
    overrides.balanceAuthorizationRequired = false
    newConsent = "renewed-consent"
    initializeWithConsent("refresh")
    check.are.same(chfResult, refreshed(mapped.CHF).transactions)
    check.are.same(gbpResult, refreshed(mapped.GBP).transactions)
    EndSession()
    check.are.equal("renewed-consent", storage.getConnectionData(WISE_ID))
    local history = storage.getLastRefresh()
    check.is_truthy(history["iban:CHF:" .. SHARED_IBAN])
    check.is_truthy(history["iban:GBP:" .. SHARED_IBAN])
  end)

  test("fails on contradictory balances or a transaction posted in the wrong currency", function()
    balances[#balances + 1] = {
      account = { iban = SHARED_IBAN, currency = "CHF" },
      balances = { { amount = "1000", currency = "CHF", balanceType = "Booked" } },
    }
    transactions["number:AUD:004821"] = { booked("EUR", "1", {}, "10") }
    overrides.missingAccounts = { { number = "004821", currency = "CAD" } }
    initializeWithConsent("new account")
    local mapped = receivedAccounts()
    check.matches("unambiguous balance", rejected(mapped.CHF))
    check.matches("unambiguous balance", rejected(mapped.CAD))
    check.matches("different currency", rejected(mapped.AUD))
    check.are.equal(59.20, refreshed(mapped.GBP).balance)
    check.is_nil(storage.getLastRefresh()["number:AUD:004821"])
  end)

  test("renews a consent once at the next manual refresh if a read needs authorization", function()
    initializeWithConsent("new account")
    local mapped = receivedAccounts()
    overrides.balanceAuthorizationRequired = true
    check.matches("requires renewed authorization", rejected(mapped.CHF))
    EndSession()
    check.is_nil(storage.getConnectionData(WISE_ID))
    check.are.equal(3, #requests)

    overrides.balanceAuthorizationRequired = false
    newConsent = "replacement-consent"
    initializeWithConsent("refresh")
    check.are.equal(101.21, refreshed(mapped.CHF).balance)
    EndSession()
    check.are.equal("replacement-consent", storage.getConnectionData(WISE_ID))
  end)

  test("uses shared discovery and preserves other banks' TAN methods after a Wise session", function()
    initializeWithConsent("new account")
    EndSession()
    local methods = GetTanMethods({ bic = "BYLADEM1001" })
    assert(type(methods) == "table")
    check.is_true(#methods > 0)
    check.is_table(SupportsBank(ProtocolWebBanking, "YAXI DKB", false, false, true))

    local challenge = InitializeSession2(ProtocolWebBanking, "YAXI DKB", 1, {}, true, {}, "new account")
    check.is_table(challenge)
    check.are.equal("accounts/service", assert(requests[3]).endpoint)
  end)

  test("rejects Wise payments before setup, callback or service I/O", function()
    check.is_false(SupportsBank(ProtocolWebBanking, BANK, false, false, true))
    check.are.equal("Payments are disabled for this bank connection.", initialize("payment"))
    check.are.equal(0, #requests)
    initializeWithConsent("new account")
    local mapped = receivedAccounts()
    local sessionCalls = #requests
    local payment = { amount = 1, currency = "AUD", type = PaymentTypeTransfer }
    check.are.equal(
      "Payments are disabled for this bank connection.",
      SubmitPayment(1, mapped.AUD, payment, { name = "mobileTAN" }, {})
    )
    check.is_nil(FetchScheduledPayments(mapped.AUD))
    check.are.equal(sessionCalls, #requests)
    local wise = require("yaxi.connections").registry[BANK]
    local wiseSession = Session:new(wise, "api-key-offline-test", base64.encode(KEY), 0.6)
    check.has_error(function()
      service.callTransfer(wiseSession, mapped.AUD, payment, PaymentTypeTransfer)
    end)
  end)
end)
