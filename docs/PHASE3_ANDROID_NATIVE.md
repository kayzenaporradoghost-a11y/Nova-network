# NETWORK — Fase 3: recursos nativos Android

## Implementado nesta fase

- Termux `RUN_COMMAND`: diagnóstico, solicitação explícita da permissão, execução em background e retorno de `stdout`, `stderr`, código de saída e erros internos do Termux.
- Bluetooth LE: iniciar/parar varredura, solicitar permissões conforme a versão do Android e receber eventos de dispositivos encontrados.
- NFC: iniciar/parar leitura em primeiro plano e receber ID, tecnologias e registros NDEF quando a etiqueta oferecer esses dados.
- Camera2 + ImageReader: captura única, com permissão Android, JPEG no cache privado do NETWORK e encerramento dos recursos após a captura.
- Samsung Knox: diagnóstico somente leitura de fabricante/modelo, presença de classes/pacotes Knox e estado de Device Owner/Profile Owner. Nenhuma política administrativa é alterada.

## Ferramentas dos agentes

| Ferramenta | Função |
| --- | --- |
| `phone_termux_status` | Verifica instalação, versão e permissão RUN_COMMAND |
| `phone_termux_request_permission` | Solicita a permissão Android RUN_COMMAND |
| `local_shell_exec` | Executa comando no ambiente Termux |
| `phone_bluetooth_start_scan` / `phone_bluetooth_stop_scan` | Controla varredura BLE |
| `phone_radio_events_read` | Lê e limpa eventos BLE/NFC recebidos |
| `phone_nfc_start_reading` / `phone_nfc_stop_reading` | Controla leitura NFC |
| `phone_camera_capture` | Captura uma foto explícita via Camera2 |
| `phone_samsung_knox_status` | Diagnóstico Knox somente leitura |

## Configuração obrigatória do Termux

1. Instale Termux de uma fonte oficial compatível e use versão **0.109 ou superior** para retorno dos resultados.
2. No NETWORK, chame `phone_termux_status` e depois `phone_termux_request_permission`; autorize a permissão **Executar comandos no Termux**.
3. No Termux, edite `~/.termux/termux.properties` e configure:
   `allow-external-apps=true`
4. Execute `termux-reload-settings` ou reinicie o Termux.
5. Chame `phone_termux_status` novamente. O NETWORK não consegue ler diretamente a configuração privada do Termux, então o valor de `allow-external-apps` permanece uma confirmação manual.

**Segurança:** a combinação da permissão RUN_COMMAND com `allow-external-apps=true` permite que o NETWORK execute comandos no contexto do Termux. Conceda essa permissão somente se confiar no app e revise comandos de alto risco antes de confirmar. Não use o Termux para armazenar ou imprimir senhas, tokens ou chaves em saídas retornadas ao NETWORK.

Documentação oficial: https://github.com/termux/termux-app/wiki/RUN_COMMAND-Intent

## Permissões e limitações por recurso

- **Android 10 / API 29:** BLE usa a permissão de localização em tempo de execução para descoberta; a localização do aparelho precisa estar habilitada quando exigido pelo Android.
- **Android 12+:** BLE solicita `BLUETOOTH_SCAN` e `BLUETOOTH_CONNECT`.
- **NFC:** depende de o modelo/região possuir hardware NFC e de o NFC estar ligado. A leitura ocorre enquanto o NETWORK está em primeiro plano.
- **Camera2:** solicita `CAMERA` e realiza apenas uma captura explícita; não grava vídeo nem captura silenciosamente.
- **Samsung Knox:** a presença de um aparelho Samsung não significa que o Knox SDK empresarial esteja disponível. Ações administrativas exigem SDK compatível, licença/políticas quando aplicáveis e provisionamento Device Owner/Profile Owner. Nesta fase, o NETWORK apenas detecta capacidades; não tenta assumir administração do aparelho.

## Checklist de validação física

- [ ] Confirmar `phone_termux_status` e autorizar RUN_COMMAND.
- [ ] Executar no Termux um comando inofensivo, por exemplo `pwd`, e confirmar saída e `exit_code=0`.
- [ ] Iniciar/parar BLE e confirmar eventos com um dispositivo BLE próximo.
- [ ] Consultar o diagnóstico NFC; se disponível, ler uma etiqueta NDEF de teste.
- [ ] Autorizar câmera, capturar uma foto e confirmar JPEG, dimensões e tamanho.
- [ ] Consultar `phone_samsung_knox_status` e registrar capacidades reais do aparelho.

A compilação automatizada não substitui esses testes no aparelho. Não declarar os recursos como validados fisicamente até executar o checklist no dispositivo.
