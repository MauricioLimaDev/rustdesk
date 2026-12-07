// Aplica uma vez, nos dispositivos já acessados, os padrões de sessão da Equipe
// (Escala adaptada, Melhor tempo de resposta, codec automático).
//
// Os padrões novos (custom/apply_branding.py) só valem para dispositivo sem
// configuração salva. Quem já foi acessado guardou "original"/"balanced" no arquivo
// do dispositivo. Esta rotina roda no início da Equipe, uma única vez por PC
// (marca em LocalConfig); depois cada técnico pode mudar por dispositivo à vontade.

use hbb_common::{
    config::{keys, LocalConfig, PeerConfig},
    log,
};

const MARCA: &str = "appelsoft-padroes-sessao";
const VERSAO: &str = "1";

pub fn aplicar_uma_vez() {
    if hbb_common::config::is_incoming_only() || LocalConfig::get_option(MARCA) == VERSAO {
        return;
    }
    std::thread::spawn(|| {
        let mut alterados = 0;
        for (id, _, mut cfg) in PeerConfig::peers(None) {
            let mut mudou = false;
            if cfg.view_style != "adaptive" {
                cfg.view_style = "adaptive".to_owned();
                mudou = true;
            }
            if cfg.image_quality != "low" {
                cfg.image_quality = "low".to_owned();
                mudou = true;
            }
            // O padrão antigo (vp9) foi copiado para as opções de cada dispositivo.
            if cfg.options.get(keys::OPTION_CODEC_PREFERENCE).map(|s| s.as_str()) == Some("vp9") {
                cfg.options
                    .insert(keys::OPTION_CODEC_PREFERENCE.to_owned(), "auto".to_owned());
                mudou = true;
            }
            if mudou {
                cfg.store(&id);
                alterados += 1;
            }
        }
        LocalConfig::set_option(MARCA.to_owned(), VERSAO.to_owned());
        log::info!("Padrões de sessão aplicados em {alterados} dispositivo(s) já acessado(s)");
    });
}
