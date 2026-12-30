// tinyasrd — локальный STT-демон на Яндекс Станции Лайт поверх tinyasr (TelegramMessenger/TinyASR).
//
// Слушает 127.0.0.1:8765 (HTTP/1.1, без зависимостей):
//   GET  /health                 -> {ok, version, model, resident, lang, threads, beam}
//   POST /config {resident?}     -> режим загрузки модели; сохраняется в config.json
//   POST /stt {audio_b64, rate?, lang?} -> {ok, text, ms}   (wav s16le/float, mono)
//   POST /unload                 -> выгрузить модель из памяти
//
// Режимы:
//   resident = true  — модель грузится при старте и держится в памяти всегда;
//   resident = false — ленивая загрузка: при первом /stt, выгрузка после idle_unload_secs простоя.
//
// Запуск: tinyasrd --data /data/opt/tinyasrd [--port 8765] [--threads 3] [--lang ru]
//          [--beam 1] [--idle-unload 180] [--resident]

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::{Duration, Instant};

use tinyasr::{Models, Transcription};

struct Args {
    data: String,
    port: u16,
    threads: usize,
    lang: String,
    beam: usize,
    idle_unload_secs: u64,
    resident: bool,
    log: String,
}

fn parse_args() -> Args {
    let mut a = Args {
        data: "/data/opt/tinyasrd".into(),
        port: 8765,
        threads: 3,
        lang: "ru".into(),
        beam: 1,
        idle_unload_secs: 180,
        resident: false,
        log: String::new(),
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        let mut val = || it.next().unwrap_or_default();
        match arg.as_str() {
            "--data" => a.data = val(),
            "--port" => a.port = val().parse().unwrap_or(8765),
            "--threads" => a.threads = val().parse().unwrap_or(3).clamp(1, 4),
            "--lang" => a.lang = val(),
            "--beam" => a.beam = val().parse().unwrap_or(1).clamp(1, 8),
            "--idle-unload" => a.idle_unload_secs = val().parse().unwrap_or(180),
            "--resident" => a.resident = true,
            "--log" => a.log = val(),
            _ => {}
        }
    }
    a
}

// ---------------- base64 ----------------

fn b64_val(c: u8) -> Option<u32> {
    match c {
        b'A'..=b'Z' => Some((c - b'A') as u32),
        b'a'..=b'z' => Some((c - b'a') as u32 + 26),
        b'0'..=b'9' => Some((c - b'0') as u32 + 52),
        b'+' | b'-' => Some(62),
        b'/' | b'_' => Some(63),
        _ => None,
    }
}

fn b64_decode(s: &str) -> Vec<u8> {
    let mut acc: u32 = 0;
    let mut bits = 0;
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    for &c in s.as_bytes() {
        if c == b'=' || c == b'\n' || c == b'\r' || c == b' ' {
            continue;
        }
        if let Some(v) = b64_val(c) {
            acc = (acc << 6) | v;
            bits += 6;
            if bits >= 8 {
                bits -= 8;
                out.push((acc >> bits) as u8);
            }
        }
    }
    out
}

// ---------------- минимальный JSON ----------------

fn json_str<'a>(body: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{}\"", key);
    let i = body.find(&pat)? + pat.len();
    let rest = body[i..].trim_start();
    let rest = rest.strip_prefix(':')?;
    let rest = rest.trim_start();
    let rest = rest.strip_prefix('"')?;
    let end = rest.find('"')?;
    Some(&rest[..end])
}

fn json_bool(body: &str, key: &str) -> Option<bool> {
    let pat = format!("\"{}\"", key);
    let i = body.find(&pat)? + pat.len();
    let rest = body[i..].trim_start().strip_prefix(':')?.trim_start();
    if rest.starts_with("true") {
        Some(true)
    } else if rest.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn json_num(body: &str, key: &str) -> Option<f64> {
    let pat = format!("\"{}\"", key);
    let i = body.find(&pat)? + pat.len();
    let rest = body[i..].trim_start().strip_prefix(':')?.trim_start();
    let end = rest
        .find(|c: char| !(c.is_ascii_digit() || c == '-' || c == '+' || c == '.'))
        .unwrap_or(rest.len());
    rest[..end].parse().ok()
}

fn json_escape(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o
}

// ---------------- WAV -> f32 mono 16k ----------------

fn wav_to_pcm(wav: &[u8], target_rate: u32) -> Option<Vec<f32>> {
    // Заголовок RIFF: ищем chunk "data" с offset 12.
    if wav.len() < 44 || &wav[0..4] != b"RIFF" {
        return None;
    }
    let mut pos = 12usize;
    let mut fmt_rate = 0u32;
    let mut fmt_bits = 0u16;
    let mut fmt_float = false;
    let mut data: &[u8] = &[];
    while pos + 8 <= wav.len() {
        let id = &wav[pos..pos + 4];
        let sz = u32::from_le_bytes([wav[pos + 4], wav[pos + 5], wav[pos + 6], wav[pos + 7]]) as usize;
        let body = pos + 8;
        if body + sz > wav.len() {
            break;
        }
        match id {
            b"fmt " if sz >= 16 => {
                fmt_rate = u32::from_le_bytes([wav[body + 4], wav[body + 5], wav[body + 6], wav[body + 7]]);
                fmt_bits = u16::from_le_bytes([wav[body + 14], wav[body + 15]]);
                let tag = u16::from_le_bytes([wav[body + 8], wav[body + 9]]);
                fmt_float = tag == 3;
            }
            b"data" => data = &wav[body..body + sz],
            _ => {}
        }
        pos = body + sz + (sz & 1); // выравнивание 2 байта
    }
    if data.is_empty() || fmt_rate == 0 {
        return None;
    }
    let pcm: Vec<f32> = match (fmt_bits, fmt_float) {
        (16, false) => data
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
            .collect(),
        (32, true) => data
            .chunks_exact(4)
            .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect(),
        (32, false) => data
            .chunks_exact(4)
            .map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]]) as f32 / 2147483648.0)
            .collect(),
        _ => return None,
    };
    // Линейная передискретизация до 16 кГц.
    if fmt_rate == 16000 {
        return Some(pcm);
    }
    let ratio = target_rate as f64 / fmt_rate as f64;
    let n = (pcm.len() as f64 * ratio).floor() as usize;
    let mut out = Vec::with_capacity(n);
    for i in 0..n {
        let x = i as f64 / ratio;
        let i0 = x.floor() as usize;
        let i1 = (i0 + 1).min(pcm.len() - 1);
        let f = (x - i0 as f64) as f32;
        out.push(pcm[i0] * (1.0 - f) + pcm[i1] * f);
    }
    Some(out)
}

// ---------------- состояние ----------------

struct State {
    models: Option<Models>,
    args: Args,
    cfg_path: String,
    last_used: Instant,
}

impl State {
    fn load_models(&mut self) -> Result<(), String> {
        if self.models.is_some() {
            return Ok(());
        }
        let asr = format!("{}/models/{}.tzf", self.args.data, "en-ru-uk");
        let vad = format!("{}/models/silero_vad.onnx", self.args.data);
        let mut m = Models::load_file(&asr, &vad).map_err(|e| format!("load: {}", e))?;
        m.set_threads(self.args.threads);
        self.models = Some(m);
        log(&format!("model loaded ({} threads)", self.args.threads));
        Ok(())
    }

    fn unload_models(&mut self) {
        if self.models.take().is_some() {
            log("model unloaded");
        }
    }

    fn resident(&self) -> bool {
        self.args.resident
    }

    fn save_resident(&self) {
        let body = format!("{{\"resident\":{}}}\n", self.resident());
        let _ = std::fs::write(&self.cfg_path, body);
    }

    fn load_resident_cfg(&mut self) {
        if let Ok(s) = std::fs::read_to_string(&self.cfg_path) {
            if let Some(r) = json_bool(&s, "resident") {
                self.args.resident = r;
            }
        }
    }

    fn stt(&mut self, body: &str) -> String {
        let t0 = Instant::now();
        let audio_b64 = match json_str(body, "audio_b64") {
            Some(s) => s,
            None => return err_resp("no audio_b64"),
        };
        let rate = json_num(body, "rate").unwrap_or(16000.0) as u32;
        let lang = json_str(body, "lang").unwrap_or(&self.args.lang).to_string();
        if self.load_models().is_err() {
            // повторим одну попытку: файл мог быть ещё не на месте при первом вызове
            self.unload_models();
            return match self.load_models() {
                Ok(()) => self.stt_inner(audio_b64, rate, &lang, t0),
                Err(e) => err_resp(&e),
            };
        }
        self.stt_inner(audio_b64, rate, &lang, t0)
    }

    fn stt_inner(&mut self, audio_b64: &str, rate: u32, lang: &str, t0: Instant) -> String {
        let wav = b64_decode(audio_b64);
        let pcm = match wav_to_pcm(&wav, 16000) {
            Some(p) if p.iter().any(|&x| x != 0.0) => p,
            _ => return r#"{"ok":false,"error":"empty or bad audio"}"#.to_string(),
        };
        let models = match self.models.as_ref() {
            Some(m) => m,
            None => return err_resp("model not loaded"),
        };
        let beam = self.args.beam;
        let mut tr = match Transcription::new(models, lang, beam) {
            Ok(t) => t,
            Err(e) => return err_resp(&e),
        };
        tr.push(&pcm);
        tr.finish();
        let mut text = String::new();
        for words in tr {
            for w in words {
                if w.join && !text.is_empty() {
                    text.push_str(&w.text);
                } else {
                    if !text.is_empty() {
                        text.push(' ');
                    }
                    text.push_str(&w.text);
                }
            }
        }
        let ms = t0.elapsed().as_millis();
        log(&format!(
            "stt: '{}' ({} ms, {} bytes pcm)",
            text,
            ms,
            pcm.len() * 2
        ));
        self.last_used = Instant::now();
        format!(
            "{{\"ok\":true,\"text\":\"{}\",\"ms\":{}}}",
            json_escape(&text),
            ms
        )
    }
}

fn err_resp(msg: &str) -> String {
    format!("{{\"ok\":false,\"error\":\"{}\"}}", json_escape(msg))
}

static LOG_PATH: std::sync::OnceLock<String> = std::sync::OnceLock::new();

fn log(msg: &str) {
    let line = format!("{} {}\n", chrono_like_now(), msg);
    eprint!("{}", line);
    // start-stop-daemon -b на BusyBox не сохраняет stderr — пишем в файл сами.
    if let Some(p) = LOG_PATH.get() {
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(p) {
            let _ = f.write_all(line.as_bytes());
        }
    }
}

fn chrono_like_now() -> String {
    // Без зависимостей: epoch-секунды достаточно для журнала на колонке.
    format!("[{}]", std::time::UNIX_EPOCH.elapsed().map(|e| e.as_secs()).unwrap_or(0))
}

// ---------------- HTTP ----------------

fn read_request(stream: &mut TcpStream) -> Option<(String, String)> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    // заголовки до \r\n\r\n
    let header_end;
    loop {
        stream.set_read_timeout(Some(Duration::from_secs(10))).ok()?;
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = p + 4;
            break;
        }
        if buf.len() > 8 * 1024 * 1024 {
            return None;
        }
    }
    let head = String::from_utf8_lossy(&buf[..header_end]).into_owned();
    let mut lines = head.lines();
    let req_line = lines.next()?.to_string();
    let mut parts = req_line.split(' ');
    let method = parts.next()?.to_string();
    let path = parts.next()?.to_string();
    let mut content_length = 0usize;
    for l in lines {
        let ll = l.to_ascii_lowercase();
        if ll.starts_with("content-length:") {
            content_length = ll[15..].trim().parse().unwrap_or(0);
        }
    }
    let mut body = buf[header_end..].to_vec();
    while body.len() < content_length {
        stream.set_read_timeout(Some(Duration::from_secs(10))).ok()?;
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    Some((format!("{} {}", method, path), String::from_utf8_lossy(&body).into_owned()))
}

fn respond(stream: &mut TcpStream, status: &str, body: &str) {
    let resp = format!(
        "HTTP/1.1 {} \r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        status,
        body.len(),
        body
    );
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn main() {
    let args = parse_args();
    if !args.log.is_empty() {
        let _ = LOG_PATH.set(args.log.clone());
    }
    let cfg_path = format!("{}/config.json", args.data);
    let mut st = State {
        models: None,
        args,
        cfg_path,
        last_used: Instant::now(),
    };
    st.load_resident_cfg();
    if st.resident() {
        if st.load_models().is_err() {
            log("resident load failed; continuing lazy");
            st.args.resident = false;
        }
    }

    let addr = format!("127.0.0.1:{}", st.args.port);
    let listener = match TcpListener::bind(&addr) {
        Ok(l) => l,
        Err(e) => {
            log(&format!("bind {}: {}", addr, e));
            std::process::exit(1);
        }
    };
    listener.set_nonblocking(true).ok();
    log(&format!(
        "tinyasrd listening on {} (resident={}, idle_unload={}s, lang={}, beam={})",
        addr, st.resident(), st.args.idle_unload_secs, st.args.lang, st.args.beam
    ));

    loop {
        match listener.accept() {
            Ok((mut stream, _)) => {
                st.last_used = Instant::now();
                if let Some((req, body)) = read_request(&mut stream) {
                    let (method, path) = req.split_once(' ').unwrap_or((&req, ""));
                    let (status, resp) = match (method, path) {
                        ("GET", "/health") => {
                            let model = if st.models.is_some() { "loaded" } else { "unloaded" };
                            (
                                "200 OK",
                                format!(
                                    "{{\"ok\":true,\"version\":{},\"model\":\"{}\",\"resident\":{},\"lang\":\"{}\",\"threads\":{},\"beam\":{},\"idle_unload\":{}}}",
                                    tinyasr::version(),
                                    model,
                                    st.resident(),
                                    st.args.lang,
                                    st.args.threads,
                                    st.args.beam,
                                    st.args.idle_unload_secs
                                ),
                            )
                        }
                        ("POST", "/config") => {
                            match json_bool(&body, "resident") {
                                Some(r) => {
                                    st.args.resident = r;
                                    st.save_resident();
                                    if r {
                                        match st.load_models() {
                                            Ok(()) => (
                                                "200 OK",
                                                "{\"ok\":true,\"resident\":true}".to_string(),
                                            ),
                                            Err(e) => (
                                                "500 Internal Server Error",
                                                err_resp(&e),
                                            ),
                                        }
                                    } else {
                                        st.unload_models();
                                        (
                                            "200 OK",
                                            "{\"ok\":true,\"resident\":false}".to_string(),
                                        )
                                    }
                                }
                                None => ("400 Bad Request", err_resp("need {\"resident\": bool}")),
                            }
                        }
                        ("POST", "/unload") => {
                            st.unload_models();
                            ("200 OK", "{\"ok\":true}".to_string())
                        }
                        ("POST", "/stt") => ("200 OK", st.stt(&body)),
                        _ => ("404 Not Found", err_resp("not found")),
                    };
                    respond(&mut stream, status, &resp);
                }
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                // выгрузка по простою (только в ленивом режиме)
                if !st.resident()
                    && st.models.is_some()
                    && st.last_used.elapsed() > Duration::from_secs(st.args.idle_unload_secs)
                {
                    st.unload_models();
                }
                std::thread::sleep(Duration::from_millis(500));
            }
            Err(_) => std::thread::sleep(Duration::from_millis(200)),
        }
    }
}