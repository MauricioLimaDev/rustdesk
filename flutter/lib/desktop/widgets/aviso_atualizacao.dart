// Appelsoft: aviso de versão nova na tela inicial da Equipe (Windows).
//
// A cada 10 minutos (e 10 s depois de abrir) consulta o canal de atualização (o mesmo
// do card "Atualização" no Sobre) e compara com a versão instalada (atualizacao.json).
// Com versão nova, mostra um card com "Atualizar agora". Se houver acesso aberto,
// pergunta antes: para atualizar, as conexões são fechadas.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;

class AvisoAtualizacao extends StatefulWidget {
  const AvisoAtualizacao({Key? key}) : super(key: key);

  @override
  State<AvisoAtualizacao> createState() => _AvisoAtualizacaoState();
}

class _AvisoAtualizacaoState extends State<AvisoAtualizacao> {
  static const _intervalo = Duration(minutes: 10);
  String _instalada = '';
  String _canal = '';
  final _publicada = ''.obs;
  final _status = ''.obs;
  final _ocupado = false.obs;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _lerInstalada();
    if (_canal.isEmpty) return;
    Future.delayed(const Duration(seconds: 10), _verificar);
    _timer = Timer.periodic(_intervalo, (_) => _verificar());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _lerInstalada() {
    try {
      final f = File(
          '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}atualizacao.json');
      if (f.existsSync()) {
        final j = jsonDecode(f.readAsStringSync());
        _instalada = (j['versao'] ?? '').toString();
        _canal = (j['canal'] ?? '').toString();
      }
    } catch (_) {}
  }

  static int _comparar(String a, String b) {
    final x = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final y = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    for (var i = 0; i < 4; i++) {
      final p = i < x.length ? x[i] : 0;
      final q = i < y.length ? y[i] : 0;
      if (p != q) return p.compareTo(q);
    }
    return 0;
  }

  bool get _temNova =>
      _publicada.value.isNotEmpty && _comparar(_publicada.value, _instalada) > 0;

  Future<void> _verificar() async {
    if (_canal.isEmpty || _ocupado.value) return;
    try {
      _lerInstalada(); // pode ter sido atualizada com o app aberto
      final r = await http.get(Uri.parse(_canal),
          headers: {'Cache-Control': 'no-cache'}).timeout(
          const Duration(seconds: 30));
      if (r.statusCode == 200) {
        _publicada.value = (jsonDecode(r.body)['versao'] ?? '').toString();
      }
    } catch (_) {}
  }

  Future<bool> _confirmarFechamento(int conexoes) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(translate('Update now')),
        content: Text(translate('aviso_atualizar_fecha_conexoes')
            .replaceAll('{n}', '$conexoes')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate('Cancel'))),
          ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(translate('aviso_fechar_e_atualizar'))),
        ],
      ),
    );
    return r == true;
  }

  Future<void> _atualizar() async {
    final subJanelas = await rustDeskWinManager.getAllSubWindowIds();
    final conexoes = subJanelas.length + gFFI.serverModel.clients.length;
    if (conexoes > 0) {
      if (!await _confirmarFechamento(conexoes)) return;
      // Fecha as janelas de acesso a clientes e quem está acessando este PC.
      await rustDeskWinManager.closeAllSubWindows();
      await gFFI.serverModel.closeAll();
      await Future.delayed(const Duration(seconds: 3));
    }
    _ocupado.value = true;
    try {
      final app = bind.mainGetAppNameSync();
      final r =
          await Process.run('schtasks', ['/run', '/tn', '$app - Atualizador']);
      if (r.exitCode != 0) {
        _status.value =
            '${translate('update_start_failed')} (${r.stderr.toString().trim()})';
        return;
      }
      _status.value = translate('update_closing');
      await _reabrirDepois(app);
      await Future.delayed(const Duration(seconds: 2));
      exit(0);
    } catch (e) {
      _status.value = '${translate('update_start_failed')} ($e)';
    } finally {
      _ocupado.value = false;
    }
  }

  // Mesmo processo do card "Atualização" do Sobre: espera a versão nova e reabre o app.
  Future<void> _reabrirDepois(String app) async {
    final pasta = File(Platform.resolvedExecutable).parent.path;
    final alvo = _publicada.value;
    final script = '''
\$cfg = '$pasta\\atualizacao.json'; \$exe = '$pasta\\$app.exe'; \$alvo = [version]'$alvo'
\$fim = (Get-Date).AddMinutes(10)
do {
  Start-Sleep -Seconds 5
  try { \$v = [version]((Get-Content \$cfg -Raw | ConvertFrom-Json).versao) } catch { \$v = \$null }
} while ((-not \$v -or \$v -lt \$alvo) -and (Get-Date) -lt \$fim)
Start-Sleep -Seconds 10
if (Test-Path \$exe) { Start-Process \$exe }
''';
    final bytes = <int>[];
    for (final u in script.codeUnits) {
      bytes
        ..add(u & 0xff)
        ..add(u >> 8);
    }
    final ps =
        '${Platform.environment['SystemRoot'] ?? 'C:\\Windows'}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
    await Process.start(
        ps,
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-EncodedCommand',
          base64Encode(bytes)
        ],
        workingDirectory: Platform.environment['TEMP'],
        mode: ProcessStartMode.detached);
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      if (!_temNova) return const SizedBox.shrink();
      return Container(
        margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.orange.withOpacity(0.18),
          border: Border.all(color: Colors.orange),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              translate('aviso_nova_versao')
                  .replaceAll('{nova}', _publicada.value)
                  .replaceAll('{atual}', _instalada.isEmpty ? '-' : _instalada),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            if (_status.value.isNotEmpty)
              Text(_status.value).marginOnly(top: 6),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: _ocupado.value ? null : _atualizar,
              child: Text(translate('Update now')),
            ),
          ],
        ),
      );
    });
  }
}
