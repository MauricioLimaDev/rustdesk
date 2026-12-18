// Vigia do atualizador automático (Suporte Appelsoft), dentro do serviço do Windows.
//
// O serviço roda como SYSTEM e fica sempre no ar. A cada hora confere a tarefa
// "<app> - Atualizador":
// - se ela sumiu (instalação interrompida, alguém apagou), recria;
// - se o atualizador.log está parado há mais de 4 horas (tarefa presa ou desativada),
//   encerra a execução presa e dispara de novo.
// Assim nenhuma máquina fica sem atualizar esperando alguém rodar comando ou reiniciar.
use hbb_common::log;
use std::{
    os::windows::process::CommandExt,
    path::PathBuf,
    process::Command,
    time::{Duration, SystemTime},
};

const SEM_JANELA: u32 = 0x0800_0000; // CREATE_NO_WINDOW
const ESPERA_INICIAL: Duration = Duration::from_secs(10 * 60);
const INTERVALO: Duration = Duration::from_secs(60 * 60);
const PARADO: Duration = Duration::from_secs(4 * 60 * 60);

pub fn iniciar() {
    std::thread::spawn(|| {
        std::thread::sleep(ESPERA_INICIAL);
        loop {
            conferir();
            std::thread::sleep(INTERVALO);
        }
    });
}

fn executar(programa: &str, args: &[&str]) -> bool {
    Command::new(programa)
        .args(args)
        .creation_flags(SEM_JANELA)
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn registrar(dados: &PathBuf, msg: &str) {
    log::info!("Vigia do atualizador: {}", msg);
    // Também no atualizador.log, que vai para o Diagnóstico do painel.
    let linha = format!(
        "{}  Vigia do serviço: {}\r\n",
        chrono::Local::now().format("%Y-%m-%d %H:%M:%S"),
        msg
    );
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dados.join("atualizador.log"))
    {
        let _ = f.write_all(linha.as_bytes());
    }
}

fn conferir() {
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let Some(pasta) = exe.parent() else {
        return;
    };
    let script = pasta.join("atualizar.ps1");
    if !script.exists() {
        return; // build sem atualizador
    }
    let app = crate::get_app_name();
    let tarefa = format!("{} - Atualizador", app);
    let dados = PathBuf::from(std::env::var("ProgramData").unwrap_or_else(|_| "C:\\ProgramData".into()))
        .join(&app);
    let _ = std::fs::create_dir_all(&dados);
    let powershell = format!(
        "{}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
        std::env::var("SystemRoot").unwrap_or_else(|_| "C:\\Windows".into())
    );
    let script_s = script.to_string_lossy().to_string();

    if !executar("schtasks", &["/query", "/tn", &tarefa]) {
        let ok = if app.contains("Equipe") {
            // Mesmo registro da instalação da Equipe.
            executar(
                &powershell,
                &[
                    "-NoProfile",
                    "-NonInteractive",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-WindowStyle",
                    "Hidden",
                    "-File",
                    &script_s,
                    "-Registrar",
                ],
            )
        } else {
            // Cliente: schtasks nativo, igual à instalação.
            let tr = format!(
                "\"{}\" -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File \"{}\"",
                powershell, script_s
            );
            executar(
                "schtasks",
                &[
                    "/create", "/tn", &tarefa, "/ru", "SYSTEM", "/rl", "HIGHEST", "/sc",
                    "HOURLY", "/mo", "1", "/f", "/tr", &tr,
                ],
            )
        };
        registrar(
            &dados,
            if ok {
                "a tarefa de atualização não existia; recriada e disparada."
            } else {
                "a tarefa de atualização não existia e não foi possível recriar."
            },
        );
        if ok {
            executar("schtasks", &["/run", "/tn", &tarefa]);
        }
        return;
    }

    let parado = std::fs::metadata(dados.join("atualizador.log"))
        .and_then(|m| m.modified())
        .ok()
        .and_then(|m| SystemTime::now().duration_since(m).ok())
        .map(|d| d > PARADO)
        .unwrap_or(true);
    if parado {
        // Execução presa (MultipleInstances IgnoreNew impede as próximas) ou tarefa
        // desativada: encerra, reativa e dispara.
        executar("schtasks", &["/end", "/tn", &tarefa]);
        executar("schtasks", &["/change", "/tn", &tarefa, "/enable"]);
        let ok = executar("schtasks", &["/run", "/tn", &tarefa]);
        registrar(
            &dados,
            if ok {
                "atualizador parado há mais de 4 horas; execução reiniciada."
            } else {
                "atualizador parado há mais de 4 horas e não foi possível disparar."
            },
        );
    }
}
