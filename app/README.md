# ICE PHOTOS

Curador de fotos **100% on-device** para iPhone/iPad: elimina duplicatas, classifica semanticamente (OCR + Vision/Core ML) e organiza a biblioteca em coleções inteligentes — sem telemetria, sem servidor.

> **Plataforma alvo:** iOS 17+ · Swift 5.9+ · Xcode 15+ (SwiftData, `MagnifyGesture`, `ContentUnavailableView`)

---

## 1. Mapa do codebase

```
IcePhotos/
├── App/
│   ├── IcePhotosApp.swift      # SwiftData container + registro do BGTask
│   └── ContentView.swift             # Onboarding (anel de progresso) + abas
├── Core/
│   ├── Models/
│   │   └── CurationModels.swift      # Domínio + @Model SwiftData (SuggestionRecord, PhotoTagRecord)
│   └── Services/
│       ├── MLInferenceService.swift  # pHash/dHash, nitidez, OCR, CLIP zero-shot (fallback Vision)
│       ├── PhotoLibraryService.swift # PhotoKit paginado, thumbs em pixels físicos, delete/álbum/mosaico
│       └── DeduplicationEngine.swift # Clusters O(n) via banding LSH + índice OCR, bursts, viagens, interpolação, entidade
└── Features/
    ├── Curation/
    │   └── CurationEngineViewModel.swift  # Pipeline cancelável, progresso/ETA, decisões, persistência, BG
    └── Review/
        ├── ConfigurableGridView.swift     # LazyVGrid dinâmico (Stepper/pinch), swipe, densidade, hover
        ├── ReviewGridView.swift           # Compacto × Split View, barra inferior, Modo Foco, gestos 2 dedos
        └── MetadataSheetView.swift        # Bottom sheet adaptativo + edição manual + VoiceOver
```

### Arquivos solicitados → onde estão

| Entregável | Arquivo |
|---|---|
| `ConfigurableGridView.swift` | `Features/Review/ConfigurableGridView.swift` |
| `CurationEngineViewModel.swift` | `Features/Curation/CurationEngineViewModel.swift` |
| `ReviewGridView.swift` | `Features/Review/ReviewGridView.swift` |
| `MLInferenceService.swift` | `Core/Services/MLInferenceService.swift` |
| `MetadataSheetView.swift` | `Features/Review/MetadataSheetView.swift` |

---

## 2. Como rodar

1. Crie um projeto **App** no Xcode (iOS 17+, SwiftUI, sem Storyboard) chamado `IcePhotos`.
2. Adicione a pasta `IcePhotos/` ao projeto (arraste mantendo grupos).
3. Em **Info ▸ Custom iOS Target Properties**, adicione:
   - `Privacy - Photo Library Usage Description` → *“O ICE PHOTOS organiza sua biblioteca localmente, sem enviar fotos para nenhum servidor.”*
   - `Privacy - Photo Library Additions Usage Description` → *“Necessário para criar álbuns, mosaicos e mover fotos duplicadas para Apagados.”*
   - `BGTaskSchedulerPermittedIdentifiers` (Array) → item `com.icephotos.metadata-refresh`
   - `UIBackgroundModes` (Array) → `fetch`, `processing`
4. Build & run num aparelho físico (OCR/Core ML reais exigem device; o simulador funciona para UI).

### Modelo CLIP (opcional)

O serviço de zero-shot (`CoreMLCLIPClassifier`) é **opcional por design**:

- Sem modelo no bundle → fallback automático para `VNClassifyImageRequest` (Vision) + keywords de OCR. O app funciona completo assim.
- Para ativar: compile um CLIP quantizado (ex.: via `coremltools`, pesos INT8/FP16, entrada 224×224) como `CLIPQuantized.mlmodelc`, inclua `candidateEmbeddings.json` (`label → [Float]`, embeddings de texto pré-computados) no bundle e ajuste o nome da saída (`image_embedding`) se o seu export usar outro identificador.

---

## 3. Design adaptativo (Size Classes)

| Contexto | Comportamento |
|---|---|
| **Compacto** (iPhone SE/Mini) | Grid de 2 colunas · **bottom sheet** de metadados (`.medium/.fraction(0.42)/.large`) mantendo o grid visível · ações primárias fixas na barra inferior (`safeAreaInset`) |
| **Regular** (Pro Max/iPad) | Grid 2–4 colunas via Stepper · `NavigationSplitView` (sugestões ↔ prévia detalhada) · `onHover` com escala de prévia em cards |

**Densidade de informação:** `Rápido` (thumbs + badges) × `Detalhado` (data, GPS, tamanho, tags, OCR sob cada thumb).
**Modo Foco:** toque no card → foto em tela cheia, controles flutuantes que somem ao tocar (cinemático).

### Gestos (Gestures-First)

- **Swipe →** aceitar · **Swipe ←** rejeitar (com feedback visual verde/vermelho e histerese vertical p/ não roubar o scroll)
- **Pinch** (polegar + indicador) → `MagnifyGesture` ajusta as colunas com snap animado
- **Long-press** → menu de contexto (tela cheia, metadados, mosaico, aceitar/rejeitar)
- **Dois dedos ←/→** → troca de categoria. *Nota técnica:* o SwiftUI não expõe a contagem de toques; `ReviewGridView` instala `UISwipeGestureRecognizer` (2 toques) via `UIViewRepresentable` na view hospedeira e remove no dismantle.

---

## 4. Motor técnico

- **Deduplicação:** pHash (DCT 8×8, 64 bits) + dHash. ≤ 5 bits ≈ exata; ≤ 10 mesma cena; documentos aceitam ≤ 18 **se** o OCR bater (Jaccard ≥ 0,85) → confiança máxima (“Duplicata Exata”).
- **Escala:** banding/LSH (4 bandas de 16 bits) + índice invertido de tokens OCR — evita O(n²) em 10 000 fotos. Bursts agrupados por `burstIdentifier`.
- **Vídeos duplicados:** frames em 10%/50%/90% do vídeo viram um hash majoritário (comparar só a capa engana); duração ±3% e frames parecidos geram a sugestão **"Vídeos duplicados"** na categoria própria 🎬.
- **Burst Intelligence:** mantém a mais nítida **ou** opção *Mosaico* (asset único 2×2 com as 3 melhores, salvo em álbum próprio).
- **Semântica local:** Vision OCR (`pt-BR`) + classificação; CLIP zero-shot opcional via protocolo `ZeroShotClassifier`.
- **Entity Resolution:** OCR cita estabelecimento + GPS presente ⇒ tag `Jantar em [Nome]`.
- **Álbuns inteligentes por regra** (`detectSmartAlbums`): vídeos longos (≥60s), clipes curtos (≤10s), vídeos 4K, documentos/recibos (OCR), fotos borradas e viagens — com mínimo configurável de itens.
- **Tempo/geo:** fotos sem data herdam o timestamp do vizinho datado mais próximo (interpolação); deslocamento > 5 km entre consecutivas ⇒ nova “Viagem”.

**Fila de revisão:** Top 50 por impacto (`economia × confiança`); todas as sugestões ficam persistidas em SwiftData (`SuggestionRecord.id` determinístico — reanálises não duplicam).

---

## 5. iCloud automático ☁️

O ICE PHOTOS enxerga a biblioteca inteira — **local + iCloud** — sem nenhum gesto extra:

- **`fetchAssets`** já lista assets que existem só na nuvem (com *Fotos do iCloud* ligado no aparelho).
- **`PhotoLibraryService`** pede imagens com `isNetworkAccessAllowed = true`: se a foto só está no iCloud, o sistema baixa **a versão otimizada do tamanho pedido** (512 px p/ análise, ~170 px p/ thumbs do grid) — nunca o original de 12 MP, salvo no Modo Foco (2048 px) e no mosaico.
- **`PhotoLibraryWatcher`** (`PHPhotoLibraryChangeObserver`) detecta quando o iCloud sincroniza fotos novas e dispara, com debounce de 3 s, a **análise incremental só dos assets novos** (`processedAssetIDs` evita reprocessar o que já foi visto; resultados são mesclados às sugestões/coleções existentes).
- **`prefetchLocalCache`** (`startCachingImages`) aquece o download do lote novo antes do OCR começar.
- O toggle **"Baixar fotos do iCloud automaticamente"** (onboarding e aba Coleções) liga/desliga o monitor e persiste em `UserDefaults` (`icephotos.icloudAutoSync`, padrão: ligado).

- **CloudKit (opcional):** para sincronizar sugestões/tags do ICE PHOTOS entre seus aparelhos, ative no Xcode: *Signing & Capabilities → + iCloud → iCloud Documents + CloudKit*, aponte o arquivo `App/IcePhotos.entitlements` (container `iCloud.com.icephotos.curator`, já incluído) e troque a inicialização do container em `IcePhotosApp` para `ModelConfiguration(..., cloudKitDatabase: .automatic)`. Sem isso, o app usa só a biblioteca de fotos do iCloud via PhotoKit (nada muda no uso).
> Requisitos: *Fotos do iCloud* ativado no aparelho e permissão `authorized` ou `limited` (com acesso limitado, só os itens selecionados + álbuns marcados aparecem). Baixar thumbs de uma biblioteca grande consome rede na primeira análise — por isso pedimos sempre as menores renditions possíveis.

## 6. Performance, privacidade e acessibilidade

- **Memória:** análise sempre sobre cópias ≤ 512 px; thumbs dimensionados em pixels físicos (`pontos × escala`, teto no cache NSCache); varredura paginada em lotes de 250 — longe do teto de 400 MB.
- **60 fps:** `LazyVGrid` + células sob demanda; pilha de processamento em `actor`s, UI só recebe resultados.
- **Privacidade:** nenhum servidor/analytics do app. O único tráfego é o download de fotos do **próprio iCloud do usuário**, feito pelo sistema (PhotoKit) sob demanda e sempre nas versões reduzidas.
- **Acessibilidade:** labels automáticas (`"Foto de um recibo… data 12/05"`) geradas de OCR+tags+data; ações de VoiceOver (aceitar/rejeitar/metadados) nos cards; alvos de toque ≥ 44 pt.

---

- **E-mail (iCloud Mail) não é lido:** o iOS não permite que apps leiam a caixa de entrada do iCloud Mail. Se você receber uma foto por e-mail, salve o anexo no app Fotos — a partir daí ele entra na biblioteca, sincroniza pelo iCloud e é detectado automaticamente pelo `PhotoLibraryWatcher`. (Uma *Share Extension* recebendo imagens do Mail é uma evolução natural, fora do escopo atual.)
- **QR dentro das fotos é lido:** `VNDetectBarcodesRequest` (Vision) decodifica QR/barcodes em cada foto durante a análise — o conteúdo vira tag ("Código QR"), entra na descrição do VoiceOver, aparece na sheet de metadados e ajuda a casar documentos repetidos (duas fotos do mesmo QR = duplicata de documento). O conteúdo nunca é aberto automaticamente.

- **Atalho web ≠ app nativo:** a página hospedada (atalho responsivo da tela inicial) inclui um *Laboratório inteligente* que roda no navegador **apenas sobre os arquivos que você seleciona naquela aba** (hash dHash de imagens e frames de vídeo) — o navegador não acessa a biblioteca do aparelho/iCloud. Quem acessa a biblioteca inteira automaticamente é o app Swift via PhotoKit, como descrito na seção iCloud. - **Nível Ultra (atalho web + nativo):** OCR opcional nas fotos do laboratório via Tesseract.js (documentos/recibos viram álbum pelo texto lido — no app nativo o OCR já é o Vision); contagem de rostos via FaceDetector onde disponível e via Vision (`VNDetectFaceRectanglesRequest`) no app iOS, alimentando o álbum **Pessoas**; **comparador lado a lado** dos grupos duplicados com vídeos tocando em sincronia (play/pausa/seek conjuntos) no laboratório.
O laboratório evoluiu (nível Pro): cópia exata por SHA-256 antes da similaridade, hash combinado aHash+dHash, 5 frames por vídeo, busca/ordenação, progresso de revisão persistente e exportação de relatório JSON.
## 7. Limitações conhecidas (deliberadas)

- Excluir fotos passa pela **confirmação do sistema** e vai para *Apagados* (30 dias) — comportamento exigido pelo iOS, não contornável.
- “Desfazer” restaura a decisão na UI; arquivos já em *Apagados* são recuperados no app Fotos.
- Exportação de coleções gera um **manifesto JSON** compartilhável (AirDrop/Mail). Para `.zip` com os binários, plugue uma lib de zip no ponto indicado em `ContentView.exportManifest`.
- Precisão > 95 % em duplicatas *exatas* depende de fotos bem expostas; cenas quase idênticas com pessoas se mexendo caem em “muito parecidas” (≤ 10 bits) com confiança menor — por isso nada é apagado sem o seu swipe.
