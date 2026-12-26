# ❄️ ICE PHOTOS

Curador de fotos e **vídeos duplicados** 100% on-device (iOS 17+ / SwiftUI + Vision/Core ML),
com iCloud automático, leitura de QR dentro das fotos e álbuns inteligentes.

## 🌐 Atalho responsivo (GitHub Pages)
A raiz deste repositório é o site do atalho: página mobile-first dark/light,
instalável na tela inicial do iPhone (Safari → Compartilhar → Adicionar à Tela de Início),
com **Laboratório inteligente** no navegador (hash visual de fotos/vídeos,
álbuns automáticos, comparador sincronizado e relatório JSON — tudo local).

## 📱 App nativo (Swift)
Código completo em [`app/`](app/README.md): motor de deduplicação
(pHash + OCR + frames de vídeo), `ConfigurableGridView`, `ReviewGridView`,
`MetadataSheetView`, SwiftData, background processing e sync do iCloud.

> Privacidade: nenhum servidor do app. As fotos ficam no aparelho/iCloud do usuário;
> o laboratório web processa apenas os arquivos selecionados na aba.
