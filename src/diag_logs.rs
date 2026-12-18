// Envio dos logs da Equipe para a API (tela "Diagnóstico" do painel).
//
// - Automático: 2 minutos depois de abrir a Equipe e depois a cada 15 minutos.
// - Vai também o log do atualizador automático (C:\ProgramData\<app>\atualizador.log).
// - Manual: botão "Enviar logs agora" na aba Logs.
// - Só envia o que ainda não foi enviado: guarda, por arquivo, até que byte já foi
//   (diag-envio.json na pasta de logs). Arquivo novo vai inteiro, com limite.
// - Com login na Equipe vai pela conta; sem login, a API confere o ID e o UUID do dispositivo.
use hbb_common::{config::LocalConfig, log};
use serde_json::{json, Map, Value};
use std::{
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    time::{Duration, SystemTime},
};

const INTERVALO: Duration = Duration::from_secs(15 * 60);
const INTERVALO_SINAL: Duration = Duration::from_secs(10 * 60);
const ESPERA_INICIAL: Duration = Duration::from_secs(120);
const MAX_POR_ARQUIVO: u64 = 1024 * 1024;
const MAX_TOTAL: usize = 6 * 1024 * 1024;
// Na primeira vez (sem histórico), só arquivos mexidos nos últimos dias.
const DIAS_PRIMEIRO_ENVIO: u64 = 3;
const ARQUIVO_ESTADO: &str = "diag-envio.json";

static INICIADO: AtomicBool = AtomicBool::new(false);
static TRAVA: Mutex<()> = Mutex::new(());

pub fn iniciar() {
    if INICIADO.swap(true, Ordering::SeqCst) {
        return;
    }
    // Sinal com a versão (healthcheck): 20 s depois de abrir e a cada 10 minutos.
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_secs(20));
        log::info!("Diag: sinal ao abrir: {}", ping("abrir"));
        loop {
            std::thread::sleep(INTERVALO_SINAL);
            let r = ping("periodico");
            if r != "ok" {
                log::info!("Diag: sinal periódico: {}", r);
            }
        }
    });
    std::thread::spawn(|| {
        std::thread::sleep(ESPERA_INICIAL);
        loop {
            let r = enviar("automatico");
            log::info!("Diag: envio automático: {}", r);
            std::thread::sleep(INTERVALO);
        }
    });
}

/// Rota e cabeçalho do envio. Com login na Equipe: rota da conta (Bearer). Sem login:
/// rota "-dispositivo", em que a API confere o ID e o UUID deste dispositivo.
fn destino(rota: &str) -> (String, String) {
    let api = crate::ui_interface::get_api_server();
    let token = LocalConfig::get_option("access_token");
    if token.is_empty() {
        (format!("{}/api/diag/{}-dispositivo", api, rota), "X-Appelsoft: 1".to_owned())
    } else {
        (format!("{}/api/diag/{}", api, rota), "Authorization: Bearer ".to_owned() + &token)
    }
}

/// Sinal leve para o Diagnóstico: só a versão em uso, a máquina e se está instalada.
/// Não manda log. Vai ao abrir, a cada 15 minutos e ao fechar pela bandeja.
pub fn ping(motivo: &str) -> String {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let id = crate::ipc::get_id();
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let id = hbb_common::config::Config::get_id();
    #[cfg(windows)]
    let nao_instalada = !crate::platform::is_installed();
    #[cfg(not(windows))]
    let nao_instalada = false;
    let corpo = json!({
        "id": id,
        "maquina": crate::common::hostname(),
        "versao": versao_completa(),
        "plataforma": format!("{} {}", std::env::consts::OS, std::env::consts::ARCH),
        "motivo": motivo,
        "uuid": crate::encode64(hbb_common::get_uuid()),
        "nao_instalada": nao_instalada,
    });
    let (url, header) = destino("ping");
    match crate::post_request_sync(url, corpo.to_string(), &header) {
        Ok(t) if t.contains("\"ok\"") => "ok".to_owned(),
        Ok(t) => t.chars().take(120).collect(),
        Err(e) => e.to_string(),
    }
}

/// Sinal ao fechar: no máximo 3 segundos, para não segurar o fechamento.
pub fn ping_ao_fechar() {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(ping("fechar"));
    });
    let _ = rx.recv_timeout(Duration::from_secs(3));
}

/// Versão com o número do build (ex.: 1.5.3.41). Vem do atualizacao.json que o
/// instalador grava ao lado do executável; sem ele, a versão base (1.5.3).
pub fn versao_completa() -> String {
    // Primeiro a versão gravada no próprio binário (é a que está rodando de fato).
    if let Some(v) = crate::common::appelsoft_versao() {
        return v;
    }
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|p| p.join("atualizacao.json")))
        .and_then(|p| std::fs::read_to_string(p).ok())
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| v["versao"].as_str().map(|s| s.trim().to_owned()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| crate::VERSION.to_owned())
}

/// Data/hora do último envio com sucesso (texto para a tela) ou vazio.
pub fn ultimo_envio() -> String {
    ler_estado()
        .get("ultimo")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_owned()
}

fn pasta() -> PathBuf {
    PathBuf::from(crate::ui_interface::pasta_de_logs())
}

fn ler_estado() -> Map<String, Value> {
    std::fs::read_to_string(pasta().join(ARQUIVO_ESTADO))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

fn gravar_estado(estado: &Map<String, Value>) {
    if let Ok(s) = serde_json::to_string(estado) {
        std::fs::write(pasta().join(ARQUIVO_ESTADO), s).ok();
    }
}

fn listar_logs(dir: &Path, saida: &mut Vec<(PathBuf, u64, SystemTime)>) {
    let Ok(itens) = std::fs::read_dir(dir) else {
        return;
    };
    for e in itens.flatten() {
        let p = e.path();
        if p.is_dir() {
            listar_logs(&p, saida);
        } else if p.extension().map(|x| x == "log").unwrap_or(false) {
            if let Ok(m) = e.metadata() {
                saida.push((p, m.len(), m.modified().unwrap_or(SystemTime::UNIX_EPOCH)));
            }
        }
    }
}

/// Processador, memória total e livre, uso de CPU agora, sistema operacional e
/// versão do app. Vai como "_pc.txt" em cada envio.
fn resumo_pc() -> String {
    use hbb_common::sysinfo::System;
    let mut s = System::new();
    s.refresh_memory();
    s.refresh_cpu();
    std::thread::sleep(Duration::from_millis(500));
    s.refresh_cpu();
    let cpus = s.cpus();
    let uso = if cpus.is_empty() {
        0.0
    } else {
        cpus.iter().map(|c| c.cpu_usage() as f64).sum::<f64>() / cpus.len() as f64
    };
    let gb = |b: u64| b as f64 / 1024.0 / 1024.0 / 1024.0;
    #[cfg(windows)]
    let instalacao = if crate::platform::is_installed() {
        "instalada".to_owned()
    } else {
        format!(
            "NÃO INSTALADA (rodando de {:?}; sem serviço e sem atualização automática)",
            std::env::current_exe().unwrap_or_default()
        )
    };
    #[cfg(not(windows))]
    let instalacao = "-".to_owned();
    format!(
        "Instalação: {}\nVersão: {}\nMemória: {:.1} GB livre de {:.1} GB\nCPU agora: {:.0}% ({} núcleos)\nSistema: {}\n",
        instalacao,
        versao_completa(),
        gb(s.available_memory()),
        gb(s.total_memory()),
        uso,
        cpus.len(),
        crate::common::get_sysinfo()
    )
}

fn ler_trecho(p: &Path, inicio: u64, fim: u64) -> String {
    let mut buf = Vec::new();
    if let Ok(mut f) = std::fs::File::open(p) {
        if f.seek(SeekFrom::Start(inicio)).is_ok() {
            let _ = f.take(fim.saturating_sub(inicio)).read_to_end(&mut buf);
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

/// Junta o que falta enviar e manda para a API. Devolve uma mensagem para a tela/log.
pub fn enviar(motivo: &str) -> String {
    let _trava = match TRAVA.try_lock() {
        Ok(t) => t,
        Err(_) => return "Já existe um envio em andamento.".to_owned(),
    };
    let raiz = pasta();
    let mut estado = ler_estado();
    let mut enviados = estado
        .get("arquivos")
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();
    let primeiro = enviados.is_empty();
    let mut logs = Vec::new();
    listar_logs(&raiz, &mut logs);
    // Log do atualizador automático (tarefa SYSTEM): C:\ProgramData\<app>\atualizador.log.
    // Usuários têm leitura nessa pasta (atualizar.ps1, Set-AclSomenteAdmins).
    #[cfg(windows)]
    if let Ok(pd) = std::env::var("ProgramData") {
        let dados = PathBuf::from(pd).join(crate::get_app_name());
        let p = dados.join("atualizador.log");
        if let Ok(m) = std::fs::metadata(&p) {
            logs.push((p, m.len(), m.modified().unwrap_or(SystemTime::UNIX_EPOCH)));
        }
        // Logs do serviço do Windows (roda como SYSTEM, numa pasta que o usuário não
        // lê). O atualizador (SYSTEM) copia para cá a cada execução.
        listar_logs(&dados.join("servico"), &mut logs);
    }
    logs.sort_by(|a, b| a.2.cmp(&b.2));

    // Rotação: o _rCURRENT.log vira _r<data>.log e começa vazio. Se o CURRENT encolheu,
    // o arquivo novo mais recente da mesma pasta é o antigo CURRENT: herda o que já foi.
    for (p, tam, _) in logs.iter() {
        let chave = p.to_string_lossy().to_string();
        if !chave.ends_with("_rCURRENT.log") {
            continue;
        }
        let ja = enviados.get(&chave).and_then(|v| v.as_u64()).unwrap_or(0);
        if *tam < ja {
            let dir = p.parent().map(|d| d.to_path_buf());
            if let Some((rot, rot_tam, _)) = logs
                .iter()
                .filter(|(q, _, _)| {
                    q.parent().map(|d| d.to_path_buf()) == dir
                        && !enviados.contains_key(&q.to_string_lossy().to_string())
                        && !q.to_string_lossy().ends_with("_rCURRENT.log")
                })
                .max_by(|a, b| a.0.cmp(&b.0))
            {
                enviados.insert(rot.to_string_lossy().to_string(), json!(ja.min(*rot_tam)));
            }
            enviados.insert(chave, json!(0u64));
        }
    }

    let limite_primeiro =
        SystemTime::now() - Duration::from_secs(DIAS_PRIMEIRO_ENVIO * 24 * 60 * 60);
    let mut arquivos = Vec::new();
    let mut total = 0usize;
    let mut novos = Map::new();
    // Mais recentes primeiro, para caber o que importa dentro do limite total.
    for (p, tam, modif) in logs.iter().rev() {
        let chave = p.to_string_lossy().to_string();
        let mut ja = enviados.get(&chave).and_then(|v| v.as_u64()).unwrap_or(0);
        if *tam < ja {
            // Encolheu: foi recriado (ex.: atualizador.log passa para .old ao chegar
            // a 1 MB). Manda o novo desde o começo.
            ja = 0;
        }
        if primeiro && *modif < limite_primeiro {
            novos.insert(chave, json!(*tam));
            continue;
        }
        if *tam <= ja {
            novos.insert(chave, json!(*tam));
            continue;
        }
        let mut inicio = ja;
        if tam - inicio > MAX_POR_ARQUIVO {
            inicio = tam - MAX_POR_ARQUIVO;
        }
        if total >= MAX_TOTAL {
            // Fica para o próximo envio.
            novos.insert(chave, json!(ja));
            continue;
        }
        let conteudo = ler_trecho(p, inicio, *tam);
        total += conteudo.len();
        let nome = p
            .strip_prefix(&raiz)
            .unwrap_or(p)
            .to_string_lossy()
            .replace('\\', "/");
        arquivos.push(json!({ "nome": nome, "inicio": inicio, "conteudo": conteudo }));
        novos.insert(chave, json!(*tam));
    }
    let qtd = arquivos.len();
    if arquivos.is_empty() && motivo != "manual" {
        return "Nada novo para enviar.".to_owned();
    }
    // Retrato do PC no momento do envio (memória livre e uso de CPU mudam muito).
    arquivos.push(json!({ "nome": "_pc.txt", "inicio": 0, "conteudo": resumo_pc() }));
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let id = crate::ipc::get_id();
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let id = hbb_common::config::Config::get_id();
    let corpo = json!({
        "id": id,
        "maquina": crate::common::hostname(),
        "versao": versao_completa(),
        "plataforma": format!("{} {}", std::env::consts::OS, std::env::consts::ARCH),
        "motivo": motivo,
        "uuid": crate::encode64(hbb_common::get_uuid()),
        "arquivos": arquivos,
    });
    let (url, header) = destino("logs");
    match crate::post_request_sync(url, corpo.to_string(), &header) {
        Ok(texto) => {
            let r: Value = serde_json::from_str(&texto).unwrap_or(Value::Null);
            if r["result"].as_str() == Some("ok") {
                let agora = hbb_common::chrono::Local::now()
                    .format("%d/%m/%Y %H:%M")
                    .to_string();
                estado.insert("arquivos".to_owned(), Value::Object(novos));
                estado.insert("ultimo".to_owned(), json!(agora));
                gravar_estado(&estado);
                format!(
                    "Logs enviados ({} arquivo(s), {} KB).",
                    qtd,
                    (total + 1023) / 1024
                )
            } else {
                let erro = r["error"].as_str().unwrap_or(&texto).to_owned();
                format!("A API recusou o envio: {}", erro)
            }
        }
        Err(e) => format!("Falha ao enviar: {}", e),
    }
}
