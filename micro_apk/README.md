# NETWORK — agente de IA para Android

O NETWORK mantém sua interface, seus agentes e seu motor de execução Android. A integração NIZY conecta esse motor ao modelo local da VPS e à voz Lua Nova, sem substituir o orquestrador nem os especialistas existentes.

## Motor de agentes

- Motor principal: `ToolAgentService`, implementado em `lib/core/network_runtime.dart`.
- O agente envia contexto e ferramentas ao modelo, recebe texto ou chamadas de ferramentas, executa uma ação por ciclo e devolve o resultado ao modelo.
- O agente principal continua sendo o único coordenador das ações. Os especialistas são consultas independentes de análise.
- A execução mantém histórico, checkpoints, retomada de tarefas e cancelamento pelo usuário.
- O catálogo de agentes, as ferramentas Android, SSH, GitHub, navegador, memória e workspaces pertencem ao NETWORK e são preservados nesta integração.

## Modelo local na VPS

- Endpoint fixo: `https://vmi3858750.contaboserver.net/v1`.
- Modelo fixo: `NVIDIA-Nemotron-3.5-Bolt-E4B-GGUF:Q4_K_M`.
- O `BlackChatService` não salva chave de API de terceiros; as chamadas do modelo vão diretamente para a VPS.
- A verificação de backend consulta `/v1/models`, testa inferência em `/v1/chat/completions` e verifica separadamente chamadas de ferramentas.
- O README antigo mencionava o gateway Kilo. Essa configuração não corresponde ao código atual desta branch.

## Voz Lua Nova

- O NETWORK captura áudio PCM16 mono a 16 kHz no Android e detecta fala localmente.
- A transcrição é enviada ao endpoint local `/asr`; o texto reconhecido entra no mesmo `ToolAgentService`, preservando o acesso dos agentes às ferramentas.
- A resposta textual do modelo chega em streaming. O texto é dividido em frases e enviado ao endpoint `/tts` da Lua Nova.
- O microfone é rearmado durante processamento e reprodução. Uma nova fala invalida a saída anterior, interrompe o agente e descarta áudio antigo.
- `NetworkVoiceStateMachine` registra os estados `idle`, `listening`, `processing`, `speaking` e `interrupted`, com identificador de turno para ignorar callbacks atrasados.
- A interface original do NETWORK foi mantida; o chat ao vivo acrescenta apenas o controle e o indicador de estado.

**Limite técnico atual:** o reconhecimento ainda é enviado por turno após a detecção de silêncio, e cada resposta de TTS é recebida integralmente antes da reprodução daquela frase. Isso não é transporte de áudio full-duplex contínuo por WebSocket/WebRTC. Não marcar essa etapa como duplex integral até existir e ser validado um transporte incremental de entrada e saída.

## Build e validação

O workflow principal `.github/workflows/network-apk.yml` executa `flutter analyze`, `flutter test` e compila o APK Android ARM64. O workflow legado `build-micro-apk.yml` prepara uma voz Sherpa/Piper alternativa e não deve ser usado para esta integração Lua Nova.
