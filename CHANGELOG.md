## v0.3.3 (2026-12-15)

### Fix

- **theme**: qualifica a paleta como Commons.Color para o Qt 6.12

## v0.3.2 (2026-12-15)

### Fix

- **history**: mantém inode e geração das imagens do histórico compartilhado

## v0.3.1 (2026-11-03)

### Fix

- mantém a seleção visível ao abrir o popup e ao filtrar
- hovering a row no longer scrolls the list away

## v0.3.0 (2026-10-14)

### Feat

- keyboard-only navigation of the popup

## v0.2.2 (2026-10-03)

### Fix

- imagens que saem do histórico são apagadas do disco (ficavam para sempre em clipboard-images; só arquivos do próprio plugin, sem uso há mais de 5 minutos, e nunca com o histórico ilegível) e textos acima de 1 MiB não são guardados (o histórico inteiro é regravado a cada cópia)

## v0.2.1 (2026-10-03)

### Fix

- **security**: histórico gravado com permissão 600 desde a criação (era 644, legível por outros usuários) e pasta de imagens 700; pré-visualização só aceita formatos de imagem reais pela assinatura dos bytes, com o decodificador explícito (um PostScript/SVG copiado como image/png chegava ao Ghostscript)

## v0.2.0 (2026-10-03)

### Feat

- permite fixar itens do clipboard, destacados no topo, e aumenta o popup padrão
- aumenta o preview de imagem, expandindo o popup enquanto está aberto
- adiciona ícone na barra para abrir o overlay do clipboard
- estrutura inicial do plugin Clipboard (clonado de omarchy.clipboard)

### Fix

- lista embaralhava (Array.sort do QML não é estável) fazendo cópias novas sumirem da área visível; pins antigos sempre visíveis e não são mais cortados no save
- valida tamanho e dimensão decodificada antes do preview de imagem (mesma classe de bomba de descompressão do media), e limita bytes capturados no capture.sh
- força textFormat: Text.PlainText no conteúdo do clipboard (texto colado é totalmente não confiável)
- itens fixados nunca são removidos pelo limite de histórico ou por limpar tudo
- preview de imagem inline no popup em vez de uma segunda janela
- move a confirmação de limpar histórico para dentro do conteúdo do popup
- importa Quickshell.Io no BarWidget para o IpcHandler resolver

### Refactor

- substitui o overlay em tela cheia por um popup no estilo dos outros plugins, com preview de imagem via botão de olho
