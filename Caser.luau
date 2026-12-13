--[[
pushLog("<Success>Robscript Team - Caser loaded</Success> - RightControl toggles the window")
=====================================================================
  CASER - Case Farm Hub (Potassium / Robly Airflow UI)
  v1.2 - RU/EN, Telegram alerts, smart case-profit selection
=====================================================================
  Game: CASER - Open Cases & Upgrade Your Skins!
  placeId 136751105840706

  How the game talks
    * every action is one call on ReplicatedStorage.Caser.Request (a RemoteFunction)
    * open : Request:InvokeServer("open", { case = id, count = n, turbo = bool, free = bool })
             -> { ok = true, items = { { uid, item, case, dropChance } ... }, profile = ... }
    * sell : Request:InvokeServer("sell", { ids = { uid, ... } }) -> { ok = true, value = n, profile = ... }
    * state: Request:InvokeServer("state", {}) -> credits, freeOpens, vip, ...

  Rules the server enforces (measured live)
    * 1..6 cases per call; VIP or the PRESET PASS unlocks 1..10
    * ~1 s lock between two successful opens ("Please wait for the current action to finish")
    * 500 items max in the inventory ("Inventory full. Sell some items first.")
    * the free case needs free opens from rank rewards, the VIP case needs VIP + a 2 h cooldown

  Tabs
    * Cases   - auto open, cases per call, rotation queue ("case x N opens")
    * Selling - rarity / kind / weapon / price filters, auto sell, inventory guard
    * Logs    - what the script is doing
    * Info    - protocol notes, session numbers

  Live game screens (v1.1)
    * the game repaints balance, inventory and drop feed inside one client function that every
      server answer goes through; calling Request directly skipped it, so the game looked frozen
      until a rejoin
    * the hub now finds that function through getgc (fingerprint, no line numbers) and replays
      every answer through it under client identity, because the game's own require calls are
      refused on an executor thread
    * nothing is hooked and the game code is not touched; if the lookup fails the hub says so in
      Info -> Game screens and keeps farming exactly as before
    
  Window: RightControl
  API:    getgenv().CaserHub
=====================================================================
--]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LocalPlayer = Players.LocalPlayer
local localize -- Airflow translation helper, initialized after settings load

local LIBRARY_URLS = {
	"https://raw.githubusercontent.com/bobloscript/Robly_Airflow/main/Source.luau",
	"https://raw.githubusercontent.com/PookiePepelsss/Airflow-UI/refs/heads/main/Source.luau",
}

-- Unload a previous copy first, so its loops and listeners die before ours appear.
do
	local previous = getgenv().CaserHub
	if previous and type(previous.destroy) == "function" then
		pcall(previous.destroy)
	end
end

----- UI library -----

local Airflow = getgenv().__CaserHubLibrary
if type(Airflow) ~= "table" or type(Airflow.CreateWindow) ~= "function" then
	Airflow = nil
	for _, url in ipairs(LIBRARY_URLS) do
		local ok, result = pcall(function()
			return loadstring(game:HttpGet(url))()
		end)
		if ok and type(result) == "table" and type(result.CreateWindow) == "function" then
			Airflow = result
			break
		end
		warn("[CaserHub] UI library failed from " .. url .. ": " .. tostring(result))
	end
end
if not Airflow then
	error("[CaserHub] could not load the Robly Airflow UI library")
end
getgenv().__CaserHubLibrary = Airflow

----- Game handles -----

local Caser = ReplicatedStorage:WaitForChild("Caser", 30)
if not Caser then
	error("[CaserHub] ReplicatedStorage.Caser is missing - this is not the CASER game")
end

local Request = Caser:WaitForChild("Request", 30)
if not Request then
	error("[CaserHub] Caser.Request never appeared")
end

local Catalog
do
	local ok, module = pcall(require, Caser:WaitForChild("Catalog", 20))
	if ok and type(module) == "table" then
		Catalog = module
	end
end
if not Catalog then
	error("[CaserHub] the case catalog could not be read")
end

local Economy
do
	local ok, module = pcall(require, Caser:WaitForChild("Economy", 20))
	if ok and type(module) == "table" then
		Economy = module
	end
end

----- Game UI bridge -----

-- The game repaints its own screens from one client function that every server answer goes
-- through: balance ticker, inventory page, drop feed. A bare Request call skips it, which is why
-- the game looked frozen during auto open and only a rejoin showed the new items. This block
-- finds that function once at runtime and replays the hub's answers through it. Nothing is hooked
-- or replaced: it is only called with the same table the server already returned to us.
local GameBridge = {
	apply = nil, -- the game's own apply function, once it is found
	status = "searching", -- searching | linked | unavailable | off
	reason = nil,
	enabled = true,
	failures = 0,
	queue = {},
	busy = false,
	pushed = 0,
	lastAt = 0,
}

local REVEAL_FIELDS = { "begin", "finish", "active", "drop" }
local STORE_FIELDS = { "sync", "layout", "ready" }
local GIFT_FIELDS = { "init", "sync", "open" }
local CATALOG_FIELDS = { "Cases", "ById" }

local function hasFields(value, fields)
	if type(value) ~= "table" then
		return false
	end
	for _, field in ipairs(fields) do
		if value[field] == nil then
			return false
		end
	end
	return true
end

-- Executors disagree about debug.getupvalue: some return (name, value), Potassium returns the
-- value alone, and the call errors once the index is past the last upvalue.
local function upvaluesOf(func)
	local values = {}
	for index = 1, 80 do
		local packed = table.pack(pcall(debug.getupvalue, func, index))
		if not packed[1] then
			break
		end
		local value
		if packed.n >= 3 then
			if packed[2] == nil then
				break
			end
			value = packed[3]
		else
			value = packed[2]
		end
		if value == nil then
			break
		end
		values[index] = value
	end
	return values
end

-- Every function of the game client reports "Players.<name>.PlayerScripts.CaserClient" as its
-- source, so the scan survives a game update that moves line numbers. The apply function is the
-- only one-argument closure holding the reveal state, the phone store, the gift dialog and the
-- catalog at once (checked against build M9.14: exactly one match).
local function findGameApplier()
	if type(getgc) ~= "function" or type(debug) ~= "table" then
		return nil, "the executor cannot scan functions (no getgc)"
	end
	local sourceName = "Players." .. tostring(LocalPlayer.Name) .. ".PlayerScripts.CaserClient"
	local scanned, garbage = pcall(getgc, false)
	if not scanned then
		scanned, garbage = pcall(getgc, true)
	end
	if not scanned or type(garbage) ~= "table" then
		return nil, "getgc failed"
	end
	for _, object in pairs(garbage) do
		if type(object) == "function" then
			local okSource, source = pcall(debug.info, object, "s")
			if okSource and source == sourceName then
				local okArity, arity = pcall(debug.info, object, "a")
				if okArity and arity == 1 then
					local reveal, store, gift, catalog = false, false, false, false
					for _, value in pairs(upvaluesOf(object)) do
						if hasFields(value, REVEAL_FIELDS) then reveal = true end
						if hasFields(value, STORE_FIELDS) then store = true end
						if hasFields(value, GIFT_FIELDS) then gift = true end
						if hasFields(value, CATALOG_FIELDS) then catalog = true end
					end
					if reveal and store and gift and catalog then
						return object
					end
				end
			end
		end
	end
	return nil, "the game UI function was not found"
end

-- The game's apply function requires its own modules, and Roblox refuses to require a normal
-- module from an executor thread (identity 8: "Cannot require a non-RobloxScript module from a
-- RobloxScript"). Running that one call with the identity of a regular client script is the whole
-- trick; the previous identity is always restored.
local function withClientIdentity(call)
	if type(setidentity) == "function" and type(getidentity) == "function" then
		local original = getidentity()
		if original ~= 2 and pcall(setidentity, 2) then
			local ok, result = pcall(call)
			pcall(setidentity, original)
			return ok, result
		end
	end
	return pcall(call)
end

local function ensureGameBridge()
	if GameBridge.apply then
		return true
	end
	if GameBridge.status == "unavailable" then
		return false
	end
	local applier, reason = findGameApplier()
	if applier then
		GameBridge.apply = applier
		GameBridge.status = "linked"
		GameBridge.reason = nil
		return true
	end
	GameBridge.status = "unavailable"
	GameBridge.reason = reason
	return false
end

-- Answers are applied one at a time and in order, but off the opening loop: the game's repaint may
-- yield and must never slow the farm down.
local function pumpGameBridge()
	if GameBridge.busy then
		return
	end
	GameBridge.busy = true
	task.spawn(function()
		while #GameBridge.queue > 0 do
			local response = table.remove(GameBridge.queue, 1)
			if GameBridge.enabled and GameBridge.apply then
				local ok, failure = withClientIdentity(function()
					return GameBridge.apply(response)
				end)
				if ok then
					GameBridge.failures = 0
					GameBridge.pushed = GameBridge.pushed + 1
					GameBridge.lastAt = os.clock()
				else
					GameBridge.failures = GameBridge.failures + 1
					GameBridge.reason = tostring(failure)
					if GameBridge.failures == 1 then
						warn("[CaserHub] game UI bridge: " .. tostring(failure))
					end
					if GameBridge.failures >= 5 then
						-- A game update changed the shape: stop calling it, keep the farm running.
						GameBridge.apply = nil
						GameBridge.status = "unavailable"
					end
				end
			end
			task.wait(0.05)
		end
		GameBridge.busy = false
	end)
end

local function pushGameResponse(response)
	if not GameBridge.enabled then
		return
	end
	if type(response) ~= "table" or type(response.profile) ~= "table" then
		return
	end
	if not GameBridge.apply and not ensureGameBridge() then
		return
	end
	table.insert(GameBridge.queue, response)
	if #GameBridge.queue > 6 then
		table.remove(GameBridge.queue, 1)
	end
	pumpGameBridge()
end

----- Constants -----

local SELL_CHUNK = 200 -- ids per "sell" call
local OPEN_LOCK = 1.25 -- measured server-side pause between two actions (open and sell share it)
local BUSY_TEXT = "wait for the current action"
local INVENTORY_MAX = tonumber(Catalog.MaxInventory) or 500

local RARITY_LABELS = {
	[1] = "1 - Mil-Spec",
	[2] = "2 - Restricted",
	[3] = "3 - Classified",
	[4] = "4 - Covert",
	[5] = "5 - Exceedingly rare",
}

local RARITY_INDEX = {
	["1 - Mil-Spec"] = 1,
	["2 - Restricted"] = 2,
	["3 - Classified"] = 3,
	["4 - Covert"] = 4,
	["5 - Exceedingly rare"] = 5,
}

local KIND_ORDER = { "gun", "knife", "gloves", "agent", "sticker", "patch", "charm", "music" }
local KIND_LABELS = {
	gun = "Guns",
	knife = "Knives",
	gloves = "Gloves",
	agent = "Agents",
	sticker = "Stickers",
	patch = "Patches",
	charm = "Charms",
	music = "Music kits",
}
local KIND_INDEX = {}
for kind, label in pairs(KIND_LABELS) do
	KIND_INDEX[label] = kind
end

local KIND_OPTIONS = {}
for _, kind in ipairs(KIND_ORDER) do
	table.insert(KIND_OPTIONS, KIND_LABELS[kind])
end

local RARITY_OPTIONS = {}
for index = 1, 5 do
	table.insert(RARITY_OPTIONS, RARITY_LABELS[index])
end

----- Formatting helpers -----

-- The game prints money as credits / 100 ("1 805.07" for 180507 credits, see Economy.money),
-- with a space every three digits and no ".00" tail. Every number the user sees in this hub
-- goes through the same two functions, so the hub and the game never disagree.
local MONEY_UNIT = 100

local function gameMoney(value)
	value = tonumber(value) or 0
	local formatted = string.format("%.2f", math.abs(value) / MONEY_UNIT)
	local whole, cents = string.match(formatted, "^(%d+)%.(%d+)$")
	if not whole then
		return formatted
	end
	whole = string.reverse(string.reverse(whole):gsub("(%d%d%d)", "%1 ")):gsub("^%s", "")
	local negative = value < 0 and (whole ~= "0" or cents ~= "00")
	return (negative and "-" or "") .. whole .. (cents == "00" and "" or "." .. cents)
end

local function money(value)
	return gameMoney(value) .. " ◈"
end

-- Sliders are shown in the same units the game uses (credits / 100), the API stays in credits.
local function unitsToCredits(units)
	return (tonumber(units) or 0) * MONEY_UNIT
end

local function formatNumber(value)
	value = tonumber(value) or 0
	local sign = value < 0 and "-" or ""
	value = math.abs(value)
	if value >= 1e9 then
		return string.format("%s%.2fb", sign, value / 1e9)
	elseif value >= 1e6 then
		return string.format("%s%.2fm", sign, value / 1e6)
	elseif value >= 1e3 then
		return string.format("%s%.1fk", sign, value / 1e3)
	end
	return sign .. tostring(math.floor(value))
end

local function shortTime(seconds)
	seconds = math.max(0, math.floor(tonumber(seconds) or 0))
	if seconds >= 3600 then
		return string.format("%dh %02dm", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
	elseif seconds >= 60 then
		return string.format("%dm %02ds", math.floor(seconds / 60), seconds % 60)
	end
	return string.format("%ds", seconds)
end

----- Shared state -----

local State = {
	profile = nil,
	vip = false,
	serverTime = nil,
	running = false,
	token = 0,
	selling = false,
	opening = false,
	lastOpenAt = 0,
	lastActionAt = 0,
	opensSinceSell = 0,
	rotationIndex = 1,
	rotationOpened = 0,
	skipped = {},
	noFree = {},
	noFreeHits = {},
	caseCooldown = {},
	skipReason = "",
	notice = nil,
	lastLoopAt = 0,
	lastSellAttempt = 0,
	lastDrop = nil,
	casePerformance = {}, -- observed drop value / spend, stored per case ID
	sessionStartBalance = nil,
	profitFallbackWarned = false,
	stats = {
		opens = 0,
		cases = 0,
		invested = 0,
		dropped = 0,
		dropValue = 0,
		sold = 0,
		earned = 0,
		best = 0,
		bestName = "",
	},
}

local ui = {}
local LogElement = nil

local function pushLog(text)
	if LogElement then
		pcall(function()
			LogElement:Push(tostring(text))
		end)
	end
end

local function notify(title, content, kind)
	pcall(function()
		Window:Notify({ Title = title, Content = content, Duration = 4, Type = kind or "Info" })
	end)
end

-- Elements expose :Get(); some also keep .Value. Read through both, never trust one shape.
local function valueOf(element, fallback)
	if not element then
		return fallback
	end
	local ok, value = pcall(function()
		return element:Get()
	end)
	if ok and value ~= nil then
		return value
	end
	local raw = element.Value
	if raw ~= nil then
		return raw
	end
	return fallback
end

local function toggleOf(element)
	return valueOf(element, false) == true
end

-- Declared here because saveSaved below needs them; filled in by buildCaseList.
local CaseList = {}
local CaseByLabel = {}
local LabelById = {}

----- Saved settings -----

-- The Airflow window flags survive only while the script runs, and the rotation queue is not
-- a flag at all, so the queue and the filters are kept in a small JSON file next to the script.
local CONFIG_FILE = "RobscriptTeamCaser.json"
local HttpService = game:GetService("HttpService")
local Saved = {}

local function loadSaved()
	if type(readfile) ~= "function" or type(isfile) ~= "function" then
		return
	end
	local ok, raw = pcall(function()
		if not isfile(CONFIG_FILE) then
			return nil
		end
		return readfile(CONFIG_FILE)
	end)
	if not ok or type(raw) ~= "string" or raw == "" then
		return
	end
	local decoded
	ok, decoded = pcall(function()
		return HttpService:JSONDecode(raw)
	end)
	if ok and type(decoded) == "table" then
		Saved = decoded
	end
end

local function saveSaved()
	if type(writefile) ~= "function" then
		return
	end
	local rows = {}
	if ui.rotationTable then
		local ok, current = pcall(function()
			return ui.rotationTable:Get()
		end)
		if ok and type(current) == "table" then
			for _, row in ipairs(current) do
				if type(row) == "table" then
					local label = row.Case or row[1]
					local entry = CaseByLabel[label]
					table.insert(rows, {
						Case = label,
						Id = entry and entry.id or row.Id or nil,
						Opens = row.Opens or row[2],
					})
				end
			end
		end
	end
	local data = {
		language = Saved.language or "en",
		rows = rows,
		rotate = ui.rotateCases and toggleOf(ui.rotateCases) or nil,
		single = valueOf(ui.caseDropdown, nil),
		perOpen = valueOf(ui.casesPerOpen, nil),
		sellEvery = valueOf(ui.sellEvery, nil),
		autoSell = ui.autoSell and toggleOf(ui.autoSell) or nil,
		gameLive = ui.gameLive and toggleOf(ui.gameLive) or nil,
		forceSellAt = valueOf(ui.forceSellAt, nil),
		minValueU = valueOf(ui.minValue, nil),
		maxValueU = valueOf(ui.maxValue, nil),
		rarities = valueOf(ui.rarityDropdown, nil),
		kinds = valueOf(ui.kindDropdown, nil),
		keywords = valueOf(ui.keywordInput, nil),
		reserveU = valueOf(ui.reserve, nil),
		telegramEnabled = ui.telegramEnabled and (toggleOf(ui.telegramEnabled) == true) or false,
		telegramMinValueU = valueOf(ui.telegramMinValue, tonumber(Saved.telegramMinValueU) or 1000),
		profitMode = ui.profitMode and (toggleOf(ui.profitMode) == true) or false,
		profitSamples = valueOf(ui.profitSamples, tonumber(Saved.profitSamples) or 5),
		casePerformance = State.casePerformance,
	}
	local ok, encoded = pcall(function()
		return HttpService:JSONEncode(data)
	end)
	if not ok then
		State.lastSaveError = tostring(encoded)
		return
	end
	local wrote, writeError = pcall(function()
		writefile(CONFIG_FILE, encoded)
	end)
	if wrote then
		State.lastSaveError = nil
		State.lastSavedAt = os.clock()
	else
		State.lastSaveError = tostring(writeError)
	end
end

loadSaved()

-- Restore only numeric case-performance fields from the local config. No account credentials
-- or game profile data are stored here.
if type(Saved.casePerformance) == "table" then
	for caseId, record in pairs(Saved.casePerformance) do
		if type(record) == "table" then
			local opens = math.max(0, math.floor(tonumber(record.opens) or 0))
			local dropValue = math.max(0, tonumber(record.dropValue) or 0)
			local spent = math.max(0, tonumber(record.spent) or 0)
			if opens > 0 then
				State.casePerformance[tostring(caseId)] = {
					opens = opens,
					dropValue = dropValue,
					spent = spent,
				}
			end
		end
	end
end

----- Localization -----

local RU_TRANSLATIONS = {
    ["auto cases, rotation, selling"] = "автооткрытие кейсов, ротация и продажа",
    ["Welcome back,"] = "С возвращением,",
    ["Players"] = "Игроки",
    ["Session"] = "Сессия",
    ["FPS"] = "Кадры/с",
    ["Ping"] = "Пинг",
    ["Game"] = "Игра",
    ["Executor"] = "Экзекьютор",

    ["Cases"] = "Кейсы",
    ["Auto open"] = "Автооткрытие",
    ["Rotation"] = "Ротация",
    ["How it works"] = "Как это работает",
    ['The script calls the same Request("open") the case page uses. Without VIP the server takes up to 6 cases per call and needs about a second between calls. Turn AUTO OPEN on and leave it.'] = "Скрипт отправляет тот же Request(\"open\"), который использует страница кейсов. Без VIP сервер принимает до 6 кейсов за вызов, между вызовами нужна пауза около секунды. Включите АВТООТКРЫТИЕ.",
    ["Opens cases in a loop until you stop it"] = "Открывает кейсы по кругу, пока вы не остановите процесс",
    ["Cases per call"] = "Кейсов за вызов",
    ["6 without VIP, 10 with VIP or the preset pass"] = "6 без VIP, 10 с VIP или специальным пропуском",
    ["Fast mode"] = "Быстрый режим",
    ["Send turbo = true, the same flag the free fast mode uses"] = "Передаёт turbo = true — тот же параметр, что использует бесплатный быстрый режим",
    ["Keep credits"] = "Сохранять валюту",
    ["Never spend below this balance (same units as the game)"] = "Не тратить валюту ниже указанного остатка",
    ["Auto sell"] = "Автопродажа",
    ['Batch sells with the Selling tab filters (see "Sell every N opens" there)'] = "Продаёт предметы партиями по фильтрам вкладки «Продажа» (параметр «Продавать каждые N открытий»)",
    ["Smart profit mode"] = "Умный фарм прибыли",
    ["Chooses the case with the best observed average net return. It needs real drop samples; profit is not guaranteed."] = "Выбирает кейс с лучшей наблюдаемой средней доходностью. Нужны реальные выпадения для анализа; прибыль не гарантируется.",
    ["Minimum samples per case"] = "Минимум открытий для кейса",
    ["A case is considered only after this many openings have been recorded."] = "Кейс учитывается только после указанного количества открытий.",
    ["No case has enough samples yet. Use rotation or open several cases manually first."] = "Пока нет кейса с достаточным числом наблюдений. Сначала используйте ротацию или откройте несколько кейсов вручную.",
    ["Best observed case"] = "Лучший проверенный кейс",
    ["Drop value"] = "Стоимость выпадений",
    ["No samples"] = "Нет данных",
    ["Profit mode selected %s: average net %s from %d openings"] = "Режим прибыли выбрал %s: средний результат %s по %d открытиям",
    ["Profit mode has no eligible sampled case; using the selected case for now."] = "Нет подходящего проверенного кейса; пока используется выбранный кейс.",
    ["Profit data reset"] = "Данные доходности сброшены",
    ["Reset profit data"] = "Сбросить данные доходности",
    ["Estimated average net per case"] = "Средний расчётный результат за кейс",
    ["Profit mode guide"] = "Как пользоваться режимом прибыли",
    ["First disable Smart profit mode, enable Rotate cases and collect the minimum number of drops for each case in your queue. Then enable Smart profit mode. It compares average catalogued drop value minus case price; results are historical estimates, not guaranteed profit."] = "Сначала выключите умный фарм, включите ротацию и соберите нужное количество выпадений для каждого кейса в очереди. Затем включите умный фарм.\nОн сравнивает среднюю каталожную стоимость дропа минус цену кейса; это оценка по прошлым результатам, а не гарантия прибыли.",
    ["Live game screens"] = "Обновлять интерфейс игры",
    ["Repaint the game's own balance, inventory and drop feed with every server answer - no rejoin needed"] = "Обновляет баланс, инвентарь и ленту выпадений в интерфейсе игры после каждого ответа сервера — без перезахода",
    ["Balance"] = "Баланс",
    ["Opened"] = "Открыто",
    ["Spent"] = "Потрачено",
    ["Earned"] = "Получено",
    ["Profit"] = "Прибыль",
    ["Each row opens its case N times, then the script moves to the next row and loops. With rotation off the single case below is used."] = "Каждая строка открывает выбранный кейс указанное количество раз, затем скрипт переходит к следующей строке. Если ротация выключена, используется одиночный кейс ниже.",
    ["Rotate cases"] = "Переключать кейсы",
    ["Walk the queue instead of one case"] = "Открывать кейсы по очереди из списка",
    ["Queue"] = "Очередь",
    ["Case and how many opens before switching"] = "Кейс и количество открытий перед переключением",
    ["Case"] = "Кейс",
    ["Opens"] = "Открытий",
    ["Single case"] = "Один кейс",
    ["Used when rotation is off"] = "Используется, когда ротация выключена",
    ["Now"] = "Сейчас",
    ["Next open"] = "Следующее открытие",
    ["Reason"] = "Причина",
    ["Last drop"] = "Последнее выпадение",
    ["idle"] = "ожидание",
    ["none"] = "нет",
    ["off"] = "выкл.",
    ["empty queue"] = "очередь пуста",
    ["no credits"] = "недостаточно валюты",
    ["stalled"] = "приостановлено",
    ["now"] = "сейчас",
    ["nothing yet"] = "пока ничего",
    ["Open once"] = "Открыть один раз",
    ["Stop"] = "Остановить",
    ["Reset skips"] = "Сбросить пропуски",
    ["skip list cleared"] = "Список пропусков очищен",

    ["Selling"] = "Продажа",
    ["Filters"] = "Фильтры",
    ["Inventory"] = "Инвентарь",
    ["What gets sold"] = "Что будет продано",
    ["An item is sold only when it passes every filter: rarity, kind, weapon keyword and the price range. Locked items are never sold."] = "Предмет продаётся, только если проходит все фильтры: редкость, тип, ключевое слово в названии и диапазон цены. Заблокированные предметы не продаются.",
    ["Rarities"] = "Редкости",
    ["Which rarity tiers may be sold"] = "Какие уровни редкости разрешено продавать",
    ["Item kinds"] = "Типы предметов",
    ["Guns, knives, gloves, agents, stickers, patches, charms, music"] = "Оружие, ножи, перчатки, агенты, наклейки, нашивки, брелоки и музыка",
    ["Guns"] = "Оружие",
    ["Knives"] = "Ножи",
    ["Gloves"] = "Перчатки",
    ["Agents"] = "Агенты",
    ["Stickers"] = "Наклейки",
    ["Patches"] = "Нашивки",
    ["Charms"] = "Брелоки",
    ["Music kits"] = "Музыкальные наборы",
    ["Weapon contains"] = "Название содержит",
    ["Optional, comma separated, matches part of the weapon or item name"] = "Необязательно. Введите слова через запятую для поиска по названию предмета",
    ["ak-47, karambit"] = "ak-47, karambit",
    ["Sell items worth at least"] = "Минимальная цена продажи",
    ["0 = no lower limit"] = "0 = без нижнего ограничения",
    ["Keep items worth at least"] = "Не продавать дороже указанной цены",
    ["Anything above this price is never sold"] = "Предметы дороже этой суммы не продаются",
    ["Protect locked items"] = "Защищать заблокированные предметы",
    ["Items you locked in the game stay in the inventory"] = "Предметы, заблокированные в игре, останутся в инвентаре",
    ["Sell every N opens"] = "Продавать каждые N открытий",
    ["Selling costs the same server pause as opening, so it runs in batches"] = "Продажа использует ту же серверную паузу, что и открытие, поэтому выполняется партиями",
    ["Force sell at inventory"] = "Продавать при заполнении инвентаря",
    ["Sell now"] = "Продать сейчас",
    ["Nothing matches the filters"] = "Нет предметов, подходящих под фильтры",
    ["Refresh"] = "Обновить",
    ["Matches"] = "Подходят под фильтры",
    ["Sold"] = "Продано",
    ["Best drop"] = "Лучшее выпадение",
    ["What the script is doing"] = "Текущие действия скрипта",
    ["Activity"] = "Активность",
    ["Nothing yet"] = "Пока ничего нет",

    ["Info"] = "Информация",
    ["Protocol"] = "Протокол",
    ["Open"] = "Открытие",
    ["Sell"] = "Продажа",
    ["Limits"] = "Ограничения",
    [=[Request:InvokeServer("open", { case = id, count = 1..6, turbo = true, free = true }) - the server answers with the dropped items and the fresh profile.]=] = "Request:InvokeServer(\"open\", { case = id, count = 1..6, turbo = true, free = true }) — сервер возвращает выпавшие предметы и обновлённый профиль.",
    [=[Request:InvokeServer("sell", { ids = { uid, ... } }) - chunked by %d ids per call.]=] = "Request:InvokeServer(\"sell\", { ids = { uid, ... } }) — продажа выполняется партиями по %d ID за вызов.",
    ["1..6 cases per call (10 with VIP or the preset pass), about one call per second, %d inventory slots, the free case needs free opens from rank rewards."] = "1–6 кейсов за вызов (10 с VIP или специальным пропуском), примерно один вызов в секунду, %d слотов инвентаря. Для бесплатного кейса нужны бесплатные открытия из наград за ранг.",
    ["Max per call"] = "Максимум за вызов",
    ["Calls"] = "Вызовы",
    ["Dropped"] = "Выпало",
    ["Free case opens"] = "Бесплатные открытия",
    ["Game screens"] = "Интерфейс игры",
    ["Destroy hub"] = "Закрыть хаб",
    ["Settings"] = "Настройки",
    ["Language"] = "Язык",
    ["Choose the interface language. Click the flag in the window header to switch languages at any time."] = "Выберите язык интерфейса. Нажмите на флаг в заголовке окна, чтобы переключить язык в любой момент.",

    ["1 - Mil-Spec"] = "1 — Mil-Spec",
    ["2 - Restricted"] = "2 — Restricted",
    ["3 - Classified"] = "3 — Classified",
    ["4 - Covert"] = "4 — Covert",
    ["5 - Exceedingly rare"] = "5 — Чрезвычайно редкий",

    ["manual"] = "вручную",
    ["inventory guard"] = "защита инвентаря",
    ["inventory full"] = "инвентарь заполнен",
    ["waiting for credits"] = "ожидание валюты",
    ["refill for credits"] = "продажа для пополнения баланса",
    ["every %d opens"] = "каждые %d открытий",
    ["Auto open started"] = "Автооткрытие запущено",
    ["Auto open stopped: %s"] = "Автооткрытие остановлено: %s",
    ["up to %d cases per call"] = "до %d кейсов за один вызов",
    ["Sold %d items for %s"] = "Продано предметов: %d на сумму %s",
    ["Sell stopped: %s"] = "Продажа остановлена: %s",
    ["%s dropped from %s"] = "Выпал предмет %s из кейса %s",
    ["Nothing matched the sell filters, waiting %d more opens"] = "Ничего не подходит под фильтры продажи. Ожидание ещё %d открытий",
    ["The server is slow to answer, waiting"] = "Сервер долго не отвечает. Ожидание",
    ["Loop error: %s"] = "Ошибка цикла: %s",
    ["every case is cooling down, next in %.1fs"] = "Все кейсы на перезарядке. Следующий будет доступен через %.1f с",
    ["pick a case first"] = "Сначала выберите кейс",
    ["%s opens again in %.1fs"] = "%s снова откроется через %.1f с",
    ["%s is skipped"] = "%s пропущен",
    ["not enough credits for %s"] = "Недостаточно валюты для кейса %s",
    ["not enough credits"] = "Недостаточно валюты",
    ["the server is not answering yet"] = "Сервер пока не отвечает",
    ["request failed: %s"] = "Ошибка запроса: %s",
    ["empty response from the server"] = "Пустой ответ от сервера",
    ["inventory is full and no item matches the sell filters"] = "Инвентарь заполнен, но ни один предмет не подходит под фильтры продажи",
    ["inventory is full and nothing can be sold"] = "Инвентарь заполнен, продавать нечего",
    ["nothing to open"] = "Нет кейсов для открытия",
    ["profile refreshed"] = "Профиль обновлён",
    ["State request failed"] = "Не удалось получить состояние профиля",
    ["Game screens linked"] = "Интерфейс игры синхронизирован",
    ["balance, inventory and drops update live"] = "баланс, инвентарь и выпадения обновляются в реальном времени",
    ["Live game screens are off"] = "Обновление интерфейса игры выключено",
    ["switch them on in the Cases tab"] = "включите его во вкладке «Кейсы»",
    ["Game screens stay frozen until a rejoin"] = "Интерфейс игры не обновится до повторного входа",
    ["not found"] = "не найдено",
    ["VIP/preset detected"] = "Обнаружен VIP/специальный пропуск",
    ["Robscript Team - Caser ready"] = "Robscript Team - Caser готов",
    ["%d cases in the list"] = "кейсов в списке: %d",
    ["RightControl toggles the window"] = "RightControl открывает и скрывает окно",
    ["Language saved"] = "Язык сохранён",
    ["The selected language is now active."] = "Выбранный язык уже активен.",
    ["English"] = "Английский",

    ["Telegram alerts"] = "Уведомления Telegram",
    ["Send a Telegram message when a dropped item reaches the minimum value."] = "Отправлять сообщение в Telegram, когда стоимость выпавшего предмета достигает заданного значения.",
    ["Enable Telegram notifications"] = "Включить уведомления Telegram",
    ["Bot token"] = "Токен бота",
    ["Paste the token from BotFather. It is used only for this session and is not saved."] = "Вставьте токен от BotFather. Он используется только в этой сессии и не сохраняется.",
    ["Chat ID"] = "ID чата",
    ["Your numeric Telegram user or group ID"] = "Ваш числовой ID пользователя или группы Telegram",
    ["Minimum item value"] = "Минимальная стоимость предмета",
    ["Items below this value will not trigger a notification"] = "Предметы дешевле этой суммы не будут вызывать уведомление",
    ["Send test message"] = "Отправить тестовое сообщение",
    ["Valuable item dropped!"] = "Выпал ценный предмет!",
    ["Item: %s"] = "Предмет: %s",
    ["Case: %s"] = "Кейс: %s",
    ["Value: %s"] = "Стоимость: %s",
    ["Rarity: %s"] = "Редкость: %s",
    ["Telegram test message from CaserHub."] = "Тестовое сообщение от CaserHub.",
    ["Telegram message queued"] = "Уведомление поставлено в очередь",
    ["Telegram notification sent"] = "Уведомление Telegram отправлено",
    ["Telegram notifications are disabled"] = "Уведомления Telegram выключены",
    ["Enter both the bot token and chat ID first."] = "Сначала укажите токен бота и ID чата.",
    ["This executor has no supported HTTP request function."] = "В этом executor нет поддерживаемой HTTP-функции.",
    ["Telegram request failed: %s"] = "Ошибка запроса Telegram: %s",
    ["linking"] = "подключение",
    ["live"] = "активно",
    ["cooling down"] = "перезарядка",
    ["the rotation queue is empty"] = "очередь ротации пуста",
    ["every case in the rotation is skipped"] = "все кейсы в ротации пропущены",
    ["the server stayed busy"] = "сервер всё ещё занят",
    ["free"] = "бесплатно",
    ["%d items, %s"] = "предметов: %d, стоимость: %s",
    ["%.1f s"] = "%.1f с",
}

-- Exact translations for UI text that contains values read from the game/library.
RU_TRANSLATIONS["The bag holds " .. tostring(INVENTORY_MAX) .. " items; sell at this fill level"] =
    "Инвентарь вмещает " .. tostring(INVENTORY_MAX) .. " предметов; запускать продажу при таком заполнении"
RU_TRANSLATIONS['Request:InvokeServer("sell", { ids = { uid, ... } }) - chunked by ' .. tostring(SELL_CHUNK) .. ' ids per call.'] =
    'Request:InvokeServer("sell", { ids = { uid, ... } }) — продажа выполняется партиями по ' .. tostring(SELL_CHUNK) .. ' ID за вызов.'
RU_TRANSLATIONS['1..6 cases per call (10 with VIP or the preset pass), about one call per second, ' .. tostring(INVENTORY_MAX) .. ' inventory slots, the free case needs free opens from rank rewards.'] =
    '1–6 кейсов за вызов (10 с VIP или специальным пропуском), примерно один вызов в секунду, ' .. tostring(INVENTORY_MAX) .. ' слотов инвентаря. Для бесплатного кейса нужны бесплатные открытия из наград за ранг.'

local function normalizeLanguage(code)
    code = string.lower(tostring(code or "en"))
    return string.sub(code, 1, 2) == "ru" and "ru" or "en"
end

-- Register Russian explicitly so the header flag has a real display name.
-- Keep AddTranslations as a compatibility fallback for older Airflow builds.
if type(Airflow.AddLanguage) == "function" then
    pcall(function()
        Airflow:AddLanguage("ru", {
            Name = "Русский",
            Flag = "ru",
            Strings = RU_TRANSLATIONS,
        })
    end)
elseif type(Airflow.AddTranslations) == "function" then
    pcall(function()
        Airflow:AddTranslations("ru", RU_TRANSLATIONS)
    end)
end

local initialLanguage = normalizeLanguage(Saved.language)
if type(Airflow.SetLanguage) == "function" then
    pcall(function()
        Airflow:SetLanguage(initialLanguage)
    end)
end

localize = function(text, ...)
    local args = table.pack(...)
    if type(Airflow.T) == "function" then
        local ok, result = pcall(function()
            return Airflow:T(text, table.unpack(args, 1, args.n))
        end)
        if ok and result ~= nil then
            return tostring(result)
        end
    end
    if args.n > 0 then
        local ok, result = pcall(string.format, text, table.unpack(args, 1, args.n))
        if ok then
            return result
        end
    end
    return tostring(text)
end

if type(Airflow.OnLanguageChanged) == "function" then
    pcall(function()
        Airflow:OnLanguageChanged(function(code)
            Saved.language = normalizeLanguage(code)
            pcall(saveSaved)
        end)
    end)
end


----- Telegram notifications -----

-- Credentials are read from the UI at runtime and are deliberately excluded from the JSON config.
-- This avoids leaving the BotFather token in a plain-text file on the executor filesystem.
local TelegramQueue = {
    items = {},
    sending = false,
    lastErrorAt = 0,
}

local function trimText(value)
    return (string.gsub(tostring(value or ""), "^%s*(.-)%s*$", "%1"))
end

local function getExecutorRequest()
    local env = getgenv()
    local candidates = {}
    local function add(candidate)
        if type(candidate) == "function" then
            table.insert(candidates, candidate)
        end
    end
    add(env.request)
    add(env.http_request)
    add(type(env.syn) == "table" and env.syn.request or nil)
    add(type(env.http) == "table" and env.http.request or nil)
    return candidates[1]
end

local function postTelegramMessage(token, chatId, message)
    local requester = getExecutorRequest()
    if not requester then
        return false, localize("This executor has no supported HTTP request function.")
    end

    local encoded
    local encodeOk, encodeError = pcall(function()
        encoded = HttpService:JSONEncode({
            chat_id = chatId,
            text = message,
            disable_web_page_preview = true,
        })
    end)
    if not encodeOk then
        return false, tostring(encodeError)
    end

    local response
    local requestOk, requestError = pcall(function()
        response = requester({
            Url = "https://api.telegram.org/bot" .. token .. "/sendMessage",
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = encoded,
        })
    end)
    if not requestOk then
        local safeError = string.gsub(tostring(requestError), token, "[token hidden]", 1)
        return false, safeError
    end

    if type(response) ~= "table" then
        return false, "empty response"
    end

    local statusCode = tonumber(response.StatusCode or response.Status or response.status_code)
    if statusCode and (statusCode < 200 or statusCode >= 300) then
        return false, "HTTP " .. tostring(statusCode)
    end

    local body = response.Body or response.body
    if type(body) == "string" and body ~= "" then
        local decoded
        local decodeOk = pcall(function()
            decoded = HttpService:JSONDecode(body)
        end)
        if decodeOk and type(decoded) == "table" and decoded.ok == false then
            return false, tostring(decoded.description or "Telegram rejected the message")
        end
    end

    return true
end

local function queueTelegramMessage(message)
    local token = trimText(valueOf(ui.telegramToken, ""))
    local chatId = trimText(valueOf(ui.telegramChatId, ""))
    if token == "" or chatId == "" then
        return false, localize("Enter both the bot token and chat ID first.")
    end

    table.insert(TelegramQueue.items, {
        token = token,
        chatId = chatId,
        message = tostring(message),
    })
    while #TelegramQueue.items > 20 do
        table.remove(TelegramQueue.items, 1)
    end

    if not TelegramQueue.sending then
        TelegramQueue.sending = true
        task.spawn(function()
            while #TelegramQueue.items > 0 and not State.destroyed do
                local job = table.remove(TelegramQueue.items, 1)
                local ok, failure = postTelegramMessage(job.token, job.chatId, job.message)
                if ok then
                    pushLog("<Success>" .. localize("Telegram notification sent") .. "</Success>")
                elseif os.clock() - TelegramQueue.lastErrorAt > 30 then
                    TelegramQueue.lastErrorAt = os.clock()
                    pushLog("<Warning>" .. localize("Telegram request failed: %s", tostring(failure)) .. "</Warning>")
                end
                task.wait(1.1) -- stay comfortably below Telegram's usual per-chat message rate
            end
            TelegramQueue.sending = false
        end)
    end

    return true
end


----- Profile access -----

local function acceptState(response)
	if type(response) ~= "table" then
		return
	end
	if type(response.profile) == "table" then
		State.profile = response.profile
	end
	if response.vip ~= nil then
		State.vip = response.vip == true
	end
	if tonumber(response.serverTime) then
		State.serverTime = tonumber(response.serverTime)
	end
end

-- Every server answer lands here: the hub's own numbers first, then the game's own screens.
local function applyResponse(response)
	acceptState(response)
	pushGameResponse(response)
end

local function credits()
	local profile = State.profile
	return profile and tonumber(profile.credits) or 0
end

local function inventory()
	local profile = State.profile
	if profile and type(profile.items) == "table" then
		return profile.items
	end
	return {}
end

local function freeOpensFor(caseId)
	local profile = State.profile
	local map = profile and profile.freeOpens
	if type(map) == "table" then
		return tonumber(map[caseId]) or 0
	end
	return 0
end

local function presetUnlocked()
	if not Economy or type(Economy.manyOpen) ~= "function" then
		return false
	end
	local ok, result = pcall(Economy.manyOpen, State.profile)
	return ok and result == true
end

-- 6 without VIP, 10 with VIP or the preset pass. The server is the real judge; this is the UI side.
local function maxOpenPerCall()
	if State.vip or presetUnlocked() then
		return 10
	end
	return 6
end

local callRemote -- forward declaration, the action layer below fills it in

local function refreshState()
	if not callRemote then
		return false
	end
	local response = callRemote("state", {}, 4)
	if type(response) == "table" then
		applyResponse(response)
		if State.sessionStartBalance == nil then
			State.sessionStartBalance = credits()
		end
		return true
	end
	return false
end

----- Case catalog view -----


local function casePriceText(case)
	if case.vip then
		return "VIP"
	elseif case.free then
		return "free"
	elseif (tonumber(case.price) or 0) > 0 then
		return money(case.price)
	end
	return "free"
end

local function buildCaseList()
	CaseList = {}
	CaseByLabel = {}
	LabelById = {}

	local now = State.serverTime
	local paid, special = {}, {}

	for _, case in ipairs(Catalog.Cases) do
		local pool = type(case.pool) == "table" and #case.pool or 0
		local ended = now and case.endsAt and case.endsAt <= now
		if pool > 0 and not ended then
			local label = string.format("%s - %s", tostring(case.name), casePriceText(case))
			if CaseByLabel[label] then
				label = label .. " (" .. tostring(case.id) .. ")"
			end
			local entry = { label = label, case = case, id = case.id, price = tonumber(case.price) or 0 }
			CaseByLabel[label] = entry
			LabelById[entry.id] = label
			table.insert(CaseList, entry)
			if case.free or case.vip then
				table.insert(special, entry)
			else
				table.insert(paid, entry)
			end
		end
	end

	table.sort(paid, function(left, right)
		if left.price == right.price then
			return left.label < right.label
		end
		return left.price < right.price
	end)
	table.sort(special, function(left, right)
		return left.label < right.label
	end)

	CaseList = {}
	for _, entry in ipairs(paid) do
		table.insert(CaseList, entry)
	end
	for _, entry in ipairs(special) do
		table.insert(CaseList, entry)
	end

	local labels = {}
	for _, entry in ipairs(CaseList) do
		table.insert(labels, entry.label)
	end
	return labels
end

local CaseLabels = buildCaseList()

local function cheapestPaidLabels(amount)
	local labels = {}
	for _, entry in ipairs(CaseList) do
		if not entry.case.free and not entry.case.vip and entry.price > 0 then
			table.insert(labels, entry.label)
			if #labels >= amount then
				break
			end
		end
	end
	return labels
end

local function defaultLabel()
	local labels = cheapestPaidLabels(1)
	return labels[1] or CaseLabels[1]
end

----- Sell filters -----

local function selectedRarities()
	local set = {}
	local picked = valueOf(ui.rarityDropdown, nil)
	if type(picked) == "table" then
		for _, label in ipairs(picked) do
			local index = RARITY_INDEX[label]
			if index then
				set[index] = true
			end
		end
	elseif type(picked) == "string" then
		local index = RARITY_INDEX[picked]
		if index then
			set[index] = true
		end
	end
	return set
end

local function selectedKinds()
	local set = {}
	local picked = valueOf(ui.kindDropdown, nil)
	if type(picked) == "table" then
		for _, label in ipairs(picked) do
			local kind = KIND_INDEX[label]
			if kind then
				set[kind] = true
			end
		end
	elseif type(picked) == "string" then
		local kind = KIND_INDEX[picked]
		if kind then
			set[kind] = true
		end
	end
	return set
end

local function keywordList()
	local raw = valueOf(ui.keywordInput, "")
	if type(raw) ~= "string" or raw == "" then
		return {}
	end
	local list = {}
	for piece in string.gmatch(raw, "[^,]+") do
		local trimmed = string.lower(string.gsub(piece, "^%s*(.-)%s*$", "%1"))
		if trimmed ~= "" then
			table.insert(list, trimmed)
		end
	end
	return list
end

local function matchesKeywords(info, keywords)
	if #keywords == 0 then
		return true
	end
	local haystack = string.lower(tostring(info.weapon or "") .. " " .. tostring(info.name or "") .. " " .. tostring(info.fullName or ""))
	for _, word in ipairs(keywords) do
		if string.find(haystack, word, 1, true) then
			return true
		end
	end
	return false
end

-- Decides whether one inventory entry may be sold. Locked entries never are.
local function shouldSellEntry(entry, info, filters)
	if not info then
		return false
	end
	if filters.keepLocked and (entry.locked == true or entry.favorite == true) then
		return false
	end
	local rarity = tonumber(info.rarity) or 1
	if not filters.rarities[rarity] then
		return false
	end
	local kind = tostring(info.kind or "")
	if not filters.kinds[kind] then
		return false
	end
	local worth = tonumber(info.value) or 0
	if worth < filters.minValue or worth > filters.maxValue then
		return false
	end
	if not matchesKeywords(info, filters.keywords) then
		return false
	end
	return true
end

local function collectSellable(filters)
	local ids = {}
	local worth = 0
	local kept = 0
	for _, entry in ipairs(inventory()) do
		local info = Catalog.ById[entry.id]
		if info then
			if shouldSellEntry(entry, info, filters) then
				table.insert(ids, entry.uid)
				worth = worth + (tonumber(info.value) or 0)
			else
				kept = kept + 1
			end
		end
	end
	return ids, worth, kept
end

local function currentFilters()
	return {
		rarities = selectedRarities(),
		kinds = selectedKinds(),
		keywords = keywordList(),
		minValue = unitsToCredits(valueOf(ui.minValue, 0)),
		maxValue = unitsToCredits(valueOf(ui.maxValue, 1e10)),
		keepLocked = toggleOf(ui.keepLocked),
	}
end

-- The server runs one action per profile at a time: opening and selling share the same
-- ~1 s lock. Sleep out the known part of it, then retry while the answer says "busy".
local function waitForAction(timeout)
	local deadline = os.clock() + (timeout or 3)
	while os.clock() < deadline do
		local left = OPEN_LOCK - (os.clock() - State.lastActionAt)
		if left <= 0 then
			return
		end
		task.wait(math.min(left, 0.25))
	end
end

-- One RemoteFunction call at a time. A server handler that errors leaves InvokeServer
-- yielded forever, so the call runs in its own thread and the caller waits with a deadline
-- instead of blocking the loop. A pending call is never duplicated: the next one waits.
local Pending = { active = false, done = false, result = nil, failure = nil, startedAt = 0 }

callRemote = function(kind, payload, timeout)
	local deadline = os.clock() + (timeout or 4)

	if Pending.active then
		while Pending.active and os.clock() < deadline do
			task.wait(0.05)
		end
		if Pending.active then
			return nil, "timeout", true
		end
	end

	Pending.active = true
	Pending.done = false
	Pending.result = nil
	Pending.failure = nil
	Pending.startedAt = os.clock()

	task.spawn(function()
		local ok, response = pcall(function()
			return Request:InvokeServer(kind, payload)
		end)
		if ok then
			Pending.result = response
		else
			Pending.failure = tostring(response)
		end
		Pending.done = true
		Pending.active = false
	end)

	while not Pending.done and os.clock() < deadline do
		task.wait(0.03)
	end

	if not Pending.done then
		return nil, "timeout", true
	end
	if Pending.failure then
		return nil, Pending.failure, false
	end
	return Pending.result, nil, false
end

local function isBusyText(text)
	local lower = string.lower(tostring(text))
	if string.find(lower, BUSY_TEXT, 1, true) then
		return true
	end
	-- The free case has its own throttle: "Free cases: wait 1s".
	if string.find(lower, "^wait", 1) or string.find(lower, "wait%d+s", 1) then
		return true
	end
	return false
end

local function invokeAction(kind, payload, timeout)
	local deadline = os.clock() + (timeout or 5)
	local lastError = nil
	repeat
		waitForAction(timeout)
		local response, failure, hung = callRemote(kind, payload, timeout)
		if hung then
			-- The previous call never came back: keep the loop honest instead of piling up.
			State.lastActionAt = os.clock()
			return nil, "timeout", true
		end
		if failure then
			return nil, failure, false
		end
		if type(response) ~= "table" then
			return nil, "empty response", false
		end
		if response.ok then
			State.lastActionAt = os.clock()
			return response, nil, false
		end
		local errorText = tostring(response.error or "")
		lastError = errorText
		if isBusyText(errorText) then
			-- Still inside the server window: wait a little and retry. Do NOT re-arm the
			-- lock timer here, or every retry would sleep a full extra second.
			task.wait(0.3)
		else
			return response, nil, false
		end
	until os.clock() > deadline
	return nil, lastError or "the server stayed busy", false
end

-- Returns how many entries were sold, or nil when the call could not run at all.
local function sellNow(reason)
	if State.selling then
		return nil
	end
	local filters = currentFilters()
	local ids, worth = collectSellable(filters)
	if #ids == 0 then
		return 0
	end

	State.selling = true
	local soldCount = 0
	local gained = 0
	local failure = nil

	for start = 1, #ids, SELL_CHUNK do
		local chunk = {}
		for index = start, math.min(start + SELL_CHUNK - 1, #ids) do
			table.insert(chunk, ids[index])
		end
		local response, transportError, hung = invokeAction("sell", { ids = chunk }, 4)
		if hung then
			failure = "the server stopped answering"
			break
		end
		if not response then
			failure = tostring(transportError)
			break
		end
		applyResponse(response)
		if response.ok then
			soldCount = soldCount + #chunk
			gained = gained + (tonumber(response.value) or 0)
		else
			failure = tostring(response.error)
			break
		end
		task.wait(0.05)
	end

	State.selling = false

	if soldCount > 0 then
		State.stats.sold = State.stats.sold + soldCount
		State.stats.earned = State.stats.earned + gained
		pushLog(string.format("<Success>%s</Success> (%s)", localize("Sold %d items for %s", soldCount, money(gained)), localize(tostring(reason or "manual"))))
	end
	if failure then
		pushLog("<Warning>" .. localize("Sell stopped: %s", failure) .. "</Warning>")
	end
	if failure and soldCount == 0 then
		return nil
	end
	return soldCount, gained, worth
end

----- Rotation -----

local function rotationRows()
	if not ui.rotationTable then
		return {}
	end
	local ok, rows = pcall(function()
		return ui.rotationTable:Get()
	end)
	if not ok or type(rows) ~= "table" then
		return {}
	end
	local list = {}
	for _, row in ipairs(rows) do
		if type(row) == "table" then
			local entry = CaseByLabel[row.Case or row[1]]
			local opens = tonumber(row.Opens or row[2]) or 0
			if entry then
				table.insert(list, { entry = entry, opens = math.max(1, math.floor(opens)) })
			end
		end
	end
	return list
end

local function profitModeEnabled()
	return ui.profitMode ~= nil and toggleOf(ui.profitMode)
end

local function rotationMode()
	-- Smart profit mode takes priority over the manual rotation queue.
	return toggleOf(ui.rotateCases) and not profitModeEnabled()
end

local function currentAmount()
	local limit = maxOpenPerCall()
	local wanted = math.floor((tonumber(valueOf(ui.casesPerOpen, 6)) or 6) + 0.5)
	return math.clamp(wanted, 1, limit)
end

local function estimatedOpenCost(entry, count)
	-- RequestOpen sends free=true whenever at least one free open is available.
	-- Treat that call as free for the reserve check; the server remains authoritative.
	if freeOpensFor(entry.id) > 0 and not State.noFree[entry.id] then
		return 0
	end
	return (tonumber(entry.price) or 0) * count
end

local function affordable(entry, count)
	return credits() >= estimatedOpenCost(entry, count)
end

local function singleCase()
	local label = valueOf(ui.caseDropdown, nil)
	if type(label) == "string" then
		local entry = CaseByLabel[label]
		if entry then
			return entry
		end
	end
	return CaseByLabel[defaultLabel()]
end

-- Select using observed results from real openings, not guessed drop odds. The average is
-- (catalogued value of drops - case spend) / number of openings. This is an estimate and
-- random outcomes can still make a previously good case lose money.
local function bestObservedCase()
	local minimumSamples = math.max(1, math.floor(tonumber(valueOf(ui.profitSamples, tonumber(Saved.profitSamples) or 5)) or 5))
	local count = currentAmount()
	local reserve = unitsToCredits(valueOf(ui.reserve, 0))
	local now = os.clock()
	local bestEntry, bestAverage, bestNet, bestRecord = nil, nil, nil, nil

	for _, entry in ipairs(CaseList) do
		local record = State.casePerformance[tostring(entry.id)]
		local cooldown = (State.caseCooldown[entry.id] or 0) - now
		local cost = estimatedOpenCost(entry, count)
		local eligible = record
			and record.opens >= minimumSamples
			and not State.skipped[entry.id]
			and cooldown <= 0
			and (not entry.case.vip or State.vip)
			and (cost <= 0 or credits() - cost >= reserve)

		if eligible then
			local sampleOpens = math.max(1, record.opens)
			local averageValue = (tonumber(record.dropValue) or 0) / sampleOpens
			local averageSpend = (tonumber(record.spent) or (entry.price * sampleOpens)) / sampleOpens
			local averageNet = averageValue - averageSpend
			if bestNet == nil or averageNet > bestNet then
				bestEntry, bestAverage, bestNet, bestRecord = entry, averageValue, averageNet, record
			end
		end
	end

	return bestEntry, bestAverage, bestNet, bestRecord
end

local function recordCaseResult(entry, openedCount, dropValue, actualSpent)
	if not entry then
		return
	end
	openedCount = math.max(1, math.floor(tonumber(openedCount) or 1))
	local key = tostring(entry.id)
	local record = State.casePerformance[key] or { opens = 0, dropValue = 0, spent = 0 }
	record.opens = (tonumber(record.opens) or 0) + openedCount
	record.dropValue = (tonumber(record.dropValue) or 0) + math.max(0, tonumber(dropValue) or 0)
	local spend = tonumber(actualSpent)
	if spend == nil then
		spend = entry.price * openedCount
	end
	record.spent = (tonumber(record.spent) or 0) + math.max(0, spend)
	State.casePerformance[key] = record
end

local function sessionCashProfit()
	if tonumber(State.sessionStartBalance) then
		return credits() - State.sessionStartBalance
	end
	return State.stats.earned - State.stats.invested
end

-- Walks the queue and returns the next entry that is not skipped, plus its row. Cases the
-- server put on a cooldown ("Free cases: wait 2s", VIP cooldown) are walked past, and when
-- every row is cooling down the shortest remaining wait is reported instead.
local function pickRotationTarget()
	local rows = rotationRows()
	if #rows == 0 then
		return nil, nil, "the rotation queue is empty"
	end
	local now = os.clock()
	local bestCooldown = nil
	for _ = 1, #rows do
		if State.rotationIndex > #rows then
			State.rotationIndex = 1
			State.rotationOpened = 0
		end
		local index = math.clamp(State.rotationIndex, 1, #rows)
		local row = rows[index]
		local cooldownLeft = (State.caseCooldown[row.entry.id] or 0) - now
		if cooldownLeft <= 0 and not State.skipped[row.entry.id] then
			return row.entry, row, nil
		end
		if cooldownLeft > 0 and (bestCooldown == nil or cooldownLeft < bestCooldown) then
			bestCooldown = cooldownLeft
		end
		State.rotationIndex = (index % #rows) + 1
		State.rotationOpened = 0
	end
	if bestCooldown then
		return nil, nil, "cooldown", bestCooldown
	end
	return nil, nil, "every case in the rotation is skipped"
end

local function advanceRotation(afterOpen)
	local rows = rotationRows()
	if #rows == 0 then
		return
	end
	if afterOpen then
		State.rotationOpened = State.rotationOpened + 1
	end
	local index = math.clamp(State.rotationIndex, 1, #rows)
	local row = rows[index]
	if not row or State.rotationOpened >= row.opens then
		State.rotationIndex = (index % #rows) + 1
		State.rotationOpened = 0
	end
end

-- Moves to the next row no matter how many opens the current one still had left. Used when
-- the row cannot be opened at all (no credits, cooldown, dead case) - otherwise the queue
-- would sit on it until its "opens" counter ran out, which never happens.
local function skipRotationRow()
	local rows = rotationRows()
	if #rows == 0 then
		return
	end
	local index = math.clamp(State.rotationIndex, 1, #rows)
	State.rotationIndex = (index % #rows) + 1
	State.rotationOpened = 0
end

----- Dropped items -----

local function noteDrops(items, caseEntry)
	if type(items) ~= "table" then
		return 0
	end
	local value = 0
	for _, drop in ipairs(items) do
		local info = Catalog.ById[drop.item]
		if info then
			local worth = tonumber(info.value) or 0
			value = value + worth
			State.stats.dropped = State.stats.dropped + 1
			if worth > State.stats.best then
				State.stats.best = worth
				State.stats.bestName = tostring(info.fullName or info.name or "?")
			end
			if (tonumber(info.rarity) or 0) >= 4 then
				pushLog(string.format(
					"<Success>%s</Success> - %s",
					localize("%s dropped from %s", tostring(info.fullName or info.name or "?"), tostring(caseEntry and caseEntry.case.name or "case")),
					money(worth)
				))
			end

			local minimumNotifyValue = unitsToCredits(valueOf(ui.telegramMinValue, tonumber(Saved.telegramMinValueU) or 1000))
			if toggleOf(ui.telegramEnabled) and worth >= minimumNotifyValue then
				local itemName = tostring(info.fullName or info.name or "?")
				local caseName = tostring(caseEntry and caseEntry.case.name or "case")
				local rarity = tonumber(info.rarity) or 0
				local rarityName = RARITY_LABELS[rarity] or tostring(rarity)
				local message = table.concat({
					"🔔 " .. localize("Valuable item dropped!"),
					localize("Item: %s", itemName),
					localize("Case: %s", caseName),
					localize("Value: %s", money(worth)),
					localize("Rarity: %s", localize(rarityName)),
				}, "\n")
				local queued, queueError = queueTelegramMessage(message)
				if not queued and not State.telegramSetupWarned then
					State.telegramSetupWarned = true
					pushLog("<Warning>" .. tostring(queueError) .. "</Warning>")
				end
			end
		end
	end
	State.stats.dropValue = (tonumber(State.stats.dropValue) or 0) + value
	return value
end

----- Opening -----

local function requestOpen(entry, count)
	local payload = {
		case = entry.id,
		count = count,
		turbo = toggleOf(ui.fastMode),
	}
	if freeOpensFor(entry.id) > 0 and not State.noFree[entry.id] then
		payload.free = true
	end
	return invokeAction("open", payload, 4)
end

-- One attempt. Returns "opened", "busy", "waiting", "skipped" or "error".
local function openAttempt()
	local entry, row
	if profitModeEnabled() then
		local averageValue, averageNet, record
		entry, averageValue, averageNet, record = bestObservedCase()
		if entry then
			State.profitSelectedCase = entry.id
			State.profitSelectedAverage = averageValue
			State.profitSelectedNet = averageNet
			State.profitSelectedSamples = record and record.opens or 0
		else
			entry = singleCase()
			if not State.profitFallbackWarned then
				State.profitFallbackWarned = true
				pushLog("<Warning>" .. localize("Profit mode has no eligible sampled case; using the selected case for now.") .. "</Warning>")
			end
		end
	elseif rotationMode() then
		local reason, cooldownLeft
		entry, row, reason, cooldownLeft = pickRotationTarget()
		if not entry then
			if reason == "cooldown" then
				return "cooling", localize("every case is cooling down, next in %.1fs", cooldownLeft or 1)
			end
			return "empty", reason
		end
	else
		entry = singleCase()
		if not entry then
			return "empty", localize("pick a case first")
		end
		local left = (State.caseCooldown[entry.id] or 0) - os.clock()
		if left > 0 then
			return "cooling", localize("%s opens again in %.1fs", tostring(entry.case.name), left)
		end
	end

	if not entry then
		return "empty", localize("pick a case first")
	end

	if State.skipped[entry.id] then
		return "skipped", localize("%s is skipped", tostring(entry.case.name))
	end

	local count = currentAmount()
	local cost = estimatedOpenCost(entry, count)
	local reserve = unitsToCredits(valueOf(ui.reserve, 0))

	if cost > 0 and credits() - cost < reserve then
		State.skipReason = localize("not enough credits for %s", tostring(entry.case.name))
		State.notice = "credits"
		if rotationMode() then
			skipRotationRow()
			return "rotate", State.skipReason
		end
		return "waiting", State.skipReason
	end

	if not affordable(entry, count) then
		State.skipReason = "not enough credits for " .. tostring(entry.case.name)
		State.notice = "credits"
		if rotationMode() then
			skipRotationRow()
			return "rotate", State.skipReason
		end
		return "waiting", State.skipReason
	end

	local balanceBeforeOpen = credits()
	State.opening = true
	local response, transportError, hung = requestOpen(entry, count)
	State.opening = false

	if hung then
		return "timeout", localize("the server is not answering yet")
	end
	if transportError then
		if string.find(string.lower(tostring(transportError)), "busy", 1, true) then
			return "busy", tostring(transportError)
		end
		return "error", localize("request failed: %s", tostring(transportError))
	end
	if type(response) ~= "table" then
		return "error", localize("empty response from the server")
	end

	if response.ok then
		State.lastOpenAt = os.clock()
		State.notice = nil
		State.skipReason = ""
		applyResponse(response)
		local actualCost = math.max(0, balanceBeforeOpen - credits())
		State.stats.opens = State.stats.opens + 1
		State.stats.cases = State.stats.cases + count
		State.stats.invested = State.stats.invested + actualCost
		local dropped = noteDrops(response.items, entry)
		recordCaseResult(entry, count, dropped, actualCost)
		State.lastDrop = {
			case = tostring(entry.case.name),
			value = dropped,
			count = #(response.items or {}),
			at = os.clock(),
		}
		if rotationMode() then
			advanceRotation(true)
		end
		return "opened", nil
	end

	local errorText = tostring(response.error or "")
	local lower = string.lower(errorText)

	local waitSeconds = string.match(lower, "wait%s*(%d+)%s*s")
	if waitSeconds and not string.find(lower, "current action", 1, true) then
		-- Per-case throttle ("Free cases: wait 2s"): park that case, keep the queue moving.
		State.caseCooldown[entry.id] = os.clock() + tonumber(waitSeconds)
		State.lastCooldown = { id = entry.id, seconds = tonumber(waitSeconds) }
		if rotationMode() then
			skipRotationRow()
			return "rotate", errorText
		end
		return "cooling", errorText
	elseif string.find(lower, "wait for the current action", 1, true) or string.find(lower, "^wait", 1) then
		return "busy", errorText
	elseif string.find(lower, "choose 1 to 6", 1, true) or string.find(lower, "opens up to 10", 1, true) then
		return "clamp", errorText
	elseif string.find(lower, "no free opens", 1, true) then
		-- The free case answered that this profile has no free opens. Try a plain (price 0)
		-- open next time, and give up on the row after a few answers like this.
		State.noFree[entry.id] = true
		State.noFreeHits[entry.id] = (State.noFreeHits[entry.id] or 0) + 1
		if State.noFreeHits[entry.id] >= 3 then
			State.noFreeHits[entry.id] = 0
			if rotationMode() then
				skipRotationRow()
				return "rotate", errorText
			end
			return "waiting", errorText
		end
		return "busy", errorText
	elseif string.find(lower, "inventory full", 1, true) then
		return "full", errorText
	elseif string.find(lower, "not enough", 1, true) or string.find(lower, "credits", 1, true) then
		State.skipReason = localize("not enough credits")
		State.notice = "credits"
		if rotationMode() then
			skipRotationRow()
			return "rotate", errorText
		end
		return "waiting", errorText
	elseif string.find(lower, "opens again in", 1, true) then
		-- VIP case cooldown: temporary, so the queue simply moves on.
		if rotationMode() then
			skipRotationRow()
			return "rotate", errorText
		end
		return "waiting", errorText
	elseif string.find(lower, "free-case slot", 1, true) then
		State.skipped[entry.id] = true
		return "skipped", errorText
	elseif string.find(lower, "vip", 1, true) then
		State.skipped[entry.id] = true
		return "skipped", errorText
	elseif string.find(lower, "ended", 1, true) or string.find(lower, "verified item prices", 1, true) then
		State.skipped[entry.id] = true
		return "skipped", errorText
	end

	return "error", errorText
end

local function stopLoop(reason)
	if not State.running then
		return
	end
	State.running = false
	State.token = State.token + 1
	if ui.autoOpen then
		pcall(function()
			ui.autoOpen:Set(false, true)
		end)
	end
	pushLog("<Warning>" .. localize("Auto open stopped: %s", localize(tostring(reason or "manual"))) .. "</Warning>")
end

local function loopStep()
	State.lastLoopAt = os.clock()

	-- Inventory guard runs first: a full bag makes every open fail.
	local guard = tonumber(valueOf(ui.forceSellAt, INVENTORY_MAX)) or INVENTORY_MAX
	if #inventory() >= guard then
		local sold = sellNow("inventory guard")
		if not sold or sold == 0 then
			stopLoop(localize("inventory is full and no item matches the sell filters"))
			return 0.5
		end
		State.opensSinceSell = 0
		return 0.05
	end

	-- Selling costs the same ~1 s lock as opening, so it runs in one batch every N opens
	-- instead of after each one (that would halve the opening speed).
	local every = math.floor(tonumber(valueOf(ui.sellEvery, 8)) or 8)
	if toggleOf(ui.autoSell) and every > 0 and State.opensSinceSell >= every then
		local sold = sellNow(localize("every %d opens", every))
		if sold and sold > 0 then
			State.opensSinceSell = 0
		elseif sold == 0 then
			-- Nothing matches the filters: do not burn a server pause on every step.
			State.opensSinceSell = 0
			pushLog("<Muted>" .. localize("Nothing matched the sell filters, waiting %d more opens", every) .. "</Muted>")
		end
		return 0.05
	end

	local status, message = openAttempt()
	State.lastOpenStatus = status

	if status == "opened" then
		State.opensSinceSell = State.opensSinceSell + 1
		local pause = math.max(OPEN_LOCK - (os.clock() - State.lastActionAt), 0)
		return math.max(pause, 0.05)
	elseif status == "busy" then
		return 0.25
	elseif status == "cooling" then
		State.skipReason = message or "cooling down"
		return 0.5
	elseif status == "timeout" then
		pushLog("<Warning>" .. localize("The server is slow to answer, waiting") .. "</Warning>")
		return 2.0
	elseif status == "clamp" then
		pcall(function()
			ui.casesPerOpen:Set(maxOpenPerCall())
		end)
		return 0.1
	elseif status == "full" then
		local sold = sellNow(localize("inventory full"))
		if not sold or sold == 0 then
			stopLoop(localize("inventory is full and nothing can be sold"))
			return 0.5
		end
		return 0.05
	elseif status == "rotate" or status == "skipped" then
		-- Every row is too expensive for the balance: sell what the filters allow so the
		-- queue can recover, but only every few seconds instead of on every step.
		if State.notice == "credits" and toggleOf(ui.autoSell) then
			if os.clock() - State.lastSellAttempt > 6 then
				State.lastSellAttempt = os.clock()
				sellNow(localize("refill for credits"))
				State.opensSinceSell = 0
			end
		end
		return 0.15
	elseif status == "waiting" then
		-- No money right now: sell what the filters allow, then wait for the balance.
		local sold = sellNow(localize("waiting for credits"))
		State.lastSellAttempt = os.clock()
		if not sold or sold == 0 then
			State.skipReason = message or localize("not enough credits")
			return 1.0
		end
		State.opensSinceSell = 0
		return 0.05
	elseif status == "empty" then
		stopLoop(message or localize("nothing to open"))
		return 0.5
	elseif status == "error" then
		State.lastErrorMessage = tostring(message)
		pushLog("<Error>" .. tostring(message) .. "</Error>")
		return 0.75
	end
	return 0.2
end

local function startLoop()
	if State.running then
		return
	end
	if profitModeEnabled() and ui.autoSell and not toggleOf(ui.autoSell) then
		pcall(function() ui.autoSell:Set(true, true) end)
	end
	refreshState()
	State.running = true
	State.token = State.token + 1
	local token = State.token
	pushLog("<Success>" .. localize("Auto open started") .. "</Success> - " .. localize("up to %d cases per call", maxOpenPerCall()))

	task.spawn(function()
		while State.running and State.token == token do
			local started = os.clock()
			local ok, result = pcall(loopStep)
			State.lastIterationMs = (os.clock() - started) * 1000
			if not ok then
				pushLog("<Error>" .. localize("Loop error: %s", tostring(result)) .. "</Error>")
				task.wait(1)
			else
				task.wait(math.max(tonumber(result) or 0.1, 0.02))
			end
		end
	end)
end

----- Theme -----

local THEME = {
	Background = Color3.fromHex("#0A0A0C"),
	Surface = Color3.fromHex("#141418"),
	Surface2 = Color3.fromHex("#1A1A20"),
	Surface3 = Color3.fromHex("#2A2A33"),
	Stroke = Color3.fromHex("#26262E"),
	StrokeHover = Color3.fromHex("#3C3C49"),
	Accent = Color3.fromHex("#FF3B7F"),
	AccentDark = Color3.fromHex("#1A0710"),
	Text = Color3.fromHex("#F5F5F7"),
	Muted = Color3.fromHex("#8D8D99"),
}

Airflow.ThemePresets.Robscript = THEME
Airflow:SetDefaultTheme(THEME)

----- Window -----

Window = Airflow:CreateWindow({
	Name = "Robscript Team - Caser",
	LoadingSubtitle = "auto cases, profit analysis, Telegram alerts",
	Language = initialLanguage,
	AutoLanguage = false,
	LanguageButton = true,
	ToggleUIKeybind = "RightControl",
	Size = UDim2.fromOffset(820, 580),
	Backdrop = { Weather = "Fireflies", Tint = 0.35 },
	Theme = THEME,
	ConfigurationSaving = { Enabled = true, FolderName = "CaserHub" },
	Home = {
		Title = "Robscript Team - Caser",
		Welcome = "Welcome back,",
		Tier = "v1.2",
		Stats = { "Players", "Session", "FPS", "Ping", "Game", "Executor" },
	},
})

----- Tab: Cases -----

local CasesTab = Window:CreateTab({ Name = "Cases", Icon = "package" })
local OpenBox = CasesTab:CreateGroupbox({ Name = "Auto open", Icon = "zap", Side = "Left" })
local QueueBox = CasesTab:CreateGroupbox({ Name = "Rotation", Icon = "repeat", Side = "Right" })

OpenBox:CreateParagraph({
	Title = "How it works",
	Content = "The script calls the same Request(\"open\") the case page uses. Without VIP the server takes up to 6 cases per call and needs about a second between calls. Turn AUTO OPEN on and leave it.",
})

ui.autoOpen = OpenBox:CreateToggle({
	Name = "Auto open",
	Desc = "Opens cases in a loop until you stop it",
	Flag = "AutoOpen",
	CurrentValue = false,
	Callback = function(enabled)
		if enabled then
			startLoop()
		else
			stopLoop("manual")
		end
	end,
})

ui.casesPerOpen = OpenBox:CreateStepper({
	Name = "Cases per call",
	Desc = "6 without VIP, 10 with VIP or the preset pass",
	Range = { 1, 10 },
	Increment = 1,
	CurrentValue = tonumber(Saved.perOpen) or 6,
	Flag = "CasesPerOpen",
})

ui.fastMode = OpenBox:CreateToggle({
	Name = "Fast mode",
	Desc = "Send turbo = true, the same flag the free fast mode uses",
	Flag = "FastMode",
	CurrentValue = true,
})

ui.reserve = OpenBox:CreateSlider({
	Name = "Keep credits",
	Desc = "Never spend below this balance (same units as the game)",
	Range = { 0, 200000 },
	Increment = 100,
	CurrentValue = tonumber(Saved.reserveU) or 0,
	Suffix = " ◈",
	Flag = "Reserve",
})

ui.autoSell = OpenBox:CreateToggle({
	Name = "Auto sell",
	Desc = "Batch sells with the Selling tab filters (see \"Sell every N opens\" there)",
	Flag = "AutoSell",
	CurrentValue = Saved.autoSell ~= false,
})

ui.profitMode = OpenBox:CreateToggle({
	Name = "Smart profit mode",
	Desc = "Chooses the case with the best observed average net return. It needs real drop samples; profit is not guaranteed.",
	Flag = "ProfitMode",
	CurrentValue = Saved.profitMode == true,
	Callback = function(enabled)
		if enabled then
			if ui.autoSell and not toggleOf(ui.autoSell) then
				pcall(function() ui.autoSell:Set(true, true) end)
			end
			local entry, averageValue, averageNet, record = bestObservedCase()
			if entry then
				pushLog("<Success>" .. localize("Profit mode selected %s: average net %s from %d openings", tostring(entry.case.name), money(averageNet), record.opens) .. "</Success>")
			else
				notify("Robscript Team - Caser", localize("No case has enough samples yet. Use rotation or open several cases manually first."), "Warning")
			end
		else
			State.profitFallbackWarned = false
		end
	end,
})

ui.profitSamples = OpenBox:CreateStepper({
	Name = "Minimum samples per case",
	Desc = "A case is considered only after this many openings have been recorded.",
	Range = { 1, 100 },
	Increment = 1,
	CurrentValue = tonumber(Saved.profitSamples) or 5,
	Flag = "ProfitSamples",
})

OpenBox:CreateParagraph({
	Title = "Profit mode guide",
	Content = "First disable Smart profit mode, enable Rotate cases and collect the minimum number of drops for each case in your queue. Then enable Smart profit mode. It compares average catalogued drop value minus case price; results are historical estimates, not guaranteed profit.",
})

ui.gameLive = OpenBox:CreateToggle({
	Name = "Live game screens",
	Desc = "Repaint the game's own balance, inventory and drop feed with every server answer - no rejoin needed",
	Flag = "GameLive",
	CurrentValue = Saved.gameLive ~= false,
	Callback = function(enabled)
		GameBridge.enabled = enabled
		if enabled then
			if not GameBridge.apply then
				GameBridge.status = "searching"
				ensureGameBridge()
			end
			if GameBridge.apply then
				GameBridge.status = "linked"
			end
			-- Everything opened or sold while the switch was off is missing from the game screens,
			-- so pull a fresh state through the bridge right away.
			task.spawn(function()
				refreshState()
			end)
		else
			GameBridge.status = "off"
			GameBridge.queue = {}
		end
	end,
})

-- The saved value is applied by the library without running the callback, so the bridge has to
-- pick the flag up by hand or the switch would show "off" while answers keep flowing through.
GameBridge.enabled = Saved.gameLive ~= false
if not GameBridge.enabled then
	GameBridge.status = "off"
end

OpenBox:CreateStatus({
	Name = "Balance",
	Style = "Row",
	Pin = true,
	UpdateRate = 0.5,
	Update = function()
		return "<Success>" .. money(credits()) .. "</Success>"
	end,
})

OpenBox:CreateStatus({
	Name = "Opened",
	Style = "Stat",
	Update = function()
		return tostring(State.stats.cases)
	end,
})

OpenBox:CreateStatus({
	Name = "Spent",
	Style = "Stat",
	Update = function()
		return money(State.stats.invested)
	end,
})

OpenBox:CreateStatus({
	Name = "Earned",
	Style = "Stat",
	Update = function()
		return money(State.stats.earned)
	end,
})

OpenBox:CreateStatus({
	Name = "Profit",
	Style = "Stat",
	Update = function()
		local profit = sessionCashProfit()
		if profit >= 0 then
			return "<Success>" .. money(profit) .. "</Success>"
		end
		return "<Error>" .. money(profit) .. "</Error>"
	end,
})

OpenBox:CreateStatus({
	Name = "Drop value",
	Style = "Stat",
	Update = function()
		return money(State.stats.dropValue)
	end,
})

QueueBox:CreateParagraph({
	Title = "Rotation",
	Content = "Each row opens its case N times, then the script moves to the next row and loops. With rotation off the single case below is used.",
})

ui.rotateCases = QueueBox:CreateToggle({
	Name = "Rotate cases",
	Desc = "Walk the queue instead of one case",
	Flag = "RotateCases",
	CurrentValue = Saved.rotate ~= false,
	Callback = function()
		State.rotationIndex = 1
		State.rotationOpened = 0
	end,
})

local queueDefaults = {}
do
	if type(Saved.rows) == "table" and #Saved.rows > 0 then
		for _, row in ipairs(Saved.rows) do
			if type(row) == "table" then
				local label = row.Case or row[1]
				-- Labels carry the price, so they change when the formatting changes. Prefer
				-- the stable case id and only then the old label.
				if not CaseByLabel[label] and row.Id and LabelById[row.Id] then
					label = LabelById[row.Id]
				end
				local opens = tonumber(row.Opens or row[2]) or 5
				if CaseByLabel[label] then
					table.insert(queueDefaults, { Case = label, Opens = math.max(1, math.floor(opens)) })
				end
			end
		end
	end
	if #queueDefaults == 0 then
		local labels = cheapestPaidLabels(3)
		if #labels == 0 then
			labels = { defaultLabel() }
		end
		for _, label in ipairs(labels) do
			table.insert(queueDefaults, { Case = label, Opens = 5 })
		end
	end
end

ui.rotationTable = QueueBox:CreateTable({
	Name = "Queue",
	Desc = "Case and how many opens before switching",
	Columns = {
		{ Name = "Case", Type = "Dropdown", Options = CaseLabels, Width = 0.66, Searchable = true },
		{ Name = "Opens", Type = "Number", Min = 1, Max = 9999, Integer = true, Align = "Right", Width = 0.24 },
	},
	Rows = queueDefaults,
	NewRow = function()
		return { Case = defaultLabel(), Opens = 5 }
	end,
	MaxRows = 12,
	Flag = "RotationQueue",
	OnChanged = function()
		State.rotationIndex = 1
		State.rotationOpened = 0
	end,
})

ui.caseDropdown = QueueBox:CreateDropdown({
	Name = "Single case",
	Desc = "Used when rotation is off",
	Options = CaseLabels,
	CurrentOption = CaseByLabel[Saved.single] and Saved.single or defaultLabel(),
	Searchable = true,
	MaxRows = 8,
	Flag = "SingleCase",
})

QueueBox:CreateStatus({
	Name = "Now",
	Style = "Row",
	Pin = true,
	UpdateRate = 0.4,
	Update = function()
		if not State.running then
			return "<Muted>idle</Muted>"
		end
		if profitModeEnabled() then
			local entry, averageValue, averageNet, record = bestObservedCase()
			if entry then
				return tostring(entry.case.name) .. " | " .. localize("Estimated average net per case") .. ": " .. money(averageNet) .. " (" .. tostring(record.opens) .. ")"
			end
			local fallback = singleCase()
			return "<Warning>" .. (fallback and tostring(fallback.case.name) or localize("No samples")) .. "</Warning>"
		end
		if not rotationMode() then
			local entry = singleCase()
			return entry and tostring(entry.case.name) or "<Muted>none</Muted>"
		end
		local rows = rotationRows()
		if #rows == 0 then
			return "<Warning>empty queue</Warning>"
		end
		local index = math.clamp(State.rotationIndex, 1, #rows)
		local row = rows[index]
		return localize("%s  %d/%d", tostring(row.entry.case.name), State.rotationOpened, row.opens)
	end,
})

QueueBox:CreateStatus({
	Name = "Next open",
	Style = "Row",
	UpdateRate = 0.3,
	Update = function()
		if not State.running then
			return "<Muted>off</Muted>"
		end
		if State.notice == "credits" then
			return "<Warning>no credits</Warning>"
		end
		if os.clock() - State.lastLoopAt > 6 then
			return "<Warning>stalled</Warning>"
		end
		local wait = math.max(OPEN_LOCK - (os.clock() - State.lastActionAt), 0)
		if wait > 0.1 then
			return "<Warning>" .. localize("%.1f s", wait) .. "</Warning>"
		end
		return "<Success>now</Success>"
	end,
})

QueueBox:CreateStatus({
	Name = "Reason",
	Style = "Row",
	UpdateRate = 0.6,
	Update = function()
		if State.skipReason and State.skipReason ~= "" then
			return "<Muted>" .. State.skipReason .. "</Muted>"
		end
		return "<Muted>-</Muted>"
	end,
})

QueueBox:CreateStatus({
	Name = "Last drop",
	Style = "Row",
	UpdateRate = 0.6,
	Update = function()
		local drop = State.lastDrop
		if not drop then
			return "<Muted>nothing yet</Muted>"
		end
		return localize("%d items, %s", drop.count, money(drop.value))
	end,
})

QueueBox:CreateButtonRow({
		{
			Name = "Open once",
			Callback = function()
				local ok, result = pcall(loopStep)
				if not ok then
					notify("Robscript Team - Caser", tostring(result), "Error")
				end
			end,
		},
		{
			Name = "Stop",
			Style = "Danger",
			Callback = function()
				stopLoop("manual")
			end,
		},
		{
			Name = "Reset skips",
			Callback = function()
				State.skipped = {}
				State.noFree = {}
				State.rotationIndex = 1
				State.rotationOpened = 0
				pushLog("<Muted>" .. localize("skip list cleared") .. "</Muted>")
			end,
		},
})

----- Tab: Selling -----

local SellTab = Window:CreateTab({ Name = "Selling", Icon = "coins" })
local FilterBox = SellTab:CreateGroupbox({ Name = "Filters", Icon = "sliders-horizontal", Side = "Left" })
local ActionBox = SellTab:CreateGroupbox({ Name = "Inventory", Icon = "shopping-cart", Side = "Right" })

FilterBox:CreateParagraph({
	Title = "What gets sold",
	Content = "An item is sold only when it passes every filter: rarity, kind, weapon keyword and the price range. Locked items are never sold.",
})

ui.rarityDropdown = FilterBox:CreateDropdown({
	Name = "Rarities",
	Desc = "Which rarity tiers may be sold",
	Options = RARITY_OPTIONS,
	MultipleOptions = true,
	CurrentOption = (type(Saved.rarities) == "table" and #Saved.rarities > 0) and Saved.rarities or RARITY_OPTIONS,
	Flag = "SellRarities",
	MaxRows = 6,
})

ui.kindDropdown = FilterBox:CreateDropdown({
	Name = "Item kinds",
	Desc = "Guns, knives, gloves, agents, stickers, patches, charms, music",
	Options = KIND_OPTIONS,
	MultipleOptions = true,
	CurrentOption = (type(Saved.kinds) == "table" and #Saved.kinds > 0) and Saved.kinds or KIND_OPTIONS,
	Flag = "SellKinds",
	MaxRows = 8,
})

ui.keywordInput = FilterBox:CreateInput({
	Name = "Weapon contains",
	Desc = "Optional, comma separated, matches part of the weapon or item name",
	PlaceholderText = "ak-47, karambit",
	CurrentValue = type(Saved.keywords) == "string" and Saved.keywords or "",
	Flag = "SellKeywords",
})

ui.minValue = FilterBox:CreateSlider({
	Name = "Sell items worth at least",
	Desc = "0 = no lower limit",
	Range = { 0, 50000 },
	Increment = 5,
	CurrentValue = tonumber(Saved.minValueU) or 0,
	Suffix = " ◈",
	Flag = "SellMinValue",
})

ui.maxValue = FilterBox:CreateSlider({
	Name = "Keep items worth at least",
	Desc = "Anything above this price is never sold",
	Range = { 0, 300000 },
	Increment = 50,
	CurrentValue = tonumber(Saved.maxValueU) or 2500,
	Suffix = " ◈",
	Flag = "SellMaxValue",
})

ui.keepLocked = FilterBox:CreateToggle({
	Name = "Protect locked items",
	Desc = "Items you locked in the game stay in the inventory",
	Flag = "KeepLocked",
	CurrentValue = true,
})

ui.sellEvery = ActionBox:CreateStepper({
	Name = "Sell every N opens",
	Desc = "Selling costs the same server pause as opening, so it runs in batches",
	Range = { 1, 50 },
	Increment = 1,
	CurrentValue = tonumber(Saved.sellEvery) or 8,
	Flag = "SellEvery",
})

ui.forceSellAt = ActionBox:CreateStepper({
	Name = "Force sell at inventory",
	Desc = "The bag holds " .. tostring(INVENTORY_MAX) .. " items; sell at this fill level",
	Range = { 100, INVENTORY_MAX },
	Increment = 10,
	CurrentValue = tonumber(Saved.forceSellAt) or 450,
	Flag = "ForceSellAt",
})

ActionBox:CreateButtonRow({
		{
			Name = "Sell now",
			Style = "Primary",
			Callback = function()
				State.selling = false
				local sold, gained = sellNow("manual")
				if sold == 0 then
					notify("Robscript Team - Caser", localize("Nothing matches the filters"), "Warning")
				elseif sold then
					notify("Robscript Team - Caser", localize("Sold %d items for %s", sold, money(gained)), "Success")
				end
			end,
		},
		{
			Name = "Refresh",
			Callback = function()
				if refreshState() then
					pushLog("<Muted>" .. localize("profile refreshed") .. "</Muted>")
				else
					notify("Robscript Team - Caser", localize("State request failed"), "Error")
				end
			end,
		},
})

ActionBox:CreateStatus({
	Name = "Inventory",
	Style = "Row",
	Pin = true,
	UpdateRate = 0.5,
	Update = function()
		local count = #inventory()
		local text = string.format("%d / %d", count, INVENTORY_MAX)
		if count >= (tonumber(valueOf(ui.forceSellAt, INVENTORY_MAX)) or INVENTORY_MAX) then
			return "<Error>" .. text .. "</Error>"
		end
		return text
	end,
})

ActionBox:CreateStatus({
	Name = "Matches",
	Style = "Row",
	UpdateRate = 0.6,
	Update = function()
		local ids, worth = collectSellable(currentFilters())
		return localize("%d items, %s", #ids, money(worth))
	end,
})

ActionBox:CreateStatus({
	Name = "Sold",
	Style = "Stat",
	Update = function()
		return tostring(State.stats.sold)
	end,
})

ActionBox:CreateStatus({
	Name = "Earned",
	Style = "Stat",
	Update = function()
		return money(State.stats.earned)
	end,
})

ActionBox:CreateStatus({
	Name = "Best drop",
	Style = "Row",
	UpdateRate = 1,
	Update = function()
		if State.stats.best <= 0 then
			return "<Muted>nothing yet</Muted>"
		end
		return string.format("%s (%s)", State.stats.bestName, money(State.stats.best))
	end,
})

----- Tab: Logs -----

local LogTab = Window:CreateTab({ Name = "Logs", Icon = "scroll-text" })
local LogBox = LogTab:CreateGroupbox({ Name = "What the script is doing", Side = "Left" })

LogElement = LogBox:CreateLog({
	Name = "Activity",
	MaxEntries = 300,
	MaxRows = 16,
	Timestamps = true,
	EmptyText = "Nothing yet",
})

----- Tab: Info -----

local InfoTab = Window:CreateTab({ Name = "Info", Icon = "info" })
local InfoBox = InfoTab:CreateGroupbox({ Name = "Protocol", Side = "Left" })
local NumbersBox = InfoTab:CreateGroupbox({ Name = "Session", Side = "Right" })
local TelegramBox = InfoTab:CreateGroupbox({ Name = "Telegram alerts", Side = "Right" })

ui.telegramEnabled = TelegramBox:CreateToggle({
	Name = "Enable Telegram notifications",
	Desc = "Send a Telegram message when a dropped item reaches the minimum value.",
	Flag = "TelegramEnabled",
	CurrentValue = Saved.telegramEnabled == true,
})

ui.telegramToken = TelegramBox:CreateInput({
	Name = "Bot token",
	Desc = "Paste the token from BotFather. It is used only for this session and is not saved.",
	PlaceholderText = "123456789:AA...",
	CurrentValue = "",
})

ui.telegramChatId = TelegramBox:CreateInput({
	Name = "Chat ID",
	Desc = "Your numeric Telegram user or group ID",
	PlaceholderText = "123456789",
	CurrentValue = "",
})

ui.telegramMinValue = TelegramBox:CreateSlider({
	Name = "Minimum item value",
	Desc = "Items below this value will not trigger a notification",
	Range = { 0, 300000 },
	Increment = 50,
	CurrentValue = tonumber(Saved.telegramMinValueU) or 1000,
	Suffix = " ◈",
	Flag = "TelegramMinValue",
})

TelegramBox:CreateButtonRow({
		{
			Name = "Send test message",
			Style = "Primary",
			Callback = function()
				local queued, failure = queueTelegramMessage("🔔 " .. localize("Telegram test message from CaserHub."))
				if queued then
					notify("Robscript Team - Caser", localize("Telegram message queued"), "Success")
				else
					notify("Robscript Team - Caser", tostring(failure), "Warning")
				end
			end,
		},
})

NumbersBox:CreateDropdown({
	Name = "Language",
	Desc = "Choose the interface language. Click the flag in the window header to switch languages at any time.",
	Options = { "English", "Русский" },
	CurrentOption = initialLanguage == "ru" and "Русский" or "English",
	Callback = function(option)
		if type(option) == "table" then
			option = option[1]
		end
		local selected = option == "Русский" and "ru" or "en"
		if type(Airflow.SetLanguage) == "function" then
			local ok, result = pcall(function()
				return Airflow:SetLanguage(selected)
			end)
			if ok and result ~= false then
				Saved.language = selected
				pcall(saveSaved)
			end
		end
	end,
})

InfoBox:CreateParagraph({
	Title = "Open",
	Content = "Request:InvokeServer(\"open\", { case = id, count = 1..6, turbo = true, free = true }) - the server answers with the dropped items and the fresh profile.",
})

InfoBox:CreateParagraph({
	Title = "Sell",
	Content = "Request:InvokeServer(\"sell\", { ids = { uid, ... } }) - chunked by " .. tostring(SELL_CHUNK) .. " ids per call.",
})

InfoBox:CreateParagraph({
	Title = "Limits",
	Content = "1..6 cases per call (10 with VIP or the preset pass), about one call per second, " .. tostring(INVENTORY_MAX) .. " inventory slots, the free case needs free opens from rank rewards.",
})

InfoBox:CreateStatus({
	Name = "Max per call",
	Style = "Row",
	UpdateRate = 2,
	Update = function()
		return tostring(maxOpenPerCall())
	end,
})

NumbersBox:CreateStatus({
	Name = "Calls",
	Style = "Row",
	Update = function()
		return tostring(State.stats.opens)
	end,
})

NumbersBox:CreateStatus({
	Name = "Cases",
	Style = "Row",
	Update = function()
		return tostring(State.stats.cases)
	end,
})

NumbersBox:CreateStatus({
	Name = "Dropped",
	Style = "Row",
	Update = function()
		return tostring(State.stats.dropped)
	end,
})

NumbersBox:CreateStatus({
	Name = "Balance",
	Style = "Row",
	Pin = true,
	UpdateRate = 0.5,
	Update = function()
		return money(credits())
	end,
})

NumbersBox:CreateStatus({
	Name = "Best observed case",
	Style = "Row",
	UpdateRate = 2,
	Update = function()
		local entry, averageValue, averageNet, record = bestObservedCase()
		if not entry then
			return "<Muted>" .. localize("No samples") .. "</Muted>"
		end
		return tostring(entry.case.name) .. " | " .. money(averageNet) .. " / open (" .. tostring(record.opens) .. ")"
	end,
})

NumbersBox:CreateButton({
	Name = "Reset profit data",
	Style = "Danger",
	Callback = function()
		State.casePerformance = {}
		State.profitSelectedCase = nil
		State.profitSelectedAverage = nil
		State.profitSelectedNet = nil
		State.profitSelectedSamples = nil
		State.profitFallbackWarned = false
		pcall(saveSaved)
		notify("Robscript Team - Caser", localize("Profit data reset"), "Success")
	end,
})

NumbersBox:CreateStatus({
	Name = "Free case opens",
	Style = "Row",
	Update = function()
		local map = State.profile and State.profile.freeOpens
		if type(map) ~= "table" then
			return "<Muted>none</Muted>"
		end
		local parts = {}
		for caseId, count in pairs(map) do
			table.insert(parts, tostring(caseId) .. ": " .. tostring(count))
		end
		table.sort(parts)
		if #parts == 0 then
			return "<Muted>none</Muted>"
		end
		return table.concat(parts, ", ")
	end,
})

NumbersBox:CreateStatus({
	Name = "Game screens",
	Style = "Row",
	Pin = true,
	UpdateRate = 1,
	Update = function()
		-- Config restores change the flag without running its callback, so the switch on the Cases
		-- tab stays the source of truth and the bridge follows it here once a second.
		if ui.gameLive then
			local wanted = toggleOf(ui.gameLive)
			if wanted ~= GameBridge.enabled then
				GameBridge.enabled = wanted
				GameBridge.status = wanted and (GameBridge.apply and "linked" or "searching") or "off"
				if not wanted then
					GameBridge.queue = {}
				elseif not GameBridge.apply then
					task.spawn(function()
						ensureGameBridge()
					end)
				end
			end
		end
		if not GameBridge.enabled then
			return "<Muted>off</Muted>"
		end
		if GameBridge.apply then
			return "<Success>live</Success> " .. tostring(GameBridge.pushed)
		end
		if GameBridge.status == "unavailable" then
			local text = tostring(GameBridge.reason or "not found")
			text = string.gsub(text, "&", "&amp;")
			text = string.gsub(text, "<", "&lt;")
			text = string.gsub(text, ">", "&gt;")
			return "<Warning>" .. text .. "</Warning>"
		end
		return "<Muted>linking</Muted>"
	end,
})

NumbersBox:CreateButton({
	Name = "Destroy hub",
	Style = "Danger",
	Callback = function()
		local api = getgenv().CaserHub
		if api and type(api.destroy) == "function" then
			api.destroy()
		end
	end,
})

----- Boot -----

task.spawn(function()
	-- Link the game's own screens first, so even the very first state sync reaches them.
	if GameBridge.enabled then
		ensureGameBridge()
	end
	refreshState()
	if State.vip or presetUnlocked() then
		pushLog("<Success>" .. localize("VIP/preset detected") .. "</Success> - " .. localize("up to %d cases per call", 10))
	end
	pushLog("<Muted>Robscript Team - Caser ready</Muted> - " .. localize("%d cases in the list", #CaseList))
	if not GameBridge.enabled then
		pushLog("<Muted>" .. localize("Live game screens are off") .. "</Muted> - " .. localize("switch them on in the Cases tab"))
	elseif GameBridge.apply then
		pushLog("<Success>" .. localize("Game screens linked") .. "</Success> - " .. localize("balance, inventory and drops update live"))
	else
		-- The game client may still be building itself; keep trying quietly in the background.
		task.spawn(function()
			for _ = 1, 20 do
				task.wait(3)
				if not GameBridge.enabled or GameBridge.apply then
					return
				end
				GameBridge.status = "searching"
				if ensureGameBridge() then
					pushLog("<Success>" .. localize("Game screens linked") .. "</Success> - " .. localize("balance, inventory and drops update live"))
					return
				end
			end
			pushLog("<Warning>" .. localize("Game screens stay frozen until a rejoin") .. "</Warning> - " .. tostring(GameBridge.reason or localize("not found")))
		end)
	end
end)

----- Public API -----

local api = {}

local function destroy()
	State.running = false
	State.destroyed = true
	State.token = State.token + 1
	GameBridge.enabled = false
	GameBridge.queue = {}
	pcall(saveSaved)
	pcall(function()
		Window:Destroy()
	end)
	if getgenv().CaserHub == api then
		getgenv().CaserHub = nil
	end
end

api = {
	state = State,
	stats = State.stats,
	open = function(count)
		if count then
			pcall(function()
				ui.casesPerOpen:Set(tonumber(count) or 6)
			end)
		end
		return openAttempt()
	end,
	start = function()
		pcall(function()
			ui.autoOpen:Set(true, true)
		end)
		startLoop()
	end,
	stop = function()
		stopLoop("api")
	end,
	sell = function()
		return sellNow("api")
	end,
	refresh = refreshState,
	telegramTest = function()
		return queueTelegramMessage("🔔 " .. localize("Telegram test message from CaserHub."))
	end,
	credits = credits,
	inventory = inventory,
	money = money,
	gameMoney = gameMoney,
	unitsToCredits = unitsToCredits,
	filterPreview = function()
		local ids, worth = collectSellable(currentFilters())
		return { count = #ids, value = worth }
	end,
	bestObservedCase = bestObservedCase,
	sessionCashProfit = sessionCashProfit,
	skip = State.skipped,
	destroy = destroy,
	saveConfig = saveSaved,
	configFile = CONFIG_FILE,
	window = Window,
	ui = ui,
	gameBridge = GameBridge,
	relink = function()
		GameBridge.apply = nil
		GameBridge.failures = 0
		GameBridge.status = "searching"
		return ensureGameBridge()
	end,
}

getgenv().CaserHub = api

pushLog("<Success>Robscript Team - Caser loaded</Success> - RightControl toggles the window")

-- Registered last on purpose: the loop compares itself with getgenv().CaserHub, so it has to
-- run after the hub published itself there.
task.spawn(function()
	local owner = api
	while owner ~= nil and getgenv().CaserHub == owner and not State.destroyed do
		task.wait(10)
		if getgenv().CaserHub == owner and not State.destroyed then
			pcall(saveSaved)
		end
	end
end)
