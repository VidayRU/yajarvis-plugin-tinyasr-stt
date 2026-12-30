# Сборка из исходников

Всё воспроизводимо: исходники демона — в `daemon/`, библиотека — [tinyasr](https://github.com/dkaraush/tinyasr) (GPL-3.0), модель — [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR) (Apache-2.0).

## 0. Что где

```
daemon/            демон tinyasrd (Rust, без зависимостей кроме tinyasr)
plugin/            Lua-плагин для ядра YaJarvis (jarvis-plugin.zip = plugin.json + main.lua в корне)
scripts/zigcc-wrapper.sh   обёртка линкера для кросс-сборки через zig
install.sh         установщик на колонку (запускается на ПК)
```

## 1. Демон tinyasrd

### Зависимости

```bash
git clone https://github.com/dkaraush/tinyasr.git   # рядом с daemon/
# структура: .../tinyasr  и  .../daemon (Cargo.toml ссылается на path = "../tinyasr")
```

Профиль релиза (уже в `daemon/Cargo.toml`): `opt-level=3`, `lto=true`,
`codegen-units=1`, `panic=abort`, `strip=true`.

### Вариант A: кросс-сборка x86_64 Linux -> aarch64-musl (проверено)

Колонке нужен **статический** бинарник (в прошивке нет ни динамического
рантайма, ни пакетного менеджера). Проверенная цепочка — Docker + zig:

```bash
docker run --rm -it -v "$PWD:/src" -w /src/daemon rust:1-slim bash
# внутри контейнера:
apt-get update && apt-get install -y wget xz-utils
# zig 0.13:
wget -q https://ziglang.org/download/0.13.0/zig-linux-x86_64-0.13.0.tar.xz
tar xf zig-linux-x86_64-0.13.0.tar.xz
export PATH="/src/zig-linux-x86_64-0.13.0:$PATH"   # если zig распакован рядом
rustup target add aarch64-unknown-linux-musl
cargo install cargo-zigbuild
cargo zigbuild --release --target aarch64-unknown-linux-musl
# -> target/aarch64-unknown-linux-musl/release/tinyasrd  (~0.95 МБ, статика, musl)
```

Нюансы:
- `cargo-zigbuild` сам подключает zig как линкер/CC. Альтернатива без
  cargo-zigbuild — `RUSTFLAGS="-C linker=scripts/zigcc-wrapper.sh"` (обёртка
  убирает флаг `-mfix-cortex-a53-843419`, который zig 0.13 не знает).
- QEMU/binfmt не нужен: сборка нативная, кросс-ится только линковка.

### Вариант B: сборка прямо на aarch64 (любой aarch64-сервер/одноплатник; на самой колонке Rust нет):

```bash
cargo build --release   # профилем из Cargo.toml; бинарник получится динамическим
                        # против glibc — для статики нужен вариант A или musl-target
```

### Проверка бинарника

```bash
# на машине с aarch64 или в qemu:
./tinyasrd --data /путь/с/моделями --threads 3 --lang ru --beam 1 --port 8765 --log /tmp/tinyasrd.log
wget -qO- http://127.0.0.1:8765/health
# -> {"ok":true,"version":10,...,"threads":3,"beam":1,...}
```

Модель кладётся в `<data>/models/en-ru-uk.tzf` и `<data>/models/silero_vad.onnx`
(см. главный README, раздел «Модель»).

## 2. Плагин

Сборка не нужна — это два файла. Плагин-архив для установки через панель:

```bash
cd plugin
zip ../jarvis-plugin.zip plugin.json main.lua   # файлы строго в КОРНЕ архива
```

Ядро при установке из GitHub-релиза ищет ассет `jarvis-plugin-arm64.zip`
или `jarvis-plugin.zip` (см. `plugins/install.rs` в YaJarvis).

Перед публикацией Lua-файлы стоит прогнать через любой Lua-парсер:
ядро исполняет `main.lua` в песочнице mlua (только TABLE/STRING/MATH/UTF8),
синтаксическая ошибка = плагин не запустится.

## 3. Релиз (набор ассетов)

К тегу GitHub Release прикрепляются:

| Ассет | Назначение |
|---|---|
| `jarvis-plugin.zip` | установка плагина из панели (каталог «От сообщества») |
| `tinyasrd` | демон aarch64-musl (статика) |
| `en-ru-uk.tzf.gz` | модель (распаковывается установщиком) |
| `silero_vad.onnx.gz` | VAD |
| `SHA256SUMS` | контрольные суммы (ядро проверяет zip по нему) |
| `install.sh` | установщик (скачивается напрямую по ссылке releases/latest/download) |

Формат `SHA256SUMS` — стандартный sha256sum (`<hex>  <имя>`), без пути.

## 4. Версии

- Ядро YaJarvis: проверено на 0.11.5 (контракт `api: 1`, `min_core: 0.11.0`).
- tinyasr: library version 0.1.0, коммит на момент сборки — см. `Cargo.lock`
  у себя при пересборке; модель зафиксирована коммитом HF (см. README).