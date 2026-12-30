#!/bin/sh
# zigcc — обёртка над zig cc для rustc при кросс-сборке x86_64 -> aarch64.
# Убирает -mfix-cortex-a53-843419 (rustc добавляет его для
# aarch64-unknown-linux-musl, а zig 0.13 этот флаг не знает)
# и явно задаёт -target aarch64-linux-musl.
# Использование: RUSTFLAGS="-C linker=/path/to/zigcc" cargo build --target aarch64-unknown-linux-musl
args=""
for a in "$@"; do
  case "$a" in
    -mfix-cortex-a53-843419) ;;
    *) args="$args \"$a\"" ;;
  esac
done
eval "zig cc -target aarch64-linux-musl $args"