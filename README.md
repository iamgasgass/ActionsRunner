<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/icon-dark.png">
  <img src=".github/assets/icon.png" width="128" height="128" alt="Icona di Actions Runner">
</picture>

# Actions Runner

**I workflow di GitHub Actions, lanciati e seguiti dall'iPhone.**

Importa lo **ZIP di una repository**, esegue i suoi `.github/workflows/*.yml` sui **runner reali di GitHub**
(Ubuntu, Windows, macOS con Xcode) e porta nell'app job, step, log, annotazioni e artifact.
Oppure **compila l'app direttamente sull'iPhone**, senza runner né Mac.

> Questo è il branch **`wright`**, che contiene il motore sul dispositivo. Nel branch `main` c'è solo il motore GitHub.

[![Build iOS App](https://github.com/iamgasgass/ActionsRunner/actions/workflows/build.yml/badge.svg?branch=wright)](https://github.com/iamgasgass/ActionsRunner/actions/workflows/build.yml?query=branch%3Awright)
[![Ultimo commit](https://img.shields.io/github/last-commit/iamgasgass/ActionsRunner/wright?style=flat&label=ultimo%20commit&color=2f81f7)](https://github.com/iamgasgass/ActionsRunner/commits/wright)

[![Piattaforma](https://img.shields.io/badge/piattaforma-iOS%20%7C%20iPadOS-000000?style=flat&logo=apple&logoColor=white)](#requisiti)
[![iOS](https://img.shields.io/badge/iOS-17.0%2B-0a84ff?style=flat&logo=ios&logoColor=white)](#requisiti)
[![Liquid Glass](https://img.shields.io/badge/Liquid%20Glass-iOS%2026-5e5ce6?style=flat&logo=apple&logoColor=white)](#interfaccia)
[![Swift](https://img.shields.io/badge/Swift-5-F05138?style=flat&logo=swift&logoColor=white)](https://www.swift.org)
[![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-0071e3?style=flat&logo=swift&logoColor=white)](https://developer.apple.com/xcode/swiftui/)
[![Xcode](https://img.shields.io/badge/Xcode-27.2-147EFB?style=flat&logo=xcode&logoColor=white)](https://developer.apple.com/xcode/)
[![XcodeGen](https://img.shields.io/badge/progetto-XcodeGen-8e8e93?style=flat)](https://github.com/yonaskolb/XcodeGen)
[![Licenza](https://img.shields.io/badge/licenza-AGPL--3.0-2ea043?style=flat)](#licenza)
[![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-REST%20API-2088FF?style=flat&logo=githubactions&logoColor=white)](https://docs.github.com/rest/actions)
[![Sideload](https://img.shields.io/badge/IPA-AltStore%20%C2%B7%20SideStore%20%C2%B7%20LiveContainer-1c2140?style=flat)](#installazione)

[Funzionalità](#funzionalità) ·
[Installazione](#installazione) ·
[Primi passi](#primi-passi) ·
[Come funziona](#come-funziona) ·
[Sul dispositivo](#compilare-sul-dispositivo) ·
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
- [Compilare sul dispositivo](#compilare-sul-dispositivo)
  - [SDK di iOS](#sdk-di-ios)
  - [LiveContainer](#livecontainer)
  - [Log ed errori](#log-ed-errori)
  - [Cosa si può compilare](#cosa-si-può-compilare)
  - [App complete: la preparazione su GitHub](#app-complete-la-preparazione-su-github)
- [Interfaccia](#interfaccia)
- [Privacy e sicurezza](#privacy-e-sicurezza)
- [Build con GitHub Actions](#build-con-github-actions)
  - [Firma e release opzionali](#firma-e-release-opzionali)
- [Build in locale](#build-in-locale)
- [Test](#test)
- [Architettura](#architettura)
- [Limiti noti](#limiti-noti)
- [Licenza](#licenza)

## Panoramica

Actions Runner è un'app **SwiftUI nativa per iPhone e iPad** che trasforma un archivio `.zip` in una run di
GitHub Actions. Non emula i runner: carica il progetto in un repository GitHub, avvia il workflow sui runner
ospitati da GitHub e ne segue l'esecuzione. Tutto ciò che GitHub produce arriva nell'app: stato dei job, log
per step, annotazioni e artifact come un `.ipa`.

Puoi quindi compilare un'app iOS su un **Mac di GitHub con Xcode** partendo da uno ZIP sull'iPhone, senza
avere un Mac. C'è anche un secondo motore, che
[compila sul dispositivo](#compilare-sul-dispositivo) app in Swift, Objective-C, C e C++, con le loro risorse, i pacchetti e
gli script di build.

> [!NOTE]
> Il motore GitHub usa solo framework Apple. Quello sul dispositivo contiene codice di terze parti
> (il compilatore Swift, Rust, Python, parti di Appwright): vedi [Licenza](#licenza).

## Funzionalità

| Area | Cosa fa |
| --- | --- |
| **Progetti** | Importa uno `.zip` o una cartella da File, dal foglio Condividi o con «Apri con». Va bene anche il *Download ZIP* di GitHub: la cartella radice `repo-main/` viene tolta, come `__MACOSX` e `.DS_Store`. Puoi sfogliare i file, modificare i file di testo, rinominare il progetto e riesportarlo come ZIP. |
| **Sul dispositivo** | Compila l'app del progetto con i compilatori inclusi e crea un IPA da installare in LiveContainer o da condividere, anche dopo aver chiuso e riaperto l'app. Vedi [Compilare sul dispositivo](#compilare-sul-dispositivo). |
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
| **Account GitHub** | per il motore GitHub: un account con un token di accesso personale (vedi [Token di GitHub](#token-di-github)) |
| **Motore sul dispositivo** | l'SDK di iOS, da scaricare con un Apple ID o importare da un Mac (vedi [SDK di iOS](#sdk-di-ios)); non serve un account GitHub, salvo per preparare le parti che l'iPhone non sa creare |
| **Per creare ActionsRunner** | solo GitHub Actions, oppure Xcode 27.2 su macOS con [XcodeGen](https://github.com/yonaskolb/XcodeGen) |
| **Bundle ID** | `com.iamgasgass.actionsrunner` |

## Installazione

1. Apri l'ultima run del branch `wright` di
   **[Build iOS App](https://github.com/iamgasgass/ActionsRunner/actions/workflows/build.yml?query=branch%3Awright)** con il
   lavoro *Build IPA* riuscito. Serve l'accesso a GitHub.
2. Scarica l'artifact **`ActionsRunner-unsigned-ipa`** (conservato 30 giorni) ed estrai
   `ActionsRunner-unsigned.ipa`.
3. Installa l'IPA con **AltStore**, **SideStore**, **Sideloadly** o **TrollStore**, oppure aprilo in **LiveContainer**. I
   primi tre lo firmano con il tuo Apple ID durante l'installazione.

Con il motore sul dispositivo l'IPA pesa circa 170 MB. Il numero fra parentesi accanto alla versione, in **Impostazioni**, è
quello dell'esecuzione del workflow che l'ha creato.

> [!TIP]
> Con un tag `v*` il workflow pubblica anche una **Release** con l'IPA allegato. Vedi
> [Firma e release opzionali](#firma-e-release-opzionali).

## Primi passi

Per usare i runner di GitHub (per l'altro motore vedi [Compilare sul dispositivo](#compilare-sul-dispositivo)):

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

## Compilare sul dispositivo

Apri un progetto e tocca **Compila sul dispositivo**. I compilatori (Swift 6.4.2, Clang per C, C++ e
Objective-C, Rust 1.101) e il linker girano dentro l'app: il codice non lascia l'iPhone. Il motore GitHub resta com'è, i due sono indipendenti.

1. **Impostazioni → Motore sul dispositivo**: installa l'SDK di iOS (una volta sola).
2. Nel progetto, **Compila sul dispositivo** → scegli app e configurazione → **Compila**. Se il progetto ha un workflow
   che crea l'app, sono già scelti il progetto, l'app e la configurazione che compila GitHub.
3. **Installa in LiveContainer**, oppure **Condividi l'IPA**.

L'IPA non è firmato: lo firma chi lo installa. Il riquadro **Ultimo IPA compilato**, con data, versione e dimensione, resta
nella stessa schermata anche dopo aver chiuso l'app o se una compilazione successiva non riesce. Il file è anche nell'app
File, nella cartella *IPA*: due progetti la cui app ha lo stesso nome usano lo stesso file, e l'ultimo compilato sostituisce l'altro.

I moduli di sistema si preparano una volta sola, dopo l'installazione dell'SDK. In **Debug** si ricompilano solo i
file cambiati e quelli che ne dipendono; in **Release** ogni modulo cambiato si ottimizza per intero, usando più core
per generare il codice. Un modulo che non cambia la propria interfaccia non fa ricompilare chi lo usa.

Tieni l'app aperta fino alla fine: la memoria necessaria cresce con il progetto (da circa 500 MB a 2 GB per un'app di
66.000 righe) e, se manca, iOS chiude l'app. Se prevede che non basti, il log avvisa prima di cominciare. Debug è più veloce di Release e ne usa un po' meno.

### SDK di iOS

L'SDK appartiene ad Apple e non è incluso. Due modi per averlo:

- **da Apple**: accedi con il tuo Apple ID nella pagina di Apple. L'app scarica solo la parte che serve
  (circa 385 MB, 163 MB installati), la verifica e, se si interrompe, riprende. Non vede Apple ID e password:
  riceve un permesso temporaneo per il download, tenuto in memoria e inviato solo ad Apple;
- **da un Mac** con Xcode 27.2 o 27.3: `OnDevice/make-sdk-zip.py 27.2 sdk.zip`, poi **Scegli lo zip**.

### LiveContainer

ActionsRunner può girare da sola o dentro [LiveContainer](https://github.com/LiveContainer/LiveContainer), e
sceglie da sé come consegnare l'IPA:

| ActionsRunner gira | Installazione |
| --- | --- |
| da sola | LiveContainer si apre e scarica l'IPA da `127.0.0.1` |
| in LiveContainer, multitasking | LiveContainer riceve direttamente il file |
| in LiveContainer, a schermo intero | copia l'indirizzo e torna a LiveContainer: tocca **+**, installazione da URL, incolla |

Alcune funzioni dipendono da come è installata **l'app compilata**. Il **cambio di icona**, per esempio, iOS lo accetta solo
se l'identificativo nella firma è quello dell'app: dentro LiveContainer la firma è di LiveContainer, quindi la richiesta
di norma fallisce (`OSStatus -54`), da qualunque motore venga l'IPA. Per usarlo installa l'IPA con uno strumento che lo firmi con
l'identificativo completo dell'app, non con uno generico (`PREFISSO.*`).

### Log ed errori

- **Segui il log** mostra la compilazione mentre avviene e resta sull'ultima riga; se scorri indietro si ferma, e un
  pulsante lo fa ripartire. **Condividi il log** invia il testo completo, con gli errori.
- Il log si scrive su file durante la compilazione: resta anche se l'app si chiude all'improvviso, e alla riapertura dice
  a che punto era e, quando si può sapere, il motivo.
- Se un errore può dipendere da un file rovinato, **File danneggiati?** elenca quelli rimasti dalla compilazione: si
  tolgono uno alla volta o con **Rimuovi e ricompila**. I file del progetto non si toccano.
- **Impostazioni → Manutenzione** elimina tutti i moduli compilati e i file temporanei. Gli IPA restano.

### Cosa si può compilare

Progetti `.xcodeproj` (anche nel formato `project.xcproj` di Xcode 27) e XcodeGen, app di Swift Playgrounds e cartelle con un file `@main`, con framework
interni e pacchetti Swift, locali o su GitHub, GitLab e Bitbucket (versione, branch o commit completo).

Si compilano insieme all'app anche i progetti inseriti nel suo, quelli dello stesso `.xcworkspace` e le librerie di
**CocoaPods**. Se la cartella `Pods` non è nel repository la crea `pod install`, che gira solo su un Mac: l'app lo
segnala e si prepara una volta [su GitHub](#app-complete-la-preparazione-su-github). I nomi dei file si cercano come sul Mac, senza distinguere
maiuscole e minuscole.

Del workflow del progetto l'app legge il comando `xcodebuild`, anche dentro script e Makefile: le impostazioni scritte
lì (per esempio `SWIFT_ACTIVE_COMPILATION_CONDITIONS=…`) valgono anche sull'iPhone. Quelle che dipendono da
qualcosa che si conosce solo durante l'esecuzione su GitHub si saltano.

| Elemento | Sul dispositivo |
| --- | --- |
| Swift, SwiftUI, UIKit, macro di Apple (`@Observable`, `#Preview`, …) | sì |
| Cataloghi di risorse: immagini (PNG, JPEG, HEIF, PDF, SVG) con tutte le varianti, colori, simboli, dati, atlanti, icone anche alternative e di Icon Composer | sì, in un `Assets.car` come quello di Xcode. No texture, oggetti di realtà aumentata e adesivi: il log avvisa |
| Colore d'accento, testi `.xcstrings` | sì |
| Framework già compilati (`.xcframework`, `.framework`, `.a`), `OTHER_LDFLAGS` | sì, statici e dinamici |
| Estensioni e widget | sì, compilati e inseriti nell'app |
| Modelli Core Data (`.xcdatamodeld`), con le classi generate | sì |
| Shader Metal | sì, tradotti da iOS per il dispositivo che compila; se non può salvarli, si preparano su GitHub |
| Cataloghi, modelli Core Data e shader nei pacchetti Swift | sì |
| Modelli Core ML (`.mlmodel`, `.mlpackage`), con la classe generata | sì |
| Azioni di Comandi Rapidi e App Shortcuts, con le frasi per Siri | sì; se una usa qualcosa che il motore non sa descrivere, l'app lo dice e propone GitHub |
| Script di build (sh e bash) | sì, con i comandi più usati (`cp`, `sed`, `grep`, `find`, `PlistBuddy`, `plutil`, `awk`, `git` in lettura, …); se uno usa altro, l'app lo dice e propone GitHub |
| Script e comandi `python3` | sì, con Python 3.14 e la sua libreria standard inclusi nell'app, connessioni a Internet (`https`) e `multiprocessing` |
| Pacchetti di Python (`pip install`, `requirements.txt`, `python3 -m venv`, quelli installati dal workflow) | sì, se sono scritti tutti in Python; quelli con codice nativo (`numpy`, `Pillow`) no: iOS non carica librerie non firmate con l'app |
| Storyboard e interfacce `.xib`, anche nei pacchetti Swift | sì, per gli elementi più usati; se ce n'è uno che il motore non sa tradurre, l'app lo dice e propone GitHub |
| Librerie in Rust, create da uno script che usa `cargo` | sì: `rustc` e `cargo` sono dentro all'app e gli script del progetto li usano lì. Il framework di un progetto vero è stato compilato su un iPhone; `ring` e `aws-lc-sys` sono provati nel simulatore. La prima volta è lenta, poi si riusa il risultato. Le librerie che richiedono CMake si preparano su GitHub |
| Librerie in C, C++ e Objective-C collegate con `-l` (`OTHER_LDFLAGS`) | sì, se sono nel progetto o se il suo `Makefile` ha una regola che le crea: `make`, `clang`, `ar` e `libtool` li esegue il motore, e si rifà solo ciò che è cambiato. Se ne manca una che si crea in altro modo (`configure`, CMake, Meson), l'app la nomina prima di compilare e propone GitHub |
| App per Apple Watch, App Clip | no: l'app si compila senza, oppure si preparano su GitHub |
| C, C++, Objective-C, Objective-C++ e assembly, anche insieme a Swift | sì, nell'app, nei framework, nelle estensioni e nei pacchetti |
| Swift che usa direttamente classi e contenitori di C++ (`objcxx`, `.interoperabilityMode(.Cxx)`) | sì, anche nei pacchetti |
| `Package.swift` con codice vero (condizioni, funzioni, cicli, file letti dal pacchetto) | sì: l'app lo interpreta. Non può avviare programmi né vedere variabili d'ambiente, e le funzioni facoltative (*traits*) chieste da un altro pacchetto non sono ancora supportate |
| Risorse dei pacchetti Swift | sì, tutti i tipi: `.process`, `.copy`, `.embedInCode` e quelle per lingua, anche da Objective-C |
| Pacchetti con framework già compilati (`binaryTarget`) | sì, scaricati e verificati con l'impronta di `Package.swift` |
| Plugin di build che controllano solo lo stile (SwiftLint, SwiftFormat) | si saltano: l'app è la stessa |
| Macro dei pacchetti Swift | sì, compilate ed eseguite sul dispositivo, con la versione di swift-syntax di Xcode |
| Plugin di build che creano codice o risorse, dei pacchetti e del progetto | sì: il plugin e i suoi strumenti si compilano e si eseguono sul dispositivo, compresi quelli già pronti (`.artifactbundle`) con una versione per Mac arm64; se uno strumento avvia altri programmi, l'app lo dice e propone GitHub |
| Versione minima di iOS | 17.0 o successiva |

iOS non permette di avviare programmi: gli script li esegue un interprete dentro all'app. Ciò che scrivono nel
progetto resta in una copia, quindi i sorgenti non cambiano; se uno script non può arrivare in fondo, le sue
modifiche si annullano. SwiftLint, SwiftFormat e l'invio dei simboli a Crashlytics o Sentry si saltano, perché
l'app è la stessa anche senza.

In `Info.plist` si scrivono anche le chiavi che aggiunge Xcode (`DTXcode`, `DTSDKName`, …). A ogni build della CI cataloghi,
immagini e colori creati dal motore si confrontano con quelli compilati da Xcode a partire dagli stessi file.

### App complete: la preparazione su GitHub

Alcune parti si creano solo su un Mac: ciò che producono gli script che usano programmi non disponibili
sull'iPhone (`configure`, CMake, Meson, l'SDK del Mac), gli elementi di storyboard e `.xib` che il motore non sa tradurre. Se al progetto ne servono, l'app le elenca e propone:

- **Prepara con GitHub**: carica una copia del progetto nel repository che scegli, nel branch `actionsrunner-frameworks`. Un Mac esegue i passaggi del
  workflow del progetto fino alla compilazione, saltando quelli che pubblicano, e al termine l'app importa il
  risultato. Si fa una volta: poi il codice Swift si compila sempre sul dispositivo e l'IPA contiene tutto;
- **Importa da uno zip**: l'artifact di una preparazione, oppure un framework già pronto, anche per aggiornarne uno
  già importato. Lo cerca a qualunque profondità, anche in uno zip dentro lo zip.

Se manca solo una parte non indispensabile, **Compila** chiede una volta se procedere senza.

> I passaggi eseguiti possono usare i secrets del repository. Il risultato resta su GitHub per 7 giorni e, se il
> repository è pubblico, chiunque abbia un account può scaricarlo, compresi i file creati a partire da un secret.

Se cambia ciò da cui dipendono le parti preparate, l'app chiede di rifare la preparazione. Non può accorgersi di
modifiche ai file letti solo dagli script: in quel caso tocca **Prepara di nuovo**.

Per tutto il resto c'è il motore GitHub.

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
- App Transport Security attivo: nessuna connessione non cifrata verso internet. L'IPA per LiveContainer è
  servito solo su `127.0.0.1`, per pochi minuti.
- Nessuna analisi, telemetria o servizio esterno oltre a GitHub, ad Apple (solo per scaricare l'SDK) e ai
  siti che il tuo progetto indica per i suoi pacchetti: GitLab, Bitbucket, PyPI e quelli dei framework già compilati.

## Build con GitHub Actions

Il workflow [`.github/workflows/build.yml`](.github/workflows/build.yml) gira su **`xcode-27`** e parte con:

| Evento | Effetto |
| --- | --- |
| `push` su `main` / `master` / `wright` | build, test e IPA non firmato |
| `pull_request` | build di verifica |
| tag `v*` | build e **Release** di GitHub con gli IPA |
| `workflow_dispatch` | build manuale, configurazione **Release** o **Debug**; con `prova` esegue solo i test indicati, senza creare l'IPA |

Due lavori indipendenti: se uno dei due non riesce, l'altro finisce comunque.

- **Build IPA**: `brew install xcodegen` → `OnDevice/prepare.sh` (scarica, verifica e prepara i compilatori) →
  `xcodegen generate` → `xcodebuild archive` senza firma → `Payload/` → **`ActionsRunner-unsigned.ipa`** caricato come artifact.
- **Test**: i test del motore su macOS, quelli dell'app nel simulatore con il compilatore vero, e l'avvio delle app che ha creato.

GitHub ha pochi Mac con Xcode 27: se non ne trova uno libero, ogni lavoro si ripete da solo fino a cinque volte. Una nuova
build completa sullo stesso ref annulla quella in corso.

`rustc` e `cargo` per iPhone hanno workflow propri ([`rust.yml`](.github/workflows/rust.yml), che può durare ore, e
[`cargo.yml`](.github/workflows/cargo.yml)), che partono solo se cambia `OnDevice/rust`. Il risultato resta nella cache di
GitHub, da cui lo prende la build; se non c'è, l'app si crea lo stesso, ma le librerie in Rust si preparano su GitHub.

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
OnDevice/prepare.sh ios iossim     # facoltativo: il compilatore per il motore sul dispositivo
ONDEVICE=YES xcodegen generate     # senza ONDEVICE=YES resta il solo motore GitHub
open ActionsRunner.xcodeproj
```

`OnDevice/prepare.sh` richiede Xcode 27.2 e `zstd`. Rust si aggiunge solo se `ONDEVICE_RUST` indica la cartella creata da
`OnDevice/rust/build.sh` e `build-cargo.sh`.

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
| `OnDeviceToolchainTests`, `OnDeviceBuildTests` | compilatore vero nel processo, app completa per simulatore e dispositivo, librerie in Rust, C++ da Swift, importazione dell'SDK, consegna dell'IPA (servono le variabili impostate in CI) |
| `InterfaceLoadingTests` | storyboard e `.xib` creati dal motore, letti da UIKit |
| `AssetColorTests` | immagini, simboli e colori dei cataloghi confrontati con quelli compilati da Xcode (servono le variabili impostate in CI) |
| `ZipTests` | andata e ritorno ZIP, CRC-32 |

Il motore ha i suoi test, oltre 450: `swift test --package-path Packages/OnDeviceKit`, su macOS o Linux. Alcuni partono solo
con le variabili impostate in CI. La CI esegue tutto, poi installa e avvia nel simulatore le app compilate dal motore.

## Architettura

```text
.
├── project.yml                     XcodeGen: target app e test
├── .github/
│   ├── workflows/build*.yml        CI: IPA non firmato, firmato e release opzionali, test
│   ├── workflows/{rust,cargo}*.yml rustc e cargo per iPhone
│   └── assets/                     icone di questo README
├── OnDevice/                       script e versioni di compilatore, Rust, Python, plugin delle macro e SDK
├── Packages/OnDeviceKit/Sources/   motore sul dispositivo
│   ├── OnDeviceKit/
│   │   ├── Project/                .xcodeproj, XcodeGen, Swift Playgrounds, impostazioni di build
│   │   ├── Packages/, AgentKit/    pacchetti Swift: Package.swift, versioni, download, piano di build
│   │   ├── Build/, Engine/         la compilazione: compilatore, linker, Info.plist, IPA, log
│   │   ├── Swift/, Native/         moduli Swift e build incrementali; C, C++, Objective-C, assembly
│   │   ├── Assets/, Resources/     Assets.car; Core Data, Core ML, Metal, App Intents e Siri
│   │   ├── Interfaces/             storyboard e .xib
│   │   ├── Scripts/                interprete di sh e bash, awk, git, PlistBuddy, Python
│   │   ├── Macros/, Programs/      macro e plugin dei pacchetti
│   │   ├── Rust/, Binaries/        rustc e cargo; framework già compilati
│   │   ├── Preparation/            parti da preparare su GitHub
│   │   ├── LiveContainer/          come consegnare l'IPA
│   │   └── Appwright/, Support/    SDK di Apple, testi localizzati, ZIP; parti comuni
│   ├── OnDeviceRun/                esecuzione dei programmi appena compilati dentro l'app
│   └── OnDeviceObjC/               eccezioni di Objective-C
├── Sources/ActionsRunner/
│   ├── App/                        avvio, schede, RunCenter (run attive e ripristino)
│   ├── GitHub/
│   │   ├── GitHubAPI.swift         client REST: ETag, limiti di richieste, tentativi, paginazione
│   │   ├── GitHubActions.swift     repository, dispatch, run, job, log, artifact, secrets
│   │   ├── RepoUploader.swift      caricamento tramite la Git Data API
│   │   ├── CloudRun.swift          avvio e monitoraggio di una run, notifiche
│   │   └── SealedBox.swift         crypto_box_seal: X25519, XSalsa20-Poly1305, BLAKE2b
│   ├── OnDevice/                   collegamento al compilatore, SDK, consegna a LiveContainer, chiusure improvvise
│   ├── Core/                       JSON ordinato, parser YAML, modelli di stato
│   ├── Workflow/                   modello e validazione dei workflow, matrix, filtri dei branch
│   ├── Expressions/                parser e valutatore delle espressioni ${{ }}
│   ├── Storage/                    progetti, impostazioni, Portachiavi, ZIP (DEFLATE, CRC-32)
│   ├── Views/                      schermate SwiftUI e componenti Liquid Glass
│   └── Resources/Assets.xcassets   AppIcon (chiara, scura, tinted), AppMark, colori
└── Tests/ActionsRunnerTests/       unit test
```

## Limiti noti

- I workflow non girano sul dispositivo, nemmeno con il motore locale, che compila l'app e basta: servono un account GitHub e i minuti di Actions del repository. I
  runner standard sono gratuiti per i repository pubblici; per quelli privati i job macOS consumano più minuti.
- Il motore sul dispositivo è provato in CI nel simulatore e con controlli sull'IPA per iPhone, che non sostituiscono le
  prove su un telefono: memoria e regole di iOS possono dare risultati diversi. Se capita, **Condividi il log**.
- Gli ZIP devono usare la compressione *store* o *deflate*, cioè quella di ogni archiviatore comune.
- Se GitHub tronca l'elenco dell'albero remoto (repository molto grandi), il branch viene ricostruito per
  intero invece che in modo incrementale.
- Il log di uno step in corso compare quando GitHub lo rende disponibile, quindi a blocchi e non riga per riga.

## Licenza

[AGPL-3.0](LICENSE). Il motore sul dispositivo deriva in parte da
[Appwright](https://github.com/blackpaw-studio/appwright) (AGPL-3.0) e
[AgentKit](https://github.com/blackpaw-studio/agentkit-swift) (Apache-2.0) di Blackpaw Studio. L'elenco completo è in
[NOTICE](NOTICE) e nell'app, in **Impostazioni → Licenze**.

<div align="center">
<sub>SwiftUI per iPhone e iPad</sub>
</div>
