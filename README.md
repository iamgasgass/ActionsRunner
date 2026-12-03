<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/icon-dark.png">
  <img src=".github/assets/icon.png" width="128" height="128" alt="Icona di Actions Runner">
</picture>

# Actions Runner

**I workflow di GitHub Actions, lanciati e seguiti dall'iPhone.**

Importa lo **ZIP di una repository**, esegue i suoi `.github/workflows/*.yml` sui **runner reali di GitHub**
(Ubuntu, Windows, macOS con Xcode) e porta nell'app job, step, log, annotazioni e artifact.

[![Build iOS App](https://github.com/iamgasgass/actionsrunner/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/iamgasgass/actionsrunner/actions/workflows/build.yml)
[![Ultimo commit](https://img.shields.io/github/last-commit/iamgasgass/actionsrunner/main?style=flat&label=ultimo%20commit&color=2f81f7)](https://github.com/iamgasgass/actionsrunner/commits/main)

[![Piattaforma](https://img.shields.io/badge/piattaforma-iOS%20%7C%20iPadOS-000000?style=flat&logo=apple&logoColor=white)](#requisiti)
[![iOS](https://img.shields.io/badge/iOS-17.0%2B-0a84ff?style=flat&logo=ios&logoColor=white)](#requisiti)
[![Liquid Glass](https://img.shields.io/badge/Liquid%20Glass-iOS%2026-5e5ce6?style=flat&logo=apple&logoColor=white)](#interfaccia)
[![Swift](https://img.shields.io/badge/Swift-5-F05138?style=flat&logo=swift&logoColor=white)](https://www.swift.org)
[![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-0071e3?style=flat&logo=swift&logoColor=white)](https://developer.apple.com/xcode/swiftui/)
[![Xcode](https://img.shields.io/badge/Xcode-26-147EFB?style=flat&logo=xcode&logoColor=white)](https://developer.apple.com/xcode/)
[![XcodeGen](https://img.shields.io/badge/progetto-XcodeGen-8e8e93?style=flat)](https://github.com/yonaskolb/XcodeGen)
[![Dipendenze](https://img.shields.io/badge/dipendenze%20esterne-0-2ea043?style=flat)](#architettura)
[![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-REST%20API-2088FF?style=flat&logo=githubactions&logoColor=white)](https://docs.github.com/rest/actions)
[![Sideload](https://img.shields.io/badge/IPA-AltStore%20%C2%B7%20SideStore%20%C2%B7%20TrollStore-1c2140?style=flat)](#installazione)

[Funzionalità](#funzionalità) ·
[Installazione](#installazione) ·
[Primi passi](#primi-passi) ·
[Come funziona](#come-funziona) ·
[Build](#build-con-github-actions) ·
[Architettura](#architettura)

</div>

---

## Indice

- [Panoramica](#panoramica)
- [Funzionalità](#funzionalità)
- [Requisiti](#requisiti)
- [Installazione](#installazione)
- [Primi passi](#primi-passi)
  - [Token di GitHub](#token-di-github)
- [Come funziona](#come-funziona)
  - [Aggiornamento in tempo reale](#aggiornamento-in-tempo-reale)
- [Interfaccia](#interfaccia)
- [Privacy e sicurezza](#privacy-e-sicurezza)
- [Build con GitHub Actions](#build-con-github-actions)
  - [Firma e release opzionali](#firma-e-release-opzionali)
- [Build in locale](#build-in-locale)
- [Test](#test)
- [Architettura](#architettura)
- [Limiti noti](#limiti-noti)

## Panoramica

Actions Runner è un'app **SwiftUI nativa per iPhone e iPad** che trasforma un archivio `.zip` in una run di
GitHub Actions. Non emula i runner: carica il progetto in un repository GitHub, avvia il workflow sui runner
ospitati da GitHub e ne segue l'esecuzione. Tutto ciò che GitHub produce arriva nell'app: stato dei job, log
per step, annotazioni e artifact come un `.ipa`.

Puoi quindi compilare un'app iOS su un **Mac di GitHub con Xcode** partendo da uno ZIP sull'iPhone, senza
avere un Mac.

> [!NOTE]
> Il codice usa solo framework Apple (SwiftUI, UIKit, Foundation, Observation, CryptoKit, Compression,
> Security, UserNotifications, UniformTypeIdentifiers): **nessun pacchetto di terze parti**, né Swift
> Package né CocoaPods.

## Funzionalità

| Area | Cosa fa |
| --- | --- |
| **Progetti** | Importa uno `.zip` o una cartella da File, dal foglio Condividi o con «Apri con». Va bene anche il *Download ZIP* di GitHub: la cartella radice `repo-main/` viene tolta, come `__MACOSX` e `.DS_Store`. Puoi sfogliare i file, modificare i file di testo, rinominare il progetto e riesportarlo come ZIP. |
| **Workflow** | Legge `.github/workflows/*.yml` e `*.yaml` con un parser YAML proprio. Mostra job, `runs-on`, `needs`, combinazioni della `matrix`, step e sorgente YAML. |
| **Validazione** | Prima dell'invio segnala chiavi sconosciute, `jobs` o `on` mancanti, ID di job e step non validi o duplicati, `needs` verso job inesistenti, dipendenze circolari, step con `uses` e `run` insieme, `uses` senza `@ref`, errori di sintassi in `${{ }}` e nelle condizioni `if`. |
| **Caricamento** | Calcola in locale lo SHA-1 git di ogni file e crea un commit con la **Git Data API**. L'albero è identico al progetto: permessi eseguibili (`100755`) e symlink (`120000`) inclusi, file rimossi cancellati. I file di testo viaggiano dentro l'albero; i binari come blob, solo quelli che GitHub non ha, 4 in parallelo e con una cache dei blob già inviati. La storia del branch non viene riscritta. |
| **Repository** | Scegli un repository esistente o creane uno nuovo, pubblico o privato, poi indica il branch. Un repository vuoto viene inizializzato automaticamente. |
| **Avvio** | Usa `workflow_dispatch` con i suoi `inputs` se il workflow lo dichiara, altrimenti fa il **push** del commit. L'ID della run arriva da `return_run_details` o viene cercato tramite il commit. |
| **Secrets e variabili** | Copia facoltativamente nel repository i `secrets.*` e i `vars.*` configurati nell'app. I secrets sono cifrati sul dispositivo con la *sealed box* di libsodium (`crypto_box_seal`), reimplementata in Swift e verificata con vettori di libsodium. |
| **Monitoraggio** | Run e job richiesti in parallelo, richieste condizionali con **ETag** (le risposte `304` non consumano il limite di GitHub), intervallo adattivo, attesa automatica quando il limite di richieste è esaurito e nuovi tentativi dopo gli errori di rete. |
| **Log** | Scaricati per ogni job, anche parziali durante l'esecuzione, e divisi per step tramite gli orari. Gruppi e righe `error`, `warning`, `notice` e `debug` sono resi come su github.com. Lo step in corso si apre da solo e il log segue la coda; il log si può condividere. |
| **Annotazioni** | Errori e avvisi dei job, con job, file e riga. |
| **Artifact** | Elenco, download, contenuto dello ZIP e condivisione dei singoli file (es. `.ipa`). |
| **Controllo della run** | Annulla (anche forzato), riesegui tutti i job, solo i falliti o con log di debug, apri su GitHub. |
| **Persistenza** | Le run restano nella scheda *Esecuzioni*. Al riavvio dell'app riprende subito il monitoraggio delle run degli ultimi 2 giorni, le altre si aggiornano quando le apri. Notifica locale a fine run se l'app è in background. |

## Requisiti

| | |
| --- | --- |
| **Dispositivo** | iPhone o iPad con **iOS / iPadOS 17.0** o successivo |
| **Liquid Glass** | nativo (`glassEffect`) su **iOS 26**, materiali di sistema come ripiego su iOS 17–25 |
| **Account** | account GitHub con un token di accesso personale (vedi [Token di GitHub](#token-di-github)) |
| **Per compilare** | solo GitHub Actions, oppure Xcode 26 su macOS con [XcodeGen](https://github.com/yonaskolb/XcodeGen) |
| **Bundle ID** | `com.iamgasgass.actionsrunner` |

## Installazione

1. Apri l'ultima run riuscita di **[Build iOS App](https://github.com/iamgasgass/actionsrunner/actions/workflows/build.yml)**.
2. Scarica l'artifact **`ActionsRunner-unsigned-ipa`** (conservato 30 giorni) ed estrai
   `ActionsRunner-unsigned.ipa`.
3. Installa l'IPA con **AltStore**, **SideStore**, **Sideloadly** o **TrollStore**. I primi tre lo firmano
   con il tuo Apple ID durante l'installazione.

> [!TIP]
> Con un tag `v*` il workflow pubblica anche una **Release** con l'IPA allegato. Vedi
> [Firma e release opzionali](#firma-e-release-opzionali).

## Primi passi

1. **Impostazioni → Account GitHub → Collega con un token**: incolla il token. L'app lo verifica e segnala
   gli scope mancanti.
2. **Progetti → Importa ZIP**: scegli l'archivio della repository.
3. Apri il progetto, poi il workflow, e tocca **Esegui su GitHub**.
4. Scegli o crea il **repository**, indica il **branch**, compila gli eventuali `inputs` e decidi se copiare
   secrets e variabili.
5. Tocca **Avvia**: segui la run nella scheda **Esecuzioni** e scarica gli artifact quando ha finito.

### Token di GitHub

| Tipo | Permessi necessari |
| --- | --- |
| **Classic** *(consigliato)* | scope **`repo`** e **`workflow`**. Il link nell'app apre la pagina di GitHub già compilata. |
| **Fine-grained** | sui repository scelti, in *lettura e scrittura*: **Contents**, **Actions**, **Workflows**, **Secrets**, **Variables**. Aggiungi **Administration** in scrittura per creare repository dall'app. |

## Come funziona

```mermaid
flowchart LR
    Z["ZIP della repository"] --> P["Progetto nell'app"]
    P --> V["Parser YAML<br/>e validazione"]
    V --> U["Git Data API<br/>blob · tree · commit · ref"]
    S["Secrets e variabili<br/>(sealed box)"] -.-> R
    U --> R[("Repository GitHub")]
    R -->|"workflow_dispatch<br/>o push"| A["GitHub Actions<br/>Ubuntu · Windows · macOS"]
    A -->|"stato, log, annotazioni,<br/>artifact"| M["Monitoraggio<br/>(ETag)"]
    M --> UI["Scheda Esecuzioni"]
```

### Aggiornamento in tempo reale

| Cosa | Frequenza |
| --- | --- |
| Stato di run e job | ogni **3 s** in esecuzione, **5 s** in coda |
| Log di un job in corso | ogni **15 s**, anche con il job aperto; subito quando uno step termina, perché il suo log diventa completo |
| Artifact | ogni **30 s** e alla fine della run |
| Limite di GitHub vicino | **20 s** per lo stato (sotto 300 richieste rimaste), **30 s** per i log (sotto 800) |
| Errori di rete | nuovi tentativi con attesa crescente, fino a **60 s** |

Un `404` subito dopo la creazione della run, quando le repliche di GitHub non sono ancora allineate, viene
ritentato. Solo un `404` che dura più di 10 minuti è considerato definitivo.

## Interfaccia

- Tre schede: **Progetti**, **Esecuzioni**, **Impostazioni**.
- Interfaccia interamente **Liquid Glass** (`Views/GlassUI.swift`): schede, pulsanti e campi in vetro.
- Aspetto **Sistema / Chiaro / Scuro**: graphite nello scuro, porcellana grigio-azzurra nel chiaro.
- Icona blu notte con variante **scura** e **tinted** (iOS 18+).
- iPhone in verticale e orizzontale, iPad in tutti gli orientamenti.

## Privacy e sicurezza

- Il token è salvato nel **Portachiavi** con accessibilità `AfterFirstUnlockThisDeviceOnly`, quindi non
  passa ad altri dispositivi. È inviato **solo** a `api.github.com`: nei redirect verso altri host (download
  di log e artifact) l'intestazione `Authorization` viene rimossa.
- Anche i secrets configurati nell'app stanno nel Portachiavi e vengono cifrati sul dispositivo prima
  dell'invio. Le variabili sono copiate in chiaro, come su GitHub.
- App Transport Security attivo: nessuna connessione non cifrata.
- Nessuna analisi, telemetria o servizio esterno oltre a GitHub.

## Build con GitHub Actions

Il workflow [`.github/workflows/build.yml`](.github/workflows/build.yml) gira su **`macos-26`** e parte con:

| Evento | Effetto |
| --- | --- |
| `push` su `main` / `master` | build e IPA non firmato |
| `pull_request` | build di verifica |
| tag `v*` | build e **Release** di GitHub con gli IPA |
| `workflow_dispatch` | build manuale, configurazione **Release** o **Debug** |

Passaggi: `xcodebuild -version` → `brew install xcodegen` → `xcodegen generate` → `xcodebuild archive`
senza firma → `Payload/` → **`ActionsRunner-unsigned.ipa`** caricato come artifact. Una nuova build sullo
stesso ref annulla quella in corso.

### Firma e release opzionali

L'IPA firmato si produce solo se nel repository sono configurati questi valori:

| Nome | Tipo | Contenuto |
| --- | --- | --- |
| `BUILD_CERTIFICATE_BASE64` | secret | certificato `.p12` *Apple Distribution* in base64 |
| `P12_PASSWORD` | secret | password del `.p12` |
| `BUILD_PROVISION_PROFILE_BASE64` | secret | profilo `.mobileprovision` per `com.iamgasgass.actionsrunner` in base64 |
| `KEYCHAIN_PASSWORD` | secret, facoltativo | password del keychain temporaneo (predefinita: ID della run) |
| `EXPORT_METHOD` | variabile, facoltativa | metodo di esportazione, predefinito `ad-hoc` |

Con la firma attiva esce anche l'artifact **`ActionsRunner-signed-ipa`**. Il keychain temporaneo viene
sempre eliminato a fine job.

Per pubblicare una release:

```bash
git tag v1.0.0
git push origin v1.0.0
```

## Build in locale

```bash
brew install xcodegen
xcodegen generate          # crea ActionsRunner.xcodeproj da project.yml
open ActionsRunner.xcodeproj
```

`ActionsRunner.xcodeproj` e `Info.plist` sono generati da XcodeGen e restano fuori dal repository
(`.gitignore`). Versione e numero di build si cambiano in `project.yml` (`MARKETING_VERSION`,
`CURRENT_PROJECT_VERSION`).

## Test

Gli unit test sono nel target `ActionsRunnerTests`. Si eseguono da Xcode con **⌘U**, oppure da terminale
indicando un simulatore installato:

```bash
xcodebuild test -project ActionsRunner.xcodeproj -scheme ActionsRunner \
  -destination 'platform=iOS Simulator,name=<nome del simulatore>'
```

| Suite | Copre |
| --- | --- |
| `GitHubTests` | Poly1305 (RFC 8439), BLAKE2b, secretbox e sealed box confrontati con libsodium, SHA dei blob git, file di testo inline, alberi troppo grandi, ID della run da `return_run_details`, paginazione `Link`, log divisi per step, nomi dei secrets |
| `ExpressionTests` | uguaglianza permissiva, operatori logici, funzioni, filtri `*`, template, condizioni, errori di sintassi |
| `MatrixTests` | esempio `include` della documentazione, `exclude`, ordine delle combinazioni |
| `WorkflowParsingTests` | `on` come chiave, cicli tra job, filtri di branch e tag |
| `YAMLParserTests` | strutture block e flow, scalari tra virgolette, chomping, sequenze annidate |
| `ZipTests` | andata e ritorno ZIP, CRC-32 |

> [!NOTE]
> I test non fanno parte della CI, che produce solo l'IPA.

## Architettura

```text
.
├── project.yml                     XcodeGen: target app e test, nessun pacchetto esterno
├── .github/
│   ├── workflows/build.yml         CI: IPA non firmato, firmato e release opzionali
│   └── assets/                     icone di questo README
├── Sources/ActionsRunner/
│   ├── App/                        avvio, schede, RunCenter (run attive e ripristino)
│   ├── GitHub/
│   │   ├── GitHubAPI.swift         client REST: ETag, limiti di richieste, tentativi, paginazione
│   │   ├── GitHubActions.swift     repository, dispatch, run, job, log, artifact, secrets
│   │   ├── RepoUploader.swift      caricamento tramite la Git Data API
│   │   ├── CloudRun.swift          avvio e monitoraggio di una run, notifiche
│   │   └── SealedBox.swift         crypto_box_seal: X25519, XSalsa20-Poly1305, BLAKE2b
│   ├── Core/                       JSON ordinato, parser YAML, modelli di stato
│   ├── Workflow/                   modello e validazione dei workflow, matrix, filtri dei branch
│   ├── Expressions/                parser e valutatore delle espressioni ${{ }}
│   ├── Storage/                    progetti, impostazioni, Portachiavi, ZIP (DEFLATE, CRC-32)
│   ├── Views/                      schermate SwiftUI e componenti Liquid Glass
│   └── Resources/Assets.xcassets   AppIcon (chiara, scura, tinted), AppMark, colori
└── Tests/ActionsRunnerTests/       unit test
```

## Limiti noti

- I workflow non girano sul dispositivo: servono un account GitHub e i minuti di Actions del repository. I
  runner standard sono gratuiti per i repository pubblici; per quelli privati i job macOS consumano più minuti.
- Gli ZIP devono usare la compressione *store* o *deflate*, cioè quella di ogni archiviatore comune.
- Se GitHub tronca l'elenco dell'albero remoto (repository molto grandi), il branch viene ricostruito per
  intero invece che in modo incrementale.
- Il log di uno step in corso compare quando GitHub lo rende disponibile, quindi a blocchi e non riga per riga.

<div align="center">
<sub>SwiftUI per iPhone e iPad · nessuna dipendenza esterna</sub>
</div>
