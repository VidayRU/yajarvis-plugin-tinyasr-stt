-- TinyASR STT: полностью локальное распознавание речи на самой колонке.
-- Тонкий клиент нативного демона tinyasrd (127.0.0.1:8765), который держит
-- модель TelegramMessenger/TinyASR (en-ru-uk, INT4) и распознаёт WAV целиком.
-- Плагин предоставляет ТОЛЬКО этап stt: LLM и TTS выбираются в профиле из
-- других движков/плагинов (или «none», если озвучка не нужна).
--
-- Контракт ядра (0.11.x):
--   transcribe(req) -> { text }; req = { audio_b64, format="wav", rate=16000, ... }
--
-- Настройки (применяются при сохранении через M.configure):
--   server_url   — адрес демона (по умолчанию http://127.0.0.1:8765)
--   memory_mode  — «По требованию» (resident=false) или «Постоянно в памяти» (resident=true)
--   lang         — язык распознавания (ru/en/uk)
--
-- Действия панели:
--   install-tinyasr — проверить демон; если не найден, показать однострочную
--                      команду установки с компьютера (Lua-плагин не может сам
--                      писать файлы на диск — это ограничение песочницы ядра).
--   test            — статус демона.
--   unload-model    — выгрузить модель из ОЗУ.
--
-- ВАЖНО (ядро): action.id и prompt.step — ^[a-z0-9][a-z0-9-]{1,31}$, БЕЗ подчёркиваний.
-- Сообщение panel_action — не длиннее 500 символов.

local M = {}

local DEFAULT_URL = "http://127.0.0.1:8765"
local REPO = "VidayRU/yajarvis-plugin-tinyasr-stt"

local MEMORY_RESIDENT = {
  ["По требованию (экономия памяти)"] = false,
  ["Постоянно в памяти (быстрый отклик)"] = true,
}

local function cfg()
  local s = jarvis.settings or {}
  local url = s.server_url
  if type(url) ~= "string" or url == "" then url = DEFAULT_URL end
  url = url:gsub("/+$", "")
  local lang = s.lang
  if type(lang) ~= "string" or lang == "" then lang = "ru" end
  return url, lang
end

local function post_json(url, body, timeout_ms)
  return pcall(jarvis.fetch, url, {
    method = "POST",
    headers = { ["Content-Type"] = "application/json" },
    body = jarvis.json.encode(body),
    timeout_ms = timeout_ms,
  })
end

local function get_json(url, timeout_ms)
  return pcall(jarvis.fetch, url, { timeout_ms = timeout_ms })
end

local function decode_body(res)
  if type(res) ~= "table" or not res.ok then return nil end
  local ok, data = pcall(jarvis.json.decode, res.body)
  if not ok or type(data) ~= "table" then return nil end
  return data
end

local function clip(s, n)
  s = tostring(s or "")
  if #s > n then s = s:sub(1, n) .. "…" end
  return s
end

-- ===== STT =====
function M.transcribe(req)
  if type(req) ~= "table" or type(req.audio_b64) ~= "string" or req.audio_b64 == "" then
    return { text = "" }
  end
  local url, lang = cfg()
  local rate = tonumber(req.rate) or 16000
  -- Первый запрос в ленивом режиме включает загрузку модели (~38 МБ с флеш) —
  -- даём запас времени; дальше распознавание идёт быстро.
  local ok_req, res = post_json(url .. "/stt", {
    audio_b64 = req.audio_b64, rate = rate, lang = lang,
  }, 40000)
  if not ok_req then
    jarvis.status("Слух: демон не отвечает (" .. url .. ")")
    jarvis.log("stt: fetch упал: " .. tostring(res))
    return { text = "" }
  end
  if type(res) ~= "table" or not res.ok then
    jarvis.status("Слух: демон кодом " .. tostring(res and res.status))
    return { text = "" }
  end
  local data = decode_body(res)
  if not data or data.error then
    jarvis.log("stt: ошибка демона: " .. clip(data and data.error or "странный ответ", 200))
    return { text = "" }
  end
  local text = tostring(data.text or "")
  jarvis.log("stt: '" .. clip(text, 80) .. "' (" .. tostring(data.ms or "?") .. " мс)")
  return { text = text }
end

-- ===== Панель =====

-- Опрос демона: nil, если не отвечает; иначе таблица health.
local function health(url)
  local ok_h, hres = get_json(url .. "/health", 8000)
  if not ok_h or type(hres) ~= "table" or not hres.ok then return nil end
  return decode_body(hres)
end

local function status_message(h)
  local model = h.model == "loaded" and "модель в памяти"
    or "модель не загружена (загрузится при первом запросе)"
  return "tinyasr v" .. tostring(h.version or "?") .. ", язык "
    .. tostring(h.lang or "?") .. ", потоков " .. tostring(h.threads or "?")
    .. ", beam " .. tostring(h.beam or "?") .. ". " .. model
    .. ". Режим: " .. (h.resident and "постоянно в памяти" or "по требованию") .. "."
end

function M.panel_action(req)
  local action = type(req) == "table" and req.action or nil
  local url = cfg()

  if action == "test" then
    local h = health(url)
    if not h then
      return { message = "Демон " .. url .. " не отвечает. Нажмите «Установить TinyASR» — там команда установки." }
    end
    return { message = status_message(h) }
  end

  if action == "install-tinyasr" then
    local h = health(url)
    if h then
      return { message = " TinyASR уже установлен и работает. " .. status_message(h) }
    end
    return { message =
      "Демон не найден на " .. url .. ". Установка — одной командой с компьютера "
      .. "(нужен adb; колонка в той же сети):\n"
      .. "1) adb connect IP-КОЛОНКИ:5555\n"
      .. "2) bash <(curl -fsSL https://github.com/" .. REPO
      .. "/releases/latest/download/install.sh) --speaker IP-КОЛОНКИ\n"
      .. "Варианты для Windows и установки по SSH — в README репозитория "
      .. "(github.com/" .. REPO .. ")." }
  end

  if action == "unload-model" then
    local ok_u, ures = post_json(url .. "/unload", {}, 8000)
    if not ok_u or type(ures) ~= "table" or not ures.ok then
      return { message = "Не получилось выгрузить модель (демон не отвечает?)" }
    end
    return { message = "Модель выгружена, ~46 МБ ОЗУ освобождены. При следующем запросе загрузится заново." }
  end

  return { message = "Неизвестное действие" }
end

-- ===== Настройки: режим памяти применяется при сохранении =====
function M.configure(settings)
  local s = type(settings) == "table" and settings or (jarvis.settings or {})
  local label = s.memory_mode
  if type(label) ~= "string" then return end
  local resident = MEMORY_RESIDENT[label]
  if resident == nil then return end
  local url = cfg()
  local ok_p, pres = post_json(url .. "/config", { resident = resident }, 15000)
  local pdata = ok_p and decode_body(pres)
  if not pdata or pdata.error then
    jarvis.status("Слух: демон не принял режим памяти — "
      .. clip(pdata and pdata.error or "нет ответа", 80))
    return
  end
  jarvis.status("Слух: режим памяти — " .. label)
  jarvis.log("configure: resident=" .. tostring(resident))
end

return M